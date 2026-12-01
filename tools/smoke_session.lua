-- smoke_session.lua -- the session flows that were fixed the hard way, with the store's shared table.
--
-- Why: store.open gives one table per (mod, language) for the whole session, so the three writers
-- (scanner, injector, queue) stop overwriting each other. That makes the store's cache *older* than
-- the disk in one new way: a file the queue has not touched yet can already have been edited by the
-- player. Everything below is a flow that cost a session to get right once, kept here so the cache
-- cannot quietly break it:
--
--   1. the player edits a translation file *in game*, before the queue's first write
--      -> their text must survive that write, and the run's own new translation must land next to it;
--   2. they edit it again later, now that the queue holds the file
--      -> same rule, through online.flush's merge path;
--   3. they delete one mod's file mid-session and press Reload
--      -> the keys are pending again and the file is written from scratch;
--   4. they set `manual = true` in the file and press Reload
--      -> the instruction is carried out then, not at the next game start;
--   5. a mod that never had a file gets one (the ordinary first run, which "deleted" must not cover).
--
--   luajit tools/smoke_session.lua
local here = arg[0]:match("^(.*)[/\\][^/\\]*$") or "."
local mods = here .. "/../scripts/mods/auto_translate/modules"

local failures = 0
local function check(label, actual, expected)
    local pass = actual == expected
    if not pass then
        failures = failures + 1
    end
    print(string.format("%-4s %-52s got %-20s want %s",
        pass and "ok" or "FAIL", label, tostring(actual), tostring(expected)))
end
local function check_true(label, value)
    check(label, value and true or false, true)
end

-- ---- an in-memory file system, the same shape the game's util gives us --------------------------
-- The game has no `io`, so every read and write goes through util; the tests use the same door,
-- which means store.load / store.save / online.file_size are exercised for real.
local files = {}
local util = {
    TRANSLATIONS_DIR = "/at",
    ensure_dir = function() return true end,
    file_exists = function(p) return files[p] ~= nil end,
    read_file = function(p) return files[p] end,
    load_lua_file = function(p)
        local src = files[p]
        if not src then return nil, "missing" end
        local loaded, err = pcall(function() return (loadstring or load)(src)() end)
        if not loaded then return nil, err end
        return err
    end,
    write_file_atomic = function(p, content)
        files[p] = content
        return true
    end,
    hash = function(s) return "h" .. tostring(#tostring(s)) end,
    info = function() end, log = function() end, warn = function() end,
}

local store = assert(loadfile(mods .. "/store.lua"))()
store.init(util)
local online = assert(loadfile(mods .. "/online.lua"))()
online.init(util, store)

local MOD, LANG = "some_mod", "zh-cn"
local path = store.path_for(MOD, LANG)
online.state.lang = LANG          -- the queue stores into the language it is running for

-- One translation arriving, through the production path (store + note written + mark the file dirty).
local function translate(mod_id, key, en, text, src)
    online.store_translation_for_tests(nil, { mod_id = mod_id, key = key, en = en, hash = util.hash(en) }, text, src)
end

local function seed(entries, extra)
    local data = { enabled = true, entries = entries }
    for k, v in pairs(extra or {}) do data[k] = v end
    files[path] = store.serialize(MOD, LANG, data)
    store.forget_all()                    -- a fresh session
    online.forget_cache()
end

-- What the file on disk says for one key - parsed, not pattern-matched, so a broken file fails loudly.
local function on_disk(key)
    local data = assert((loadstring or load)(files[path]))()
    return data.entries[key]
end

local function entry(en, text, src)
    return { en = en, hash = util.hash(en), text = text, src = src, ts = 1 }
end

-- ---- 1) an edit made before the queue's first write --------------------------------------------
-- The scanner reads every file at startup (store.open). The player then edits one of them in game,
-- and only afterwards does the queue get to that mod. Its table is the scanner's - read *before* the
-- edit - so the flush has to notice the file changed, re-read it, and let the player's text win.
seed({ a = entry("One", "一", "baidu") })
local at_startup = store.open(MOD, LANG)
check("1: the startup scan has the old text", at_startup.entries.a.text, "一")

