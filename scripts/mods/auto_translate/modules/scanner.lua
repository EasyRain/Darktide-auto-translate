-- scanner.lua — enumerates loaded mods, reads their localization tables and
-- works out which keys still need a translation for the current target language.
local M = {}

local util
local store
local injector

function M.init(u, s)
    util = u
    store = s
end

-- Attached after construction: the injector is loaded after this module (see auto_translate.lua), and the only
-- thing needed here is the answer to "did we write this value?", which is asked per key at scan time.
function M.attach_injector(i)
    injector = i
end

-- Attached after construction, like the injector: online owns the "is this worth translating at all"
-- rules (shortcut labels, symbols, colour swatches, text already in the target language), and the scan
-- asks before it writes a to-do line. The alternative - writing the line and having the queue skip it
-- later - filled the file with strings that can never be translated, which a player reads as a bug.
local guards = nil
function M.attach_guards(fn)
    guards = fn
end

-- Text in a mod's own `value[lang]` slot that this mod put there earlier in the session is not the mod
-- author's translation, and must not stop a new engine from redoing it. See injector.is_ours.
local function is_our_text(name, key, lang)
    return injector ~= nil and injector.is_ours ~= nil and injector.is_ours(name, key, lang)
end

-- never translate these
local SKIP_MODS = {
    ["DMF"] = true,
    ["auto_translate"] = true,
}

local function find_mod_file(mod_id)
    local path = "../mods/" .. mod_id .. "/" .. mod_id .. ".mod"
    if util.file_exists(path) then
        return path
    end
    return nil
end

local function localization_path(mod_file_path)
    local text = util.read_file(mod_file_path)
    if not text then
        return nil, "cannot read .mod file"
    end
    local loc = text:match('mod_localization%s*=%s*"([^"]+)"')
    if not loc or loc == "" then
        return nil, "no mod_localization field"
    end
    local path = "../mods/" .. loc
    if not path:match("%.lua$") then
        path = path .. ".lua"
    end
    return path
end

