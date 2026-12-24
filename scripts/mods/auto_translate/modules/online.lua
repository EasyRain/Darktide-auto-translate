-- online.lua — drives the machine translation queue, one request at a time.
--
-- The game thread must never block, so this is a poll loop rather than a function
-- that runs to completion: mod.update() calls M.update(mod, dt) once per frame,
-- which either collects a finished response or starts the next request. All the
-- per-provider knowledge (URLs, language spellings, response shapes) lives in the
-- native core (at_core.dll) — the same code at_cli.exe exercises offline.
--
-- Why the parsing is not done here: logic in Lua can only be tested by launching
-- the game, which is exactly what we wanted to stop doing. See src/at_online.c.
local M = {}

local util
local store
local glossary
local engines
local injector
local custom          -- modules/custom.lua: builds requests for a user-described endpoint

function M.init(u, s, g, e, i, c)
    util = u
    store = s
    glossary = g
    engines = e
    injector = i
    custom = c
end

-- ---------------------------------------------------------------------------
-- Native core
-- ---------------------------------------------------------------------------
local core = nil              -- ffi library handle, nil until loaded
local core_state = "unloaded" -- unloaded | ok | failed
local core_reason = nil

local CORE_PATHS = {
    "../mods/auto_translate/bin/at_core.dll",
    "mods/auto_translate/bin/at_core.dll",
    "../../mods/auto_translate/bin/at_core.dll",
}

local CDEF = [[
int at_available(void);
const char* at_error(void);
const char* at_version(void);
int at_http_get(const char*, const char*);
int at_http_get_ex(const char*, const char*, const char*);
int at_http_post(const char*, const char*, const char*, const char*, const char*);
int at_http_poll(int*, int*, int*, char*, int, int*, unsigned long*);
int at_http_pending(void);
const char* at_win_error_text(unsigned long);
int at_set_proxy(const char*);
int at_set_use_system_proxy(int);
const char* at_proxy_in_use(void);
const char* at_proxy_hint(void);
int at_online_provider_known(const char*);
int at_online_needs_key(const char*);
int at_online_uses_post(const char*);
int at_online_host(const char*, const char*, char*, int);
int at_online_path(const char*, const char*, const char*, const char*, const char*, char*, int);
int at_online_body(const char*, const char*, const char*, const char*, char*, int);
int at_online_body_multi(const char*, const char*, const char*, const char**, int, char*, int);
int at_online_supports_multi_text(const char*);
int at_online_headers(const char*, const char*, char*, int);
void at_online_set_region(const char*);
void at_online_set_appid(const char*);
const char* at_online_content_type(const char*);
int at_online_parse(const char*, const char*, char*, int);
int at_online_parse_at(const char*, const char*, int, char*, int);
int at_online_bootstrap_needed(const char*);
int at_online_bootstrap_path(const char*, char*, int);
int at_online_bootstrap_parse(const char*);
int at_online_bootstrap_ready(void);
void at_online_bootstrap_clear(void);
const char* at_online_error(void);
int at_online_lang_code_for(const char*, const char*, char*, int);
int at_set_model_dir(const char*);
int at_set_model_threads(int);
int at_model_ready(void);
int at_model_status(void);
int at_load_model_async(void);
int at_submit(const char*, const char*);
int at_poll(char*, int);
const char* at_model_error(void);
long long at_model_disk_size(void);
int at_model_threads(void);
int at_model_core_count(void);
int at_model_loaded_dir(char*, int);
int at_download_start(const char*, const char*, const char*);
int at_download_use_proxy(int);
int at_download_proxy_mode(void);
int at_download_route_is_proxied(const char*);
int at_download_status(void);
long long at_download_received(void);
long long at_download_total(void);
int at_download_cancel(void);
const char* at_download_error(void);
const char* at_download_path(void);
int at_sha256_file(const char*, char*, int);
long long at_file_size64(const char*);
int at_delete_file(const char*);
int at_json_string_at(const char*, const char*, char*, int);
]]

-- Reads a C string safely: a NULL pointer is cdata (truthy!) in LuaJIT, so a
-- plain nil check is not enough.
local function cstr(ptr)
    local ffi = Mods and Mods.lua and Mods.lua.ffi
    if not (ffi and ptr) then
        return nil
    end
    local ok, s = pcall(ffi.string, ptr)
    if ok and type(s) == "string" then
        return s
    end
    return nil
end