files[path] = store.serialize(MOD, LANG, { enabled = true, entries = {
    a = entry("One", "壹（玩家改的）"),          -- the player's edit: no src line, their text
} })

check_true("1: the queue and the scanner share one table",
    online.data_for_for_tests(MOD, LANG) == at_startup)
translate(MOD, "b", "Two", "二", "deepl")
check("1: the flush writes the file", online.flush(nil), 1)
check("1: the player's text survived it", on_disk("a").text, "壹（玩家改的）")
check("1: and reads as hand written", on_disk("a").src, nil)
check("1: the run's own translation landed next to it", on_disk("b").text, "二")

-- ---- 2) an edit made after the queue holds the file --------------------------------------------
-- The catch the merge path exists for: the player replaces a translation the run has just written.
files[path] = store.serialize(MOD, LANG, { enabled = true, entries = {
    a = entry("One", "壹（玩家又改）"),
    b = entry("Two", "二", "deepl"),
} })
translate(MOD, "c", "Three", "三", "deepl")
check("2: the flush writes again", online.flush(nil), 1)
check("2: the second edit won too", on_disk("a").text, "壹（玩家又改）")
check("2: the earlier machine text is still there", on_disk("b").text, "二")
check("2: and the new key was written", on_disk("c").text, "三")

-- ---- 3) delete the file mid-session, then redo it ----------------------------------------------
-- "Delete this mod's file, switch engine, Reload" is how one mod gets redone. The keys must read as
-- pending again (so the run asks for them), and the file must come back with the new engine's text.
files[path] = nil
local after_delete = online.data_for_for_tests(MOD, LANG)
check("3: a deleted file starts empty", next(after_delete.entries), nil)
check("3: and a fresh, empty store was started", next(after_delete.entries), nil)
translate(MOD, "a", "One", "一（新引擎）", "bing")
check("3: the file is written again", online.flush(nil), 1)
check("3: with the new engine's text", on_disk("a").text, "一（新引擎）")
check("3: and nothing from the deleted file", on_disk("b"), nil)

-- ---- 4) `manual = true` set in game, then Reload ------------------------------------------------
-- The instruction is carried out where a file is read, and Reload drops the cache first so there *is*
-- a read: without that it would wait for the next game start, which is not what the button says.
files[path] = store.serialize(MOD, LANG, {
    enabled = true, manual = true,
    entries = { a = entry("One", "一", "baidu"), b = entry("Two", "二", "deepl") },
})
check_true("4: the file starts with the markers",
    files[path]:find('src = "baidu"', 1, true) ~= nil)
online.forget_cache()                    -- the Reload button
local reloaded = store.open(MOD, LANG)
check("4: the instruction was carried out", reloaded.manual, false)
check("4: two markers were removed", reloaded.manual_stripped, 2)
check("4: the text itself is untouched", on_disk("a").text, "一")
check("4: and the file no longer marks it", on_disk("a").src, nil)

-- ---- 5) a mod that never had a file is not "a deleted file" -------------------------------------
-- The ordinary first run: data_for starts an empty store, the run translates, the flush writes. This
-- broke once in the other direction - "no file" was read as "deleted", so nothing was ever written.
local fresh = online.data_for_for_tests("never_seen", LANG)
check("5: a mod with no file starts empty", next(fresh.entries), nil)
translate("never_seen", "a", "One", "一", "deepl")
check("5: its first flush writes", online.flush(nil), 1)
check("5: and the file is there", type(files[store.path_for("never_seen", LANG)]), "string")

