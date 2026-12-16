-- smoke_store.lua -- load modules/store.lua outside the game and prove the hand-written / machine
-- distinction survives the file, with LuaJIT (the same runtime the game uses).
--
-- Why: the marker rules are invisible until a player relies on them. Two of them are new: a store
-- file now always says `manual = false` or `manual = true` (so there is one word to flip), and
-- `manual = true` is carried out on load - the engine markers are stripped, the flag goes back to
-- false, and an entry without a marker is hand written from then on and never overwritten while its
-- source text is unchanged. A machine entry must keep its marker, and a hand entry that goes stale
-- must come back with one.
--
--   luajit tools/smoke_store.lua
local here = arg[0]:match("^(.*)[/\\][^/\\]*$") or "."
local path = here .. "/../scripts/mods/auto_translate/modules/store.lua"

local failures = 0
local function check(label, actual, expected)
    local pass = actual == expected
    if not pass then
        failures = failures + 1
    end
    print(string.format("%-4s %-48s got %-14s want %s",
        pass and "ok" or "FAIL", label, tostring(actual), tostring(expected)))
end
local function check_true(label, value)
    check(label, value and true or false, true)
end
local function contains(haystack, needle)
    return type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil
end

-- The entries section of a written file. "No marker" has to mean "no marker on an entry": the
-- comment block explains the fields by name, and it is prose, not data.
local function entries_of(text)
    if type(text) ~= "string" then
        return ""
    end
    return text:match("entries = {(.*)") or ""
end

-- ---- a file system and a util, small enough to reason about ------------------------------------
local files, writes = {}, {}
local util = {
    TRANSLATIONS_DIR = "/at",
    ensure_dir = function() return true end,
    file_exists = function(p) return files[p] ~= nil end,
    read_file = function(p) return files[p] end,
    load_lua_file = function(p)
        local src = files[p]
        if not src then return nil, "missing" end
        local chunk = assert(loadstring or load)
        local loaded, err = pcall(function() return (loadstring or load)(src)() end)
        if not loaded then return nil, err end
        return err
    end,
    write_file_atomic = function(p, content)
        files[p] = content
        writes[#writes + 1] = p
        return true
    end,
    hash = function(s) return "h" .. tostring(#tostring(s)) end,
    info = function() end, log = function() end, warn = function() end,
}

local chunk, err = loadfile(path)
if not chunk then
    io.stderr:write("could not load the module: ", tostring(err), "\n")
    os.exit(1)
end
local ok, store = pcall(chunk)
if not ok then
    io.stderr:write("the module failed to load: ", tostring(store), "\n")
    os.exit(1)
end
store.init(util)

local file = store.path_for("some_mod", "zh-cn")

-- ---- 1) a machine entry keeps its marker, and both flags are written --------------------------
local data = { enabled = true, entries = {} }
store.set_entry(data, "greeting", "Hello", util.hash("Hello"), "你好", "deepl", 111)
local text = store.serialize("some_mod", "zh-cn", data)
check_true("a fresh file says manual = false", contains(text, "    manual = false,"))
check_true("and says enabled", contains(text, "    enabled = true,"))
check_true("the machine entry keeps its marker", contains(text, 'src = "deepl"'))
check_true("and its source hash", contains(text, 'hash = "h5"'))

-- ---- 2) an entry with no marker is hand written, and protected ---------------------------------
data.entries["mine"] = { text = "我手写的", en = "Hello", hash = util.hash("Hello") }
text = store.serialize("some_mod", "zh-cn", data)
local hand_block = text:match('%["mine"%] = {(.-)}') or ""
check_true("the hand written entry has no src line", not contains(hand_block, "src ="))
check_true("nor is one invented for it", not contains(text, 'src = "local"'))
check("lookup calls a marker-less entry manual", (store.lookup(data, "mine", "Hello", util.hash("Hello"))), "我手写的")
check("and its provenance is 'manual'", select(2, store.lookup(data, "mine", "Hello", util.hash("Hello"))), "manual")

local before = data.entries["mine"].text
store.set_entry(data, "mine", "Hello", util.hash("Hello"), "MACHINE TEXT", "deepl", 222)
check("a machine translation does not overwrite it", data.entries["mine"].text, before)
check("and leaves no marker on it", data.entries["mine"].src, nil)