-- Loads the DLL once. Returns the library handle, or nil plus a reason.
function M.load_core(mod)
    if core then
        return core
    end
    if core_state == "failed" then
        return nil, core_reason
    end

    local ffi = Mods and Mods.lua and Mods.lua.ffi
    if not (ffi and ffi.cdef and ffi.load) then
        core_state = "failed"
        core_reason = "LuaJIT FFI is unavailable"
        return nil, core_reason
    end

    local ok, err = pcall(ffi.cdef, CDEF)
    if not ok then
        -- re-declaring the same prototypes is harmless; do not let it stop us
        util.log(mod, "ffi.cdef reported: %s", tostring(err))
    end

    local tried = {}
    for _, path in ipairs(CORE_PATHS) do
        local loaded, handle = pcall(ffi.load, path)
        if loaded and handle then
            local probed, available = pcall(function()
                return handle.at_available()
            end)
            if probed and available == 1 then
                core = handle
                core_state = "ok"
                -- ffi.string, not tostring: at_version() returns a `const char*`, and tostring on
                -- a cdata pointer is what printed "[cdata (deleted)]" in the game log - in the one
                -- line that says which core version is loaded.
                util.info(mod, "native core loaded: %s (v%s)", path,
                    tostring(ffi.string(handle.at_version())))
                return core
            end
            tried[#tried + 1] = path .. " (loaded but not available)"
        else
            tried[#tried + 1] = path .. " (" .. tostring(handle) .. ")"
        end
    end

    core_state = "failed"
    core_reason = "at_core.dll not found or unusable: " .. table.concat(tried, "; ")
    util.warn(mod, "%s", core_reason)
    return nil, core_reason
end

function M.core_status()
    return core_state, core_reason
end

-- ---------------------------------------------------------------------------
-- Tuning
-- ---------------------------------------------------------------------------
-- How often a request may be sent, per engine. Two different reasons, two different numbers.
--
-- The free endpoints are rate limited by request and are the tier most likely to be cut off,
-- so they get one request per second - a burst inside the same second is what gets them to
-- stop answering, and no amount of batching makes that safe. With batching (up to eight short
-- labels per request) that is still several times the throughput of a request per label.
--
-- The API is paid or quota'd rather than hostile: being rate limited costs a 300 s cooldown, so
-- a request every 0.25 s is the sensible ceiling. The API does *not* need the request-count
-- relief the free endpoints do (DeepL's limit is characters, not requests), but batching still
-- saves the round trips - the marker text it adds is a few characters per label, which is why
-- the option is worth having on a fast engine and mandatory on a slow one.
local MIN_INTERVAL_FREE = 1.0
local MIN_INTERVAL_API = 0.25

-- HTTP 429/403 means "you are over the quota" — back off instead of burning
-- through the rest of the queue (the same idea as Lingua's 300 s cooldown).
local QUOTA_COOLDOWN = 300

-- The rate-limit path (HTTP 429). A rate limit is nearly always transient: the service wants
-- fewer requests per second, not five minutes of silence. So the queue waits a few seconds (the
-- "rate_limit_pause" slider, default 3) *and* the pace backs off - the request interval doubles
-- up to BACKOFF_MAX and halves again after a run of answers. Measured on a DeepL free key: 225
-- keys went out at 0.25 s per request and the 429 arrived at ~4 requests/s, so slowing the pace
-- removes the cause instead of only waiting out the symptom.
--
-- The long cooldown is kept for the cases where waiting is the only answer: HTTP 403 (a key
-- problem) and a 429 that repeats after the backoff has already grown (three in a row).
local RATE_LIMIT_PAUSE = 3            -- fallback when the slider cannot be read
local RATE_LIMIT_PAUSE_MAX = 300      -- hand-edited settings are clamped to this
local RATE_LIMIT_STREAK_HARD = 3      -- this many 429s in a row -> QUOTA_COOLDOWN instead
local BACKOFF_MAX = 8                 -- interval ceiling: API 0.25 s -> 2 s, free 1 s -> 8 s
local BACKOFF_DECAY_AFTER = 20        -- answered requests before the interval halves again

local backoff = 1                     -- multiplier on the per-engine request interval
local backoff_ok = 0                  -- answers since the last backoff change
local rate_limit_streak = 0           -- 429s in a row, cleared by any answer
local rate_limit_notified = false     -- one rate-limit notice per run

-- How long to wait after a 429, from the player's slider and clamped: the settings file is a text
-- file a player can edit, and a negative or absent value must not turn into a busy loop.
local function rate_limit_pause(mod)
    local value
    if mod and type(mod.get) == "function" then
        local ok, got = pcall(mod.get, mod, "rate_limit_pause")
        if ok then
            value = tonumber(got)
        end
    end
    if not value then
        return RATE_LIMIT_PAUSE
    end
    return math.max(1, math.min(RATE_LIMIT_PAUSE_MAX, math.floor(value)))
end

-- One rate limit: the pace backs off and the streak grows. Returns true when waiting longer is
-- the only answer left, in which case the caller uses QUOTA_COOLDOWN rather than the slider.
local function note_rate_limit()
    rate_limit_streak = rate_limit_streak + 1
    backoff_ok = 0
    backoff = math.min(backoff * 2, BACKOFF_MAX)
    return rate_limit_streak >= RATE_LIMIT_STREAK_HARD
end

-- A service that answered: the streak is over, and after a run of answers the pace comes back.
local function note_rate_limit_ok()
    rate_limit_streak = 0
    if backoff <= 1 then
        return
    end
    backoff_ok = backoff_ok + 1
    if backoff_ok >= BACKOFF_DECAY_AFTER then
        backoff_ok = 0
        backoff = math.max(1, backoff / 2)
    end
end

-- Everything the *old* configuration taught us about pacing, dropped. A different service has its own
-- limits, and inheriting a doubled interval (or a "three 429s in a row" streak) from the provider the
-- player just switched away from makes the new one look slow or throttled before it has said anything.
-- A field rather than a `local function`: this chunk is at LuaJIT's ceiling of 200 locals, and one
-- more local is a load error ("main function has more than 200 local variables").
function M.reset_pacing()
    backoff, backoff_ok, rate_limit_streak, rate_limit_notified = 1, 0, 0, false
end

local LOG_EVERY = 25

-- How much of a reply this layer keeps, and the ceiling the core clamps it to (AT_MAX_BODY).
-- 256 KB was enough for every translation API and not for Bing's translator page (645,986 bytes
-- measured, session block at offset 579,411), which is the one reply that is a whole web page.
local BODY_CAP = 1536 * 1024
local SMALL_CAP = 8192
local PATH_CAP = 16384

local ffi_ready = nil
local body_buf, host_buf, path_buf, out_buf, id_buf, result_buf, code_buf, len_buf, win_buf, headers_buf

local function ensure_buffers()
    if ffi_ready ~= nil then
        return ffi_ready
    end
    local ffi = Mods and Mods.lua and Mods.lua.ffi
    if not (ffi and ffi.new) then
        ffi_ready = false
        return false
    end
    -- body_buf doubles as the POST request body (the core copies it when the job
    -- is queued) and as the response buffer.
    body_buf = ffi.new("char[?]", BODY_CAP)
    host_buf = ffi.new("char[?]", 512)
    path_buf = ffi.new("char[?]", PATH_CAP)
    out_buf = ffi.new("char[?]", SMALL_CAP)
    headers_buf = ffi.new("char[?]", 1024)
    id_buf = ffi.new("int[1]")
    result_buf = ffi.new("int[1]")
    code_buf = ffi.new("int[1]")
    len_buf = ffi.new("int[1]")
    win_buf = ffi.new("unsigned long[1]")
    ffi_ready = true
    return true
end

-- ---------------------------------------------------------------------------
-- Text safety
--
-- A translation goes into the game's localization table and may pass through
-- string.format (DMF's localize always calls it). A '%' the source did not have
-- either throws "invalid option" or silently eats a character, so a translation
-- whose format specifiers do not match the source is refused rather than stored.
--
-- Scanned by hand instead of by pattern: in "%%s" the first two characters are an
-- escaped percent, and a Lua pattern cannot tell that apart from the specifier "%s".
-- ---------------------------------------------------------------------------
local FLAG_CHARS = "[-+ #0-9.]"
local CONV_CHARS = "[diouxXeEfgGqcs]"

-- Returns: counts by specifier, total specifiers, count of lone '%' (unsafe).
local function scan_format(text)
    local counts, total, strays = {}, 0, 0
    local i, n = 1, #text

    while i <= n do
        if text:sub(i, i) == "%" then
            local j = i + 1
            if text:sub(j, j) == "%" then
                i = j + 1 -- literal percent, safe
            else
                while j <= n and text:sub(j, j):match(FLAG_CHARS) do
                    j = j + 1
                end
                if text:sub(j, j):match(CONV_CHARS) then
                    local spec = text:sub(i, j)
                    counts[spec] = (counts[spec] or 0) + 1
                    total = total + 1
                    i = j + 1
                else
                    strays = strays + 1
                    i = i + 1
                end
            end
        else
            i = i + 1
        end
    end

    return counts, total, strays
end

-- The offline model marks anything it could not represent with SentencePiece's
-- unknown-token marker (U+2047). It appears whenever the model produced <unk> -
-- an out-of-vocabulary word, or a glossary placeholder whose bracket characters it
-- could not encode - and it means content was lost. Stored, it shows up in the game
-- as "⁇" in the middle of a sentence, so it is refused instead. A service never
-- returns this character, so the check costs the online path nothing.
local UNK_MARKER = "\226\129\135"   -- UTF-8 for U+2047, written byte-wise: Lua 5.1


-- The placeholder characters, without naming a member the glossary module does not have (it has no
-- close accessor, and the api check insists every member named here exists).
local PLACE_OPEN = (type(glossary) == "table" and glossary.placeholder_open
    and glossary.placeholder_open()) or "⟦"
local PLACE_CLOSE = "⟧"

-- Hide the line breaks from the service, the way the terms and the markup are hidden.
--
-- The online paths send an item's whole text, and a service collapses blank lines: measured, bing
-- turned "...\n\nSet to 0 to disable." into "...\nSet to 0 to disable." and once dropped both
-- breaks. The offline path does not need this - it translates the text line by line (dispatch_lines).
--
-- With the break masked, glossary.unmask puts it back and counts a placeholder that did not come back
-- as missing, so a service that loses a break is refused instead of stored collapsed - the same
-- enforcement the terms and the rich-text tags already have.
local function mask_breaks(text, tokens)
    if type(text) ~= "string" or not text:find("\n", 1, true) then
        return text, tokens
    end
    if type(tokens) ~= "table" then
        tokens = {}
    end
    local out = {}
    for i = 1, #tokens do
        out[i] = tokens[i]
    end
    text = text:gsub("\n", function()
        out[#out + 1] = { term = "\n", raw = true }
        return PLACE_OPEN .. (#out - 1) .. PLACE_CLOSE
    end)
    return text, out
end

-- Send the named terms as plain text instead of placeholders, and compact the token list so the
-- remaining placeholders still match it.
--
-- Plan A for a service that drops a placeholder: measured, both bing and Google (japanese) dropped the
-- "tab" token from "Choose a {hotkey} to use as the 'reset {tab} to default {settings}' keybind",
-- reading the sentence as "reset (the settings) to default". A word cannot be dropped the way a
-- bracketed token can, so the retry sends that one word as words; the answer is kept, and the term
-- arrives as the service renders it rather than as our glossary spells it.
local function relax_mask(text, tokens, relax)
    if type(relax) ~= "table" or type(tokens) ~= "table" then
        return text, tokens
    end
    local kept, map, relaxed = {}, {}, 0
    for i = 1, #tokens do
        if relax[i] then
            local pattern = PLACE_OPEN .. "%s*" .. tostring(i - 1) .. "%s*" .. PLACE_CLOSE
            text = text:gsub(pattern, function()
                return tokens[i].term
            end, 1)
            relaxed = relaxed + 1
        else
            kept[#kept + 1] = tokens[i]
            map[i - 1] = #kept - 1
        end
    end
    if relaxed == 0 then
        return text, tokens
    end
    -- Renumber. A placeholder whose token is gone keeps its old index, and the leftover guard then
    -- refuses the answer - which is the honest outcome for a token we could not place.
    text = text:gsub(PLACE_OPEN .. "%s*(%d+)%s*" .. PLACE_CLOSE, function(index)
        local new = map[tonumber(index)]
        if new == nil then
            return nil
        end
        return PLACE_OPEN .. new .. PLACE_CLOSE
    end)
    return text, kept
end

M.relax_mask_for_tests = relax_mask

-- The wire form lives in glossary; the wrappers keep this file working when a test double provides only
-- mask and unmask (the smoke tests do), and when the module is absent entirely.
-- Which wire form this provider's text goes out in.
--
-- Circled digits by default (0.3.8 measured them as what the services keep), and bracketed labels for the
-- one service measured to rewrite single glyphs: a self-hosted LibreTranslate 1.9.6 turns `①` into `1` and
-- `Ⓐ` into `B`, but keeps `[a]` exactly. See the WIRE_LABELS comment in modules/glossary.lua.
--
-- Held in one variable rather than threaded through ten call sites, which is safe because this module keeps
-- exactly one request in flight (the single `inflight` slot): a reply is read before the next request is
-- built. It is set where a request is built and reset from req.provider where a reply is read, so the two
-- directions cannot disagree.
local current_wire = nil

M.wire_for_for_tests = nil   -- assigned below, after the definition
local function wire_for(provider)
    -- Baidu gets bracketed labels, measured 2026-10-12: with a circled digit in the string the endpoint
    -- decides there is nothing to translate and returns it untouched - "Show ①" came back as "Show ①",
    -- "Show ① ②" as itself, and it is why the store held "Show 浩劫任务" (the term was restored, the word
    -- around it never was). The same string with a bracket came back translated: "Show [a]" -> "显示[a]".
    --
    -- Nothing else is switched yet. The circled digits were measured in 0.3.8 against DeepL, Google and bing
    -- and they keep them, so this is a per-provider choice until those three are measured again with the
    -- label form.
    if provider == "baidu" then
        return "labels"
    end
    return nil
end
M.wire_for_for_tests = wire_for

-- Percent escapes, and why they need a pair of helpers.
--
-- A source string like "(92%%)" is a *format* string: DMF passes every stored translation through
-- string.format, so "%%" there means one literal '%'. A service sees "92%%" and tidies it to "92%", which is
-- not an escape but a lone '%' - and a lone '%' in a format string is a syntax error at the worst moment. The
-- guard refused three FpsDoctor strings for exactly that, three times each, before anyone looked.
--
-- So the service is shown the plain percent (it has no reason to know about Lua escaping, and no opportunity to
-- drop one), and the reply is escaped back on the way in. A real specifier ("%s", "%d", "%.2f") is left alone -
-- those do not survive a service either, and the placeholder guard is what deals with them.
local PCT = {}

function PCT.unescape(s)
    if type(s) ~= "string" then return s end
    local out, i, n = {}, 1, #s
    while i <= n do
        local c = s:sub(i, i)
        if c == "%" and s:sub(i + 1, i + 1) == "%" then
            out[#out + 1] = "%"
            i = i + 2
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

function PCT.escape(s)
    if type(s) ~= "string" then return s end
    local out, i, n = {}, 1, #s
    while i <= n do
        local c = s:sub(i, i)
        if c == "%" then
            local nx = s:sub(i + 1, i + 1)
            if nx == "%" then
                out[#out + 1] = "%%"
                i = i + 2
            elseif nx ~= "" and nx:match("[%a%.%d]") then
                out[#out + 1] = "%"
                i = i + 1
            else
                out[#out + 1] = "%%"
                i = i + 1
            end
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

M._pct_for_tests = PCT

local function to_wire(text, tokens)
    local out = text
    if type(glossary) == "table" and glossary.to_wire then
        out = glossary.to_wire(text, glossary.wire_reserved and glossary.wire_reserved(tokens) or nil,
                            current_wire)
    end
    -- What leaves the mod: a plain percent.
    return PCT.unescape(out)
end

local function from_wire(text, tokens)
    if type(glossary) ~= "table" or not glossary.to_internal then
        return text
    end
    local reserved = glossary.wire_reserved and glossary.wire_reserved(tokens) or nil
    -- The variant goes to to_internal, not to wire_reserved. An earlier version of this line passed it to
    -- the wrong call, so to_internal fell back to the circled pool and never converted a bracketed label
    -- back: two store entries were written with "[a]"/"[b]" in the text and the player saw them. Isolated
    -- tests passed throughout because they passed the variant by hand.
    local out = glossary.to_internal(text, reserved, current_wire)
    -- And if a label from the *other* variant is still in there, the two directions disagreed - convert it
    -- too, since a marker reaching the store is displayed as-is.
    if out:find("%[[a-zA-Z%]]%]") then
        out = glossary.to_internal(out, reserved, current_wire == "labels" and nil or "labels")
    end
    return out
end

-- Characters, not bytes: Lua's '#' counts bytes, so a 13-character Chinese translation
-- measures 39 - which made the first version of the guard below let the truncated
-- description through. This counts UTF-8 lead bytes, which LuaJIT can do without a
-- utf8 library.
local function char_count(text)
    local n = 0
    for i = 1, #text do
        local b = text:byte(i)
        if not b or b < 0x80 or b >= 0xC0 then
            n = n + 1
        end
    end
    return n
end

-- A translation that keeps only a fraction of the source is not a translation.
--
-- The offline model truncates: "Match curios whose Health blessing is at least this
-- percent (max roll 21). 0 disables this check." (97 characters) came back as
-- "請與此相關的好奇心相匹配," (13), with "curios" read as "curiosity" - two thirds of the
-- sentence simply gone, and nothing above noticed because the format-specifier check
-- has nothing to compare when the source carries no specifiers.
--
-- The bar depends on where the text is going, because the compaction is the target language's:
-- Chinese, Japanese and Korean are far more compact than English, so a *complete* Chinese
-- sentence regularly lands at a fifth to a quarter of the English character count. Measured
-- against the real service on two BetterBots strings:
--
--     "Stops several bots from using the same kind of ability at the same time."  (72)
--         -> "阻止多个机器人同时使用同一种技能。"                                (17)  23.6%
--     "Health stations and med-crates"                                            (30)
--         -> "医疗站和医疗箱"                                                     (7)  23.3%
--
-- Both complete and correct, and both were refused by the flat quarter-of-the-source rule
-- that used to be here - which is also why one of them (`healing_deferral_mode_...`, exactly
-- 30 characters) slipped past the short-string exemption below. A sixth is the bar for those
-- targets now; the truncation above is 13.4% and still refused, and a Latin target that drops
-- to 23.3% is still refused as well.
--
-- Short strings are exempt either way - a label is short by nature - which is also why this
-- cannot replace the guards above.
local CJK_TARGETS = {
    ["zh-cn"] = true,
    ["zh-tw"] = true,
    ja = true,
    ko = true,
}

-- A sixth of the source for the compacting targets, a quarter for everyone else.
local function too_short(source, translated, lang)
    local source_chars = char_count(source)
    if source_chars < 30 then
        return false
    end
    local divisor = CJK_TARGETS[lang] and 6 or 4
    return char_count(translated) * divisor < source_chars
end

-- Hoisted above its first use: finish() formats it into the parked notice, and a local declared
-- after that function is not in its scope - Lua read a global, got nil, and the failed
-- string.format fell back to the raw message, '%d key(s) were parked...' (2026-10-08).
local MAX_REFUSALS = 3

 -- The "[n]" markers a translation carries have to be the ones the source had. This is the same
 -- rule tools/check_stores.lua applies to a written store, applied while the answer is still in
 -- hand: the local model prefixes its own index ("[1] 条纹方向"), and 39 of its 165 answers did
 -- on 2026-10-08, so refusing parks the entry instead of showing a number to a player.
-- Every {...} tag, in order. Compared as a sequence because a tag that comes back *changed* keeps
-- the count equal, and a changed tag is exactly the case that matters (check_stores.lua makes
-- the same comparison on a written file).
local function tag_sequence(text)
    local out = {}
    for tag in text:gmatch("{[^{}]*}") do out[#out + 1] = tag end
    return table.concat(out, "|")
end

local function bracket_marks(text)
    local out = {}
    for mark in text:gmatch("%[%d+%]") do out[#out + 1] = mark end
    return table.concat(out, " ")
end

-- Returns true when the translation is safe to store, or false plus a reason.
-- `lang` is the target language: the length bar depends on it (see too_short). It is optional so
-- that callers which only guard the format specifiers can still call this with two arguments.
function M.text_is_safe(source, translated, lang)
    if type(source) ~= "string" or type(translated) ~= "string" or translated == "" then
        return false, "empty translation"
    end

    if translated:find(UNK_MARKER, 1, true) then
        return false, "the model could not represent part of the text (unknown tokens)"
    end

    local source_marks, translated_marks = bracket_marks(source), bracket_marks(translated)
    if source_marks ~= translated_marks then
        return false, string.format("the [n] markers differ (source '%s', translation '%s')",
                                    source_marks, translated_marks)
    end

    -- Line breaks are the same kind of structural detail as the [n] markers, and a service does
    -- collapse a blank line now and then: measured, two AutoMark tooltips came back from bing with
    -- "source 2, text 1", and in a tooltip that means two paragraphs run together. Refusing it parks
    -- the key after the usual three tries and the English original is shown instead, which at least
    -- keeps its layout.
    -- Line breaks may not be LOST, but an extra one is harmless: a service that wraps a long line itself
    -- only changes where the text folds, while a missing break runs two paragraphs together (which is what
    -- the guard was written for - measured: bing turned a tooltip's blank line into a single break).
    -- Sampled against the live service, one of the RGB tooltips came back with five breaks for four, and
    -- refusing that turned a cosmetic fold into a parked key.
    local src_breaks = select(2, source:gsub("\n", ""))
    local dst_breaks = select(2, translated:gsub("\n", ""))
    if dst_breaks < src_breaks then
        return false, string.format("the translation lost line breaks (source %d, translation %d)",
                                    src_breaks, dst_breaks)
    end

    if too_short(source, translated, lang) then
        -- Characters, not bytes: the message used to print '#' (bytes), so a 17-character
        -- Chinese answer for a 72-character sentence read as "51 characters for 72" and looked
        -- like a mild shortening instead of the fifth it is.
        return false, string.format("the translation dropped most of the text (%d of %d characters, target %s)",
                                    char_count(translated), char_count(source), tostring(lang or "?"))
    end

    local src_counts, src_total = scan_format(source)
    local dst_counts, dst_total, dst_strays = scan_format(translated)

    if dst_strays > 0 then
        return false, string.format("translation has %d stray '%%' the source does not have", dst_strays)
    end
    if src_total ~= dst_total then
        return false, string.format("format placeholders differ (source %d, translation %d)", src_total, dst_total)
    end
    for spec, count in pairs(src_counts) do
        if (dst_counts[spec] or 0) ~= count then
            return false, string.format("format placeholder '%s' is missing or changed", spec)
        end
    end

    -- The two things check_stores.lua calls a broken entry, checked here so one is never written.
    -- Measured: an AutoMark tooltip with several colour runs was stored with a leftover "\u27e60\u27e7"
    -- and a tag list that no longer matched its source, so the game showed the placeholder and the
    -- stores check only found it afterwards. A report is too late; the guard belongs before the write.
    -- The characters come from glossary when the module is there - this file is loaded without one by
    -- the language check - and the literals are the fallback (Lua 5.1 has no \u escapes, so they are
    -- written out). Only placeholder_open() is called: the api check insists that every member named
    -- in this file exists on the module, and there is no close accessor.
    local open, close = "⟦", "⟧"
    if type(glossary) == "table" and glossary.placeholder_open then
        open = glossary.placeholder_open()
    end
    if translated:find(open, 1, true) or translated:find(close, 1, true) then
        return false, "a mask placeholder was left in the translation"
    end

    -- And the *wire* form of one, which the internal check above cannot see. Two store entries were written
    -- with "[a]"/"[b]" in the text because the reply was un-wired with the wrong variant, and the game
    -- showed the markers. Only a label the source did not itself contain counts: game strings legitimately
    -- contain things like "[F10]" or "[X]".
    for label in translated:gmatch("%[[a-zA-Z%]]%]") do
        if not source:find(label, 1, true) then
            return false, string.format("a wire marker was left in the translation ('%s')", label)
        end
    end
    local src_tags, dst_tags = tag_sequence(source), tag_sequence(translated)
    if src_tags ~= dst_tags then
        return false, string.format("the rich-text tags differ (source %s, translation %s)",
                                    src_tags ~= "" and src_tags or "none",
                                    dst_tags ~= "" and dst_tags or "none")
    end

    return true
end

-- Text with no letters at all ("12", "—", "100") has nothing to translate.
local function has_letters(text)
    return tostring(text or ""):find("[%a]") ~= nil
end

-- Key labels - "[F10]", "[TAB]", "[Ctrl+S]", "[Mouse 1]" - are key names, not prose.
--
-- A translation service returns them untouched, which is why they were never a
-- problem before; the offline model answers them with an invented sentence instead
-- ("[TAB]" came back as "這就是我想要的.", "[F10]" as "沒有任何其他方法"), which then
-- gets stored and shown in the game's UI. Skipping them is the honest fix: there is
-- nothing to translate in a key name.
local function is_key_label(text)
    return text:match("^%[.-%]$") ~= nil
end

-- Styled asset names: the whole string is one {#tag(...)}...#reset() run whose content is the
-- name of an asset rather than prose.
--
--   {#color(162,158,145)}Rakarth Flesh{#reset()}    a colour-picker swatch
--   {#font(mono_tide_bold)}Mono Tide Bold{#reset()} a font-picker entry
--
-- Several mods surface the game's entire colour palette as swatch names, and on a live install
-- that is almost the whole workload: 1300 of 1356 keys. The names are Citadel paint names
-- ("Rakarth Flesh", "Rhinox Hide"), which players know in English; translating them literally
-- ("拉卡斯要塞的血色") makes them harder to match against the paint, and short brand-like strings
-- are exactly where a machine translation drifts between calls.
--
-- The font lists are the same category and were measured doing real damage: two mods wrap each
-- font name as {#font(id)}Proxima Nova Bold{#reset()}, and their own source says the text is the
-- same in every language on purpose ("одинаково для всех языков"). Sent to a translation service
-- they came back refused instead - the markup placeholders were dropped - which cost requests on
-- the tier that is rate limited for no answer at all. Left in English, like the swatches.
--
-- A colour or font tag does not by itself make a string an asset name. Two questions decide it, and the
-- user asked the second one directly ("will a text that merely mentions colours be skipped too?"):
--
--   * the whole-string single-run shapes (the swatch and font-picker entries - 1300 of 1356 keys on a
--     live install) are skipped only when what they wrap is a *name*: a few words and no sentence
--     punctuation. "{#color(...)}Rakarth Flesh{#reset()}" is a swatch; a colour-styled sentence is
--     interface text and is translated;
--   * a tag anywhere in a longer string is skipped only when nothing but the styled run is there -
--     a list like "{#color(...)}Fire{#reset()} and {#color(...)}Ice{#reset()}" is translated.
--
-- Everything else goes to the service, and if it mangles the markup anyway the refusal budget handles
-- that one item without touching the run (see fail_item). The "Translate colour names" option takes all
-- of them on regardless.
local COLOUR_TAG = "{#color%(%d+,%d+,%d+%)"
local FONT_TAG = "{#font%([^)]+%)"
local MARKUP_ANY = "{[#%w][^{}]*}"

-- A mod that writes its own colour names uses these words to open them (`citadel` is the game's own table
-- too, but a mod can borrow the shape). The game's table is consulted first, so this is the fallback for
-- names the table does not know - the user's "keep the filter for colours a mod hand-writes".
local ASSET_PREFIXES = { ui = true, terminal = true, text = true, citadel = true, item = true }

-- The game's own colour table is the source of these names: scripts/foundation/utilities/color.lua defines a
-- global Color with Color.list in it, and every mod with a colour picker iterates it (true_level_data.lua
-- does `for i, name in ipairs(Color.list)`), which is why their lists are identical and why no colour name
-- appears as a literal in any mod's source. Verified against the palette that had been translated: all
-- fifteen names sampled - alice blue, citadel agrax earthshade, cheeseburger, ui health default, terminal
-- background selected, item rarity desaturated 1 among them - are in that table, so this lookup is exact
-- where the prefix, case and length heuristics below can only be a good guess. The table is keyed with
-- underscores ("alice_blue"), the strings carry spaces, so the lookup normalises both.
--
-- It is read lazily and only cached once found: our module may load before the game defines Color, and an
-- empty cache would then be wrong for the rest of the session. The heuristics stay as the fallback for
-- everything the table does not cover - font entries, and any tool or test that runs outside the game.
local game_colour_names = nil

local function normalise_name(text)
    return (text:lower():gsub("[_%s]+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_game_colour_name(text)
    local names = game_colour_names
    if names == nil then
        names = {}
        local colour = rawget(_G or {}, "Color")
        if type(colour) == "table" and type(colour.list) == "table" then
            for _, name in ipairs(colour.list) do
                if type(name) == "string" then
                    names[normalise_name(name)] = true
                end
            end
            game_colour_names = names
        end
    end
    return names[normalise_name(text)] == true
end

-- The first word of a run's inner text, lower-cased, or nil.
local function first_word(text)
    local word = text:match("^%s*(%S+)")
    if not word then
        return nil
    end
    return (word:gsub("^%p+", ""):gsub("%p+$", "")):lower()
end

-- True when a whole-string colour or font run wraps a name rather than a sentence.
--
-- Two hard signals only. The game's own colour table (Color.list, read above) is exact, and a mod that
-- writes its own colour names uses the UI/asset prefixes. The case-and-length guesses this used to make are
-- gone: measured over every store on this machine (19 files, 1352 entries), they marked nothing the table
-- did not already cover - 0 entries - and a rule that cannot be shown to do anything is a rule that will
-- quietly do the wrong thing later.
local function wraps_a_name(text, pattern)
    local inside = text:match(pattern)
    if not inside then
        return false
    end
    inside = inside:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if is_game_colour_name(inside) then
        return true
    end
    return ASSET_PREFIXES[first_word(inside) or ""] == true
end

local function is_asset_entry(text)
    if type(text) ~= "string" then
        return false
    end
    -- A whole-string font run is a style or font name: structural, not a guess about its words, and the one
    -- case the game's colour table cannot answer for.
    if text:match("^{#font%([^)]+%)}([^{}]*){#reset%(%)}$") then
        return true
    end
    if wraps_a_name(text, "^{#color%(%d+,%d+,%d+%)}([^{}]*){#reset%(%)}$") then
        return true
    end
    if text:find(COLOUR_TAG) == nil and text:find(FONT_TAG) == nil then
        return false
    end
    -- How much text is there, really? Characters, not words: a per-character gradient puts one letter
    -- between every pair of tags, so counting whitespace-separated tokens would call "Alf's DMF
    -- Extensions" eighteen of them. And only colour and font tags count - "Fire and Ice" has four tags
    -- if the closing {#reset()} runs are counted, which would put a real two-item list on the wrong side
    -- of the line.
    local tags, letters = 0, 0
    for tag in text:gmatch(MARKUP_ANY) do
        if tag:find("^%{#color") or tag:find("^%{#font") then
            tags = tags + 1
        end
    end
    for _ in text:gsub(MARKUP_ANY, ""):gmatch("[%a%d]") do
        letters = letters + 1
    end
    if tags >= 4 and letters > 0 and letters <= 40 then
        return true
    end
    -- Prose outside the styled run means interface text; nothing outside means the run is the whole
    -- string, and then its content has to look like a name for it to be an asset.
    local outside = text:gsub(MARKUP_ANY, ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if outside ~= "" then
        return false
    end
    return wraps_a_name(text, "^{[#%w][^{}]*}(.-){#reset%(%)}$")
end

-- Exposed so the smoke test can pin the two shapes that are skipped and the two that are not.
M.is_asset_entry_for_tests = is_asset_entry

-- A mod may write `en = Localize("loc_some_game_key")`. That is evaluated when the
-- file loads, so "en" ends up holding the *game's own text in the player's current
-- language* — already Chinese for a Chinese player. Sending that to a translator
-- means translating Chinese into Chinese. (Design note 3 in
-- i18n/AUTO_TRANSLATE_DESIGN.md.)
--
-- Scripts we refuse to translate *into* when the text is already written in them.
--
-- The rule exists for "Chinese into Chinese": sending a Chinese string to a Chinese
-- target makes the model answer with an invented sentence. It is deliberately limited
-- to the Chinese targets. A Japanese or Korean target with Chinese source text is a
-- legitimate translation - a Chinese mod read by a Japanese player - and a Japanese
-- string sent to a Japanese target simply comes back unchanged, which the queue
-- already tags as such.
--
-- Detected by script: one leading byte in E3..ED means a three-byte UTF-8 sequence
-- in U+3000..U+DFFF, which covers CJK ideographs, kana and Hangul.
--
-- A CJK source is skipped for EVERY target (2026-12-01). Measured, not assumed: no installed
-- mod writes Chinese into `en` as a literal - the only CJK sources are mods that build their
-- text with the game's own `Localize()` (`en = Localize(breed.display_name)`, often inside a
-- loop over game data), so `en` is the *game's current language*, not a source string.
--
-- That means two things follow, and neither needs the target:
--   * for a Chinese target it is not a translation at all;
--   * for any other target the string would be handed to a service as "English to X" while
--     being Chinese - which is either refused or answered with nonsense.
-- The one case that would make "Chinese into Japanese" a legitimate request - a mod whose
-- `en` really is Chinese - does not exist, and a mod that computes its text cannot be
-- translated at all: the same string is Chinese in a Chinese game and Japanese in a Japanese
-- one, so there is nothing stable to translate from.
--
-- Cyrillic/Greek sources are the same "not English" shape but a Russian-authored mod's `en`
-- may legitimately be its own text, so they stay translatable - no installed mod has one, and
-- the pure forms are dropped by has_letters anyway.

local function contains_cjk(text)
    for i = 1, #text do
        local b = text:byte(i)
        if b and b >= 0xE3 and b <= 0xED then
            return true
        end
    end
    return false
end

-- Is there anything in this string worth translating?
--
-- NOTE: this has to stay below contains_cjk. It was moved up
-- once, and because Lua resolves locals lexically at compile time that reference
-- became a global - nil at runtime - so the mod died with "attempt to index global
-- 'CJK_TARGETS'" the moment the queue started. A syntax check cannot see that;
-- tools/smoke_online.lua catches it because it actually calls this function.
local function translatable(text, lang)
    if not has_letters(text) then
        return false
    end
    if is_key_label(text) then
        return false
    end
    if contains_cjk(text) then
        return false
    end
    return true
end

-- Exposed so tools/smoke_online.lua can exercise the guards outside the game.
M.is_translatable = function(text, lang)
    return translatable(text, lang)
end

-- Why a string is not worth a to-do line in the translation file, or nil when it is.
--
-- The scan writes every key that still needs a translation into the file (store.reconcile), and a
-- player opening that file found it full of strings nobody will ever translate: shortcut labels
-- ("[F10]", "[TAB]"), symbols, colour swatch names, and mods that build their text with the game's
-- own Localize() - whose `en` field is therefore already Chinese/Japanese. Asking a service about
-- those costs requests and fills the list with lines that can never be answered, so they are left
-- out of it entirely. A key whose entry already carries text (hand written, or a refusal record with
-- its counts) is never dropped - only the placeholders are, and the next scan brings them back if the
-- reason goes away (turning "Translate colour names" on, say).
function M.todo_skip_reason(text, lang, take_colours)
    if type(text) ~= "string" or text == "" then
        return "empty"
    end
    if is_asset_entry(text) and not take_colours then
        return "colour"
    end
    if not translatable(text, lang) then
        return "untranslatable"
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Queue
--
-- Head and tail are tracked explicitly. The obvious `#queue - qhead + 1` is
-- wrong here: the table is deliberately left with nil holes where items were
-- popped, and Lua's '#' is allowed to return any border of such a table. It
-- reported a negative length and, worse, q_push could write over live entries.
-- ---------------------------------------------------------------------------
local queue, qhead, qtail = {}, 1, 0
local inflight = nil

local function q_count()
    return qtail - qhead + 1
end

local function q_push(item)
    qtail = qtail + 1
    queue[qtail] = item
end

local function q_pop()
    if qhead > qtail then
        return nil
    end
    local item = queue[qhead]
    queue[qhead] = nil
    qhead = qhead + 1
    return item
end

local function q_unshift(item)
    qhead = qhead - 1
    queue[qhead] = item
end

local function q_clear()
    queue, qhead, qtail = {}, 1, 0
end

-- ---------------------------------------------------------------------------
-- Multi-line strings: translated one line at a time, then put back together
--
-- Real mod text is full of line breaks - Enhanced_descriptions joins its English
-- descriptions with .."\n", IME_Enable ends its tooltip with "\n\n" - and a model given
-- the whole block as one request moves the breaks, drops them, or translates the text
-- on both sides of one as a single sentence ("... on Energised Hits. Immune to Ranged
-- Attacks ..." becomes one line). The game then renders one long paragraph, or loses a
-- line outright.
--
-- So the *masked* text is split at its breaks, each piece is translated on its own, and
-- the pieces are joined again with the exact separators that were removed. Masking
-- happens once for the whole string, which keeps one token list for it (no placeholders
-- are ever introduced or lost by the split itself), and the reassembled text goes
-- through accept_translation() exactly like a single-line answer, so every guard still
-- applies to the whole string.
--
-- The escape forms are handled too: a literal backslash-n (the game expands it later,
-- so it has to survive as written) and backslash-r-backslash-n.
--
-- (No pattern alternation here: Lua patterns have no "|", which is why this walks the
-- bytes and asks line_break_at() about each position.)
-- ---------------------------------------------------------------------------
local function line_break_at(text, pos)
    local c = text:sub(pos, pos)
    if c == "\n" then
        return "\n"
    end
    if c == "\r" then
        if text:sub(pos + 1, pos + 1) == "\n" then
            return "\r\n"
        end
        return "\r"
    end
    if c == "\\" then
        local next_char = text:sub(pos + 1, pos + 1)
        if next_char == "n" then
            return "\\n"                     -- the two characters, backslash and n
        end
        if next_char == "r" and text:sub(pos + 2, pos + 3) == "\\n" then
            return "\\r\\n"
        end
    end
    return nil
end

local function has_line_break(text)
    if type(text) ~= "string" then
        return false
    end
    return text:find("\n", 1, true) ~= nil
        or text:find("\r", 1, true) ~= nil
        or text:find("\\n", 1, true) ~= nil
        or text:find("\\r\\n", 1, true) ~= nil
end

-- Returns the pieces and the separators between them, so the original text can be
-- rebuilt byte for byte: split_lines("a\r\nb") -> { "a", "b" }, { "\r\n" }.
local function split_lines(text)
    local segments, separators = {}, {}
    local start, pos = 1, 1
    while pos <= #text do
        local sep = line_break_at(text, pos)
        if sep then
            segments[#segments + 1] = text:sub(start, pos - 1)
            separators[#separators + 1] = sep
            pos = pos + #sep
            start = pos
        else
            pos = pos + 1
        end
    end
    segments[#segments + 1] = text:sub(start)
    return segments, separators
end

-- The next piece that actually needs the model, skipping the ones that do not: an
-- empty line, and a piece that is only a placeholder or a key label ("[F10]"). Skipped
-- pieces are remembered verbatim, so the reassembled string keeps them.
local function next_line_segment(state, lang)
    while state.index <= #state.segments do
        local index = state.index
        local segment = state.segments[index]
        if segment == "" or not M.is_translatable(segment, lang) then
            state.done[index] = segment
            state.index = index + 1
        else
            return index, segment
        end
    end
    return nil
end

local function assemble_lines(state)
    local out = {}
    for i, segment in ipairs(state.segments) do
        out[#out + 1] = state.done[i] or segment
        if state.separators[i] then
            out[#out + 1] = state.separators[i]
        end
    end
    return table.concat(out)
end

-- True when masking left nothing to translate but placeholders: the whole string was
-- known terms ("Right", "Hive Scum"), and the answer is simply the unmasking.
--
-- Measured, this is not a micro-optimisation but the fix for a real failure: a bare
-- placeholder is exactly what these models mangle ("⟦0⟧" came back as "⁇ 0 ⁇ "), so
-- those strings used to be refused forever even though their official translation was
-- sitting in the token list. The conditions matter: something has to have been masked
-- (masked ~= en) and no letters may be left - otherwise a Cyrillic or Chinese source
-- with no glossary terms would count as "nothing to translate" and be stored as is.
local function is_fully_protected(en, masked, tokens)
    return type(masked) == "string"
        and type(en) == "string"
        and #tokens > 0
        and masked ~= en
        and not masked:find("%a")
end

-- ---------------------------------------------------------------------------
-- Batching short strings for the offline model
--
-- A label on its own has no context, and that is exactly what the model gets wrong:
-- measured on the real conversion, "Right" came back as "這樣的情況" and "Top" as
-- "排在第一位", while a batch of numbered items came back right:
--   "[1] Left [2] Center [3] Right [4] Top [5] Bottom"
--   -> "左側 [2] 中部 [3] 右側 [4] 上方 [5] 下方"
-- Numbered markers survive; "Left | Center | ..." collapsed into one sentence, so the
-- markers are what this uses. It also cuts the per-call overhead: one inference for up
-- to LOCAL_BATCH_MAX_ITEMS strings.
--
-- Only short strings are batched, and the batch is balanced by *length* rather than by
-- count, so a handful of longer phrases is not pushed into one request while a pile of
-- two-word labels can share more room. Anything that already carries its own context
-- (a sentence, or text with a line break) is translated on its own as before.
-- ---------------------------------------------------------------------------
local LOCAL_BATCH_MAX_ITEMS = 8
local LOCAL_BATCH_MAX_CHARS = 160     -- total source characters per batch
local LOCAL_BATCH_ITEM_CHARS = 24     -- longer than this is a sentence, not a label

local function batchable(item)
    if item.no_batch then
        return false                    -- a batch it was in came back unusable
    end
    local text = item.en
    -- Multi-line text is never batched. On the offline engine that is because dispatch_lines() sends
    -- it line by line; on the online engines it is sent on its own, because a service that is handed
    -- several lines joined by [n] markers collapses the blank ones (measured: bing turned a tooltip's
    -- blank line into a single break). The line-break masking in mask_breaks() protects the breaks
    -- themselves; this keeps the lines out of a batch.
    return type(text) == "string" and char_count(text) <= LOCAL_BATCH_ITEM_CHARS
        and not has_line_break(text)
end

local function q_peek()
    if qhead > qtail then
        return nil
    end
    return queue[qhead]
end

-- Takes the items that will travel together. `item` has already been popped; more are
-- popped only while they qualify, so nothing has to be pushed back into place.
local function take_batch(item)
    local batch = { item }
    if not batchable(item) then
        return batch
    end

    local chars = char_count(item.en)
    while #batch < LOCAL_BATCH_MAX_ITEMS do
        local nxt = q_peek()
        if not nxt or not batchable(nxt) then
            break
        end
        local size = char_count(nxt.en)
        if chars + size > LOCAL_BATCH_MAX_CHARS then
            break
        end
        q_pop()
        batch[#batch + 1] = nxt
        chars = chars + size
    end
    return batch
end

-- Splits a translated batch back into one string per input.
--
-- Returns nil when the result cannot be trusted - a marker missing, a part empty - and
-- the caller then translates those items one by one. The leading marker is allowed to
-- be missing, because the model does sometimes swallow it: item 1 is then whatever
-- comes before "[2]".
--
-- Markers are single digit: the batch cap is 8 items, so "[1]" can never be a prefix of
-- a longer marker ("[10]") and matching them textually is safe.
local function split_batch(text, count)
    if type(text) ~= "string" or count < 1 then
        return nil
    end

    if count == 1 then
        local only = text:gsub("^%s+", ""):gsub("%s+$", "")
        return only ~= "" and { only } or nil
    end

    local parts = {}
    for i = 1, count do
        local marker = "[" .. i .. "]"
        local from = text:find(marker, 1, true)

        if not from then
            if i > 1 then
                return nil
            end
            local second = text:find("[2]", 1, true)
            if not second then
                return nil
            end
            parts[1] = text:sub(1, second - 1)
        else
            local following = (i < count) and text:find("[" .. (i + 1) .. "]", from + #marker, true) or nil
            parts[i] = text:sub(from + #marker, following and (following - 1) or #text)
        end
    end

    for i = 1, count do
        local part = parts[i]
        if not part then
            return nil
        end
        part = part:gsub("^%s+", ""):gsub("%s+$", "")
        if part == "" then
            return nil
        end
        parts[i] = part
    end
    return parts
end

-- Exposed for tools/smoke_online.lua. It loads the real queue and drives the real
-- take_batch(), so the test cannot drift from what dispatch() actually does - a test
-- with its own copy of the grouping rule would keep passing while the loaded one broke.
M.plan_batch_for_tests = function(items)
    q_clear()
    for i = #items, 1, -1 do
        q_unshift(items[i])
    end

    local groups = {}
    while true do
        local first = q_pop()
        if not first then
            break
        end
        groups[#groups + 1] = take_batch(first)
    end
    return groups
end
M.split_batch_for_tests = split_batch
M.split_lines_for_tests = split_lines
M.has_line_break_for_tests = has_line_break
M.batch_limits = { items = LOCAL_BATCH_MAX_ITEMS, chars = LOCAL_BATCH_MAX_CHARS, item_chars = LOCAL_BATCH_ITEM_CHARS }

-- Exposed for tools/verify_batch.lua: the caps were chosen by measuring the real model
-- (a batch of short labels is where its word-sense errors go away, and a long one loses
-- markers), so the tool has to be able to vary them and the smoke test has to be able to
-- read them back.
function M.set_batch_limits_for_tests(items, chars, item_chars)
    LOCAL_BATCH_MAX_ITEMS = items or LOCAL_BATCH_MAX_ITEMS
    LOCAL_BATCH_MAX_CHARS = chars or LOCAL_BATCH_MAX_CHARS
    LOCAL_BATCH_ITEM_CHARS = item_chars or LOCAL_BATCH_ITEM_CHARS
    M.batch_limits.items = LOCAL_BATCH_MAX_ITEMS
    M.batch_limits.chars = LOCAL_BATCH_MAX_CHARS
    M.batch_limits.item_chars = LOCAL_BATCH_ITEM_CHARS
    return M.batch_limits
end

-- Loaded translation files, keyed by mod+language. Cached on purpose: re-reading
-- the file for every key would throw away the entries stored moments ago.
local data_cache = {}
local dirty = {}
local dirty_count = 0

local function cache_key(mod_id, lang)
    return mod_id .. "\0" .. tostring(lang)
end

-- True when the file we loaded for this mod has since disappeared from disk.
--
-- The distinction that matters, and getting it wrong cost a round: a mod with no file at all is the normal
-- first-run case and its translations must be written; only a file we actually read and that is now gone was
-- deleted by the player. Treating "no file" as "deleted" made every new mod's work vanish - the report was
-- simply "the translation file is not being written".
--
-- Why the check exists at all: deleting one mod's file while the game runs and pressing Reload is how a single
-- mod gets redone, possibly with another engine, and the cache used to answer for the file anyway - the flush
-- wrote the old table back to disk and the run saved into it, so the file reappeared with the previous engine's
-- text and the new engine's work had nowhere to go.
local loaded_from_disk = {}
-- The size of the file as we last saw it (after a read or after our own write). A different size means someone
-- edited it - the player, in game, which is the case this exists for.
local seen_size = {}

-- The darktide Lua sandbox has no global `io`; every file operation goes through util (which resolves the real
-- library from Mods.lua). Using io.open here crashed the whole startup pipeline - "attempt to index global 'io' (a
-- nil value)" - which is how this was caught: the run never started and the three translations the player was
-- testing never appeared.
local function file_size(path)
    if type(path) ~= "string" then return nil end
    if type(util.read_file) ~= "function" then return nil end
    local content = util.read_file(path)
    if type(content) ~= "string" then return nil end
    return #content
end

local function path_for(mod_id, lang)
    if type(store.path_for) ~= "function" then return nil end
    return store.path_for(mod_id, lang)
end

-- The player edited this mod's file since we read it. Their edit has to win, or editing a translation in game is
-- pointless: the run would write its cached copy over the change on the next flush. Reported by the user, who
-- found that a hand edit made while playing was silently reverted.
local function edited_since_load(mod_id, lang)
    local k = cache_key(mod_id, lang)
    local known = seen_size[k]
    if not known then return false end
    local now = file_size(path_for(mod_id, lang))
    return now ~= nil and now ~= known
end

-- Which keys this session has written itself. Anything else that turns up on disk was put there by the player,
-- and their text has to win - that is the whole point of editing a translation.
local written_keys = {}

-- Records the *text* this session wrote for a key, not just that it wrote one. Comparing the text is what tells a
-- player's edit apart from this run's own work: a flush that finds different text on disk than it wrote must be
-- looking at an edit and has to keep it. A boolean was not enough - the three FpsDoctor strings had just been
-- translated when the player replaced them, so "this run wrote it" was true and the edit would have been thrown
-- away.
local function note_written(mod_id, lang, key, text)
    local k = cache_key(mod_id, lang)
    local set = written_keys[k]
    if not set then set = {}; written_keys[k] = set end
    set[key] = text
end

-- Take what is on disk, with the player's text winning over anything this session did not produce itself:
--
--   * a key on disk that we have no entry for      -> taken (a key the player added);
--   * a key on disk that we have and did NOT write -> taken (the player edited it; the cache is stale);
--   * a key on disk that this session wrote        -> ours is kept, or new translations could never be saved;
--   * a key we have that is not on disk            -> kept (missing entries are exactly what a run fills).
local function merge_from_disk(memory, disk, wrote)
    if type(disk) ~= "table" or type(disk.entries) ~= "table" then return 0 end
    if type(memory.entries) ~= "table" then memory.entries = {} end
    wrote = wrote or {}
    local taken = 0
    for key, entry in pairs(disk.entries) do
        -- Three shapes count as "something is on disk for this key": a translation, a refusal record, and
        -- the placeholder (`en` + `hash`, no text) that the scan writes for a key it still has to
        -- translate. All three are edits worth taking - but a placeholder must not undo a translation
        -- this session already stored, which is what a naive "anything on disk wins" did.
        local disk_text = type(entry) == "table" and type(entry.text) == "string" and entry.text ~= ""
            and entry.text or nil
        local disk_known = type(entry) == "table"
            and (disk_text ~= nil
                or (type(entry.en) == "string" and entry.en ~= "")
                or (type(entry.refused_by) == "string" and entry.refused_by ~= ""))
        if disk_known then
            local ours = memory.entries[key]
            local ours_text = wrote[key]
            local take
            if ours == nil then
                take = true                                   -- a key the player added
            elseif disk_text == nil then
                -- The entry on disk has no text: either it is still the placeholder we wrote at scan
                -- time (older than the translation we just stored - keep ours), or the player emptied
                -- it to have it redone (take theirs). "We wrote this key this session" tells them apart.
                take = type(ours_text) ~= "string"
            elseif type(ours_text) ~= "string" then
                take = true                                   -- we never wrote it: the disk is theirs
            else
                take = disk_text ~= ours_text                 -- different text on disk means an edit
            end
            if take then
                memory.entries[key] = entry
                taken = taken + 1
            end
        end
    end
    return taken
end

local function deleted_since_load(mod_id, lang)
    local k = cache_key(mod_id, lang)
    if not loaded_from_disk[k] then
        return false
    end
    if type(store.path_for) ~= "function" or type(util.file_exists) ~= "function" then
        return false
    end
    return not util.file_exists(store.path_for(mod_id, lang))
end

M.deleted_since_load_for_tests = deleted_since_load

local function data_for(mod_id, lang)
    local k = cache_key(mod_id, lang)
    local data = data_cache[k]
    if data and deleted_since_load(mod_id, lang) then
        -- The player deleted it: forget what we loaded, so the run starts from an empty store and writes the
        -- new engine's translations into a file that is created fresh. The store's own cache has to forget
        -- it too, or the next open hands the deleted file's table back.
        data_cache[k] = nil
        loaded_from_disk[k] = nil
        store.forget(mod_id, lang)
        data = nil
    end
    if not data then
        -- store.open, not store.load: this is the table the scanner and the injector are using, and a
        -- separate copy here is what made the last writer win the whole file.
        data = store.open(mod_id, lang)
        if type(data) == "table" then
            loaded_from_disk[k] = true
            -- The size as the *store* read it, not as it is now: with one shared table per (mod,
            -- language) the disk was read at store.open, possibly before this call, and an edit made
            -- in between has to count as an edit (store.size_at_open).
            seen_size[k] = (store.size_at_open and store.size_at_open(mod_id, lang))
                or file_size(path_for(mod_id, lang))
        else
            data = { enabled = true, entries = {} }
            seen_size[k] = nil
        end
        data_cache[k] = data
    end
    return data
end


M.edited_since_load_for_tests = edited_since_load
M.merge_from_disk_for_tests = merge_from_disk

M.data_for_for_tests = data_for

local function mark_dirty(mod_id, lang)
    local k = cache_key(mod_id, lang)
    if not dirty[k] then
        dirty_count = dirty_count + 1
    end
    dirty[k] = { mod_id = mod_id, lang = lang }
end

-- Writes every changed translation file. Returns the number written.
function M.flush(mod)
    local written = 0
    for k, item in pairs(dirty) do
        local data = data_cache[k]
        if data and deleted_since_load(item.mod_id, item.lang) then
            -- Do not resurrect a file the player deleted: dropping the cache is what lets the next scan see the
            -- keys as missing and redo them. The store's cache goes with it.
            data_cache[k] = nil
            store.forget(item.mod_id, item.lang)
            data = nil
            util.info(mod, "translation file for %s was deleted; not writing it back", item.mod_id)
        end
        if data and edited_since_load(item.mod_id, item.lang) then
            -- The file changed under us. Keep the player's text for every entry this run did not produce, and
            -- keep ours for the ones it did, so a translation written now is still written.
            local disk = store.load(item.mod_id, item.lang)
            local taken = merge_from_disk(data, disk, written_keys[k])
            util.info(mod, "translation file for %s was edited; re-read it, took %d entr(ies) from disk",
                item.mod_id, taken)
        end
        if data and store.save(item.mod_id, item.lang, data) then
            seen_size[k] = file_size(path_for(item.mod_id, item.lang))
            written = written + 1
        else
            util.warn(mod, "could not write translations for %s (%s)", item.mod_id, item.lang)
        end
        dirty[k] = nil
    end
    dirty_count = 0
    return written
end

-- Drops cached store tables so the next run re-reads them from disk.
--
-- `loaded_from_disk` and `seen_size` go with them, because they describe the files being forgotten:
-- "we read this file at time T, it was N bytes" is not true any more after a reset. The queue would
-- recover on its own (its next data_for treats the pair as "deleted since load" and drops both), so
-- this is not the mechanism that keeps a deleted file from being written back - store.open's own disk
-- check and the deleted-since-load rule are. It is the state, not the rescue.
function M.forget_cache()
    data_cache = {}
    dirty = {}
    dirty_count = 0
    loaded_from_disk = {}
    seen_size = {}
    -- The store's own cache is the one the scanner and the injector see: half a reset would leave the
    -- queue reading a table nobody else has.
    if store.forget_all then
        store.forget_all()
    end
end

-- One button's worth of reset: save what is done, stop, and forget everything read from disk.
--
-- mod.reload_translations (the "Reload translations" button) is exactly this followed by a fresh
-- pipeline run; it lives here so tools/smoke_session.lua can drive the same sequence instead of a
-- copy of it. The order matters: the flush must happen *before* the cache is dropped, so a file the
-- player deleted is still "deleted since load" for it (flush then declines to write it back).
function M.reload_reset(mod)
    local written = M.flush(mod)
    M.stop(mod)
    M.forget_cache()
    return written
end

-- ---------------------------------------------------------------------------
-- Provider health
--
-- Some providers are simply unreachable from some networks (Google's translate hosts
-- have their TLS handshake reset by network filtering, so google_gtx fails on every
-- single key while mymemory works fine). Retrying a dead provider for every queued key
-- would double the runtime and hide the real problem, so a provider that fails to
-- connect repeatedly is dropped for the rest of the session and the log says so once.
-- ---------------------------------------------------------------------------
local PROVIDER_DISABLE_AFTER = 3

-- When *every* provider of the keyless tier is unusable, that is the network rather than the
-- string - and the free endpoints are what a player with no key and no model has, so ending the
-- run is the one answer that helps nobody. Instead the whole tier is given another chance after
-- a wait (the same 300 s the quota path uses, and the HUD counts it down because `cooldown` is
-- already part of M.status()). Bounded on purpose: TIER_RETRY_LIMIT waits, then the run stops
-- with its usual message, so a machine that is simply offline does not loop forever.
local TIER_RETRY_COOLDOWN = 300
local TIER_RETRY_LIMIT = 3
local tier_retries = 0

local provider_failures = {}
local disabled_providers = {}

local function note_provider_transport_failure(mod, name, reason)
    provider_failures[name] = (provider_failures[name] or 0) + 1
    if provider_failures[name] >= PROVIDER_DISABLE_AFTER and not disabled_providers[name] then
        disabled_providers[name] = reason or "unreachable"
        util.warn(mod, "provider '%s' is unreachable (%s); skipping it for the rest of this session",
            name, tostring(reason))
        if name == "google_gtx" then
            local hint = core and cstr(core.at_proxy_hint()) or nil
            if hint and hint ~= "" then
                util.warn(mod, "%s", hint)
            end
        end
    end
end

local function note_provider_success(name)
    if (provider_failures[name] or 0) > 0 then
        provider_failures[name] = 0
    end
    -- A provider that answered means the outage the tier retry was waiting out is over.
    tier_retries = 0
    -- ... and that the rate limit is over too: forget the streak and, after a run of answers,
    -- give the request pace back (see note_rate_limit).
    note_rate_limit_ok()
end

-- Which endpoint to try first is learned, because a fixed order cannot be right for both
-- networks: the Google hosts are faster and reachable in most of the world and blocked in China,
-- where Bing answers - and the reverse for a VPN exit. Measured in the game log with a fixed
-- order: 2 min 19 s of timeouts before the first translated key. So the endpoint that last
-- answered is tried first (remembered in the settings, so it survives the restart), and within a
-- session a single timeout demotes a host below the untried ones - the provider breaker needs
-- three, which is too slow when each attempt costs a full timeout.
local FIRST_PROVIDER_SETTING = "free_provider_first"

local function provider_answered(mod, name)
    if type(name) ~= "string" or name == "" then
        return
    end

    -- Only the keyless tier has a learnt order. The paid API reports success through the same hook,
    -- so without this an API run wrote its own provider name into a setting that is only ever
    -- compared against free endpoints - found in a real settings file as
    -- `free_provider_first = "deepl"` - and threw away the free endpoint that network needs.
    if M.state.engine ~= "online_free" then
        return
    end

    if type(mod) ~= "table" or type(mod.get) ~= "function" or type(mod.set) ~= "function" then
        return
    end
    if mod:get(FIRST_PROVIDER_SETTING) ~= name then
        mod:set(FIRST_PROVIDER_SETTING, name)
        util.log(mod, "%s answered; trying it first from now on", name)
    end
end

-- A stored translation, from whichever provider produced it.
local function note_success(mod, req)
    engines.note_success()
    if req then
        provider_answered(mod, req.provider)
    end
end

function M.provider_health()
    return disabled_providers, provider_failures
end

-- Drops the per-session verdict that an endpoint could not be reached. Shared by reconfigure
-- (a new engine, service or proxy is a new network configuration to try) and by the "Refresh
-- network connection" button; without it a provider dropped at startup stayed dropped until the
-- game was restarted - even after the VPN had come back.
-- Kept on M rather than as a file-local: the file already sits at LuaJIT's 200-local ceiling,
-- and one more local stops it from compiling at all.
function M.clear_provider_health()
    local cleared = 0
    for name in pairs(disabled_providers) do
        disabled_providers[name] = nil
        cleared = cleared + 1
    end
    for name in pairs(provider_failures) do
        provider_failures[name] = nil
        cleared = cleared + 1
    end
    return cleared
end

-- Tells modules/engines.lua which free providers are still alive, so that "auto" stops choosing that
-- tier once every one of them has been dropped for the session and the offline model takes over.
-- Declared here, not at the top of the file: `engines` arrives through M.init() and `disabled_providers`
-- is created further down, so anything earlier would capture a nil global (Lua resolves locals when the
-- chunk is compiled).
function M.wire_engine_health(e)
    if e == nil or e.provider_usable ~= nil then
        return
    end
    e.provider_usable = function(provider)
        return not disabled_providers[provider]
    end
end


-- ---------------------------------------------------------------------------
-- Endpoints that hand out a session on a page load (Bing)
-- ---------------------------------------------------------------------------
-- cn.bing.com/translator carries a key, a token and an IG in the page, and every later
-- /ttranslatev3 request has to send them back. The page is fetched through the core's async
-- HTTP like every other request - nothing on the game thread ever waits - so the item goes
-- back to the head of the queue and M.update() collects the session in the meantime. One
-- page load then serves the rest of the run: measured at 15 requests, one per second, with
-- the same token still valid after 110 seconds.
local BOOTSTRAP_CAP = 256

-- True when this provider can send a request right now (no session needed, or one loaded).
local function session_ready(provider)
    if core.at_online_bootstrap_needed(provider) == 0 then
        return true
    end
    return core.at_online_bootstrap_ready() == 1
end

-- Starts the page fetch. Returns true when a job is now in flight.
local function start_bootstrap(mod, provider)
    local ffi_lib = Mods.lua.ffi
    local host_buf = ffi_lib.new("char[?]", BOOTSTRAP_CAP)
    local path_buf = ffi_lib.new("char[?]", BOOTSTRAP_CAP)
    local headers_buf = ffi_lib.new("char[?]", 512)

    if core.at_online_host(provider, nil, host_buf, BOOTSTRAP_CAP) == 0
        or core.at_online_bootstrap_path(provider, path_buf, BOOTSTRAP_CAP) == 0 then
        local why = cstr(core.at_online_error()) or "could not build the session request"
        util.warn(mod, "%s: %s", tostring(provider), tostring(why))
        note_provider_transport_failure(mod, provider, why)
        return false
    end

    -- The page gets the provider's User-Agent too (Edge for bing), so that every request this mod
    -- sends to a service looks like the same browser.
    if core.at_online_headers(provider, nil, headers_buf, 512) == 0 then
        local why = cstr(core.at_online_error()) or "could not build the session headers"
        util.warn(mod, "%s: %s", tostring(provider), tostring(why))
        note_provider_transport_failure(mod, provider, why)
        return false
    end

    local job = core.at_http_get_ex(host_buf, path_buf, headers_buf)
    if job <= 0 then
        local why = cstr(core.at_error()) or "the session request was rejected"
        util.warn(mod, "%s: %s", tostring(provider), tostring(why))
        note_provider_transport_failure(mod, provider, why)
        return false
    end

    inflight = { kind = "bootstrap", provider = provider, job = job }
    M.state.provider = provider
    -- Log only, no on-screen notification: this is bookkeeping the player cannot act on, and a
    -- notification that appears and vanishes during a run reads as a problem (reported, with the
    -- "session ready" line, as "a bing message that disappeared too fast to read").
    util.log(mod, "%s: fetching the session page", tostring(provider))
    return true
end

-- Called by dispatch() before a request is built: true when the provider can be used now,
-- false when the caller should put its item back and wait (a fetch is running, or has just
-- started).
local function ensure_session(mod, provider)
    if session_ready(provider) then
        return true
    end
    if not (inflight and inflight.kind == "bootstrap") then
        start_bootstrap(mod, provider)
    end
    return false
end

-- Exposed for tools/smoke_online.lua: the gate that keeps a request from being built before
-- the session page has been read, and the fetch that fills it in.
M.session_ready_for_tests = session_ready
M.start_bootstrap_for_tests = start_bootstrap
-- The reply buffer has to be at least as large as the biggest reply any provider sends, and the
-- core clamps it silently. That is how Bing's 645,986-byte translator page once arrived cut in
-- half, so the size is asserted in the tests rather than left to whoever edits this line next.
M.body_cap_for_tests = function() return BODY_CAP end

-- The providers of an item, minus the ones this session has given up on.
local function usable_providers(list)
    local out = {}
    for _, name in ipairs(list) do
        if not disabled_providers[name] then
            out[#out + 1] = name
        end
    end
    return out
end

-- Which "everything is unreachable" notice fits the configuration: a configured service (the
-- official API or a custom endpoint - a custom endpoint can work without a key) or any player who
-- has filled in an API key is a different case from a player with no key. The old single notice
-- told a DeepL user with a key to "enter an API key or use the offline model", which described
-- neither the cause nor the fix.
function M.service_is_keyed(mod, engine)
    if engine == "online_api" then
        return true
    end
    local key = type(mod) == "table" and type(mod.get) == "function" and mod:get("online_api_key") or nil
    return type(key) == "string" and key ~= ""
end


-- Throws away responses left in the core's result queue.
--
-- A request that is already in flight cannot be cancelled, so when a run is
-- stopped (reload, setting change) its answer arrives later and sits in the queue.
-- If the next run polls it as "its own" first response, that translation is stored
-- under the wrong key and EVERY following translation is shifted by one - silent
-- data corruption. Draining here removes the ones that already arrived; the job id
-- check in M.update catches the ones still running.
local function drain_results(mod)
    if not core or not ensure_buffers() then
        return 0
    end
    local dropped = 0
    while dropped < 64 do
        if core.at_http_poll(id_buf, result_buf, code_buf, body_buf, BODY_CAP, len_buf, win_buf) ~= 1 then
            break
        end
        dropped = dropped + 1
    end
    if dropped > 0 then
        util.info(mod, "discarded %d response(s) left over from the previous queue", dropped)
    end
    return dropped
end

-- True when the provider copes with the game's rich-text markup on its own.
--
-- Empty on purpose. DeepL did pass "{#color(162,158,145)}Citadel Rakarth Flesh{#reset()}" through
-- intact, so an earlier build trusted it - but a trust list is only as good as the last
-- measurement, and masking costs one placeholder per tag whose loss the guard turns into a refusal
-- (visible in the log) instead of a silently broken tag (visible only on screen).
--
-- The bug that prompted this was ours, not DeepL's: see glossary.mask. The terms used to be masked
-- *before* the tags, so "{#color(151,151,151)}" became "{#⟦0⟧(151,151,151)}" and unmask wrote the
-- Chinese word for "Color" into the tag *name* (hud_studio, 2026-09-27).
local MARKUP_SAFE = {}

-- ---------------------------------------------------------------------------
-- Local model engine
--
-- The offline engine runs through this same module on purpose: the queue, the
-- pacing, the live injection, the failure accounting and - most importantly - the
-- four anti-misalignment guards are all here, and a second copy of them would be a
-- second place to get them wrong. Only the transport differs: instead of an HTTP
-- job there is a submit/poll pair in the core, and instead of JSON there is plain
-- text.
--
-- Model status codes from the core: 0 no files, 1 files but not loaded, 2 ready,
-- 3 a background load is running.
-- ---------------------------------------------------------------------------
local MODEL_READY = 2
local MODEL_LOADING = 3

local function model_loading()
    return core ~= nil and core.at_model_status() == MODEL_LOADING
end

local function model_ready()
    return core ~= nil and core.at_model_status() == MODEL_READY
end

-- The local twin of drain_results(). The core holds at most one uncollected result,
-- and at_submit() refuses to start while that slot is full - so a result belonging
-- to a run we threw away would both block the next item and, when finally collected,
-- look like the answer to it. That is exactly the off-by-one this module fights, one
-- transport over.
local function drain_local(mod)
    if not core or not ensure_buffers() then
        return 0
    end
    local n = core.at_poll(out_buf, SMALL_CAP)
    if n > 0 then
        util.info(mod, "discarded a stale local translation (%d bytes)", n)
    elseif n < 0 then
        local why = cstr(core.at_model_error())
        util.info(mod, "discarded a stale local failure: %s", tostring(why))
    end
    return n
end

-- ---------------------------------------------------------------------------
-- Pacing
-- ---------------------------------------------------------------------------
local elapsed = 0
local next_slot = 0
local cooldown_until = 0

-- Keep what has been translated on disk while the run goes. The only flush used to be in finish(), so a
-- run that stopped - a dead endpoint, a stopped game, a crash - lost everything it had already done.
-- Reported from a real session: "it stopped at 13 and not a single translation was written".
local FLUSH_EVERY_ITEMS = 20
-- How many times an item may be retried with its dropped terms sent as plain text (plan A, see
-- relax_mask). Two: the first retry relaxes the term a service kept losing, the second covers a
-- different term going missing in the same string; after that the refusal budget has it.
local RELAX_TRIES = 2

-- How many providers one item may try before it is parked (see fail_item).
local PROVIDER_TRIES_PER_ITEM = 3
local FLUSH_EVERY_SECONDS = 30
local flushed_done = 0
local next_flush = 0

M.state = {
    running = false,
    finished = false,
    lang = nil,
    engine = nil,
    provider = nil,
    is_local = false,     -- true when the queue is driven by the offline model
    model_files = 0,      -- how many of the 4 model files were found
    queued = 0,
    done = 0,
    failed = 0,
    refused = 0,
    skipped = 0,
    live = 0,
    unchanged = 0,
    parked = 0,           -- keys the engine in use gave up on (see MAX_REFUSALS)
    last_error = nil,
}


-- The "cores for the offline model" setting, in the form the core wants:
--   0  = automatic (min(cores/2, 8)), which is the default
--  -1  = every core, the CTranslate2 default: measurably the slowest and the one that
--        takes the machine away from the game, so it is a deliberate choice, not the
--        automatic one
--  n  = exactly n cores
local function threads_setting(mod)
    local want = mod and mod:get("model_threads")
    if type(want) == "number" then
        return want >= 0 and math.floor(want) or -1
    end
    if want == "all" then
        return -1
    end
    if type(want) == "string" and want ~= "" and want ~= "auto" then
        local n = tonumber(want)
        if n and n > 0 then
            return math.floor(n)
        end
    end
    return 0
end

-- Whether a model is in memory right now. Used by the settings handler: the offline
-- model's thread pool is fixed at load time, so a change to the thread option cannot take
-- effect until the process restarts.
function M.model_in_memory()
    return model_ready()
end

-- Says, once per session, that the model the mod asked for is not the one in memory.
--
-- Only one model fits in the game process - the core never releases one (1,663 MB for
-- the 1.3B, 3,813 MB for the 3.3B, and the whole point is to never pay both) - so
-- changing the engine takes a restart. The notice has to say so: otherwise the player
-- switches to the 3.3B and keeps getting the 1.3B's answers, with nothing anywhere
-- telling them why.
function M.note_model_switch(mod, wanted)
    if M.state.model_switch_reported then
        return
    end
    M.state.model_switch_reported = true

    local ffi = Mods.lua.ffi
    local buf = ffi.new("char[?]", 1024)
    local n = core.at_model_loaded_dir(buf, 1024)
    local loaded = n > 0 and ffi.string(buf, n) or ""
    if loaded == "" or loaded == wanted then
        return
    end

    util.log(mod, "the model in memory is %s, not %s (only one fits in the process)", loaded, tostring(wanted))
    util.popup(mod, "model_restart_needed", loaded)
end

-- The core's direct-mode proxy hint (the Windows system proxy is ignored; an explicit
-- proxy option is needed). Logged when the queue starts and attached to a connection
-- failure when one happens.
M.proxy_hint = ""

local function provider_needs_key(name)
    -- The custom service has its own key field, which may be empty on purpose (a local
    -- endpoint, or one that authenticates some other way).
    if name == "custom" then
        return false
    end
    -- The described services were keyless (a self-hosted LibreTranslate); both are gone now, and the core
    -- has never heard of them.
    if name == "modernmt" then
        return true
    end
    -- The core knows which of its providers need a key; ask it once it is loaded, and keep this list as
    -- the fallback for the frames before that. Azure was missing from the hand-written list and would have
    -- gone out without a key, which is a 401 the player cannot do anything about.
    if core then
        return core.at_online_needs_key(name) == 1
    end
    return name == "deepl" or name == "google_api" or name == "azure" or name == "baidu"
end

-- Which entry of this item's list one attempt should use.
--
-- The list itself is built once per run (M.start), so its order is a starting point; the choice
-- is made here from what the session has actually seen: the first entry this item has not passed
-- yet that has failed the fewest times. That is the difference between the failure counting
-- meaning something and meaning nothing - without it, an item that had never been tried started at
-- position 1, the host another item had just spent 20 seconds timing out on, and every later item
-- paid that timeout again until the breaker disabled it three failures later (measured in the game
-- log: 2 min 19 s before the first translated key, on a network where the second entry answered).
local function pick_provider(item)
    local providers = item.providers
    local start = item.provider_index or 1
    local best_index = nil
    local best_failures = nil

    for i = start, #providers do
        local name = providers[i]
        if not disabled_providers[name] then
            local failures = provider_failures[name] or 0
            if best_index == nil or failures < best_failures then
                best_index, best_failures = i, failures
            end
        end
    end

    if not best_index then
        return nil
    end

    item.provider_index = best_index
    return providers[best_index]
end

local function providers_for(mod, engine, lang)
    if engine == "online_api" then
        return { engines.api_provider(mod) }
    end
    if engine == "online_free" then
        -- The keyless public endpoints. Reachable through the proxy setting when the player's
        -- network needs one; a provider that fails repeatedly is dropped for the rest of the
        -- session, so the next one in the list gets its turn.
        local list = engines.providers_for(engine, lang)

        if #list < 2 then
            return list
        end

        -- Ranked rather than fixed: the remembered endpoint first, then the ones this session has
        -- not failed on, then the rest in the order modules/engines.lua lists them. Ties keep
        -- that order (table.sort is not stable, so the original index is part of the key).
        local remembered = type(mod) == "table" and type(mod.get) == "function"
            and mod:get(FIRST_PROVIDER_SETTING) or nil
        local ranked = {}

        for index, name in ipairs(list) do
            local failed = provider_failures[name] or 0
            local rank

            if failed > 0 then
                -- This session's evidence outranks last session's memory: a remembered endpoint
                -- that has just timed out goes behind the ones nobody has tried yet.
                rank = 2 + failed
            elseif name == remembered then
                rank = 0
            else
                rank = 1
            end
            ranked[#ranked + 1] = { name = name, rank = rank, index = index }
        end

        table.sort(ranked, function(a, b)
            if a.rank ~= b.rank then
                return a.rank < b.rank
            end
            return a.index < b.index
        end)

        local out = {}
        for i = 1, #ranked do
            out[i] = ranked[i].name
        end
        return out
    end
    return {}
end

-- ---------------------------------------------------------------------------
-- Checking the keyless tier once, when a session's first run starts.
--
-- The order the free endpoints are tried in is learnt (FIRST_PROVIDER_SETTING), but that learning only
-- ever came from real translations, so the first strings of a session paid for whichever endpoint was
-- blocked or throttled on the player's network. Measured in a game log with a fixed order: 2 min 19 s
-- of timeouts before the first key came back. One tiny request per endpoint answers the same question,
-- so later strings start on an endpoint that was just proven.
--
-- The check is a parallel batch: after the first real translation has gone out, all usable free
-- endpoints get one short request at the same time. The worker pool in at_core.c runs them
-- concurrently and Lua tracks each job id separately, so the whole check costs one slow host's
-- timeout rather than the sum. The normal translation queue stays serial: while probes are pending
-- no translation request is dispatched. A failure here ranks an endpoint down for the session but
-- does *not* count towards the three-strike breaker: a network that is not up yet when the game
-- starts must not cost the player an endpoint all session.
-- ---------------------------------------------------------------------------
local TIER_PROBE_TEXT = "Reload Speed"
local TIER_PROBE_BUDGET = 20        -- whole check; parallel probes make the per-host timeout the real cap
local TIER_PROBE_SETTING = "check_free_services"
local tier_probe = nil              -- { list, started, pending, pending_count, deadline, answered, failed } while checking
local tier_probe_done = false       -- one check per session
local min_interval                  -- forward declaration: the real definition sits below the pace helpers

local function tier_probe_enabled(mod)
    if type(mod) ~= "table" or type(mod.get) ~= "function" then
        return false
    end
    local value = mod:get(TIER_PROBE_SETTING)
    if value == nil then
        return true                 -- the setting's own default, for a file written before it existed
    end
    return value == true
end

local function begin_tier_probe(mod, lang, queued_providers)
    if tier_probe_done or tier_probe then
        return false
    end
    tier_probe_done = true
    if not tier_probe_enabled(mod) then
        return false
    end
    local list = providers_for(mod, "online_free", lang)
    if #list == 0 then
        return false
    end
    tier_probe = {
        list = list,
        lang = lang,
        providers = queued_providers,
        started = false,
        pending = {},
        pending_count = 0,
        deadline = elapsed + TIER_PROBE_BUDGET,
        answered = {},
        failed = {},
    }
    util.log(mod, "checking %d free service(s) alongside the run; the fastest preferred answer is used from then on",
        #list)
    return true
end

local function tier_probe_record(mod, name, ok, why)
    if not tier_probe then
        return
    end
    if ok then
        tier_probe.answered[#tier_probe.answered + 1] = name
        note_provider_success(name)
        -- Remember the first preferred responder early (the old smoke pins this), but never
        -- promote MyMemory on speed alone: it waits for tier_probe_finish and only becomes
        -- the candidate if no preferred provider answered at all.
        if name ~= "mymemory" and not tier_probe.preferred_answered then
            tier_probe.preferred_answered = name
            provider_answered(mod, name)
        end
    else
        tier_probe.failed[#tier_probe.failed + 1] = name
        provider_failures[name] = (provider_failures[name] or 0) + 1
        util.info(mod, "%s did not answer the check (%s)", tostring(name), tostring(why or "no reply"))
    end
end

local function tier_probe_finish(mod)
    if not tier_probe then
        return
    end
    local checked = tier_probe
    tier_probe = nil
    if #checked.answered > 0 then
        util.log(mod, "free services: %s answered%s", table.concat(checked.answered, ", "),
            #checked.failed > 0 and (", no answer from " .. table.concat(checked.failed, ", ")) or "")
    else
        util.warn(mod, "none of the %d free service(s) answered the check; the run will try them in turn",
            #checked.list)
    end
    -- Choose the fastest *preferred* responder, with MyMemory as a last resort even if it
    -- answered first: its dictionary-quality answers can be noticeably worse. Only when no
    -- other service answered is it promoted. The choice is written once here, after the
    -- whole batch, and then applied to the provider list the queue was built with.
    local winner = nil
    for _, name in ipairs(checked.answered) do
        if name ~= "mymemory" then
            winner = name
            break
        end
    end
    if not winner and #checked.answered > 0 then
        winner = checked.answered[1]
    end
    if winner then
        provider_answered(mod, winner)
    end
    if checked.providers then
        local ranked = providers_for(mod, "online_free", checked.lang or M.state.lang or "en")
        for i = 1, #checked.providers do
            checked.providers[i] = ranked[i]
        end
        if #checked.providers > 0 then
            M.state.provider = checked.providers[1]
        end
    end
end

-- Builds one check request. Mirrors the dispatch's request building, minus masking: the sample is
-- plain text, and what is being measured is whether the endpoint answers at all.
-- A provider may need a second value beside its key: Azure the resource's region (a header of its own),
-- Baidu an appid (half of its signature). The core holds each until its next call, so *every* place that
-- builds a request has to set them - the run, the free-tier probe and the test button.
--
-- This was three copies of the same two lines, which is how the appid ended up handed over in one of them
-- and forgotten in the other two: at_cli tested fine while a real run would have failed to build a Baidu
-- request. One helper, so that cannot happen twice.
local function hand_over_provider_options(mod, provider)
    if provider == "azure" then
        core.at_online_set_region(mod:get("azure_region") or "")
    elseif provider == "baidu" then
        -- Not logged here, deliberately: this function sits at LuaJIT's 60-upvalue ceiling (adding a local,
        -- or even a reference to the module table, fails to compile the whole file), and the diagnosis a
        -- player needs is already in the failure popup - it names the provider and repeats Baidu's own
        -- sentence. The appid is visible on the settings screen either way.
        core.at_online_set_appid(mod:get("baidu_appid") or "")
    end
end

-- Queue one short probe for a free endpoint. Kept on M (rather than as another file-level local):
-- online.lua is at LuaJIT's 200-local ceiling. It returns the native job id and records the growing
-- pending table; the batch is polled by M.tier_probe_poll, not through the single `inflight` slot.
M.tier_probe_send = function(mod, provider)
    local api_key = nil
    if provider_needs_key(provider) then
        api_key = mod:get("online_api_key")
        if type(api_key) ~= "string" or api_key == "" then
            return nil
        end
    end
    hand_over_provider_options(mod, provider)
    if core.at_online_host(provider, api_key, host_buf, 512) == 0 or
        core.at_online_path(provider, api_key, "en", M.state.lang or "en", TIER_PROBE_TEXT,
            path_buf, PATH_CAP) == 0 or
        core.at_online_headers(provider, api_key, headers_buf, 1024) == 0 then
        return nil
    end

    local job
    if core.at_online_uses_post(provider) == 1 then
        if core.at_online_body(provider, "en", M.state.lang or "en", TIER_PROBE_TEXT,
            body_buf, BODY_CAP) == 0 then
            return nil
        end
        job = core.at_http_post(host_buf, path_buf, core.at_online_content_type(provider),
            headers_buf, body_buf)
    else
        job = core.at_http_get_ex(host_buf, path_buf, headers_buf)
    end
    if job <= 0 then
        return nil
    end

    tier_probe.pending[job] = { name = provider, bootstrap = false }
    tier_probe.pending_count = tier_probe.pending_count + 1
    util.log(mod, "checking %s", tostring(provider))
    return job
end

-- The page fetch for an endpoint whose session is not open yet (Bing). It is just another job in
-- the parallel batch; when its result arrives tier_probe_poll parses the page and queues the
-- actual one-string translation job for that provider.
M.tier_probe_enqueue_page = function(mod, provider)
    if core.at_online_host(provider, nil, host_buf, 512) == 0 or
        core.at_online_bootstrap_path(provider, path_buf, PATH_CAP) == 0 or
        core.at_online_headers(provider, nil, headers_buf, 1024) == 0 then
        return nil
    end
    local job = core.at_http_get_ex(host_buf, path_buf, headers_buf)
    if job <= 0 then
        return nil
    end
    tier_probe.pending[job] = { name = provider, bootstrap = true }
    tier_probe.pending_count = tier_probe.pending_count + 1
    util.log(mod, "checking %s session page", tostring(provider))
    return job
end

-- Starts the whole batch at once. Called once, after the first real translation has gone out.
-- Returns true when at least one job is pending; the caller then leaves the translation queue
-- paused while M.tier_probe_poll collects the results.
local function tier_probe_step(mod)
    if not tier_probe then
        return false
    end
    if elapsed > tier_probe.deadline then
        util.info(mod, "the free service check ran out of time; whatever is left is tried as the run goes")
        tier_probe_finish(mod)
        return false
    end
    if tier_probe.started then
        return tier_probe.pending_count > 0
    end
    tier_probe.started = true
    for _, name in ipairs(tier_probe.list) do
        if not disabled_providers[name] then
            if session_ready(name) then
                if not M.tier_probe_send(mod, name) then
                    tier_probe_record(mod, name, false, "the request could not be built")
                end
            elseif not M.tier_probe_enqueue_page(mod, name) then
                tier_probe_record(mod, name, false, "no session")
            end
        end
    end
    if tier_probe and tier_probe.pending_count == 0 then
        tier_probe_finish(mod)
    end
    return tier_probe ~= nil and tier_probe.pending_count > 0
end

-- Takes one completed result out of the native queue and attributes it to its provider by job id.
-- A non-2xx reply or one without a parseable translation counts as a failed probe (ranked down,
-- not disabled). When the last pending job is done the check is finished here.
M.tier_probe_poll = function(mod)
    if not tier_probe or tier_probe.pending_count <= 0 then
        return false
    end
    local ffi = Mods.lua.ffi
    local rc = core.at_http_poll(id_buf, result_buf, code_buf, body_buf, BODY_CAP, len_buf, win_buf)
    if rc ~= 1 then
        return false
    end
    local id = id_buf[0]
    local pending = tier_probe.pending[id]
    if not pending then
        util.info(mod, "discarding stale response %d (startup check)", id)
        return false
    end
    tier_probe.pending[id] = nil
    tier_probe.pending_count = tier_probe.pending_count - 1
    local result = result_buf[0]
    local http_code = code_buf[0]
    local name = pending.name

    if pending.bootstrap then
        if result == 0 and http_code >= 200 and http_code < 300 and
            core.at_online_bootstrap_parse(body_buf) == 1 then
            if not M.tier_probe_send(mod, name) then
                tier_probe_record(mod, name, false, "the request could not be built")
            end
        else
            local why
            if result ~= 0 then
                why = "transport " .. tostring(result)
            elseif http_code < 200 or http_code >= 300 then
                why = "HTTP " .. tostring(http_code)
            else
                why = cstr(core.at_online_error()) or "the session page carried no session"
            end
            tier_probe_record(mod, name, false, why)
        end
    elseif result == 0 and http_code >= 200 and http_code < 300 then
        local parsed = core.at_online_parse(name, ffi.string(body_buf, len_buf[0]),
            out_buf, SMALL_CAP)
        if parsed > 0 then
            tier_probe_record(mod, name, true)
        else
            tier_probe_record(mod, name, false,
                cstr(core.at_online_error()) or "the reply carried no translation")
        end
    else
        tier_probe_record(mod, name, false,
            result ~= 0 and ("transport " .. tostring(result))
                         or ("HTTP " .. tostring(http_code)))
    end

    if tier_probe and tier_probe.pending_count == 0 then
        tier_probe_finish(mod)
    end
    return true
end

-- Some services limit by requests per second, and the engine's interval is not their limit. Baidu's free
-- tier is 1 QPS, so the API engine's 0.25 s would send four requests a second and the endpoint answers 54003
-- - measured: seven back-to-back requests failed, the same seven 1.6 s apart all succeeded. The user's
-- suggestion, and the number used here: the limit plus half a second for latency.
--
-- A floor rather than a value: whichever is slower wins, so a provider can only ever be paced *more*
-- gently than its engine.
local PROVIDER_MIN_INTERVAL = {
    baidu = 1.5,
}

local function base_interval(engine, provider)
    local engine_interval = engine == "online_api" and MIN_INTERVAL_API or MIN_INTERVAL_FREE
    local provider_interval = provider and PROVIDER_MIN_INTERVAL[provider] or 0
    return math.max(engine_interval, provider_interval)
end

-- The pace actually used: the engine's own interval times whatever backoff the rate limiter asked
-- for (1 while the service is answering normally). Assigned rather than declared here because the
-- startup check, which paces itself with it, is defined above.
min_interval = function(engine, provider)
    return base_interval(engine, provider) * backoff
end

-- Exposed because the two numbers encode a rule, not a preference: the free endpoints are the
-- ones that get cut off by a burst, so they must be the slower of the two.
M.min_interval_for_tests = min_interval
M.base_interval_for_tests = base_interval

-- Exposed so the smoke test can drive the rate-limit path without a network: these are the same
-- functions the 429 branch calls.
M.rate_limit_for_tests = {
    note = note_rate_limit,
    ok = note_rate_limit_ok,
    pause = rate_limit_pause,
    state = function() return backoff, backoff_ok, rate_limit_streak end,
    reset = function() M.reset_pacing() end,
    -- The rate-limit cooldown the queue is holding (seconds, wall clock based) - see reconfigure.
    set_cooldown = function(until_elapsed) cooldown_until = until_elapsed end,
    cooldown_until = function() return cooldown_until end,
    defaults = {
        pause = RATE_LIMIT_PAUSE,
        max_pause = RATE_LIMIT_PAUSE_MAX,
        hard_streak = RATE_LIMIT_STREAK_HARD,
        backoff_cap = BACKOFF_MAX,
        decay_after = BACKOFF_DECAY_AFTER,
        cooldown = QUOTA_COOLDOWN,
    },
}

-- The learned free-tier order, and the write that learns it.
M.providers_for_tests = providers_for
M.provider_answered_for_tests = provider_answered
-- And the per-attempt choice, which is what makes the failure counting act inside a run.
M.pick_provider_for_tests = pick_provider

-- The startup check of the keyless tier (see tier_probe): the smoke drives it a step at a time, which
-- is also how the queue sees it.
M.tier_probe_for_tests = {
    begin = begin_tier_probe,
    step = tier_probe_step,
    poll = M.tier_probe_poll,
    record = tier_probe_record,
    finish = tier_probe_finish,
    enabled = tier_probe_enabled,
    state = function() return tier_probe end,
    reset = function() tier_probe = nil tier_probe_done = false end,
}

-- ---------------------------------------------------------------------------
-- Pipeline control
-- ---------------------------------------------------------------------------
function M.is_running()
    return M.state.running
end

-- True while a request (translation, test or startup check) is in flight. The test button needs this: it stops
-- the queue, and the run can only be picked back up once its own reply has been handed in.
function M.busy()
    return inflight ~= nil or (tier_probe ~= nil and tier_probe.pending_count > 0)
end

-- A test the player asked for while a request was in flight. The queue keeps one request outstanding almost all
-- the time and dispatches the next one in the same frame it handles a reply, so the only reliable gap is here,
-- just before the next request goes out. Deferring beats refusing: "press again in a moment" was the answer every
-- time a player actually wanted to test something.
local pending_test = nil
-- M.pending_proxy_test: a "Test proxy" press waiting for the gap between requests (on M,
-- like the other helpers that keep this file under LuaJIT's 200-local limit).

function M.request_test(mod, lang)
    pending_test = { mod = mod, lang = lang or M.state.lang }
    return true
end

function M.test_pending()
    return pending_test ~= nil
end

-- Builds the queue from a scan report and starts (or resumes) work.
-- Reads the two proxy options into the native core. Called when a run starts and by the
-- model downloader (which can be used before any translation run has loaded the core).
-- "Use system proxy" takes over the route and the explicit "Proxy" field is ignored;
-- otherwise only a filled Proxy field uses a proxy, and empty means direct.
function M.sync_proxy(mod)
    if not core then
        return nil
    end
    local proxy = mod:get("proxy")
    if type(proxy) ~= "string" then
        proxy = ""
    end
    core.at_set_use_system_proxy(mod:get("use_system_proxy") == true and 1 or 0)
    core.at_set_proxy(proxy)
    -- The route is an info line only when it changes (startup and a real switch of route);
    -- repeated syncs of the same route are debug-only noise, because this runs twice for
    -- one setting change (once here, once when the rebuilt run starts).
    local route = tostring(cstr(core.at_proxy_in_use()))
    if route ~= M.last_proxy_route then
        M.last_proxy_route = route
        util.info(mod, "proxy: %s", route)
    else
        util.log(mod, "proxy: %s", route)
    end
    -- The direct-mode hint is repeated on every sync and is only useful when diagnosing
    -- a connection failure; the request error path still attaches it (fail_item).
    M.proxy_hint = cstr(core.at_proxy_hint()) or ""
    if M.proxy_hint ~= "" then
        util.log(mod, "proxy note: %s", M.proxy_hint)
    end
    return M.proxy_hint
end

function M.start(mod, report, lang)
    M.wire_engine_health(engines)
    local engine = engines.resolve(mod, lang)
    local gap = engines.gap(engine, lang)

    M.stop(mod)
    -- The in-memory reuse map is for *this* run: "one English string, several keys" is deduplicated as the
    -- answers arrive, which is what makes a mod's first run cheap. It must not survive into the next run,
    -- because the store may have been edited in between - and it was, exactly this way: three entries were
    -- removed from a translation file so the mod would redo them with a new glossary term, and two of the three
    -- were answered out of this map with the old engine's wording. The log said "queued: 1 key" where three
    -- were expected, which is the symptom that led here.
    M.clear_shared_text()
    -- One rate-limit notice per run (the notice is the only place the player is told the run is
    -- waiting rather than stuck), and a clean backoff for a run that may use another engine.
    rate_limit_notified = false

    if engine == nil then
        util.warn(mod, "no translation engine is available (no API key, no downloaded model, and no free provider for this language)")
        M.state.finished = true
        util.popup(mod, "no_engine_available")
        return false
    end

    if gap then
        util.warn(mod, "engine '%s' cannot produce '%s' (would return '%s'); nothing queued",
            engine, tostring(lang), tostring(gap.actual))
        return false
    end

    local providers = providers_for(mod, engine, lang)
    local is_local = engines.is_local_engine(engine) == true

    -- The offline engine needs no provider, no API key and no proxy; it needs the
    -- model on disk and (asynchronously) in memory.
    if is_local then
        providers = {}

    -- A selected preset is the request's source of truth, but the settings screen shows the stored fields:
    -- write them once here so the two agree before the first request goes out.
    if custom and custom.sync_preset then
        pcall(custom.sync_preset, mod)
    end
    elseif #providers == 0 then
        util.info(mod, "engine '%s' has no online provider for '%s'", engine, tostring(lang))
        return false
    end

    if not is_local then
        local key = mod:get("online_api_key")
        local has_key = type(key) == "string" and key ~= ""
        if not has_key then
            for _, provider in ipairs(providers) do
                if provider_needs_key(provider) then
                    util.warn(mod, "provider '%s' needs an API key but none is set", provider)
                    return false
                end
            end
        end
    end

    if not M.load_core(mod) then
        return false
    end
    if not ensure_buffers() then
        util.warn(mod, "could not allocate FFI buffers; online translation disabled")
        return false
    end

    if is_local then
        -- The flat models folder, or a legacy subdirectory when that is where the files
        -- still are (an installation made before the layout was flattened).
        local dir, legacy = engines.model_dir_in_use(engine)
        if legacy then
            util.warn(mod, "the model files are in %s; with one model left they belong directly in %s",
                tostring(dir), tostring(engines.model_dir(engine)))
        end
        local files = core.at_set_model_dir(dir)
        if files < 4 then
            util.warn(mod, "the %s model is incomplete in %s (%d/4 files); not starting",
                tostring(engine), tostring(dir), files)
            return false
        end
        M.state.model_files = files

        -- How many cores the offline model may use. The core only accepts this before a
        -- model is loaded, so a change mid-session cannot apply - and saying that is the
        -- point of the check below (the setting's tooltip promises a restart).
        local wanted_threads = threads_setting(mod)
        -- pcall, because indexing a symbol the cdef never declared raises "missing declaration for
        -- symbol" and that aborted the whole startup pipeline: offline users on 0.3.4 reported it
        -- through Nexus (2026-10-08). A thread cap is not worth the engine - and a mod folder whose
        -- at_core.dll could not be replaced (the game holds it open) is the other way to get here.
        local applied, result = pcall(core.at_set_model_threads, wanted_threads)
        if not applied then
            util.warn(mod, "the native core does not accept a thread cap (%s); using its default",
                tostring(result))
        elseif not result then
            local current = core.at_model_threads()
            if wanted_threads ~= 0 and current ~= wanted_threads then
                M.state.threads_pending = true
                util.info(mod, "the thread cap (%d) applies after a restart; the loaded model uses %d",
                    wanted_threads, current)
            end
        end

        -- Loading reads 1.4 GB; on the game thread that is a visible freeze, so it
        -- runs on a background thread of the core and the HUD shows it while it
        -- lasts (see M.status().loading).
        local started = core.at_load_model_async()
        if started < 0 then
            -- Only one model fits in the process (the core never releases one), so a
            -- different model than the loaded one is refused. Saying so is the whole
            -- point: the player changed the engine and would otherwise be told nothing
            -- while the old model keeps answering.
            util.warn(mod, "could not start loading the offline model: %s", tostring(cstr(core.at_model_error())))
            M.note_model_switch(mod, dir)
            return false
        end
        if started == 1 then
            util.info(mod, "loading the offline model from %s (%d/4 files, %.0f MB) with %d of %d core(s)",
                tostring(dir), files, tonumber(core.at_model_disk_size()) / (1024 * 1024),
                core.at_model_threads(), core.at_model_core_count())
        elseif not M.state.model_switch_checked then
            -- Already loaded: the same directory is fine, a different one means the
            -- request did nothing at all.
            M.note_model_switch(mod, dir)
        end
        M.state.model_switch_checked = true
    else
        M.sync_proxy(mod)

        -- drop providers this session already found to be unreachable
        providers = usable_providers(providers)
        if #providers == 0 then
            util.warn(mod, "every online provider for '%s' has been unreachable this session", tostring(lang))
        -- A translated reason for the player: the free tier being dead on this network is something
        -- to act on, and the warning above is English and log-only now.
        util.popup(mod, M.service_is_keyed(mod, engine) and "providers_unreachable_api_notice"
            or "providers_unreachable_notice")
            return false
        end
    end

    local queued, skipped, colours = 0, 0, 0
    local take_colours = mod:get("translate_colours") == true

    for _, entry in ipairs(report.mods) do
        if not entry.skipped and #entry.pending > 0 then
            for _, item in ipairs(entry.pending) do
                if not take_colours and is_asset_entry(item.en) then
                    -- Swatch and font names: left in English on purpose (see the patterns above). A
                    -- refusal record from an earlier run goes with it: this string is never sent again,
                    -- so an entry saying "an engine refused it" would sit in the file - and in the
                    -- stores check - for good.
                    local data = data_for(entry.name, lang)
                    if data and type(data.entries) == "table" and
                        store.parked_for(data, item.key, item.hash) then
                        data.entries[item.key] = nil
                        mark_dirty(entry.name, lang)
                    end
                    colours = colours + 1
                elseif translatable(item.en, lang) then
                    q_push({
                        mod_id = entry.name,
                        key = item.key,
                        en = item.en,
                        hash = item.hash,
                        provider_index = 1,
                        providers = providers,
                    })
                    queued = queued + 1
                else
                    skipped = skipped + 1
                end
            end
        end
    end

    M.state.running = queued > 0
    M.state.finished = queued == 0
    M.state.lang = lang
    M.state.engine = engine
    M.state.is_local = is_local
    M.state.provider = is_local and nil or providers[1]
    M.state.queued = queued
    M.state.done = 0
    M.state.failed = 0
    M.state.refused = 0
    M.state.skipped = skipped
    M.state.colours = colours
    M.state.live = 0
    M.state.unchanged = 0
    M.state.last_error = nil

    -- The keyless tier is what this run will use: if there is work, check which endpoints
    -- answer in one parallel batch before the first request, then start with the fastest
    -- preferred responder (MyMemory stays a fallback).
    if M.state.running and engine == "online_free" and not is_local then
        begin_tier_probe(mod, lang, providers)
    end
    -- The periodic flush counts from this run's own total (see FLUSH_EVERY_ITEMS).
    flushed_done = 0
    next_flush = elapsed + FLUSH_EVERY_SECONDS

    local notes = {}
    if skipped > 0 then
        notes[#notes + 1] = string.format("%d had no text to translate", skipped)
    end
    if colours > 0 then
        notes[#notes + 1] = string.format("%d styled asset name(s) left in English (colour/font)", colours)
    end
    util.info(mod, "online translation queued: %d key(s) into '%s' via %s [%s]%s",
        queued, tostring(lang), engine,
        is_local and "offline model" or table.concat(providers, ", "),
        #notes > 0 and (" (" .. table.concat(notes, ", ") .. ")") or "")

    -- The second value says why when nothing was queued, and there are two answers. With a fully
    -- translated install that is the normal case ("every key already has a translation"); with pending
    -- keys the guards passed over - colour swatches, one-word labels - it is *not*, and the old text
    -- sent the player looking for missing translations that were right there. Reported from a session
    -- whose 1125 pending keys were all colour names.
    local reason
    if queued <= 0 then
        local passed_over = skipped + colours
        local guarded = tonumber(report.stats and report.stats.guarded) or 0
        if passed_over > 0 then
            reason = string.format(
                "%d key(s) were passed over by the guards (%d colour/font name(s), %d too short or without letters)",
                passed_over, colours, skipped)
        elseif guarded > 0 then
            -- The scan already left these out of the to-do list (see online.todo_skip_reason): shortcut
            -- labels, symbols, colour swatches, text already in the target language.
            reason = string.format(
                "%d key(s) are not translatable (shortcut labels, symbols, colour/font names, or already in the target language)",
                guarded)
        else
            reason = "every key already has a translation"
        end
    end
    return queued > 0, reason
end

function M.stop(mod)
    -- Drain before clearing: see drain_results() for why this matters. The local
    -- engine has its own single-slot queue and needs the same treatment.
    drain_results(mod)
    drain_local(mod)
    q_clear()
    inflight = nil
    -- A stopped run abandons the startup check too; it does not run again this session.
    tier_probe = nil
    M.state.running = false
    M.state.finished = false
    M.state.is_local = false
    -- A deliberate stop cancels a test that was waiting for a gap; otherwise the test would fire later, after the
    -- player had already switched the run off.
    pending_test = nil
    M.pending_proxy_test = nil
end

local function finish(mod, reason)
    M.state.running = false
    M.state.finished = true
    local written = M.flush(mod)
    local translated = M.state.done - M.state.unchanged
    util.info(mod,
        "online translation %s: %d translated, %d unchanged, %d failed, %d refused, %d skipped, %d file(s) written",
        reason, translated, M.state.unchanged, M.state.failed, M.state.refused, M.state.skipped, written)
    if M.state.unchanged > 0 then
        util.info(mod, "%d key(s) came back unchanged (font names, key labels, numbers) and are marked src = 'unchanged'",
            M.state.unchanged)
    end
    if (M.state.reused or 0) > 0 then
        -- Visibility for the saving: these are keys whose English another key already had, so they
        -- were answered from that translation instead of spending an item against the service's limit.
        util.info(mod, "%d key(s) shared their text with another key and were answered from it, not sent",
            M.state.reused)
    end
    if (M.state.parked or 0) > 0 then
        util.info(mod, "%d key(s) were parked: the engine refused them %d times, and their source text is stored in the translation files with a 'refused' marker - another engine picks them up again",
            M.state.parked, MAX_REFUSALS)
        -- One notice per run, and it says the two things a player can do about it (the HUD line only
        -- shows the count). The reasons stay in the log, in English, because they carry the numbers.
        util.popup(mod, "refused_notice", M.state.parked)
    end

    -- One message per run, and it says what the player has to do: mod option texts
    -- are localised (and cached as plain strings) while DMF initialises `data`, so
    -- a translation produced afterwards is only picked up on the next launch.
    if M.state.done > 0 then
        util.popup(mod, "translation_done", M.state.done, tostring(M.state.lang))
    end
end

-- ---------------------------------------------------------------------------
-- Requests
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- One English string, several keys.
--
-- A mod with per-screen settings repeats the same label under ten keys (measured on the installed
-- set: true_level has 41 keys and five distinct strings, so 88% of its work is the same sentence
-- again). Sending those to a service costs an item each against its rate limit, and the provider
-- cannot tell the keys apart any better than we can, so a translation we already have is reused
-- instead. The key is the full English string, not the 32-bit hash, so a collision cannot leak a
-- wrong translation, and it includes the mod and the language: nothing is shared across mods (their
-- terms and context differ) and nothing across languages.
--
-- scanner.lua does the same thing at scan time for entries the file already has; this map is for the
-- ones that arrive during the run, which is what makes the *first* run of such a mod cheap.
-- ---------------------------------------------------------------------------
local shared_text = {}

local function shared_key(mod_id, lang, en)
    return tostring(mod_id) .. "\n" .. tostring(lang) .. "\n" .. tostring(en)
end

local function remember_shared_text(mod_id, lang, en, text, src)
    if type(text) ~= "string" or text == "" or text == en then
        return
    end
    local key = shared_key(mod_id, lang, en)
    if shared_text[key] == nil then
        shared_text[key] = { text = text, src = src }
    end
end

local function shared_text_for(mod_id, lang, en)
    return shared_text[shared_key(mod_id, lang, en)]
end

-- The reuse map (one English string, several keys): the smoke pins the rules it enforces. Declared
-- here, after both functions, because a name assigned before its `local` is defined would be nil.
-- Thrown away when the engine changes, because a reused answer carries the engine that produced it: after
-- DeepL -> Baidu the map still held DeepL's text and `src = "deepl"`, so keys whose source text was already in
-- it were "answered" without Baidu ever seeing them and the file kept DeepL's wording. Clear() drops only this
-- in-memory shortcut - the store is untouched, and no other mod is affected.
function M.clear_shared_text()
    shared_text = {}
end

M.shared_text_for_tests = {
    remember = remember_shared_text,
    get = shared_text_for,
    clear = function() shared_text = {} end,
}

-- The engine tier or the API service changed: everything this session concluded about the *old* one
-- has to go, or the new one inherits its verdict. Three of those conclusions are sticky, and each of
-- them has cost a report:
--
--   * the shared-text map carries the engine that produced each answer, so a key whose source text was
--     already in it was "answered" without a request and the file kept the old wording;
--   * the failure breaker belongs to the service that failed - after switching away from a dead one,
--     "paused after 3 failures" means the new provider is never asked at all;
--   * the rate-limit cooldown and the learned pace belong to the service that hit the limit - up to
--     300 s of waiting, at a doubled interval, for a provider that has not been asked anything yet.
function M.reconfigure(mod)
    M.clear_shared_text()
    cooldown_until = 0
    tier_retries = 0
    M.reset_pacing()
    M.clear_provider_health()
    if engines and engines.reset then
        engines.reset(mod)
    end
end

-- The "Refresh network connection" button: forget what this session concluded about the network
-- (dropped providers, the engine's failure breaker, cooldown and learned pace) so the next run
-- asks again with the current explicit proxy option (never the Windows system proxy).
function M.refresh_network(mod)
    local cleared = M.clear_provider_health()
    M.reconfigure(mod)
    return cleared
end

local function store_translation(mod, item, text, src)
    local data = data_for(item.mod_id, M.state.lang)
    -- Named one by one: "3 translated" next to a file whose three entries say baidu cannot be told apart from
    -- a file that was never touched. This says which key was written with which engine.
    util.log(mod, "store write %s:%s src=%s", tostring(item.mod_id), tostring(item.key), tostring(src))
    note_written(item.mod_id, M.state.lang, item.key, text)
    store.set_entry(data, item.key, item.en, item.hash, text, src)
    mark_dirty(item.mod_id, M.state.lang)
    remember_shared_text(item.mod_id, M.state.lang, item.en, text, src)

    -- Make it visible right away instead of waiting for the run to finish: the
    -- first pass over ~2500 keys takes tens of minutes.
    if injector and injector.set_live(item.mod_id, item.key, M.state.lang, text) then
        M.state.live = (M.state.live or 0) + 1
    end
end

-- The production "a translation arrived" path: store it, remember we wrote it, mark the file dirty.
-- Exported for tools/smoke_session.lua, which drives whole sessions against a fake file system. (A
-- name assigned before its local is declared would be nil - see the note above clear_shared_text.)
M.store_translation_for_tests = store_translation

-- Forward declarations. dispatch() is defined before these two, and without the
-- declaration Lua resolves the names as *globals* inside it: the calls were nil, so any
-- path through them ("the core refused the text", the fully-protected shortcut) would
-- have died with "attempt to call a nil value" instead of doing its job.
local accept_translation
local fail_item

-- A request built from a *description* rather than from the native core: the custom endpoint, whose
-- request the player wrote, or a service out of modules/services.lua (LibreTranslate). They share the same
-- request shape and the same reader, and several places spelled that as req.provider == "custom" - a
-- literal, which a described service is not. The one that bit was read_response(): a LibreTranslate reply
-- went to the native parser, came back negative, and the negative reached ffi.string as a length, so the
-- test button did nothing while the instance had answered correctly.
local function is_described(provider)
    -- The custom endpoint, and only it: LibreTranslate was the other described service until it was dropped
    -- for translation quality, and this predicate is kept as the one place that answers the question.
    return provider == "custom"
end

local dispatch_custom     -- defined below, next to handle_response()
local handle_online_batch -- defined below, next to handle_local_batch()
local join_batch          -- defined below, next to dispatch_lines()
local native_batch_for    -- defined below, next to join_batch()
local retry_whole_tier    -- defined below, next to fail_item()

-- Starts a request for one queued item. Returns false when nothing was started.
-- dispatch_lines() is defined further down, next to the accept path it has to use.
local dispatch_lines

local function dispatch(mod)
    local ffi = Mods.lua.ffi
    local item = q_pop()
    if not item then
        return false
    end

    -- The same English under another key: a translation for it is already in hand (from this run, or
    -- from the file), so it costs no request at all. See the reuse rule above store_translation.
    local shared = shared_text_for(item.mod_id, M.state.lang, item.en)
    if shared then
        store_translation(mod, item, shared.text, shared.src)
        M.state.done = M.state.done + 1
        M.state.reused = (M.state.reused or 0) + 1
        return true
    end

    -- Nothing but masked terms and the separators between them: there is no prose to send.
    --
    -- A service turns a string of bare markers into rubbish - measured with Baidu: "[a] [b]" came back as
    -- "a ____ b", the brackets gone and the gap filled with underscores, and the same string with a word in it
    -- survives - and although the guard refuses that answer, the key then never gets translated at all. Both
    -- terms are ours and their values are the whole answer, so it is assembled here: no request, nothing for a
    -- service to mangle, and no chance of a mismatch to refuse.
    --
    -- "No ASCII letters left in the masked text" is the test, which needs no new pattern and does not catch a
    -- markup-only string: "{#color(..)}" still carries the letters of the tag itself.
    if #item.en > 0 then
        local probe_masked, probe_tokens = glossary.mask(item.en, M.state.lang, true)
        if #probe_tokens > 0 and not has_letters(probe_masked) then
            local composed = glossary.glue_cjk(glossary.unmask(probe_masked, probe_tokens, probe_masked))
            -- No "has letters" test on the result: terms the game keeps in English ("Tab") are part of a
            -- correct answer, so the composed text may well contain letters. That the masked text had none is
            -- the whole test.
            if composed and composed ~= item.en then
                store_translation(mod, item, composed, "terms")
                M.state.done = M.state.done + 1
                util.log(mod, "terms only %s:%s -> %s", tostring(item.mod_id), tostring(item.key), composed)
                return true
            end
        end
    end

    -- A request from a run we already threw away can still be finishing, and its
    -- answer would sit at the head of the result queue. Nothing of ours is in flight
    -- here (dispatch is only reached with inflight == nil), so anything already
    -- queued belongs to the old run: dropping it here means the next poll cannot
    -- mistake it for our own first response and shift every later translation by one.
    -- The job-id check in M.update covers whatever is still running right now.
    drain_results(mod)

    -- The offline engine takes the same shape: throw away whatever the previous run
    -- left in the core's single result slot, then hand over this item.
    if M.state.is_local then
        drain_local(mod)

        if not model_ready() then
            -- Still loading (or failed). Put the item back untouched and let the next
            -- frame decide; M.status().loading drives the on-screen note.
            q_unshift(item)
            if not model_loading() then
                local why = cstr(core.at_model_error())
                util.warn(mod, "the offline model is not ready: %s", tostring(why))
                M.state.last_error = why
                finish(mod, "stopped: the offline model could not be loaded")
            end
            return false
        end

        -- Nothing left but known terms: the official translations are already in the
        -- token list, so the answer is the unmasking itself - deterministically, and
        -- without a request that the model can only get wrong.
        local pre_masked, pre_tokens = glossary.mask(item.en, M.state.lang, true)
        if is_fully_protected(item.en, pre_masked, pre_tokens) then
            local req = { kind = "local", item = item, masked = pre_masked, tokens = pre_tokens }
            local ok, why = accept_translation(mod, req, pre_masked, M.state.engine)
            if ok then
                note_success(mod, req)
            else
                fail_item(mod, req, why, 0, false, "unsafe")
            end
            return true
        end

        -- A multi-line string never goes into a batch: it is sent one line at a time
        -- and put back together verbatim (see the note above split_lines()).
        if item.line or has_line_break(item.en) then
            return dispatch_lines(mod, item)
        end


        local batch = take_batch(item)
        local parts, tokens = {}, {}
        local joined = {}

        for i, one in ipairs(batch) do
            -- Each item is masked on its own, so its placeholder indices match its own
            -- token list and every part can be restored independently. The model only
            -- has to copy the markers it is given.
            local masked, item_tokens = glossary.mask(one.en, M.state.lang, true)
            masked, item_tokens = relax_mask(masked, item_tokens, one.relax)
            -- parts stays internal: it is what the per-part occurrence check compares the answer
            -- against. Only the text the model is handed carries the wire form.
            parts[i] = masked
            tokens[i] = item_tokens
            joined[i] = string.format("[%d] %s", i, to_wire(masked, item_tokens))
        end

        -- The marker is a batch device, and only a batch gets one. A single item used to be sent as
        -- "[1] text" as well, and the model - correctly - copied the marker back; the answer then went
        -- through the single-answer path, where nothing strips it, so the bracket-mark guard refused it
        -- ("the [n] markers differ (source '', translation '[1]')"), three refusals tripped the engine
        -- breaker and a whole offline run looked broken after two keys. The online batch has always
        -- joined only when there is more than one item (see join_batch_impl); this mirrors it.
        local text
        if #batch > 1 then
            text = table.concat(joined, " ")
        else
            text = to_wire(parts[1], tokens[1])
        end
        local accepted = core.at_submit(text, M.state.lang)
        if accepted == 0 then
            -- The core is still busy with the previous string; try again next frame.
            if #batch > 1 then
                -- the extra items were popped for this attempt, so put them back in order
                for i = #batch, 2, -1 do
                    q_unshift(batch[i])
                end
            end
            q_unshift(item)
            return false
        end
        if accepted < 0 then
            -- Refused by the core: bad arguments (an item that masks down to
            -- nothing, say). Putting it back would retry it every frame and print a
            -- warning each time, so it is retired as a content problem - the local
            -- counterpart of "this provider will not translate this string".
            local why = cstr(core.at_model_error()) or "the offline engine refused the text"
            for i = #batch, 1, -1 do
                fail_item(mod, { kind = "local", item = batch[i] }, why, 0, false)
            end
            return true
        end

        if #batch > 1 then
            inflight = {
                kind = "local_batch",
                items = batch,
                parts = parts,
                tokens = tokens,
            }
        else
            inflight = {
                kind = "local",
                item = item,
                masked = parts[1],
                tokens = tokens[1],
                src = M.state.engine,
            }
        end
        -- The local model is CPU-bound rather than rate limited: no pacing delay
        -- beyond the frame, which is what keeps a 2500-key pass at ~180 ms apiece.
        next_slot = elapsed
        return true
    end

    local provider = pick_provider(item)

    if not provider then
        -- Every provider this language had was ruled out. For the keyless tier that is almost
        -- always the network rather than the string, and there is nothing below it to fall back
        -- to, so wait the outage out and try the tier again before ending the run.
        if M.state.engine == "online_free"
            and retry_whole_tier(mod, item, "every provider was unreachable") then
            return false
        end
        -- Otherwise: consuming the rest of the queue here would count hundreds of "refusals"
        -- without a single request (that happened: 252 items drained in two seconds), so stop.
        M.state.last_error = "no usable provider left"
        util.warn(mod, "no online provider is usable for '%s'; stopping with %d key(s) left",
            tostring(M.state.lang), q_count())
        -- What a report needs: which endpoint was dropped and why (host, status, timeout). A stopped
        -- run that says only "every provider was unreachable" cannot be diagnosed from the log, and
        -- this is the path a player hits when the free tier dies on their network.
        for name, why in pairs(disabled_providers) do
            util.info(mod, "dropped %s: %s", tostring(name), tostring(why))
        end
        util.popup(mod, M.service_is_keyed(mod, M.state.engine) and "run_stopped_api_notice"
            or "run_stopped_notice", q_count())
        q_unshift(item)
        finish(mod, "stopped: every provider was unreachable")
        return false
    end
    M.state.provider = provider

    -- An endpoint that needs a session first (Bing) cannot build a request yet: the item goes
    -- back to the head and the next frames collect the session page. Nothing is counted as a
    -- failure here - a fetch that never lands is counted when its answer is read.
    if not ensure_session(mod, provider) then
        q_unshift(item)
        return false
    end

    -- Everything the core knows how to build is for the services it ships. A custom
    -- endpoint is described by settings instead, so its request is built in
    -- modules/custom.lua and handed to the generic HTTP entry points; the rest of the
    -- path (masking, inflight, the accept guards) is exactly the same.
    -- A described service (LibreTranslate, ModernMT) is built exactly like a custom endpoint, so it
    -- travels that path rather than a second copy of it.
    -- The wire form follows the provider: see wire_for() above.
    current_wire = wire_for(provider)
    if is_described(provider) then
        return dispatch_custom(mod, item, provider)
    end

    local api_key = nil
    if provider_needs_key(provider) then
        api_key = mod:get("online_api_key")
        if type(api_key) ~= "string" or api_key == "" then
            M.state.last_error = "no API key"
            M.state.failed = M.state.failed + 1
            return false
        end
    end

    -- Several short labels in one request.
    --
    -- The request count is the budget that matters for the free endpoints: they are rate
    -- limited and easily cut off, so one request per eight labels is eight times the headroom
    -- (and the same saving on a metered API). Eligibility is the local batch's rule - short
    -- labels, one line, not already refused as part of a batch - and each item is masked on
    -- its own so its placeholders restore independently.
    --
    -- Two ways to carry them, and the core says which one a provider takes:
    --   * the provider's own multi-text form (DeepL: `text=a&text=b`), which needs no markers
    --     at all - nothing extra to bill, nothing for the service to copy back correctly - and
    --     the reply is read back by position;
    --   * otherwise one joined text with [n] markers, split on the way back. Measured: all four
    --     shipped services keep the markers, so this is the portable path, and it is the one a
    --     *custom* endpoint gets: the player described that endpoint, and a generic marker
    --     request works with any of them.
    local batch = take_batch(item)

    -- Glossary masking: official terms become placeholders so a service cannot
    -- paraphrase them; they are restored from the token list afterwards. Rich-text
    -- markup is masked too, but only for providers that cannot handle it.
    local native = native_batch_for(provider, #batch)
    local masked, batch_parts, batch_tokens
    if native then
        batch_parts, batch_tokens = {}, {}
        for i, one in ipairs(batch) do
            local part, item_tokens = glossary.mask(one.en, M.state.lang, not MARKUP_SAFE[provider])
            batch_parts[i], batch_tokens[i] = part, item_tokens
        end
        -- The wire form here too: this branch (the native multi-part request) used to send the internal
        -- bracketed placeholders while join_batch sent glyphs, and the services mangle the brackets -
        -- measured in the game: "the rich-text tags differ (... translation none)" and "the line breaks
        -- differ (source 4, translation 0)" appearing together, which is exactly what a service does to
        -- {#color(..)} and to a masked newline when they arrive as U+27E6/U+27E7. batch_parts stays
        -- internal: it is what the occurrence check compares the answer against.
        masked = to_wire(batch_parts[1], batch_tokens)
    else
        masked, batch_parts, batch_tokens = join_batch(batch, provider)
    end
    local tokens = batch_tokens[1]

    -- The extra items were taken out of the queue for this attempt, so any failure before the
    -- request is in flight has to put them back in order (the local batch does the same).
    local function put_batch_tail_back()
        for i = #batch, 2, -1 do
            q_unshift(batch[i])
        end
    end

    hand_over_provider_options(mod, provider)
    if core.at_online_host(provider, api_key, host_buf, 512) == 0 then
        M.state.last_error = cstr(core.at_online_error())
        M.state.failed = M.state.failed + 1
        util.warn(mod, "could not build request for %s: %s", provider, tostring(M.state.last_error))
        put_batch_tail_back()
        return false
    end
    if core.at_online_path(provider, api_key, "en", M.state.lang, masked, path_buf, PATH_CAP) == 0 then
        M.state.last_error = cstr(core.at_online_error())
        M.state.failed = M.state.failed + 1
        util.warn(mod, "could not build request path for %s: %s", provider, tostring(M.state.last_error))
        put_batch_tail_back()
        return false
    end

    -- Providers that take their query in the body (DeepL) also need an auth header.
    local job
    if core.at_online_uses_post(provider) == 1 then
        local body_ok
        if native then
            -- LuaJIT hands a Lua string to a `const char*` element directly; the core then
            -- writes `text=..&text=..&source_lang=..&target_lang=..`.
            -- Every part goes out in the wire form, sharing one reserved set with the answer's decode
            -- (glossary.wire_reserved takes the per-part token lists).
            local texts = ffi.new("const char*[?]", #batch_parts)
            for i, part in ipairs(batch_parts) do
                texts[i - 1] = to_wire(part, batch_tokens)
            end
            body_ok = core.at_online_body_multi(provider, "en", M.state.lang, texts, #batch_parts,
                                               body_buf, BODY_CAP) == 1
        else
            body_ok = core.at_online_body(provider, "en", M.state.lang, masked, body_buf, BODY_CAP) == 1
        end
        if not body_ok then
            M.state.last_error = cstr(core.at_online_error())
            M.state.failed = M.state.failed + 1
            util.warn(mod, "could not build the request body for %s: %s", provider, tostring(M.state.last_error))
            put_batch_tail_back()
            return false
        end
        if core.at_online_headers(provider, api_key, headers_buf, 1024) == 0 then
            M.state.last_error = cstr(core.at_online_error())
            M.state.failed = M.state.failed + 1
            util.warn(mod, "could not build the request headers for %s: %s", provider, tostring(M.state.last_error))
            put_batch_tail_back()
            return false
        end
        job = core.at_http_post(host_buf, path_buf, core.at_online_content_type(provider),
                                headers_buf, body_buf)
    else
        -- The GET providers (the two Google hosts) get the same per-provider header block, which for
        -- them is just the User-Agent: Chrome, the browser their own service sees most of.
        if core.at_online_headers(provider, api_key, headers_buf, 1024) == 0 then
            M.state.last_error = cstr(core.at_online_error())
            M.state.failed = M.state.failed + 1
            util.warn(mod, "could not build the request headers for %s: %s", provider,
                tostring(M.state.last_error))
            put_batch_tail_back()
            return false
        end
        job = core.at_http_get_ex(host_buf, path_buf, headers_buf)
    end

    if job <= 0 then
        M.state.last_error = cstr(core.at_error())
        M.state.failed = M.state.failed + 1
        util.warn(mod, "request rejected by the native core: %s", tostring(M.state.last_error))
        put_batch_tail_back()
        return false
    end

    if #batch > 1 then
        inflight = {
            kind = "online_batch",
            native = native,
            items = batch,
            parts = batch_parts,
            tokens = batch_tokens,
            provider = provider,
            job = job,
            masked = masked,
        }
    else
        inflight = {
            item = item,
            provider = provider,
            job = job,
            masked = masked,
            tokens = tokens,
        }
    end
    next_slot = elapsed + min_interval(M.state.engine, M.state.provider)
    return true
end

-- Stores `raw` as the translation of req.item, after undoing the glossary masking
-- and checking that the result is safe to put into a localization table.
--
-- Shared by the HTTP providers and the local model so the rules cannot differ: an
-- engine that skips the format-specifier check or the unchanged tagging would write
-- broken strings or inflate the "translated" count.
function accept_translation(mod, req, raw, src)
    local item = req.item

    -- An empty answer is its own refusal, and it has to be checked before the placeholder count.
    -- Measured: yandex returned "" for one string and the log said "5 placeholder(s) missing", which sent
    -- a reader hunting for a token problem - the same masked text through the same endpoint came back
    -- with every placeholder intact. The count is a consequence, not the cause.
    if raw == nil or raw:match("^%s*$") then
        util.log(mod, "%s: the reply was empty", tostring(req.provider or "?"))
        return false, "the service returned an empty answer", false, "empty"
    end

    -- The typographic tidy runs even when this request carried no mask at all: unmask() returns early
    -- without tokens, and a plain sentence that came back with a space in the middle of it ("显示 小数位")
    -- was stored as-is until this existed. Cheap, and it can only remove a space the target language does
    -- not want.
    if type(glossary) == "table" and glossary.tidy then
        raw = glossary.tidy(raw, M.state.lang)
    end

    local restored, missing, missing_indices = glossary.unmask(raw, req.tokens, req.masked)
    req.missing = missing_indices
    if missing and missing > 0 then
        -- What the service actually said, so a refusal can be diagnosed from the log instead of
        -- guessed at: the placeholder that came back mangled is the whole answer, and it is only
        -- visible here (the store keeps the source, not the reply).
        util.log(mod, "%s: %d placeholder(s) missing; reply was %q", tostring(req.provider or "?"),
            missing, tostring(raw):sub(1, 160))
        -- The code is kept for the log and the refusal budget in fail_item(): a lost
        -- placeholder is the one refusal a *different* engine may well handle.
        -- "placeholder", not "glossary term": the count covers every masked token, and on a string
        -- like "{#color(..)}Choose a {hotkey}...{#reset()}" most of them are markup. The old
        -- wording sent a reader looking for a mismatched term that was never there.
        return false, string.format("%d masked placeholder(s) were dropped by the service", missing), false, "tokens"
    end

    -- The service handed the text back unchanged. That is usually a correct answer,
    -- not a failure: font names ("{#font(arial)}Arial{#reset()}"), key labels
    -- ("[F10]") and numbers have nothing to translate, and forcing them through
    -- again would waste a request every run forever.
    --
    -- So it is stored - but tagged, because it is not a translation: the file says
    -- which keys are effectively still English, the summary counts them separately,
    -- and a human translator can find them with a search for src = "unchanged".
    -- (This comparison used to read item.masked, a field the queue item does not
    -- have, so the whole check was dead and the tag was never applied.)
    if restored == req.masked then
        store_translation(mod, item, restored, "unchanged")
        M.state.done = M.state.done + 1
        M.state.unchanged = M.state.unchanged + 1
        util.log(mod, "unchanged %s:%s -> %s", item.mod_id, item.key, restored)

        if M.state.done % LOG_EVERY == 0 then
            M.flush(mod)
            util.info(mod, "progress: %d done (%d translated, %d unchanged), %d failed, %d refused, %d left",
                M.state.done, M.state.done - M.state.unchanged, M.state.unchanged,
                M.state.failed, M.state.refused, q_count())
        end
        return true
    end

    -- What comes back is a plain percent again; make it format-safe before any guard looks.
    restored = PCT.escape(restored)

    local safe, why = M.text_is_safe(item.en, restored, M.state.lang)
    if not safe then
        -- Every guard failure logs what it saw. The tags/line-break refusals in the game produced no
        -- "placeholder missing" line at all, which means the count was zero and the damage happened
        -- somewhere else - and two rounds of reasoning about that were wrong. The reply and the restored
        -- text settle it in one run.
        util.log(mod, "%s:%s refused (%s)\n    reply    %q\n    restored %q\n    source   %q",
            item.mod_id, item.key, tostring(why), tostring(raw):sub(1, 200),
            tostring(restored):sub(1, 200), tostring(item.en):sub(1, 200))
        return false, why, false, "unsafe"
    end

    store_translation(mod, item, restored, src)
    M.state.done = M.state.done + 1

    util.log(mod, "translated %s:%s -> %s", item.mod_id, item.key, restored)
    if M.state.done % LOG_EVERY == 0 then
        -- persist as we go: a crash or a quit mid-run must not lose the work
        local written = M.flush(mod)
        util.info(mod, "progress: %d translated (%d live), %d failed, %d refused, %d left (%d file(s) saved)",
            M.state.done, M.state.live, M.state.failed, M.state.refused, q_count(), written)
    end
    return true
end

-- Reports a configuration problem with the custom endpoint once per session.
--
-- Without this, a wrong response path would print one identical notice per string (the
-- failures are per item), which buries the one message that says what to fix.
local custom_problems_seen = {}
local function note_custom_problem(mod, key, detail)
    if custom_problems_seen[key] then
        return
    end
    custom_problems_seen[key] = true
    util.popup(mod, key, tostring(detail))
end

-- Reads the translated string out of a reply. The services the core ships have a parser
-- each; a custom endpoint instead names where the string is ("choices.0.message.content"),
-- which at_json_string_at() walks. Returns the byte count (>0) or sets `why`.
local function read_response(req, body, why_out)
    local ffi = Mods.lua.ffi

    -- A request that carries a response path was built from a *description* - the custom endpoint, or a
    -- service out of modules/services.lua - and both read their reply the same way. This used to test
    -- req.provider == "custom", which is a literal: LibreTranslate is not that literal, so its reply went to
    -- the native parser instead, which does not know the name and returns a negative, and the negative was
    -- then handed to ffi.string as a length. The result was "string length overflow" and a test button that
    -- appeared to do nothing at all, while the instance had answered correctly.
    if req.response_path then
        -- custom.string_at() owns the one trap here: at_json_string_at() answers 1 when it
        -- found a string - a flag, not a length - and NUL-terminates the buffer. Taking that
        -- flag for a length is what truncated every custom translation to its first byte
        -- (measured: the "translation" of "Reload Speed" was "R").
        local text = custom and custom.string_at(core, req.response_path, body, out_buf,
                                                 SMALL_CAP, ffi.string)
        if not text then
            why_out(nil, string.format("%s (path '%s')", tostring(cstr(core.at_error())),
                tostring(req.response_path)))
            return 0
        end
        return #text
    end

    local n = core.at_online_parse(req.provider, body, out_buf, SMALL_CAP)
    -- A parser that failed answers negative, and a negative length is not a length: ffi.string() raises
    -- "string length overflow" on it, which is how the above turned into a button that did nothing.
    if n and n < 0 then
        why_out(nil, tostring(cstr(core.at_online_error())))
        return 0
    end
    return n
end

-- Builds and sends a request for a user-described endpoint.
--
-- Everything that can go wrong here is a mis-configuration rather than a bad string, so a
-- missing URL/path/body stops the run with a notice naming the field, instead of failing
-- item by item with "translation failed".
function dispatch_custom(mod, item, provider)
    if not custom then
        M.state.last_error = "the custom API module is not loaded"
        util.warn(mod, "%s", M.state.last_error)
        finish(mod, "stopped: the custom API module is missing")
        return false
    end

    local spec
    spec = custom.spec(mod)
    local problem = custom.problem(spec)
    if problem then
        M.state.last_error = problem
        -- The message names the field, and the URL is included when that is what is wrong.
        if problem == "custom_url_invalid" then
            util.popup(mod, problem, tostring(spec.url))
        else
            util.popup(mod, problem)
        end
        util.warn(mod, "the custom API is not usable: %s", problem)
        q_unshift(item)
        finish(mod, "stopped: the custom API is not configured")
        return false
    end

    local host, path = custom.split_url(spec.url)
    -- A custom endpoint is never trusted with rich-text markup (nothing is known about it),
    -- so markup is masked exactly as it is for every provider but DeepL.
    local masked, tokens = glossary.mask(item.en, M.state.lang, true)
    -- The same wire form every other provider gets: a custom endpoint is no more likely to keep U+27E6
    -- than bing is.
    masked = to_wire(masked, tokens)
    local values = custom.values(spec, masked, "en", M.state.lang)

    local job
    if spec.method == "get" then
        path = custom.append_query(path, custom.query_for(spec, values))
        job = core.at_http_get(host, path)
    else
        local body = custom.build(spec, values)
        -- The values matter: build_headers() substitutes {key}/{region} by reading values[name], so a spec
        -- with any header at all (Azure's region, ModernMT's two) crashed the caller with a nil index.
        local headers = custom.build_headers(spec, values)
        job = core.at_http_post(host, path, spec.content_type, headers, body)
    end

    if job <= 0 then
        M.state.last_error = cstr(core.at_error())
        M.state.failed = M.state.failed + 1
        util.warn(mod, "the custom request was rejected by the native core: %s", tostring(M.state.last_error))
        return false
    end

    inflight = {
        item = item,
        provider = "custom",
        job = job,
        masked = masked,
        tokens = tokens,
        response_path = spec.path,
    }
    next_slot = elapsed + min_interval(M.state.engine)
    return true
end

-- Parses a response and stores the result.
-- Returns true, or false plus a reason and whether this was a transport problem.
local function handle_response(mod, req, body)
    local ffi = Mods.lua.ffi
    local item = req.item

    -- A batch reply carries several answers, so it is attributed per item instead of being
    -- accepted or failed as a whole (see handle_online_batch). Returning true here means "the
    -- round trip worked": whether each part was usable is decided inside, and the parts that
    -- were not go back into the queue on their own.
    if req.kind == "online_batch" and handle_online_batch then
        handle_online_batch(mod, req, body)
        return true
    end

    if is_described(req.provider) then
        local parse_error
        local n = read_response(req, body, function(_, message) parse_error = message end)
        if n == 0 then
            -- A reply we cannot read is a configuration problem, not a bad connection:
            -- report it once with the path it looked at, and do not disable the provider.
            util.warn(mod, "%s could not be read from custom: %s", item.key, tostring(parse_error))
            note_custom_problem(mod, "custom_unreadable", tostring(parse_error))
            return false, parse_error, false
        end
        return accept_translation(mod, req, from_wire(ffi.string(out_buf, n), req.tokens),
            req.provider)
    end

    local n = core.at_online_parse(req.provider, body, out_buf, SMALL_CAP)
    if n < 0 then
        -- A response we cannot read is a problem with *this text* or with the
        -- reply, not with the connection: it must not count towards disabling the
        -- provider or tripping the circuit breaker. (Google answers [null,...]
        -- for text it will not translate, which used to take a healthy provider
        -- offline after three keys.)
        local why = cstr(core.at_online_error()) or "unreadable response"
        util.warn(mod, "%s could not be read from %s: %s", item.key, req.provider, tostring(why))
        return false, why, false
    end

    -- The main single-answer path, and the one most items take: the reply carries the wire form
    -- (circled digits, see glossary.to_wire) and has to come back to the internal form before any
    -- guard looks at it. Without this the guards saw glyphs where the tags and the line breaks were
    -- supposed to be and refused every styled or multi-line string.
    return accept_translation(mod, req, from_wire(ffi.string(out_buf, n), req.tokens),
        req.provider)
end

-- Records one refusal of an item by the engine in use and returns the running total.
-- Written straight to the store (and marked dirty) so the budget survives a crash, a
-- restart or a reload - a count that lived only in memory would be reset by exactly the
-- events that make a player reload the translations.
local function note_refusal(mod, item)
    local data = data_for(item.mod_id, M.state.lang)
    local total = store.note_refusal(data, item.key, item.en, item.hash, M.state.engine)
    mark_dirty(item.mod_id, M.state.lang)
    return total
end

-- How many times one engine may refuse one string before the key is parked for that engine.
--
-- A refusal is a content problem, and the answer to a content problem is the same on the next
-- ask: the offline model is deterministic, and a service's wording for a string does not change
-- between runs either. So the alternative to a budget is retrying on every launch forever (three
-- requests per string, per run, for a service that already said no) or dropping it silently.
--
-- This used to be the offline model's alone: the API and the keyless endpoints counted a refusal
-- and moved on, so the same strings were asked again on every single run - reported by a player
-- whose two BetterBots strings were refused on every launch. Every engine spends the same budget
-- now; switching engine (or service) picks the key up again, which is exactly when a retry can
-- produce something better.

-- Whether the engine should try this string again after `refusals` refusals.
-- How many attempts the engine in use gets for one string. The on-device model is deterministic - the same
-- input gives the same answer - so a retry cannot produce anything different, and at ~14 s a key it is
-- pure cost. One attempt, then the queue moves on. (The same argument retires the plain-text retry for it,
-- see fail_item.)
local function refusal_budget()
    return M.state.is_local and 1 or MAX_REFUSALS
end

local function retry_after_refusal(refusals)
    return (tonumber(refusals) or 0) < refusal_budget()
end

-- Counts one refusal of `item` by the engine in use and decides what happens to it: back into the
-- queue while the budget lasts, parked for this engine once it is spent. Returns true when the
-- caller should stop handling the item (it has been put back).
--
-- The park writes the source text into the store with a marker (store.note_refusal), so the
-- refusal is visible in the file and hand-editable; the scanner reads it and leaves the key to
-- other engines.
local function budget_refusal(mod, item, reason)
    local refusals = note_refusal(mod, item)
    if retry_after_refusal(refusals) then
        util.info(mod, "%s:%s was refused (%d of %d) by '%s'; trying it again",
            item.mod_id, item.key, refusals, refusal_budget(), tostring(M.state.engine))
        q_unshift(item)
        return true
    end

    M.state.last_error = reason
    M.state.refused = M.state.refused + 1
    M.state.parked = (M.state.parked or 0) + 1
    util.info(mod, "%s:%s refused %d times by '%s' (%s); parked, the source text is stored and marked",
        item.mod_id, item.key, refusals, tostring(M.state.engine), tostring(reason))
    return false
end

M.retry_after_refusal_for_tests = retry_after_refusal
M.budget_refusal_for_tests = budget_refusal
M.max_refusals = MAX_REFUSALS
M.max_local_refusals = MAX_REFUSALS   -- the name the tests used while this was the offline model's alone
M.is_fully_protected_for_tests = is_fully_protected

-- Which localization key says what a refusal reason means, for the HUD line and the notices.
--
-- The reasons themselves are English sentences written for the log: they carry the numbers (how many
-- characters, which placeholder) and, for a service, the sentence the service sent - which this mod
-- cannot translate. So the player gets a short line in their own language and the log keeps the exact
-- wording. Anything not recognised is one of those service or network messages.
local REASON_KEYS = {
    { "empty translation", "hud_reason_empty" },
    { "returned an empty answer", "hud_reason_empty" },
    { "the model could not represent", "hud_reason_unknown_tokens" },
    { "the translation dropped most of the text", "hud_reason_too_short" },
    { "the line breaks differ", "hud_reason_line_breaks" },
    { "a mask placeholder was left", "hud_reason_placeholders" },
    { "a wire marker was left", "hud_reason_placeholders" },
    { "the rich-text tags differ", "hud_reason_placeholders" },
    { "stray '%'", "hud_reason_placeholders" },
    { "format placeholder", "hud_reason_placeholders" },
    { "masked placeholder", "hud_reason_placeholders" },
    { "glossary term", "hud_reason_glossary" },
    { "the batch left it unchanged", "hud_reason_unchanged" },
    { "offline model", "hud_reason_model" },
    { "the offline engine refused", "hud_reason_model" },
    { "no API key", "hud_reason_no_key" },
    { "needs an API key", "hud_reason_no_key" },
    -- The two first-class services answer with their own codes, both stable and documented; the player
    -- gets the same short line in their own language either way, and the log keeps the code.
    { "Azure error 401000", "hud_reason_no_key" },
    { "Azure error 403001", "hud_reason_quota" },
    { "API key not valid", "hud_reason_no_key" },
    -- Baidu answers 54003 (Invalid Access Limit) inside an HTTP 200, so the status-based rate-limit path
    -- never sees it; the free tier allows very few requests per second, which is exactly what a burst of
    -- labels hits. The player gets the quota line and the engine moves on.
    { "Baidu error 54003", "hud_reason_quota" },
    { "Daily Limit Exceeded", "hud_reason_quota" },
    { "no usable provider", "hud_reason_no_provider" },
    { "character quota", "hud_reason_quota" },
}

function M.reason_key(reason)
    local text = tostring(reason or "")
    if text == "" then
        return nil
    end
    for _, entry in ipairs(REASON_KEYS) do
        if text:find(entry[1], 1, true) then
            return entry[2]
        end
    end
    return "hud_error_generic"
end

-- The English reason behind a key, for the log lines that still want the detail.
M.reason_keys_for_tests = REASON_KEYS
-- The native core is loaded lazily and cannot be loaded outside the game (the DLL is x64 and
-- the smoke test's ffi.load refuses), so the test button's whole request/reply path - the one
-- whose reply was stranded because the collection was gated on a run being in progress - can
-- only be exercised by handing the module a core.
M.set_core_for_tests = function(fake)
    core = fake
end

-- Retries the current item on the next provider, or gives up on it.
-- `transport` marks a genuine engine problem (network/HTTP), which is what the
-- provider health tracker and the circuit breaker count; a refused translation is
-- a content problem and must not pause the engine.
-- `code` says *why* it failed, because one reason is worth a different second attempt:
-- "tokens" means the glossary placeholders went missing, and the same sentence without
-- masking may well come back translated.
-- True when a failure is worth another provider (see fail_item): a transport failure, where another
-- host may answer, or a lost placeholder, which is engine-specific - measured, bing dropped the "tab"
-- token from a five-placeholder tooltip on all three tries. A content refusal would meet the same
-- answer everywhere.
local function worth_another_provider(transport, code)
    return transport or code == "tokens"
end

M.worth_another_provider_for_tests = worth_another_provider

function fail_item(mod, req, reason, http_status, transport, code, quiet_provider)
    local item = req.item

    -- A batch is several strings in one request, so its record carries `items` and no `item` -
    -- the planner popped them together. Everything below is written for one item (the provider
    -- advance, the store write, the refusal budget), and a failed batch used to arrive here
    -- unchanged: `item.provider_index` then threw "attempt to index local 'item'" *inside*
    -- M.update(), after the batch had already been popped, so the frame's remaining work was
    -- lost and the batch's keys went with it. Measured in the game log: a Google endpoint
    -- timing out (network error -13) on a batched request produced exactly that, once per
    -- timeout, and the run crawled.
    --
    -- Two rules make the batch case behave like the single case rather than like eight of them:
    -- the provider is counted once (it is one failed request), and the whole-tier wait is
    -- entered once - the budget is three waits, and a batch of eight spending all three on one
    -- timeout would replace this crash with a quieter one.
    if not item and type(req.items) == "table" then
        local items = req.items
        req.items = nil

        if not quiet_provider then
            if transport then
                note_provider_transport_failure(mod, req.provider, reason)
            else
                note_provider_success(req.provider)
            end
        end

        local exhausted = 0
        for i = 1, #items do
            local one = items[i]
            local index = one.provider_index or 1
            local advanced = nil

            while one.providers[index + 1] do
                index = index + 1
                if not disabled_providers[one.providers[index]] then
                    advanced = index
                    break
                end
            end

            if advanced then
                one.provider_index = advanced
                util.log(mod, "provider %s failed (%s); retrying %s:%s with %s",
                    tostring(req.provider), tostring(reason), one.mod_id, one.key,
                    one.providers[advanced])
                q_unshift(one)
            else
                exhausted = exhausted + 1
                items[exhausted] = one        -- compacted: what is left for the tier wait below
            end
        end

        if exhausted == 0 then
            return
        end

        if transport and M.state.engine == "online_free"
            and retry_whole_tier(mod, items[1], tostring(reason)) then
            for i = 2, exhausted do
                q_unshift(items[i])
            end
            return
        end

        -- No wait left (or not the keyless tier): the items that ran out of providers are
        -- counted exactly the way a single one would be.
        for i = 1, exhausted do
            local one = items[i]
            if transport then
                M.state.failed = M.state.failed + 1
                util.warn(mod, "could not translate %s:%s (%s)", one.mod_id, one.key, tostring(reason))
            else
                M.state.refused = M.state.refused + 1
                util.info(mod, "refused %s:%s (%s)", one.mod_id, one.key, tostring(reason))
            end
        end

        if transport then
            engines.note_failure(mod, reason)
            if engines.is_paused() then
                M.state.running = false
            end
        end
        return
    end

    if not item then
        -- Nothing to attribute this to. Said out loud instead of thrown: an error here lands in
        -- the middle of update() and takes the frame's pacing and dispatch with it.
        util.warn(mod, "internal: a failed request carried no item (%s)", tostring(req.kind or "?"))
        return
    end

    -- The offline engine has no provider to blame and no quota to respect. A string it
    -- cannot translate is a content problem - the same category as a service refusing
    -- one - so it is counted as refused, which deliberately does not pause anything. A
    -- model that is actually broken is caught in dispatch() (not ready -> finish), so
    -- this cannot spin forever.
    if req.kind == "local" then
        -- The offline engine has no provider to blame and no quota to respect, and what it does
        -- with a string it cannot translate is the same thing every other engine does now: count
        -- the refusal (in the store, so it survives the run), try again while the budget lasts,
        -- then park the key with the source text kept as a marker.
        --
        -- What is *not* done any more is translating the string again without the glossary
        -- masking: measured, that mostly traded a missing term for a wrong script variant and lost
        -- the official terminology, and a refusal is the honest outcome for a string this model
        -- cannot do.
        budget_refusal(mod, item, reason)
        return
    end

    -- A described service's HTTP failures are almost always configuration, and each one has
    -- a different fix (key, URL, quota), so they get their own wording - once per session.
    if is_described(req.provider) and core and custom then
        local key = custom.error_key(http_status)
        if key then
            note_custom_problem(mod, key, tostring(http_status))
        end
    end

    -- HTTP 456 is DeepL's "you used up the monthly character quota": waiting cannot help, and
    -- running the rest of the queue would only burn the refusal budget and park every key, so the
    -- run stops and the notice says the two things a player can do about it.
    if http_status == 456 then
        M.state.last_error = "the service's character quota is used up"
        util.warn(mod, "the service reports its character quota is used up (HTTP 456); stopping this run")
        q_unshift(item)
        M.state.running = false
        util.popup(mod, "quota_exhausted")
        return
    end

    -- 429: a short breather and a slower pace instead of a five-minute silence (see
    -- RATE_LIMIT_PAUSE). Only a 429 that repeats after the backoff has grown takes the long one.
    if http_status == 429 then
        local hard = note_rate_limit()
        local pause = hard and QUOTA_COOLDOWN or rate_limit_pause(mod)
        cooldown_until = elapsed + pause
        if not rate_limit_notified then
            rate_limit_notified = true
            util.popup(mod, "rate_limited_notice", pause)
        end
        -- One warning per streak, and every further 429 of the same streak at info level: a
        -- rate-limited run answers 429 again and again, and a wall of warnings is what a player
        -- reports as "an error again" (Nexus, 2026-10-07). The line names the service, says that the
        -- run continues, and - on the keyless tier, which is the one that gets throttled - says what
        -- actually fixes it.
        local advice = M.state.engine == "online_free"
            and "; a key (options) or the offline model avoids this"
            or ""
        local line = "service is rate limiting (HTTP 429, %s); pausing %d s, then one request "
            .. "every %.2f s (backoff x%d), and it continues on its own%s"
        if rate_limit_streak <= 1 or hard then
            util.warn(mod, line, tostring(req.provider), pause, min_interval(M.state.engine, M.state.provider), backoff,
                advice)
        else
            util.info(mod, line, tostring(req.provider), pause, min_interval(M.state.engine, M.state.provider), backoff,
                advice)
        end
        q_unshift(item) -- retried once the pause expires
        M.state.provider = nil
        return
    end

    -- A keyless provider's 403 is that host refusing this client/IP (Bing did exactly that while
    -- we identified as Edge without Edge's client-hint headers), not an API-key problem. Let the
    -- transport path demote this provider and try the next free one; stopping the whole keyless
    -- tier for five minutes with a "check your API key" notice helped nobody. Keyed and described
    -- services keep the wording below, where a 403 really is about the key or its permissions.
    if http_status == 403 and M.state.engine ~= "online_free" then
        cooldown_until = elapsed + QUOTA_COOLDOWN
        util.warn(mod, "the service refused the key (HTTP 403); pausing translation for %d s",
            QUOTA_COOLDOWN)
        util.popup(mod, "key_refused_notice", QUOTA_COOLDOWN)
        q_unshift(item)
        M.state.provider = nil
        return
    end

    if transport then
        if not quiet_provider then
            note_provider_transport_failure(mod, req.provider, reason)
        end
    else
        note_provider_success(req.provider)
    end

    -- advance to the next provider that this session has not given up on.
    --
    -- Only a transport failure is worth another provider: the connection failed, and another host may
    -- well answer. A refusal is different - the answer *arrived* and our own guards rejected it (the
    -- service dropped masked glossary terms, mangled the [n] markers, lost most of the text). Asking
    -- five providers the same question about the same string cannot change that; it only spends a
    -- request (and possibly a timeout) per provider while the run produces nothing. Reported from a
    -- real session: a batch whose reply dropped 22 terms made the run look stopped at 13 of 2320,
    -- because the item walked the whole tier and the free-service check could never get a turn.
    -- Advance to the next provider in two cases, and only these two.
    --
    -- A transport failure: the connection failed, and another host may well answer.
    --
    -- A lost placeholder: the service answered but did not copy a token back. Measured from the reply
    -- this code now logs - bing answered a five-placeholder Alfs tooltip with one index missing from
    -- "...3...4...5...", and dropped the "tab" token from keybind_reset_tab_tooltip on all three tries.
    -- That is engine-specific by nature, which is why the token refusal carries its own code, and
    -- another engine may well keep it.
    --
    -- Anything else - our own guards refusing the text, a shortened answer, changed markup, lost line
    -- breaks - would meet the same answer everywhere, and retrying it on four more hosts only spends
    -- the requests this tier is rate limited on.
    -- Plan A for a dropped placeholder: ask again with just those terms sent as plain text (see
    -- relax_mask). That is aimed at the measured shape - both bing and Google japanese dropped the
    -- "tab" token from "...the 'reset {tab} to default {settings}' keybind...", reading it as "reset
    -- (the settings) to default" - and it costs one extra request instead of a parked key.
    if code == "tokens" and not M.state.is_local and type(req.missing) == "table" and #req.missing > 0 then
        local relax = item.relax or {}
        local added = 0
        for _, index in ipairs(req.missing) do
            if not relax[index] then
                relax[index] = true
                added = added + 1
            end
        end
        item.relax = relax
        item.relax_tries = (item.relax_tries or 0) + 1
        if added > 0 and item.relax_tries <= RELAX_TRIES then
            util.info(mod, "%s:%s: retrying with %d term(s) as plain text (try %d of %d)",
                item.mod_id, item.key, added, item.relax_tries, RELAX_TRIES)
            q_unshift(item)
            return
        end
    end

    -- A lost placeholder is engine-specific, so another provider is worth one try - but only one, and a
    -- few in total: measured, one AutoMark string walked bing (1 token lost), yandex (empty answer) and
    -- two google hosts that time out on that network, so the HUD sat at 33 of 2563 while nothing came
    -- back. Three providers is enough to find one that keeps the tokens; after that the item is parked
    -- like any other refusal and the queue moves on.
    local tier_tries = (item.tier_tries or 0) + 1
    item.tier_tries = tier_tries
    local next_index = nil
    if worth_another_provider(transport, code) and tier_tries <= PROVIDER_TRIES_PER_ITEM then
        local index = item.provider_index or 1
        while item.providers[index + 1] do
            index = index + 1
            if not disabled_providers[item.providers[index]] then
                next_index = index
                break
            end
        end
    end

    if next_index then
        item.provider_index = next_index
        util.log(mod, "provider %s failed (%s); retrying with %s",
            req.provider, tostring(reason), item.providers[next_index])
        q_unshift(item)
        return
    end

    M.state.last_error = reason

    if worth_another_provider(transport, code) then
        -- The item ran out of providers: for the keyless tier that means the whole tier is
        -- unreachable right now, so wait it out rather than counting an engine failure that
        -- would pause the engine and end the run.
        if M.state.engine == "online_free" and retry_whole_tier(mod, item, tostring(reason)) then
            return
        end
        M.state.failed = M.state.failed + 1
        util.warn(mod, "could not translate %s:%s (%s)", item.mod_id, item.key, tostring(reason))
        engines.note_failure(mod, reason)
        if engines.is_paused() then
            M.state.running = false
        end
    else
        -- A refusal from a service (or any other engine): the answer arrived, and the guards said
        -- no. Same budget as the offline model - three tries, then the key is parked for this
        -- engine with its source text stored as the marker - instead of asking the same service
        -- for the same string on every launch.
        budget_refusal(mod, item, reason)
    end
end

-- Waits out an outage of the whole free tier and gives its providers another chance.
--
-- Returns true when the run should wait rather than end: the item goes back to the head of the
-- queue, the per-provider verdicts are cleared (they were made *during* the outage, which is
-- exactly what the retry is testing), and the usual cooldown clock holds dispatch off - the HUD
-- counts it down. After TIER_RETRY_LIMIT waits it returns false and the caller stops the run the
-- way it always did, so an offline machine gets three 5-minute chances and then a clear message
-- instead of an endless loop.
retry_whole_tier = function(mod, item, reason)
    if tier_retries >= TIER_RETRY_LIMIT then
        return false
    end
    tier_retries = tier_retries + 1

    -- Cleared in place: M.provider_health() hands these tables out.
    for name in pairs(disabled_providers) do
        disabled_providers[name] = nil
    end
    for name in pairs(provider_failures) do
        provider_failures[name] = nil
    end

    cooldown_until = elapsed + TIER_RETRY_COOLDOWN
    M.state.provider = nil
    -- The item starts over at the top as well: the verdicts this position was based on have just
    -- been cleared, so keeping a position past them would hide providers that are re-armed now.
    item.provider_index = 1
    q_unshift(item)

    util.popup(mod, "free_tier_retry", math.floor(TIER_RETRY_COOLDOWN / 60), tier_retries, TIER_RETRY_LIMIT)
    util.warn(mod, "every free endpoint failed (%s); waiting %d s and trying the whole tier again (attempt %d of %d)",
        tostring(reason), TIER_RETRY_COOLDOWN, tier_retries, TIER_RETRY_LIMIT)
    return true
end

-- Exposed for tools/smoke_online.lua: the wait, its bound, and that it re-arms the providers.
M.retry_whole_tier_for_tests = function(mod, item, reason)
    return retry_whole_tier(mod, item, reason)
end
M.tier_retry_for_tests = function()
    return tier_retries, TIER_RETRY_LIMIT, TIER_RETRY_COOLDOWN
end
M.note_provider_success_for_tests = note_provider_success
-- A failed *batch* is the case that crashed inside update() (see fail_item): the planner pops
-- several items into one request, and the failure path was written for one item only.
M.fail_item_for_tests = fail_item

-- Puts items back at the head of the queue, marked so that take_batch() leaves them
-- alone. Used when a batch answer cannot be attributed to individual items: the same
-- items must not be grouped again, or the retry would fail the same way forever.
local function requeue_no_batch(items)
    for i = #items, 1, -1 do
        local one = items[i]
        one.no_batch = true
        q_unshift(one)
    end
end

-- Why a part of a batch answer cannot be used as it stands, or nil when it can.
--
-- Two reasons, both measured against the real model:
--   * the placeholders are gone, so the part cannot be restored safely;
--   * the model handed the label back unchanged. Inside a numbered list that is how it
--     says "nothing to translate here", and it is not to be trusted: the very same
--     strings, translated on their own, came back as "退出" for "EXIT" and "購買" for
--     "BUY", while the batch left both in English. A batch is only allowed to be
--     *better* than a solo request, never worse, so an unchanged part is refused here
--     and the item is retried on its own.
local function batch_part_refusal(item, masked, part, tokens)
    local restored, missing = glossary.unmask(part, tokens, masked)
    if missing and missing > 0 then
        return string.format("%d masked placeholder(s) were dropped", missing)
    end
    if restored == masked then
        return "the batch left it unchanged"
    end
    local safe, why = M.text_is_safe(item.en, restored, M.state.lang)
    if not safe then
        return why
    end
    return nil
end

-- Exposed for tools/smoke_online.lua: this is a rule, not plumbing, and it is the rule
-- that decides whether a batch is allowed to replace a solo answer.
M.batch_part_refusal_for_tests = batch_part_refusal

-- Stores the answer to a batched local request.
--
-- Each part is restored and checked on its own, exactly like a solo answer, and the
-- parts that come back clean are stored. A part that does not is retried on its own -
-- never dropped - because a batch that half-failed is still a batch whose answer
-- covers several strings, and guessing which text belongs to which key is the one
-- failure this module must not make. The retried item carries no_batch, so a second
-- failure ends in the usual refusal instead of an endless regroup.
local function handle_local_batch(mod, req, raw)
    local parts = split_batch(raw, #req.items)

    if not parts then
        util.info(mod, "the offline model did not keep the batch markers; %d item(s) go through one at a time",
            #req.items)
        requeue_no_batch(req.items)
        return
    end

    local stored, retry = 0, {}
    for i, item in ipairs(req.items) do
        local why = batch_part_refusal(item, req.parts[i], parts[i], req.tokens[i])

        if not why then
            -- accept_translation() repeats the same checks and stores; it cannot fail
            -- here, but a false answer is still treated as a reason to retry rather
            -- than to drop the item.
            local ok, failed = accept_translation(mod, {
                kind = "local",
                item = item,
                masked = req.parts[i],
                tokens = req.tokens[i],
            }, parts[i], M.state.engine)
            if ok then
                stored = stored + 1
            else
                why = failed
            end
        end

        if why then
            retry[#retry + 1] = item
            util.log(mod, "%s:%s came back unusable from a batch (%s); retrying it on its own",
                item.mod_id, item.key, tostring(why))
        end
    end

    if stored > 0 then
        note_success(mod, req)
    end
    if #retry > 0 then
        requeue_no_batch(retry)
    end
end

-- Stores the answer to a batched *online* request.
--
-- The same rules as the local batch, one transport over: the parts are split on the markers
-- the service copied back, each part is restored and checked on its own, and a part that
-- cannot be trusted is retried on its own (never guessed at, never dropped). A reply whose
-- markers are gone sends the whole batch through singly, because there is no way to tell which
-- text belongs to which key - and that is the one failure this module must not make.
handle_online_batch = function(mod, req, body)
    local ffi = Mods.lua.ffi

    -- A provider with a multi-text form answers with one translation per input, so the parts are
    -- read by position and no marker has to survive the round trip. A reply that is missing one
    -- of them falls through to the marker path below, which then reports it as unusable and
    -- sends the batch through singly - the same outcome as a lost marker.
    local parts
    if req.native then
        parts = {}
        for i = 1, #req.items do
            local n = core.at_online_parse_at(req.provider, body, i - 1, out_buf, SMALL_CAP)
            if n == 0 then
                util.warn(mod, "the reply from %s is missing answer %d of %d (%s); %d item(s) go through one at a time",
                    tostring(req.provider), i, #req.items, tostring(cstr(core.at_online_error())), #req.items)
                parts = nil
                break
            end
            parts[i] = from_wire(ffi.string(out_buf, n), req.tokens)
        end
    end

    if not parts then
        if req.native then
            requeue_no_batch(req.items)
            return
        end

        local parse_error
        local n = read_response(req, body, function(_, message) parse_error = message end)
        if n == 0 then
            util.warn(mod, "a batch reply from %s could not be read (%s); %d item(s) go through one at a time",
                tostring(req.provider), tostring(parse_error), #req.items)
            requeue_no_batch(req.items)
            return
        end

        parts = split_batch(from_wire(ffi.string(out_buf, n), req.tokens), #req.items)
        if not parts then
            util.info(mod, "%s did not keep the batch markers; %d item(s) go through one at a time",
                tostring(req.provider), #req.items)
            requeue_no_batch(req.items)
            return
        end
    end

    local stored, retry = 0, {}
    for i, item in ipairs(req.items) do
        local why = batch_part_refusal(item, req.parts[i], parts[i], req.tokens[i])

        if not why then
            local ok, failed = accept_translation(mod, {
                kind = "online",
                item = item,
                masked = req.parts[i],
                tokens = req.tokens[i],
                provider = req.provider,
            }, parts[i], req.provider)
            if ok then
                stored = stored + 1
            else
                why = failed
            end
        end

        if why then
            retry[#retry + 1] = item
            util.log(mod, "%s:%s came back unusable from a batch (%s); retrying it on its own",
                item.mod_id, item.key, tostring(why))
        end
    end

    if stored > 0 then
        note_success(mod, req)
    end
    if #retry > 0 then
        requeue_no_batch(retry)
    end
end

-- The loaded native library, for modules that need the same DLL (the model downloader).
function M.core()
    return core
end

-- The offline engine has three inflight shapes: "local" for one string, "local_batch"
-- for several, "local_line" for one line of a multi-line string. All three are collected
-- from the core's single result slot.
local function is_local_request(kind)
    return kind == "local" or kind == "local_batch" or kind == "local_line"
end


-- Whether this batch travels in the provider's own multi-text form rather than as one text with
-- [n] markers. One string is never a batch, and a provider without that form (the free hosts, a
-- custom endpoint) always uses markers.
local function native_batch_for_impl(provider, count)
    return count > 1 and core ~= nil
        and core.at_online_supports_multi_text(provider) == 1
end

native_batch_for = native_batch_for_impl

M.native_batch_for_tests = native_batch_for

-- Turns a batch of items into the text one request carries, plus the per-item masked text
-- and token lists (one entry per item, so each part restores on its own).
--
-- Masking is per item, not per batch: an item's placeholder numbers refer to its own token
-- list, which is what lets a part be restored and checked without knowing anything about its
-- neighbours. The markers are the only thing added, and the service only has to copy them.
--
-- Extracted (and exposed below) because this is the rule that decides what a batched request
-- says: the rest of the path is transport, and the smoke test can only check what it can call.
local function join_batch_impl(items, provider)
    -- Set here rather than trusting the caller's order: this is where the markers are laid down, and a path
    -- that reached it before the dispatch had set the variant sent the internal ⟦n⟧ form instead. A
    -- self-hosted LibreTranslate drops those outright, so an item carrying rich-text markup came back with
    -- no tags at all and the guard refused it - "the rich-text tags differ (... translation none)" in the
    -- log, with the tags intact in every isolated test of this path. The provider is an argument here.
    current_wire = wire_for(provider)
    local parts, tokens, lines = {}, {}, {}
    for i, one in ipairs(items) do
        local masked, item_tokens = glossary.mask(one.en, M.state.lang, not MARKUP_SAFE[provider])
        masked, item_tokens = mask_breaks(masked, item_tokens)
        masked, item_tokens = relax_mask(masked, item_tokens, one.relax)
        parts[i], tokens[i] = masked, item_tokens
        lines[i] = string.format("[%d] %s", i, masked)
    end
    local text = #items > 1 and table.concat(lines, " ") or parts[1]
    -- The wire form (circled digits, see glossary.to_wire) is what a service sees. `parts` stays in
    -- the internal form: it is what the occurrence check compares the answer against, and every
    -- guard, store check and test works on that one shape.
    return to_wire(text, tokens), parts, tokens
end

join_batch = join_batch_impl

M.join_batch_for_tests = function(items, provider)
    return join_batch(items, provider)
end

-- Sends the next line of a multi-line item, or stores the item once every line is in.
-- The state lives on the item (item.line), so an item can go back into the queue between
-- two lines without losing what was already translated.
function dispatch_lines(mod, item)
    local state = item.line
    if not state then
        local masked, tokens = glossary.mask(item.en, M.state.lang, true)
        masked = to_wire(masked, tokens)
        local segments, separators = split_lines(masked)
        state = {
            masked = masked,
            tokens = tokens,
            segments = segments,
            separators = separators,
            done = {},
            index = 1,
        }
        item.line = state
    end

    local index, segment = next_line_segment(state, M.state.lang)
    if not index then
        -- Every line is translated (or did not need translating). The answer goes through
        -- the same accept path as a single-line one, so the format-specifier, placeholder
        -- and truncation guards see the whole string.
        local req = {
            kind = "local",
            item = item,
            masked = state.masked,
            tokens = state.tokens,
            src = M.state.engine,
        }
        local ok, why, transport, code = accept_translation(mod, req, assemble_lines(state), req.src)
        if ok then
            note_success(mod, req)
        else
            fail_item(mod, req, why, 0, transport, code)
        end
        return true
    end

    local accepted = core.at_submit(segment, M.state.lang)
    if accepted == 0 then
        -- The core is still busy with the previous line; try again next frame. The item
        -- keeps its state, so nothing already translated is lost.
        q_unshift(item)
        return false
    end
    if accepted < 0 then
        local why = cstr(core.at_model_error()) or "the offline engine refused the text"
        fail_item(mod, { kind = "local", item = item }, why, 0, false, "core")
        return true
    end

    inflight = { kind = "local_line", item = item, index = index }
    next_slot = elapsed
    return true
end

-- ---------------------------------------------------------------------------
-- Per-frame driver
-- ---------------------------------------------------------------------------
-- "Test proxy": a tiny GET through whatever route the proxy options currently select.
-- Success is an HTTP 2xx (the endpoint answers 204); a transport error or a non-2xx answer is
-- reported with the provider-less reason, not through the translation queue's failure bookkeeping.
function M.finish_proxy_probe(mod, req, result, http_code, win)
    local ok_http = result == 0 and http_code >= 200 and http_code < 300
    local reason
    if result ~= 0 then
        local text = win ~= 0 and cstr(core.at_win_error_text(win)) or nil
        reason = string.format("network error %d (%s)", result, text or "no detail")
    elseif not ok_http then
        reason = string.format("HTTP %d", http_code)
    end
    local route = tostring(req.route or "")
    local shown = route:match("^(.-) %(") or route
    if ok_http then
        if req.direct then
            util.info(mod, "proxy test: direct connection works (HTTP %d)", http_code)
            util.popup(mod, "proxy_test_ok_direct", http_code)
        else
            util.info(mod, "proxy test: proxy connection works via %s (HTTP %d)", shown, http_code)
            util.popup(mod, "proxy_test_ok_proxy", shown, http_code)
        end
    else
        local hint = cstr(core.at_proxy_hint()) or ""
        if hint ~= "" then
            reason = reason .. " - " .. hint
        end
        if req.direct then
            util.warn(mod, "proxy test: direct connection failed: %s", reason)
            util.popup(mod, "proxy_test_failed_direct", reason)
        else
            util.warn(mod, "proxy test: proxy connection failed via %s: %s", shown, reason)
            util.popup(mod, "proxy_test_failed_proxy", shown, reason)
        end
    end
end

function M.start_proxy_probe(mod)
    M.sync_proxy(mod)
    local route = tostring(cstr(core.at_proxy_in_use()) or "")
    local job = core.at_http_get("https://cp.cloudflare.com", "/generate_204")
    if job <= 0 then
        util.popup(mod, "custom_test_failed", tostring(cstr(core.at_error()) or "could not start the request"))
        return false
    end
    inflight = {
        kind = "proxy_probe",
        job = job,
        provider = "cloudflare_204",
        route = route,
        direct = (route:sub(1, 5) == "none "),
    }
    util.info(mod, "proxy test: queued GET https://cp.cloudflare.com/generate_204 via %s", route)
    return true
end

-- Called from the options button. If a request is already in flight, remember the press and
-- run it in the next gap instead of refusing (the same contract as the online-engine test).
function M.test_proxy(mod)
    if not core then
        local _, why = M.load_core(mod)
        if not core then
            util.popup(mod, "custom_test_failed", tostring(why))
            return false
        end
    end
    if not ensure_buffers() then
        util.popup(mod, "custom_test_failed", "could not allocate request buffers")
        return false
    end
    if inflight or (tier_probe and tier_probe.pending_count > 0) then
        M.pending_proxy_test = { mod = mod }
        util.info(mod, "a request is in flight; the proxy test runs when it finishes")
        return true
    end
    return M.start_proxy_probe(mod)
end

function M.update(mod, dt)
    elapsed = elapsed + (dt or 0)

    -- Before the core check, and that placement is the whole point: the core is loaded lazily, on the first
    -- translation or test, so a player who only picks a preset and restarts never gets past that early
    -- return - which is exactly how this was reported, twice, with the settings file showing
    -- custom_preset = "azure_v3" beside DeepL's URL. Nothing here needs the core.
    if custom and custom.watch_preset then
        local ok, err = pcall(custom.watch_preset, mod)
        if not ok then
            -- Not a warning: a diagnostic must not become a notification (see util.warn's history).
            util.info(mod, "the preset watcher failed: %s", tostring(err))
        end
    end

    if not core then
        M.state.running = false
        return
    end

    local ffi = Mods.lua.ffi

    -- The startup check of the keyless tier must never outlive its budget, whatever else this frame
    -- decides to skip. It holds the queue, so a check that is not driven - because a pacing wait or a
    -- rate-limit cooldown (up to 300 s) returned first, or because the run was stopped - would hold
    -- the run for exactly as long as that wait lasts. Reported from a real session: switching the
    -- target language left the run waiting instead of translating.
    if tier_probe and elapsed > tier_probe.deadline then
        util.info(mod, "the free service check ran out of time; whatever is left is tried as the run goes")
        tier_probe_finish(mod)
    end

    -- 1. collect a finished response
    --
    -- This runs whether or not a translation run is in progress, because the test button's
    -- request is not part of a run: M.probe() stops the run before sending it. Gating the
    -- collection on M.state.running stranded that reply - the request went out, nothing ever
    -- read it, and every later press was answered "a request is already in flight". Measured
    -- in the game log: the first press logged its request and no reply ever followed.
    --
    -- A local (offline model) request is different: the model's slot belongs to a run, so a
    -- stopped run has no answer to collect and no item to give it to.
    if inflight and is_local_request(inflight.kind) and not M.state.running then
        inflight = nil
    end

    if inflight and is_local_request(inflight.kind) then
        local n = core.at_poll(out_buf, SMALL_CAP)

        if n == 0 then
            -- still working; one request at a time
            return
        end

        local req = inflight

        -- The reply is read with the same wire form the request went out in.

        current_wire = wire_for(req.provider)
        inflight = nil

        if n < 0 then
            local why = cstr(core.at_model_error()) or "the offline model failed"
            local reason = "offline model: " .. tostring(why)
            if req.kind == "local_batch" then
                -- The failure belongs to the combined request (a result that does not
                -- fit the buffer, say), not to the individual strings, so they are asked
                -- again one at a time instead of being written off as refused.
                M.state.last_error = reason
                util.warn(mod, "the offline model failed on a batch of %d (%s); retrying them one at a time",
                    #req.items, tostring(why))
                requeue_no_batch(req.items)
            else
                fail_item(mod, req, reason, 0, false, req.code)
            end
        elseif req.kind == "local_batch" then
            handle_local_batch(mod, req, from_wire(ffi.string(out_buf, n), req.tokens))
        elseif req.kind == "local_line" then
            -- One line of a multi-line string: keep it and go back into the queue for
            -- the next one. The item is only stored once every line is in (dispatch_lines).
            req.item.line.done[req.index] = from_wire(ffi.string(out_buf, n), req.tokens)
            req.item.line.index = req.index + 1
            q_unshift(req.item)
        else
            local ok, why, transport, code = accept_translation(mod, req,
                from_wire(ffi.string(out_buf, n), req.tokens), req.src or M.state.engine)
            if ok then
                note_success(mod, req)
            else
                fail_item(mod, req, why, 0, transport, code)
            end
        end
    end

    if inflight and inflight.kind == "bootstrap" then
        -- The session page for an endpoint that needs one. Fetching it is a request like any
        -- other, so it is polled here rather than blocking the frame; a page that does not
        -- arrive, or does not carry a session, counts against the provider (three of those and
        -- it is skipped for the session, exactly like an unreachable host).
        local rc = core.at_http_poll(id_buf, result_buf, code_buf, body_buf, BODY_CAP, len_buf, win_buf)

        if rc == 0 then
            return
        end

        -- Same rule as the translation branch below: the answer has to belong to the request we
        -- are waiting for. A page fetched by a run that was stopped or replaced can still be
        -- finishing, and reading it here would both invent a session out of whatever it is and
        -- eat the turn of the page actually on its way.
        if rc == 1 and id_buf[0] ~= inflight.job then
            util.info(mod, "discarding stale response %d (waiting for %d)", id_buf[0], inflight.job)
            return
        end

        local req = inflight

        -- The reply is read with the same wire form the request went out in.

        current_wire = wire_for(req.provider)
        inflight = nil

        if rc ~= 1 or result_buf[0] ~= 0 then
            local why = cstr(core.at_error()) or "the session page could not be fetched"
            util.warn(mod, "%s: %s", tostring(req.provider), tostring(why))
            note_provider_transport_failure(mod, req.provider, why)
        elseif code_buf[0] < 200 or code_buf[0] >= 300 then
            util.warn(mod, "%s: the session page answered HTTP %d", tostring(req.provider), code_buf[0])
            note_provider_transport_failure(mod, req.provider,
                string.format("HTTP %d for the session page", code_buf[0]))
        elseif core.at_online_bootstrap_parse(body_buf) == 1 then
            util.log(mod, "%s: session ready", tostring(req.provider))
            next_slot = elapsed
        else
            local why = cstr(core.at_online_error()) or "the session page carried no session"
            util.warn(mod, "%s: %s", tostring(req.provider), tostring(why))
            note_provider_transport_failure(mod, req.provider, why)
        end
        return
    end

    if inflight then
        local rc = core.at_http_poll(id_buf, result_buf, code_buf, body_buf, BODY_CAP, len_buf, win_buf)

        if rc == 1 then
            local got_id = id_buf[0]

            -- The answer must belong to the request we are waiting for. A response
            -- from a queue we already discarded would otherwise be attributed to the
            -- item in hand, and every later translation would be off by one.
            if got_id ~= inflight.job then
                util.info(mod, "discarding stale response %d (waiting for %d)", got_id, inflight.job)
                return
            end

            local req = inflight

            -- The reply is read with the same wire form the request went out in.

            current_wire = wire_for(req.provider)
            inflight = nil
            local result = result_buf[0]   -- 0 = completed, <0 = transport failure
            local http_code = code_buf[0]  -- only meaningful when result == 0

            if req.kind == "proxy_probe" then
                M.finish_proxy_probe(mod, req, result, http_code, win_buf[0])
                return
            end

            if req.kind == "probe" then
                -- The test button: show what came back and stop. Nothing is stored, and the
                -- reply is shown as it is, so a wrong response path is obvious.
                local len = len_buf[0]
                local body = len > 0 and ffi.string(body_buf, len) or ""
                util.info(mod, "test reply (%d bytes) from %s: %s", #body, tostring(req.describe), body)
                if result ~= 0 then
                    util.popup(mod, "custom_test_failed_provider", tostring(req.provider), tostring(result))
                elseif http_code < 200 or http_code >= 300 then
                    local key = custom and custom.error_key(http_code)
                    -- The service's own sentence, when it wrote one: DeepL answers a bad
                    -- parameter with "Value for 'source_lang' not supported", and a self-hosted
                    -- LibreTranslate without that language's model answers "ja is not supported" - which is
                    -- the whole diagnosis. Naming the provider matters just as much as the sentence: the
                    -- user saw "HTTP 400: ja is not supported" and reasonably read it as the mod being
                    -- broken, when it was their instance missing a model.
                    local said = custom and custom.error_message(core, body, out_buf,
                                                                  SMALL_CAP, ffi.string)
                    local reason
                    if said and not key then
                        reason = string.format("HTTP %d: %s", http_code, said)
                    elseif key then
                        reason = mod:localize(key, tostring(http_code))
                    else
                        reason = string.format("HTTP %d", http_code)
                    end
                    util.popup(mod, "custom_test_failed_provider", tostring(req.provider), reason)
                else
                    local why
                    local n = read_response(req, body, function(_, message) why = message end)
                    -- <= 0, not == 0: a negative answer is a failed parse, and using it as a length is
                    -- what crashed this path ("string length overflow") instead of saying why.
                    if not n or n <= 0 then
                        util.popup(mod, "custom_unreadable", tostring(why))
                    else
                        -- The reply is whatever the endpoint did with the *masked* text, so the
                        -- glossary terms have to be put back before the player reads it:
                        -- otherwise the chat shows the placeholders, which look like garbage.
                        local answer = from_wire(ffi.string(out_buf, n), req.tokens)
                        if req.tokens and #req.tokens > 0 then
                            local restored, missing = glossary.unmask(answer, req.tokens, req.masked)
                            answer = restored
                            if missing and missing > 0 then
                                answer = mod:localize("custom_test_placeholder_lost", answer, missing)
                            end
                        end
                        -- Who answered goes into the message itself, not only into a follow-up: the
                        -- button sits under the service dropdown, so a bare "Reload Speed -> 装填速度"
                        -- reads as "the service I picked works" even when a free provider answered. The
                        -- user reported exactly that, with DeepL selected and no key entered.
                        --
                        -- req.provider, not the local `provider`: that name does not exist in this
                        -- function, so the first version of this passed nil and did nothing at all.
                        -- Who answered goes into the message itself, and so does the reason when it was
                        -- not the service the player picked: the button sits under the service dropdown, so
                        -- a bare "Reload Speed -> 装填速度" reads as "the service I picked works" even when
                        -- a free provider answered. The user reported exactly that with DeepL selected and
                        -- no key entered, and then asked for the reason in the same popup rather than in a
                        -- second one.
                        local answered = tostring(req.provider or "?")
                        local selected = tostring(engines.api_provider(mod) or "")
                        if answered == "" or answered == selected then
                            util.popup(mod, "custom_test_ok", req.item.en, answer, answered)
                        else
                            local reason
                            if mod:get("engine") == "online_free" then
                                -- A deliberate choice of the free tier: nothing is wrong with the API.
                                reason = mod:localize("custom_test_reason_free_engine")
                            elseif mod:get("online_api_key") == nil or mod:get("online_api_key") == "" then
                                reason = mod:localize("custom_test_reason_no_key")
                            else
                                reason = mod:localize("custom_test_reason_not_configured")
                            end
                            util.popup(mod, "custom_test_ok_other", req.item.en, answer, answered, reason)
                        end
                    end
                end
                return
            end

            if result == 0 and http_code >= 200 and http_code < 300 then
                local len = len_buf[0]
                local body = len > 0 and ffi.string(body_buf, len) or ""
                -- The fourth value is the refusal code ("tokens", "lines", "unsafe", ...). Dropping it
                -- here was a real bug: fail_item() decides whether a lost placeholder is worth another
                -- provider, and whether to retry with that term sent as plain text, from exactly that
                -- code - so on this path both sat dead and the same provider repeated the same mistake.
                local ok, why, transport, code = handle_response(mod, req, body)
                if ok then
                    note_success(mod, req)
                else
                    fail_item(mod, req, why, 0, transport, code)
                end
            elseif result == 0 then
                -- completed, but the service answered with an error status
                local reason = string.format("HTTP %d", http_code)
                -- A custom endpoint usually says *why* in the reply, and that sentence is the
                -- only thing that distinguishes a wrong language code from a wrong key from a
                -- wrong URL. Reported once per session, like the other configuration
                -- problems: the failure itself is per item and would repeat verbatim.
                if is_described(req.provider) and custom and not custom.error_key(http_code) then
                    local len = len_buf[0]
                    local said = len > 0
                        and custom.error_message(core, ffi.string(body_buf, len), out_buf,
                                                 SMALL_CAP, ffi.string)
                    if said then
                        reason = string.format("HTTP %d: %s", http_code, said)
                        note_custom_problem(mod, "custom_http_error", reason)
                    end
                end
                fail_item(mod, req, reason, http_code, true)
            else
                local win = win_buf[0]
                local text = win ~= 0 and cstr(core.at_win_error_text(win)) or nil
                local reason = string.format("network error %d (%s)", result, text or "no detail")
                -- This is the moment the proxy note is actually worth showing.
                if win == 12029 or win == 12007 or win == 12185 then
                    -- Re-read rather than reuse the copy taken at run start: the proxy
                    -- option may have changed while the run was already going.
                    M.proxy_hint = cstr(core.at_proxy_hint()) or ""
                    if M.proxy_hint ~= "" then
                        reason = reason .. " - " .. M.proxy_hint
                    end
                end
                fail_item(mod, req, reason, 0, true)
            end
        elseif rc < 0 then
            local req = inflight
            -- The reply is read with the same wire form the request went out in.
            current_wire = wire_for(req.provider)
            inflight = nil
            if req.kind == "proxy_probe" then
                M.finish_proxy_probe(mod, req, -1, 0, 0)
                return
            end
            fail_item(mod, req, "native core poll failed", 0, true)
        else
            -- still waiting; one request in flight at a time
            return
        end
    end

    -- 1b. The parallel startup check has its own job ids. While any are pending no
    -- translation request is in flight (dispatch is gated below), so the result slot is
    -- free; one finished probe is attributed per frame. When the last one is in, the run
    -- continues with the order it just learned.
    if not inflight and tier_probe and tier_probe.pending_count > 0 then
        M.tier_probe_poll(mod)
        if tier_probe and tier_probe.pending_count > 0 then
            return
        end
    end

    -- Everything below drives a *run* (pacing, queue, dispatch); a probe stops here, having
    -- shown its reply above. This gate used to sit at the top of the function, where it also
    -- skipped the collection of a probe's reply.
    if not M.state.running then
        if M.pending_proxy_test and not inflight then
            local req = M.pending_proxy_test
            M.pending_proxy_test = nil
            M.start_proxy_probe(req.mod)
            return
        end
        if pending_test and not inflight then
            local req = pending_test
            pending_test = nil
            M.send_probe(req.mod, req.lang)
            return
        end
        return
    end

    -- 2. pacing and cooldown
    if elapsed < next_slot then
        return
    end
    if cooldown_until > 0 and elapsed < cooldown_until then
        return
    end
    cooldown_until = 0

    -- 3. nothing left to do
    if q_count() <= 0 then
        finish(mod, "finished")
        return
    end

    -- 4. a test the button deferred: this is the gap it was waiting for
    if M.pending_proxy_test then
        local req = M.pending_proxy_test
        M.pending_proxy_test = nil
        M.start_proxy_probe(req.mod)
        return
    end
    if pending_test then
        local req = pending_test
        pending_test = nil
        -- No M.stop(): the run keeps its counters and picks up where it was when the test's reply is in.
        M.send_probe(req.mod, req.lang)
        return
    end

    -- 5. Start the parallel startup check before the first real request when there is
    -- pending work (begin_tier_probe is only called from M.start when queued > 0). While
    -- pending, block 1b holds the queue; once finished, tier_probe_finish puts the fastest
    -- preferred responder at the front of the shared provider list before dispatch runs.
    if tier_probe and not tier_probe.started and inflight == nil then
        if tier_probe_step(mod) then
            return
        end
    end

    -- 6. start the next request
    dispatch(mod)

    -- 7. put what is done on disk while the run goes (see FLUSH_EVERY_ITEMS): a run that stops must not
    -- lose the translations it already has.
    if dirty_count > 0 and
        (M.state.done - flushed_done >= FLUSH_EVERY_ITEMS or elapsed >= next_flush) then
        local written = M.flush(mod)
        flushed_done = M.state.done
        next_flush = elapsed + FLUSH_EVERY_SECONDS
        if written > 0 then
            util.info(mod, "%d translation file(s) written so far", written)
        end
    end
end

-- The "Test the online engine" button.
--
-- One sample string through whatever service is configured, with the request, the status
-- and the reply in the chat. A custom endpoint is eight fields and every mistake in them
-- looks the same from the outside ("translation failed"), so this is what makes it
-- configurable at all. It uses the same single inflight slot as a translation - one
-- request at a time is what keeps the answers paired with their strings - so a run in
-- progress is stopped first.
-- The request half of the test button, without touching the queue.
--
-- Split out so a test asked for in the middle of a run can slip one request in between the run's own
-- requests: stopping and restarting the run (the first version of this fix) worked, but the restart is a
-- new run, so the progress counters went back to zero and the player watched the count they had already
-- seen start over.
local function probe_body(mod, lang)
    -- Which provider the button tests is the engine's business, not the API setting's: with
    -- "Online (free)" selected (or 'auto' falling back to it because there is no key and no
    -- model), testing DeepL would ask for a key the player does not have and miss the point of
    -- the button. The free tier has up to three providers, and the first is the one a run
    -- would try first.
    local engine = engines.resolve(mod, lang)
    local provider = engines.api_provider(mod)
    if engine == "online_free" then
        provider = engines.providers_for("online_free", lang)[1] or provider
    end

    -- But a player who typed a custom endpoint means to test *that*. With no key the engine resolves to the
    -- free tier, so the button tested Bing instead and answered a question nobody asked - reported as "I
    -- filled the template and the test failed", with a popup about Bing's session token and a perfectly good
    -- Azure configuration sitting in the settings.
    if provider ~= "custom" and custom then
        local wanted = mod:get("api_provider")
        local url = mod:get("custom_url")
        if wanted == "custom" and type(url) == "string" and url ~= "" then
            provider = "custom"
            util.info(mod, "the test button follows the custom endpoint the player filled in, not the engine")
        end
    end
    local sample = "Reload Speed"
    -- The same masking rule the run uses for this provider (a service that passes the game's
    -- rich-text markup through gets it unmasked; a custom endpoint is assumed not to).
    local masked, tokens = glossary.mask(sample, lang, not (MARKUP_SAFE[provider] == true))
    -- A sample the glossary covers entirely masks down to a bare placeholder, and a request
    -- carrying nothing but "⟦0⟧" proves nothing: the endpoint echoes the placeholder back and
    -- the test shows the player "⟦0⟧", which reads as mojibake (the font has no glyph for it).
    -- The game log recorded exactly that - a 69-byte reply whose whole translation was ⟦0⟧.
    -- A real run never sends such a string either: it answers from the token table (see
    -- is_fully_protected), so the test sends the plain sample and has nothing to unmask.
    if is_fully_protected(sample, masked, tokens) then
        masked, tokens = sample, {}
    end
    -- The same wire form a real request uses, so the test shows what a run would actually send.
    masked = to_wire(masked, tokens)
    local probe_item = { mod_id = "test", key = "test", en = sample, hash = "" }
    current_wire = wire_for(provider)
    local job, describe, response_path

    if is_described(provider) then
        if not custom then
            util.popup(mod, "custom_test_no_module")
            return false
        end
        local spec = custom.spec(mod)
        -- LibreTranslate may be keyless on purpose (a self-hosted instance), ModernMT never is, and an
        -- empty key would go out as an empty header and come back 401.
        if provider == "modernmt" and (type(spec.key) ~= "string" or spec.key == "") then
            util.popup(mod, "api_key_missing")
            return false
        end
        local problem = custom.problem(spec)
        if problem then
            if problem == "custom_url_invalid" then
                util.popup(mod, problem, tostring(spec.url))
            else
                util.popup(mod, problem)
            end
            return false
        end

        local host, path = custom.split_url(spec.url)
        local values = custom.values(spec, masked, "en", lang)
        if spec.method == "get" then
            path = custom.append_query(path, custom.query_for(spec, values))
            job = core.at_http_get(host, path)
        else
            job = core.at_http_post(host, path, spec.content_type, custom.build_headers(spec, values),
                                    custom.build(spec, values))
        end
        describe = custom.describe(spec)
        response_path = spec.path
        util.info(mod, "testing the custom endpoint: %s, response path '%s', sample '%s'",
            describe, tostring(spec.path), sample)
    else
        -- The run path establishes the session before it builds a request (see ensure_session); the button
        -- skipped it, so testing the free tier answered "bing needs a session token before the first
        -- request" and the player was told the endpoint was broken when it was the test that was.
        if core.at_online_bootstrap_needed(provider) == 1 and not ensure_session(mod, provider) then
            util.popup(mod, "custom_test_session")
            return false
        end

        local api_key = nil
        if provider_needs_key(provider) then
            api_key = mod:get("online_api_key")
            if type(api_key) ~= "string" or api_key == "" then
                util.popup(mod, "api_key_missing")
                return false
            end
        end
        hand_over_provider_options(mod, provider)
    if core.at_online_host(provider, api_key, host_buf, 512) == 0
            or core.at_online_path(provider, api_key, "en", lang, masked, path_buf, PATH_CAP) == 0 then
            util.popup(mod, "custom_test_failed", tostring(cstr(core.at_online_error())))
            return false
        end
        if core.at_online_uses_post(provider) == 1 then
            if core.at_online_body(provider, "en", lang, masked, body_buf, BODY_CAP) == 0
                or core.at_online_headers(provider, api_key, headers_buf, 1024) == 0 then
                util.popup(mod, "custom_test_failed", tostring(cstr(core.at_online_error())))
                return false
            end
            job = core.at_http_post(host_buf, path_buf, core.at_online_content_type(provider),
                                    headers_buf, body_buf)
        else
            if core.at_online_headers(provider, api_key, headers_buf, 1024) == 0 then
                util.popup(mod, "custom_test_failed", tostring(cstr(core.at_online_error())))
                return false
            end
            job = core.at_http_get_ex(host_buf, path_buf, headers_buf)
        end
        describe = provider
        util.info(mod, "testing the online engine: %s, sample '%s'", tostring(provider), sample)
    end

    if job <= 0 then
        util.popup(mod, "custom_test_failed", tostring(cstr(core.at_error())))
        return false
    end

    inflight = {
        kind = "probe",
        item = probe_item,
        provider = provider,
        job = job,
        masked = masked,
        tokens = tokens,
        response_path = response_path,
        describe = describe,
    }
    return true
end

M.send_probe = probe_body

function M.probe(mod, lang)
    lang = lang or M.state.lang or "en"
    if not core then
        local _, why = M.load_core(mod)
        if not core then
            util.popup(mod, "custom_test_failed", tostring(why))
            return false
        end
    end
    if inflight or (tier_probe and tier_probe.pending_count > 0) then
        util.popup(mod, "custom_test_busy")
        return false
    end

    M.stop(mod)
    return probe_body(mod, lang)
end

-- Progress snapshot for the HUD and for the options buttons.
function M.status()
    local disabled = {}
    for name, reason in pairs(disabled_providers) do
        disabled[#disabled + 1] = name .. " (" .. tostring(reason) .. ")"
    end

    return {
        running = M.state.running,
        finished = M.state.finished,
        lang = M.state.lang,
        engine = M.state.engine,
        provider = M.state.provider,
        local_engine = M.state.is_local == true,
        -- The offline model loads in the background at the start of a run; the HUD
        -- says so instead of leaving the player wondering why nothing is happening.
        loading = M.state.is_local == true and model_loading(),
        queued = M.state.queued,
        left = q_count(),
        done = M.state.done,
        failed = M.state.failed,
        refused = M.state.refused,
        skipped = M.state.skipped,
        live = M.state.live or 0,
        unchanged = M.state.unchanged or 0,
        cooldown = math.max(0, math.floor(cooldown_until - elapsed)),
        -- A request that is simply slow (an endpoint that will time out) is not a cooldown, and the HUD
        -- used to show "N left" for the whole of it: a player watching a free endpoint time out saw a
        -- stall. This is the age of the request in flight, so the HUD can count it down too.
        waiting = inflight and inflight.since and math.max(0, math.floor(elapsed - inflight.since)) or 0,
        checking_providers = tier_probe ~= nil,
        last_error = M.state.last_error,
        disabled_providers = table.concat(disabled, ", "),
    }
end

return M