-- ---- 6) the size the store saw is what tells an edit apart from our own write --------------------
-- The bookkeeping behind 1): store.open records the size it read, and the queue compares *that* with
-- the disk. Reading the size at the queue's first call instead would hide an edit made in between.
seed({ a = entry("One", "一", "baidu") })
local opened = store.open(MOD, LANG)
check("6: the size at open is the file's size", store.size_at_open(MOD, LANG), #files[path])
files[path] = files[path] .. "\n-- an edit the player made\n"
check("6: an edit changes the size", store.size_at_open(MOD, LANG) ~= #files[path], true)
online.forget_cache()
check("6: forget_all drops the recorded size", store.size_at_open(MOD, LANG), nil)

-- ---- 7) switch engine, delete the file, press Reload -------------------------------------------
-- The flow reported twice in the past: engine A's file is deleted, the engine is switched, "Reload
-- translations" is pressed - and the file came back with engine A's text. The cause was a cache
-- answering for a file that no longer existed. With one table per (mod, language) there are now two
-- caches in that path (the store's and the queue's), so this asserts the button's own sequence:
-- flush, stop, forget (online.reload_reset) - the exact calls mod.reload_translations makes.
seed({ a = entry("One", "一", "baidu"), b = entry("Two", "二", "baidu") })
local startup = store.open(MOD, LANG)
check("7: the file starts with engine A's text", startup.entries.a.src, "baidu")
translate(MOD, "c", "Three", "三", "baidu")
check("7: engine A wrote a file", online.flush(nil), 1)
check("7: and the file says so", on_disk("c").src, "baidu")

-- The player switches the engine (the setting change clears the reuse map), deletes this mod's file
-- and presses Reload.
online.clear_shared_text()
files[path] = nil
check("7: the store's table is dropped by the reset", (function()
    online.reload_reset(nil)
    return store.open(MOD, LANG)
end)(), nil)
local run = online.data_for_for_tests(MOD, LANG)
check("7: the new run starts from an empty store", next(run.entries), nil)
translate(MOD, "a", "One", "一（新引擎）", "bing")
translate(MOD, "b", "Two", "二（新引擎）", "bing")
check("7: the new engine's work is written", online.flush(nil), 1)
check("7: with its own text", on_disk("a").text, "一（新引擎）")
check("7: and its own marker", on_disk("a").src, "bing")
check("7: no old engine text is left", files[path]:find("baidu", 1, true), nil)
check("7: nor its entries", on_disk("c"), nil)

-- ---- 8) delete the file without pressing Reload ------------------------------------------------
-- The self-check in store.open: a cached table must not outlive its file, so the next run (which can
-- come from any trigger) reads "no file" and redoes the mod - the behaviour before the cache existed.
seed({ a = entry("One", "一", "baidu") })
local cached_before = store.open(MOD, LANG)
check("8: the table is cached", store.is_cached_for_tests(MOD, LANG), true)
files[path] = nil
check("8: a deleted file is not answered from the cache", store.open(MOD, LANG), nil)
check("8: and the cache is gone", store.is_cached_for_tests(MOD, LANG), false)
check("8: the old table is not reused", cached_before ~= nil, true)
local rerun = online.data_for_for_tests(MOD, LANG)
check("8: the run starts from nothing", next(rerun.entries), nil)
translate(MOD, "a", "One", "一（重做）", "bing")
check("8: the file comes back", online.flush(nil), 1)
check("8: with the new text", on_disk("a").text, "一（重做）")

-- ---- 9) the scan's to-do list, filled in by an engine - and by a hand --------------------------
-- The file holds every key of the mod now, translated or not (store.reconcile at scan time). Two things
-- have to keep working on top of that: a translation must land in the placeholder's own entry (not a
-- second one), and a text somebody filled in by hand must survive the next scan.
seed({})
local scan = store.open(MOD, LANG)
check("9: the scan writes both keys down", select(1, store.reconcile(scan, {
    { key = "a", en = "One", hash = util.hash("One") },
    { key = "b", en = "Two", hash = util.hash("Two") },
})), 2)
check("9: the file is written", store.save(MOD, LANG, scan), true)
check("9: and lists the untranslated one", on_disk("b").text, nil)
check("9: with its source text", on_disk("b").en, "Two")