-- ---- 3) when the source changes, the hand entry is replaced and comes back with a marker -------
store.set_entry(data, "mine", "Hello there", util.hash("Hello there"), "机器重译", "deepl", 333)
check("the stale hand entry is replaced", data.entries["mine"].text, "机器重译")
check("and now carries the engine's marker", data.entries["mine"].src, "deepl")
-- The old hand text is NOT kept any more: a translation for a source string that is gone looks
-- verified and is not (see the note at the top of store.lua).
check("and the old hand text is dropped", data.entries["mine"].text_prev, nil)
text = store.serialize("some_mod", "zh-cn", data)
hand_block = text:match('%["mine"%] = {(.-)}') or ""
check_true("so the file shows it as machine again", contains(hand_block, 'src = "deepl"'))

-- ---- 4) manual = true is carried out on load ---------------------------------------------------
-- The state a player creates by flipping the flag in a file that still has markers: entries first,
-- then the hand edit, which is also why the flag is written last here.
local flagged = { enabled = true, entries = {} }
store.set_entry(flagged, "a", "One", util.hash("One"), "一", "deepl", 1)
store.set_entry(flagged, "b", "Two", util.hash("Two"), "二", "local_base", 2)
flagged.entries["c"] = { text = "三", en = "Three", hash = util.hash("Three") }
flagged.manual = true
files[file] = store.serialize("some_mod", "zh-cn", flagged)
check_true("the file we start from has markers",
    contains(files[file], 'src = "deepl"') and contains(files[file], 'src = "local_base"'))
check_true("and the flag the player set", contains(files[file], "    manual = true,"))