-- Scans a single mod for the target language. Manual translation files are still
-- fully read and validated: only their existing translations are protected, while
-- missing or out of date keys stay pending so an engine can fill them in.
function M.scan_mod(name, lang, opts)
    local entry = { name = name, total = 0, already = 0, ready = {}, pending = {}, stale = 0, parked = 0,
                    reused = 0 }

    local mod_file = find_mod_file(name)
    if not mod_file then
        entry.skipped = "mod file not found"
        return entry
    end

    local loc_path, path_err = localization_path(mod_file)
    if not loc_path then
        entry.skipped = path_err
        return entry
    end

    local tbl, load_err = util.load_lua_file(loc_path)
    if type(tbl) ~= "table" then
        entry.skipped = "localization load failed: " .. tostring(load_err)
        return entry
    end

    -- The shared table (store.open): the injector and the queue must see the same one. A file the
    -- player edited in between is handled by store.forget, which is where the file is re-read.
    local data = store.open(name, lang)
    -- Placeholders this scan removes because the string can never be translated (see guards below).
    local guarded_dropped = 0
    if type(data) == "table" and data.enabled == false then
        entry.skipped = "disabled in translation file"
        entry.tbl = tbl
        return entry
    end

    -- Every key the mod has, whatever its shape: a key whose entry is just `{ ["de"] = "..." }` is
    -- still a key, and its store entry is not an orphan.
    local present = {}
    for key in pairs(tbl) do
        present[key] = true
    end

    for key, value in pairs(tbl) do
        if type(value) == "table" and type(value["en"]) == "string" and value["en"] ~= "" then
            entry.total = entry.total + 1
            local existing = value[lang]
            if type(existing) == "string" and existing ~= "" and not is_our_text(name, key, lang) then
                -- the mod already ships this language
                entry.already = entry.already + 1
            else
                -- ...or the text is the one this mod injected earlier in this session (a translation file the
                -- player deleted, an engine they switched), in which case it is not a translation at all and
                -- the loop below decides it again - from the store if it survived, as pending if it did not.
                local hash = util.hash(value["en"])
                local text, reason = store.lookup(data, key, value["en"], hash)
                if text then
                    entry.ready[#entry.ready + 1] = { key = key, en = value["en"], hash = hash, text = text, src = reason }
                elseif opts and opts.engine and store.parked_for(data, key, hash) == opts.engine then
                    -- This engine already refused it the allowed number of times: asking
                    -- again on every run is what the refusal budget exists to stop. Any
                    -- other engine picks it up, so "switch to the API" retries it.
                    entry.parked = entry.parked + 1
                else
                    -- Nothing translated it yet, or the source text changed since it was written.
                    local skip = guards and guards(value["en"], lang)
                    if skip then
                        -- Not worth a line in the file (a shortcut label, a symbol, a colour swatch, or
                        -- text that is already in the target language). A placeholder an older version
                        -- wrote for it goes now; an entry with text, or a refusal record, is left alone.
                        entry.guarded = (entry.guarded or 0) + 1
                        if skip == "colour" then
                            -- The only one of these the player can turn back on ("Translate colour names").
                            entry.guarded_colours = (entry.guarded_colours or 0) + 1
                        end
                        if data and type(data.entries) == "table" and store.is_placeholder(data.entries[key]) then
                            data.entries[key] = nil
                            guarded_dropped = guarded_dropped + 1
                        end
                    else
                        entry.pending[#entry.pending + 1] = { key = key, en = value["en"], hash = hash }
                        if reason == "source changed" then
                            entry.stale = entry.stale + 1
                        end
                    end
                end
            end
        end
    end

    -- Reuse what another key already has, when the English is identical. A mod with per-screen
    -- settings repeats one label under ten keys (measured on the installed set: true_level has 41
    -- keys and five distinct strings), and sending those to a service costs an item each against its
    -- rate limit for no gain - the provider cannot tell the keys apart either. The comparison is the
    -- full English string, not the hash, so a collision cannot leak a wrong translation, and it never
    -- crosses mods (their terms differ) or languages. A hand-written entry is the best source there
    -- is, so it is reused like any other.
    local shared = {}
    for _, item in ipairs(entry.ready) do
        if shared[item.en] == nil then
            shared[item.en] = item
        end
    end
    if next(shared) ~= nil then
        local kept = {}
        for _, item in ipairs(entry.pending) do
            local source = shared[item.en]
            if source then
                entry.ready[#entry.ready + 1] = {
                    key = item.key, en = item.en, hash = item.hash,
                    text = source.text, src = source.src, reused = true,
                }
                entry.reused = entry.reused + 1
            else
                kept[#kept + 1] = item
            end
        end
        entry.pending = kept
    end

    -- Entries for keys the mod no longer has are *kept* (a key that comes back finds its translation
    -- again - the hash decides whether it still matches - and nothing here is worth throwing a hand
    -- written translation away for). Counted so the log can say it out loud instead of leaving the
    -- player to wonder why a string is in the file but not in the game.
    if type(data) == "table" and type(data.entries) == "table" then
        for key in pairs(data.entries) do
            if not present[key] then
                entry.orphans = (entry.orphans or 0) + 1
            end
        end
    end

    table.sort(entry.pending, function(a, b)
        return a.key < b.key
    end)
    entry.tbl = tbl
    -- The write happens in M.scan (it has to, the redo pass adds pending items after this returns), so
    -- the count of placeholders dropped here travels on the entry. A name that is not a local of the
    -- function that uses it is a global - nil at runtime - and that is exactly the crash this cost
    -- (scanner.lua:265, "arithmetic on global 'guarded_dropped'"): the scan threw before it wrote
    -- anything, and Reload did nothing at all.
    entry.guarded_dropped = guarded_dropped
    return entry
end

-- Whether a stored entry came from an offline model rather than from a service or a
-- human. The `src` values are the engine ids ("local_base", and the older "local_small" /
-- "local_large" tiers); "unmasked" is kept because stores written while that retry existed
-- still contain it. All of them are offline answers just the same.
function M.is_local_source(src)
    if type(src) ~= "string" then
        return false
    end
    return src:match("^local") ~= nil or src == "unmasked"
end

function M.scan(mod, lang, opts)
    local report = {
        lang = lang,
        mods = {},
        stats = { mods_total = 0, keys_total = 0, already = 0, ready = 0, pending = 0, stale = 0, skipped = 0, redo = 0, parked = 0, reused = 0 },
    }

    local dmf = get_mod("DMF")
    if not (dmf and type(dmf.mods) == "table") then
        report.error = "dmf.mods is not available"
        return report
    end

    local names = {}
    for name in pairs(dmf.mods) do
        names[#names + 1] = name
    end
    table.sort(names)

    for _, name in ipairs(names) do
        if not SKIP_MODS[name] then
            local entry = M.scan_mod(name, lang, opts)

            -- Offline answers are answers of last resort. With a better engine available
            -- (opts.redo_local, decided by the caller: the option is on *and* an online
            -- engine is in use) the entries a local model wrote are scanned as pending
            -- again, so adding an API key later really does replace them. Nothing is
            -- deleted first: the old text stays in the store until a better one is stored,
            -- so a failing API costs requests, never data.
            if opts and opts.redo_local and #entry.ready > 0 then
                local keep = {}
                for _, ready in ipairs(entry.ready) do
                    if M.is_local_source(ready.src) then
                        entry.pending[#entry.pending + 1] = { key = ready.key, en = ready.en, hash = ready.hash }
                        entry.redo = (entry.redo or 0) + 1
                    else
                        keep[#keep + 1] = ready
                    end
                end
                entry.ready = keep
                table.sort(entry.pending, function(a, b)
                    return a.key < b.key
                end)
            end

            -- The translation file is the to-do list, not only the result (store.reconcile): every key
            -- that still needs a translation is written down as `{ en, hash }`, and an entry whose source
            -- text changed loses its now-wrong text. Once per mod, and only when something changed - an
            -- unchanged scan must not touch the disk (mtime, and every check that reads the folder).
            local guarded_dropped = entry.guarded_dropped or 0
            if #entry.pending > 0 or guarded_dropped > 0 then
                -- store.open is the same cached table scan_mod worked on (and with the placeholder
                -- removals already applied to it); a fresh table here would overwrite the file with
                -- the pending keys alone.
                local data = store.open(name, lang)
                if not data then
                    data = { enabled = true, entries = {} }
                end
                local created, dropped, refreshed = store.reconcile(data, entry.pending)
                local changed = created + dropped + refreshed + guarded_dropped
                if changed > 0 then
                    if store.save(name, lang, data) then
                        entry.wrote = changed
                        report.stats.written = (report.stats.written or 0) + changed
                        report.stats.files_written = (report.stats.files_written or 0) + 1
                        if created > 0 or dropped > 0 or guarded_dropped > 0 then
                            local parts = {}
                            if created > 0 then parts[#parts + 1] = string.format("%d new key(s)", created) end
                            if dropped > 0 then parts[#parts + 1] = string.format("%d out of date translation(s) dropped", dropped) end
                            if guarded_dropped > 0 then parts[#parts + 1] = string.format("%d untranslatable line(s) removed", guarded_dropped) end
                            util.info(mod, "%s: wrote the to-do list (%s)", name, table.concat(parts, ", "))
                        end
                    else
                        util.warn(mod, "could not write the to-do list for %s", name)
                    end
                end
            end

            report.mods[#report.mods + 1] = entry
            local st = report.stats
            st.mods_total = st.mods_total + 1
            st.keys_total = st.keys_total + entry.total
            st.already = st.already + entry.already
            st.ready = st.ready + #entry.ready
            st.pending = st.pending + #entry.pending
            st.stale = st.stale + entry.stale
            st.parked = st.parked + (entry.parked or 0)
            st.redo = st.redo + (entry.redo or 0)
            st.reused = st.reused + (entry.reused or 0)
            st.orphans = (st.orphans or 0) + (entry.orphans or 0)
            st.guarded = (st.guarded or 0) + (entry.guarded or 0)
            st.guarded_colours = (st.guarded_colours or 0) + (entry.guarded_colours or 0)
            if entry.skipped then
                st.skipped = st.skipped + 1
                util.log(mod, "skipped %s: %s", name, entry.skipped)
            end
        end
    end

    -- Keys that are not worth a line in the file: shortcut labels, symbols, colour swatches, and mods
    -- that build their text with the game's own Localize() (so their `en` is already the game language).
    -- Said out loud once, because "why is my list shorter than the mod" is a fair question.
    if (report.stats.guarded or 0) > 0 then
        -- Two different answers in one number is what made this confusing: colour/font swatches are a
        -- *preference* ("Translate colour names" turns them back on), while the rest cannot be
        -- translated at all (shortcut labels, symbols, text that is already in the target language).
        local colours = report.stats.guarded_colours or 0
        util.info(mod, "%d key(s) left out of the list: %d colour/font name(s) (the «Translate colour names» option turns those back on), %d that cannot be translated (shortcut labels, symbols, text already in the target language)",
            report.stats.guarded, colours, report.stats.guarded - colours)
    end

    -- Entries whose key the mod does not have any more: kept (see scan_mod), and said out loud once,
    -- because a file that holds strings the game no longer shows is the kind of thing a player reads as
    -- a bug.
    if (report.stats.orphans or 0) > 0 then
        util.info(mod, "%d entr(ies) in the translation files belong to strings their mod no longer has (kept, so a key that comes back finds its translation again)",
            report.stats.orphans)
    end

    -- Say the saving out loud: these keys were answered from another key's translation instead of
    -- spending an item against the service's rate limit (see the reuse rule in scan_mod).
    if report.stats.reused > 0 then
        util.log(mod, "%d key(s) share their text with another key; their translations are reused, not sent",
            report.stats.reused)
    end

    return report
end

return M