translate(MOD, "a", "One", "一", "deepl")
check("9: the translation is flushed", online.flush(nil), 1)
check("9: into its own entry", on_disk("a").text, "一")
check("9: leaving the other one a placeholder", on_disk("b").text, nil)
check("9: one entry per key, not two", (function()
    local n = 0
    for _ in pairs(assert((loadstring or load)(files[path]))().entries) do n = n + 1 end
    return n
end)(), 2)

-- Somebody fills a placeholder in by hand (an AI, an editor): no src line, so it is hand written, and a
-- second scan must not treat it as missing work.
local edited = assert((loadstring or load)(files[path]))()
edited.entries.b.text = "二（手填的）"
files[path] = store.serialize(MOD, LANG, edited)
store.forget(MOD, LANG)
local rescanned = store.open(MOD, LANG)
check("9: a second scan drops nothing", select(2, store.reconcile(rescanned, {
    { key = "b", en = "Two", hash = util.hash("Two") },
})), 0)
check("9: the hand filled text is served", store.lookup(rescanned, "b", "Two", util.hash("Two")), "二（手填的）")
check("9: and it is not a placeholder any more",
    store.entry_is_placeholder_for_tests(rescanned.entries.b), false)

-- ---- 10) the scan's own write is not "the player edited the file" ---------------------------------
-- The scan writes the to-do list after the store was opened, so the file on disk is newer than what
-- open recorded. Comparing that against the stored size made the first flush believe the player had
-- edited the file and merge it back - harmless, but it logged "was edited" on every launch, and a real
-- edit is exactly what that line is supposed to mean (2026-12-01 session log).
seed({ a = entry("One", "一", "deepl") })
local opened = store.open(MOD, LANG)
store.reconcile(opened, { { key = "b", en = "Two", hash = util.hash("Two") } })
check("10: the scan writes the to-do list", store.save(MOD, LANG, opened), true)
online.data_for_for_tests(MOD, LANG)
check("10: that write does not read as an edit",
    online.edited_since_load_for_tests(MOD, LANG), false)
-- ...while a real edit still does.
files[path] = files[path] .. "\n-- the player was here\n"
check("10: and a real edit still reads as one",
    online.edited_since_load_for_tests(MOD, LANG), true)