writes = {}
local notified = {}
store.set_notifier(function(mod_id, lang, stripped)
    notified[#notified + 1] = string.format("%s/%s/%d", mod_id, lang, stripped)
end)
local loaded = store.load("some_mod", "zh-cn")
check("one rewrite happened", #writes, 1)
check("both markers were counted", loaded.manual_stripped, 2)
-- The notice belongs to the store rather than to a caller: whoever reads the file first (the merge
-- hook, the scanner or the queue) still reports it.
check("the notifier fired once", #notified, 1)
check("with the file, the language and the count", notified[1], "some_mod/zh-cn/2")
check("the flag went back to false", loaded.manual, false)
check_true("the rewritten file says manual = false", contains(files[file], "    manual = false,"))
check_true("and no longer carries a marker", not contains(entries_of(files[file]), "src ="))
check("the entries survived", loaded.entries["a"].text, "一")
check("and are hand written now", select(2, store.lookup(loaded, "a", "One", util.hash("One"))), "manual")

writes = {}
local again = store.load("some_mod", "zh-cn")
check("loading again rewrites nothing", #writes, 0)
check("and the flag is not set a second time", again.manual_stripped, nil)

-- ---- 4b) a file an outside editor marked "manual" ----------------------------------------------
-- The file a player gets back from a calibration pass (an AI, an editor, a person with a script)
-- carries `src = "manual"` on every entry, and the player then flips the flag. "manual" is not an
-- engine, but it is still a marker, and the state the header documents for a hand written entry is
-- *no* src line at all - so the instruction has to remove it too. It also has to write the file back
-- even when there was nothing to remove, or the flag itself never reaches the file and stays armed
-- for the next start (which is how the markers came back the first time this was reported).
files[file] = table.concat({
    "return {",
    "    enabled = true,",
    "    manual = true,",
    "    entries = {",
    '        ["a"] = { en = "One", hash = "h3", text = "一", src = "manual", ts = 1 },',
    '        ["b"] = { en = "Two", hash = "h3", text = "二", src = "manual", ts = 2 },',
    "    },",
    "}", "",
}, "\n")
writes = {}
notified = {}
local calibrated = store.load("some_mod", "zh-cn")
check("an outside editor's 'manual' markers are counted", calibrated.manual_stripped, 2)
check("the file is written back once", #writes, 1)
check_true("and carries no marker any more", not contains(entries_of(files[file]), "src ="))
check_true("with the flag reset in the file", contains(files[file], "    manual = false,"))
check("the notifier still reports it", notified[1], "some_mod/zh-cn/2")
check("the entries are hand written now",
    select(2, store.lookup(calibrated, "a", "One", util.hash("One"))), "manual")
check("a machine translation no longer overwrites them", (function()
    store.set_entry(calibrated, "a", "One", util.hash("One"), "MACHINE", "deepl", 9)
    return calibrated.entries["a"].text
end)(), "一")

-- The flag on a file that has no marker left (an editor that already removed them, or a second
-- run): the instruction is still carried out, so the file stops saying "hand checked".
files[file] = table.concat({
    "return {",
    "    enabled = true,",
    "    manual = true,",
    "    entries = {",
    '        ["k"] = { text = "只有译文" },',
    "    },",
    "}", "",
}, "\n")
writes = {}
local nothing = store.load("some_mod", "zh-cn")
check("a flag with nothing to strip reports zero", nothing.manual_stripped, 0)
check("and still writes the file once", #writes, 1)
check_true("so the flag is false in the file", contains(files[file], "    manual = false,"))

-- ---- 5) a file the player wrote by hand, in the documented format ------------------------------
local hand_body = table.concat({
    "return {",
    "    enabled = true,",
    "    manual = false,",
    "    entries = {",
    '        ["k"] = { text = "只有译文" },',
    "    },",
    "}", "",
}, "\n")
files[file] = hand_body
writes = {}
local plain = store.load("some_mod", "zh-cn")
check("a plain hand file loads", plain.entries["k"].text, "只有译文")
-- It gets the documentation the mod puts on every file it manages (it is in the store folder, under a
-- mod's id), but only that: the body is written back byte for byte, so nothing the player wrote is
-- normalised, reordered or dropped by it.
check("the missing header is added", plain.header_refreshed, true)
check("which is one write", #writes, 1)
check_true("and the body is byte for byte what it was", files[file]:sub(-#hand_body) == hand_body)
check("and it is protected from machines",
    (function()
        store.set_entry(plain, "k", "Source", util.hash("Source"), "MACHINE", "deepl", 9)
        return plain.entries["k"].text
    end)(), "只有译文")

-- ---- 6) "Clear machine translations" keeps the player's own text -------------------------------
-- The button in the options threw the whole file away, which deleted hand written entries with it -
-- the one path in the mod that destroyed text nothing can bring back. It clears machine work now:
-- entries an engine wrote and the refusal records go, hand written entries (no marker, or the
-- "manual" an outside editor writes) and the file itself stay.
local mixed = { enabled = true, entries = {
    hand = { en = "One", hash = "h3", text = "手写的" },
    typed = { en = "Two", hash = "h3", text = "也是手写的", src = "manual" },
    machine = { en = "Three", hash = "h5", text = "机器写的", src = "deepl" },
    parked = { en = "Four", hash = "h4", refused_by = "bing", refusals = 3 },
    stale = { en = "Five", hash = "h4", text = "新的机翻", src = "local_base", text_prev = "以前手写的" },
} }
local removed, kept = store.drop_machine_entries(mixed)
check("clearing drops the machine entries and the refusals", removed, 3)
check("and keeps the hand written ones", kept, 2)
check("a hand written entry survives", mixed.entries.hand and mixed.entries.hand.text, "手写的")
check("an editor's 'manual' entry survives too", mixed.entries.typed and mixed.entries.typed.text, "也是手写的")
check("an engine's entry goes", mixed.entries.machine, nil)
check("a refusal record goes with it", mixed.entries.parked, nil)
-- An entry an engine rewrote (an older file's `text_prev` leftover, kept only as a legacy shape) is
-- the engine's now: it goes with the rest of the machine work.
check("and so does one an engine rewrote", mixed.entries.stale, nil)

local only_machine = { enabled = true, entries = {
    a = { en = "One", hash = "h3", text = "机翻", src = "deepl" },
} }
check("a file with nothing hand written keeps nothing", select(2, store.drop_machine_entries(only_machine)), 0)
check("which is how the caller decides to remove the file", only_machine.entries.a, nil)
check("an empty table is not a failure", select(1, store.drop_machine_entries({})), 0)
check("and neither is a missing one", select(1, store.drop_machine_entries(nil)), 0)

-- ---- 7) an old file's comment block is brought up to date, and nothing else ---------------------
-- The comment block is the part a player reads and hands to an AI, so a file written by an older
-- version must not keep yesterday's explanation for ever: it is refreshed when the file is read - and
-- only the block above `return {` is replaced, so a hand edit inside an entry survives it.
local old_body = 'return {\n'
    .. '    enabled = true,\n'
    .. '    manual = false,\n'
    .. '    entries = {\n'
    .. '        ["k"] = { text = "手写的" }, -- my own note\n'
    .. '    },\n'
    .. '}\n'
files[file] = "-- Auto Translate translations for mod: some_mod  (language: zh-cn)\n"
    .. "-- the explanation an older version wrote\n"
    .. old_body
writes = {}
local refreshed = store.load("some_mod", "zh-cn")
check("an out of date header is refreshed", refreshed.header_refreshed, true)
check("which is one write", #writes, 1)
-- The block is prose in the file's own language now, so this asks for the two fields a player has to
-- know about rather than for an English sentence (the wording lives in HEADER_BODY).
check_true("the file now carries the current explanation",
    contains(files[file], "manual  = true") and contains(files[file], "src"))
check_true("written in the file's language", contains(files[file], "自动翻译：一个模组、一种语言"))
check_true("and not in English", not contains(files[file], "Auto Translate: one mod, one language"))
check_true("with the mod and the language named on the first line",
    files[file]:find("-- Auto Translate · some_mod · 简体中文", 1, true) == 1)
check_true("and not the old one", not contains(files[file], "an older version wrote"))
check_true("while the body is byte for byte what it was, note and all",
    files[file]:sub(-#old_body) == old_body)
check("and the entries still load", refreshed.entries.k.text, "手写的")

writes = {}
store.load("some_mod", "zh-cn")
check("reading it again writes nothing", #writes, 0)
check_true("because the header is current now", contains(files[file], "manual  = true"))
-- The other way the comments go missing: an editor or an AI strips them, and the file starts straight
-- at `return {`. Ours is put in front of whatever is there, so a note of the player's own survives.
files[file] = '-- my own note\nreturn { entries = { ["k"] = { text = "我写的" } } }\n'
writes = {}
local stripped = store.load("some_mod", "zh-cn")
check("a file with no header at all gets one", stripped.header_refreshed, true)
check("which is one write", #writes, 1)
check_true("it is the first thing in the file",
    files[file]:find(store.header_mark, 1, true) == 1)
check_true("and the player's own note is still there", contains(files[file], "-- my own note"))
check("the entries still load", stripped.entries.k.text, "我写的")
writes = {}
store.load("some_mod", "zh-cn")
check("and it is not written a second time", #writes, 0)

-- ---- 8) a parked key still serializes without a marker, and stays machine territory -------------
local parked = { enabled = true, entries = { r = { en = "Bad", hash = "h3", refused_by = "bing", refusals = 3 } } }
text = store.serialize("some_mod", "zh-cn", parked)
check_true("a refusal keeps its bookkeeping", contains(text, 'refused_by = "bing"') and contains(text, "refusals = 3"))
check_true("and needs no src", not contains(entries_of(text), "src ="))
-- A parked key has no text and no marker: it must NOT look hand written, or the translation that
-- ends its refusal story would be refused as if a human had written it.
check("a parked key is not hand written", (store.lookup(parked, "r", "Bad", "h3")), nil)
check("so a translation lands on it", (function()
    store.set_entry(parked, "r", "Bad", "h3", "译文", "deepl", 7)
    return parked.entries["r"].text
end)(), "译文")
check("and clears the refusal", store.parked_for(parked, "r", "h3"), nil)

-- ---- 9) a refusal keeps the source text, marked, and a hand edit makes it the player's ----------
-- What a player asked for: when an engine gives up on a string (three tries), the entry should be
-- *there* - carrying the source text, marked refused - so it is visible in the file and hand
-- editable, while nothing is injected from it and it stops being asked for. Another engine picks it
-- up again, and replacing the text by hand turns it into hand written work with the markers gone.
local refused = { enabled = true, entries = {} }
check("the first refusal is counted", store.note_refusal(refused, "k", "Health stations and med-crates", "h30", "deepl"), 1)
local refused_entry = refused.entries.k
check("the source text is kept as the entry's text", refused_entry.text, "Health stations and med-crates")
check("and marked as not a translation", refused_entry.src, "refused")
check("with who gave up", refused_entry.refused_by, "deepl")
check("and how often", refused_entry.refusals, 1)
check("nothing is served from it", (store.lookup(refused, "k", "Health stations and med-crates", "h30")), nil)
check("but it is parked for that engine", (store.parked_for(refused, "k", "h30")), "deepl")
check("and not for a source that changed", (store.parked_for(refused, "k", "h31")), nil)

text = store.serialize("some_mod", "zh-cn", refused)
check_true("the file carries the marker", contains(entries_of(text), 'src = "refused"'))
check_true("and the bookkeeping",
    contains(entries_of(text), 'refused_by = "deepl"') and contains(entries_of(text), "refusals = 1"))
check_true("and the source text itself", contains(entries_of(text), 'text = "Health stations and med-crates"'))
files[file] = text
store.load("some_mod", "zh-cn")
check("the refusal survives a round trip", files[file]:find('src = "refused"', 1, true) ~= nil, true)

-- Another engine translates it: the marker and the bookkeeping go with the new text.
check("a machine translation lands on it", (function()
    store.set_entry(refused, "k", "Health stations and med-crates", "h30", "医疗站和医疗箱", "local_base", 9)
    return refused.entries.k.text
end)(), "医疗站和医疗箱")
check("and the refusal is cleared", refused.entries.k.refused_by, nil)
check("so it is served now", (store.lookup(refused, "k", "Health stations and med-crates", "h30")), "医疗站和医疗箱")

-- The player replaces the text but leaves the marker: that translation is theirs from then on, and
-- the markers are dropped the next time the file is written.
local hand = { enabled = true, entries = {
    k = { en = "Health stations and med-crates", hash = "h30", text = "医疗站与医疗箱",
          src = "refused", refused_by = "deepl", refusals = 3 },
} }
check("a hand written replacement is served", (store.lookup(hand, "k", "Health stations and med-crates", "h30")), "医疗站与医疗箱")
check("and reads as hand written", select(2, store.lookup(hand, "k", "Health stations and med-crates", "h30")), "manual")
check("so a machine may not overwrite it", (function()
    store.set_entry(hand, "k", "Health stations and med-crates", "h30", "机器重译", "deepl", 10)
    return hand.entries.k.text
end)(), "医疗站与医疗箱")
check("and it is not parked either", store.parked_for(hand, "k", "h30"), nil)
text = store.serialize("some_mod", "zh-cn", hand)
check_true("the marker is not written back", not contains(entries_of(text), "refused"))
check_true("and neither is the bookkeeping", not contains(entries_of(text), "refused_by"))

-- "I have hand checked this file" removes a refusal record rather than keeping the English text as
-- if a human had written it, and the key goes back to pending.
files[file] = table.concat({
    "return {",
    "    enabled = true,",
    "    manual = true,",
    "    entries = {",
    '        ["r"] = { en = "Bad", hash = "h3", text = "Bad", src = "refused", refused_by = "bing", refusals = 3 },',
    '        ["t"] = { en = "Two", hash = "h3", text = "二", src = "deepl" },',
    "    },",
    "}", "",
}, "\n")
local checked = store.load("some_mod", "zh-cn")
check("the refusal record is gone", checked.entries.r, nil)
check("the machine entry only loses its marker", checked.entries.t.text, "二")
check("and both were carried out", checked.manual_stripped, 2)
check_true("the written file no longer carries the refusal",
    not contains(entries_of(files[file]), "refused_by"))

-- ---- 9b) an older file's `text_prev` is dropped, once, and written back -------------------------
-- The pair existed to keep an out of date hand written translation. It is not kept any more: the entry
-- had been hand checked, the source changed, and a translation for text that is no longer there looks
-- verified without being it. Files written by an older version still carry it, so it is cleaned on the
-- first load and the file is written once - then reading it again writes nothing.
files[file] = table.concat({
    "return {",
    "    enabled = true,",
    "    manual = false,",
    "    entries = {",
    '        ["a"] = { en = "New English", hash = "h6", text = "新的机翻", src = "deepl", text_prev = "旧的机翻", text_prev_src = "deepl", ts = 5 },',
    '        ["b"] = { en = "Same", hash = "h6", text = "手写的" },',
    "    },",
    "}", "",
}, "\n")
writes = {}
local legacy = store.load("some_mod", "zh-cn")
check("the retired field is gone from the entry", legacy.entries.a.text_prev, nil)
check("and so is its companion", legacy.entries.a.text_prev_src, nil)
check("one entry carried it", legacy.text_prev_dropped, 1)
check("the file is written once for it", #writes, 1)
check_true("the written file no longer mentions it", not contains(files[file], "text_prev"))
check("the text itself is untouched", legacy.entries.a.text, "新的机翻")
writes = {}
store.load("some_mod", "zh-cn")
check("reading it again writes nothing", #writes, 0)
check("and reports nothing dropped", store.load("some_mod", "zh-cn").text_prev_dropped, nil)

-- ---- 10) the comment block is prose in the file's own language --------------------------------
-- A player who opens translations/ru/<mod>.lua is translating *into* Russian; the block that tells
-- them what the fields mean has no business being English. What must survive every translation is the
-- field names (they are code) and the language's own name on the first line (a code means nothing to
-- the reader). The bodies that are not written yet fall back to English on purpose.
local FIELD_NAMES = { "text", "en", "hash", "src", "manual", "enabled" }
local function mentions_all_fields(body)
    for _, name in ipairs(FIELD_NAMES) do
        local found = false
        for _, line in ipairs(body) do
            if line:find(name, 1, true) then found = true break end
        end
        if not found then return false, name end
    end
    return true
end
local function is_ascii(s)
    return s:find("[\128-\255]") == nil
end

check_true("the English fallback is pure ASCII",
    is_ascii(table.concat(store.header_fallback_for_tests, "\n")))
check_true("and names every field", mentions_all_fields(store.header_fallback_for_tests))
-- English is not a target language: the mod does nothing for it and writes no file, so it must not be
-- one of the per-language bodies. It is the fallback for a community language, nothing else.
check("English is not a language body", store.header_body_for_tests.en, nil)
check("twelve target languages have a body", (function()
    local n = 0
    for _ in pairs(store.header_body_for_tests) do n = n + 1 end
    return n
end)(), 12)
local missing = nil
for lang, body in pairs(store.header_body_for_tests) do
    local ok_fields, which = mentions_all_fields(body)
    if not ok_fields then missing = lang .. " is missing " .. tostring(which) end
end
check("every language names every field", missing, nil)

-- The failure mode these two catch: a line the translator forgot, so it is still the English one.
-- (An "is it ASCII" test would fire on half the Latin-script lines - "en, hash i ts nie zmieniaj" is a
-- perfectly good Polish line - so the comparison is against the English lines themselves.)
local en_lines = {}
for _, line in ipairs(store.header_fallback_for_tests) do
    if line ~= "" then en_lines[line] = true end
end
for lang, body in pairs(store.header_body_for_tests) do
    if lang ~= "en" then
        local left = nil
        for _, line in ipairs(body) do
            -- Short lines are the code ones ("--   enabled = false"), which are meant to be identical.
            if line ~= "" and #line > 40 and en_lines[line] then left = line end
        end
        check(lang .. ": no line is still the English one", left, nil)
    end
end

local en_header = store.header_for_tests("some_mod", "en")
check("the English fallback names the language", en_header[1], "-- Auto Translate · some_mod · English")
check_true("and starts with the mark a load looks for", en_header[1]:find(store.header_mark, 1, true) == 1)
local cn_header = store.header_for_tests("some_mod", "zh-cn")
check("the simplified Chinese header names its language", cn_header[1], "-- Auto Translate · some_mod · 简体中文")
-- A target language this mod does not translate yet (a file in that folder is possible: the store
-- is just a file on disk) still gets a readable first line - never a bare code, never no block.
check("a language with no body falls back to English",
    #store.header_for_tests("some_mod", "nl"), #en_header)
check("but still names itself", store.header_for_tests("some_mod", "nl")[1],
    "-- Auto Translate · some_mod · nl")
check("an unknown code is passed through", store.header_for_tests("some_mod", "xx")[1],
    "-- Auto Translate · some_mod · xx")

-- The block got shorter: 35 lines and 2.4 kB per file was 8.8% of the store folder, spent on prose.
check_true("the block is at most 20 lines", #en_header <= 20)
check_true("and the written header is at most 1.6 kB", #store.serialize("some_mod", "zh-cn", data):match("^(.-)\nreturn {") <= 1600)

-- ---- 12) the file is the to-do list: placeholders, and the scan's reconcile ---------------------
-- A key that still needs a translation is written down as `{ en, hash }` - no text, no ts, nothing
-- invented - so the file says what is left, not only what is done. store.reconcile is what the scan
-- calls: it adds those, and it drops the text of an entry whose source text changed.
local todo = { enabled = true, entries = {} }
local created, dropped, refreshed = store.reconcile(todo, {
    { key = "a", en = "One", hash = "h3" },
    { key = "b", en = "Two", hash = "h3" },
})
check("a scan adds the pending keys", created, 2)
check("with no text", todo.entries.a.text, nil)
check("no marker", todo.entries.a.src, nil)
check("and no timestamp", todo.entries.a.ts, nil)
check("but the source text", todo.entries.a.en, "One")
check("and its hash", todo.entries.a.hash, "h3")
text = store.serialize("some_mod", "zh-cn", todo)
local block_ = text:match('%["a"%] = {(.-)}') or ""
check_true("the file carries it", contains(block_, 'en = "One"') and contains(block_, 'hash = "h3"'))
check_true("and does not invent a translation", not contains(block_, "text ="))
check_true("nor a timestamp", not contains(block_, "ts ="))
check("a placeholder is not served", store.lookup(todo, "a", "One", "h3"), nil)
check("and does not count as translated", store.count(todo), 0)
check_true("but is recognised as one", store.entry_is_placeholder_for_tests(todo.entries.a))

-- Idempotent: a second scan of the same strings writes nothing.
check("a second scan changes nothing", select(1, store.reconcile(todo, {
    { key = "a", en = "One", hash = "h3" },
    { key = "b", en = "Two", hash = "h3" },
})), 0)
check("and touches no disk", (function()
    local before = files[file]
    store.reconcile(todo, { { key = "a", en = "One", hash = "h3" } })
    return files[file] == before
end)(), true)

-- The source text changed: the old translation is for a string that is no longer there.
todo.entries.c = { en = "Three", hash = "h5", text = "三（旧）", src = "deepl", ts = 7 }
check("a changed source drops the old text", select(2, store.reconcile(todo, {
    { key = "c", en = "Three (new)", hash = "h9" },
})), 1)
check("the text is gone", todo.entries.c.text, nil)
check("the marker too", todo.entries.c.src, nil)
check("and the new source is recorded", todo.entries.c.en, "Three (new)")

-- The same source text, a translation that exists: left alone. That is the redo_local case - the scan
-- lists the key as work to redo, but the old text stays until a better one is stored (a failing API
-- costs requests, never data).
todo.entries.d = { en = "Four", hash = "h6", text = "四", src = "local_base", ts = 8 }
check("a redo keeps the old text", select(2, store.reconcile(todo, {
    { key = "d", en = "Four", hash = "h6" },
})), 0)
check("which is still there", todo.entries.d.text, "四")

-- A refusal record is left alone: its text is the source and its counts are the budget.
todo.entries.e = { en = "Five", hash = "h7", text = "Five", src = "refused", refused_by = "deepl", refusals = 3 }
store.reconcile(todo, { { key = "e", en = "Five", hash = "h7" } })
check("a refusal keeps its bookkeeping", todo.entries.e.refused_by, "deepl")
check("and its count", todo.entries.e.refusals, 3)

-- A placeholder follows the source text.
check("a placeholder with a new source is refreshed", select(3, store.reconcile(todo, {
    { key = "a", en = "One (edited)", hash = "h1" },
})), 1)
check("and now says the new source", todo.entries.a.en, "One (edited)")

-- Clearing the machine work keeps the to-do list: the button is for redoing translations, not for
-- throwing away the list of what is left.
do
    local mixed2 = { enabled = true, entries = {
        hand = { en = "One", hash = "h3", text = "手写的" },
        machine = { en = "Two", hash = "h3", text = "机翻", src = "deepl" },
        parked = { en = "Three", hash = "h3", refused_by = "bing", refusals = 3 },
        todo_key = { en = "Four", hash = "h4" },
    } }
    local r, k, kp = store.drop_machine_entries(mixed2)
    check("clearing removes the machine entry and the refusal", r, 2)
    check("and keeps the hand written one", k, 1)
    check("and the to-do entry", kp, 1)
    check_true("which is still there", mixed2.entries.todo_key ~= nil)
    check("while the machine text is gone", mixed2.entries.machine, nil)
    -- The caller's rule: a file with only the to-do list left is kept, not deleted.
    check("so the file is kept", k + kp > 0, true)
end

-- ---- 12b) "Clear unused translations": only the entries the mod does not have ------------------
-- The one action that removes hand written text on purpose, so the rule has to be exactly "the key is
-- gone from the mod", nothing else: a translated entry, a to-do line, a refusal record and a hand
-- written entry all stay when the mod still has the key.
do
    local prune = { enabled = true, entries = {
        translated = { en = "One", hash = "h3", text = "一", src = "deepl" },
        hand = { en = "Two", hash = "h4", text = "二（手写）" },
        todo = { en = "Three", hash = "h5" },
        parked = { en = "Four", hash = "h6", refused_by = "bing", refusals = 3 },
        gone = { en = "Five", hash = "h7", text = "五（手写，键已删）" },
        gone_too = { en = "Six", hash = "h8" },
    } }
    local live = { translated = true, hand = true, todo = true, parked = true }
    check("unused: two entries go", store.drop_orphans(prune, live), 2)
    check("unused: a translated entry stays", prune.entries.translated.text, "一")
    check("unused: a hand written entry stays", prune.entries.hand.text, "二（手写）")
    check("unused: a to-do line stays", prune.entries.todo and prune.entries.todo.text, nil)
    check("unused: a refusal record stays", prune.entries.parked.refusals, 3)
    check("unused: the removed key is gone, hand written or not", prune.entries.gone, nil)
    check("unused: and so is the empty one", prune.entries.gone_too, nil)
    check("unused: nothing to do is not an error", store.drop_orphans(prune, nil), 0)
    check("unused: and neither is an empty table", store.drop_orphans({}, {}), 0)
end

-- ---- 11) one table per (mod, language), and forgetting it ---------------------------------------
-- Three writers (scanner, injector, queue) used to hold their own copy of the same file, so the last
-- write won the whole file - fine only while the pipeline called them in one order. store.open hands
-- out one table and store.forget drops it when the file changed under us.
-- Written through serialize, so the file already carries the current header: otherwise the first
-- open would legitimately rewrite it and "no disk write" would be measuring the header, not the cache.
files[file] = store.serialize("some_mod", "zh-cn", { enabled = true, entries = {
    a = { en = "One", hash = "h3", text = "一" },
} })
store.forget_all()
writes = {}
local first = store.open("some_mod", "zh-cn")
local second = store.open("some_mod", "zh-cn")
check_true("two opens hand out the same table", first == second)
check("and neither read the disk again", #writes, 0)
first.entries["b"] = { en = "Two", hash = "h4", text = "二" }
check("a write through one is visible through the other", second.entries["b"] and second.entries["b"].text, "二")
check_true("and the store says it is cached", store.is_cached_for_tests("some_mod", "zh-cn"))

-- The file changes under us (the player saved it, or another path wrote it): forget, then re-read.
files[file] = table.concat({
    "return {",
    "    enabled = true,",
    "    manual = false,",
    "    entries = {",
    '        ["a"] = { en = "One", hash = "h3", text = "一（改过）" },',
    "    },",
    "}", "",
}, "\n")
store.forget("some_mod", "zh-cn")
check("forget drops the cached table", store.is_cached_for_tests("some_mod", "zh-cn"), false)
local reread = store.open("some_mod", "zh-cn")
check("and the next open sees the disk", reread.entries["a"].text, "一（改过）")
check("the key written through the old table is gone", reread.entries["b"], nil)

-- A language with no file is not cached as a table, and asking twice does not invent one.
check("a missing file opens as nil", store.open("no_such_mod", "zh-cn"), nil)
check("and stays nil", store.open("no_such_mod", "zh-cn"), nil)
check("without being cached as a table", store.is_cached_for_tests("no_such_mod", "zh-cn"), false)

store.forget_all()
check("forget_all empties it", store.is_cached_for_tests("some_mod", "zh-cn"), false)
check("and the next open reads the file again", store.open("some_mod", "zh-cn").entries["a"].text, "一（改过）")

print("")
if failures > 0 then
    print(string.format("%d FAILURE(S)", failures))
    os.exit(1)
end
print("smoke_store: all checks passed")