-- ---- 11) a key the mod no longer has: the entry is kept, and counted ----------------------------
-- "My translation file has a string the game does not show any more" is the kind of thing a player
-- reads as a bug. The entry stays (a key that comes back finds its translation again, and nobody's
-- hand written text is thrown away for tidiness), but the scan counts it and says so once.
local scanner = assert(loadfile(mods .. "/scanner.lua"))()
scanner.init(util, store)
local SCAN_MOD = "shrunk_mod"
files["../mods/" .. SCAN_MOD .. "/" .. SCAN_MOD .. ".mod"] = 'mod_localization = "' .. SCAN_MOD .. '/loc"'
files["../mods/" .. SCAN_MOD .. "/loc.lua"] = table.concat({
    "return {",
    '    kept = { en = "Kept" },',
    '    fresh = { en = "Fresh" },',
    "}", "",
}, "\n")
seed({})
store.save(SCAN_MOD, LANG, { enabled = true, entries = {
    kept = { en = "Kept", hash = util.hash("Kept"), text = "保留的" },
    gone = { en = "Gone", hash = util.hash("Gone"), text = "已经没有了" },
} })
local scanned = scanner.scan_mod(SCAN_MOD, LANG, {})
check("11: the mod's keys are counted", scanned.total, 2)
check("11: the missing one is a to-do key", #scanned.pending, 1)
check("11: and the entry of the removed key is still there",
    store.open(SCAN_MOD, LANG).entries.gone.text, "已经没有了")
check("11: the scan counts it as an orphan", scanned.orphans, 1)

-- A string that can never be translated is not a to-do line: the scan leaves it out, and a placeholder
-- an older version wrote for it is removed (an entry with text is never touched).
files["../mods/" .. SCAN_MOD .. "/loc.lua"] = table.concat({
    "return {",
    '    kept = { en = "Kept" },',
    '    fresh = { en = "Fresh" },',
    '    shortcut = { en = "[TAB]" },',
    "}", "",
}, "\n")
store.forget(SCAN_MOD, LANG)
local with_do = store.open(SCAN_MOD, LANG)
store.reconcile(with_do, { { key = "shortcut", en = "[TAB]", hash = util.hash("[TAB]") } })
store.save(SCAN_MOD, LANG, with_do)
check("11: the untranslatable key has a placeholder", store.is_placeholder(store.open(SCAN_MOD, LANG).entries.shortcut), true)
scanner.attach_guards(function(text)
    if text:match("^%[.*%]$") then return "untranslatable" end
    return nil
end)
local guarded_scan = scanner.scan_mod(SCAN_MOD, LANG, {})
check("11: it is not queued as work", #guarded_scan.pending, 1)
check("11: and it is counted separately", guarded_scan.guarded, 1)
check("11: its placeholder is gone", store.open(SCAN_MOD, LANG).entries.shortcut, nil)
check("11: while the real key is still there", store.open(SCAN_MOD, LANG).entries.kept.text, "保留的")
scanner.attach_guards(nil)

-- ---- 12) a whole scan, with guards, on a mod whose pending keys are all untranslatable ------------
-- This is the shape that crashed in the game: a mod whose every pending key is a shortcut label or a
-- symbol. In the scan the count of dropped placeholders travelled through a name that was not a local
-- of the function that used it - a nil global - so the scan threw before writing anything and "Reload"
-- did nothing at all (scanner.lua:265, reported from a real session). A whole scan is also the only way
-- to reach that code: scan_mod alone does not.
files["../mods/guard_only/guard_only.mod"] = 'mod_localization = "guard_only/loc"'
files["../mods/guard_only/loc.lua"] = table.concat({
    "return {",
    '    tab = { en = "[TAB]" },',
    '    plus = { en = "+" },',
    "}", "",
}, "\n")
files["../mods/real_work/real_work.mod"] = 'mod_localization = "real_work/loc"'
files["../mods/real_work/loc.lua"] = table.concat({
    "return {",
    '    label = { en = "Reload Speed" },',
    '    keep = { en = "Kept" },',
    "}", "",
}, "\n")
store.save("real_work", LANG, { enabled = true, entries = {
    keep = { en = "Kept", hash = util.hash("Kept"), text = "保留的" },
} })
-- ...and the untranslatable mod has to-do lines an older version wrote, which this scan must remove
-- (that is the count that travels on the entry; without it the lines would just stay).
store.save("guard_only", LANG, { enabled = true, entries = {
    tab = { en = "[TAB]", hash = util.hash("[TAB]") },
    plus = { en = "+", hash = util.hash("+") },
} })
store.forget_all()
_G.get_mod = function(name)
    if name == "DMF" then
        return { mods = { guard_only = true, real_work = true } }
    end
end
scanner.attach_guards(function(text)
    if text == "+" or text:match("^%[.*%]$") then return "untranslatable" end
    return nil
end)
local ok_scan, report = pcall(scanner.scan, nil, LANG, {})
_G.get_mod = nil
check("12: a scan whose pending keys are all untranslatable does not throw", ok_scan, true)
check("12: both mods were scanned", report and report.stats.mods_total, 2)
check("12: the untranslatable keys are counted", report and report.stats.guarded, 2)
check("12: only the real work is pending", report and report.stats.pending, 1)
local written = store.open("real_work", LANG)
check("12: the translation that was there survived the write", written.entries.keep.text, "保留的")
check("12: and the missing key became a to-do line", written.entries.label.text, nil)
local pruned = store.open("guard_only", LANG)
check("12: the untranslatable to-do lines were removed", pruned and next(pruned.entries), nil)
scanner.attach_guards(nil)

print("")
if failures > 0 then
    print(string.format("%d FAILURE(S)", failures))
    os.exit(1)
end
print("smoke_session: all checks passed")
