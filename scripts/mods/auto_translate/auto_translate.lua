-- auto_translate.lua — main entry point.
--
-- Pipeline on startup (and on demand):
--   1. scan every loaded mod's localization table (DMF's registry) for the target language
--   2. look up our local translation library (translations/<language>/<modid>.lua)
--   3. inject the merged table back into DMF (in memory — original mod files untouched)
--   4. hand the remaining keys to the selected translation engine (later step)
local mod = get_mod("auto_translate")

local BASE = "auto_translate/scripts/mods/auto_translate/modules/"
local util = mod:io_dofile(BASE .. "util")

local store = mod:io_dofile(BASE .. "store")
store.init(util, mod)

local scanner = mod:io_dofile(BASE .. "scanner")
scanner.init(util, store)

local injector = mod:io_dofile(BASE .. "injector")
-- The scanner asks it whether a value was written by us or shipped by the mod's author.
scanner.attach_injector(injector)
injector.init(util, store)

-- "manual = true" is carried out where a store is read, and a store is read from three places (the
-- injector's merge, the scanner and the translation queue). Whoever gets there first does the work,
-- so the notice belongs to the store itself rather than to one of its callers - the first version
-- hung it on the injector and stayed silent when the scanner was the one that read the file.
store.set_notifier(function(mod_id, lang, stripped)
    util.info(mod, "%s [%s]: %d hand checked entr%s - engine markers removed, the file now says manual = false",
        mod_id, lang, stripped, stripped == 1 and "y" or "ies")
end)

local engines = mod:io_dofile(BASE .. "engines")
engines.init(util, store)

local glossary = mod:io_dofile(BASE .. "glossary")
glossary.init(util)

local custom = mod:io_dofile(BASE .. "custom")

local online = mod:io_dofile(BASE .. "online")
online.init(util, store, glossary, engines, injector, custom)

-- The scan asks before it writes a to-do line: a shortcut label, a symbol, a colour swatch or a string
-- that is already in the target language does not belong in the file (see online.todo_skip_reason).
-- Attached here because the rules live in the module that owns the guards.
scanner.attach_guards(function(text, lang)
    return online.todo_skip_reason(text, lang, mod:get("translate_colours") == true)
end)

-- The model downloader: owns the file sequence, the progress state and the notices; the
-- transfer itself is native (src/at_download.c).
local download = mod:io_dofile(BASE .. "download")
download.init(mod, util, online, engines)

local progress_hud = mod:io_dofile(BASE .. "progress_hud")
progress_hud.init(mod, util, online, download)
progress_hud.install(mod)

local options_refresh = mod:io_dofile(BASE .. "options_refresh")
-- The injector's localization tables are handed over: a mod's name key is found in there by value
-- (see options_refresh.name_key_for), because every mod picks its own key name.
options_refresh.init(util, injector.tables)
options_refresh.install_hook(mod)

-- The settings screen builds its mod list and toggles from copies of the header data, so those copies
-- have to be patched on every open as well (see reapply_templates). The hook is queued by class name
-- and DMF applies it when the screen is first created, so this is a log line when it works and a log
-- line when it cannot be queued - never a warning: DMF turns warnings into notifications.
local list_refresh_ok = options_refresh.install_view_hook(mod)
if not list_refresh_ok then
    util.log(mod, "the settings list will keep its language until the game restarts")
end

-- DMF shows a checkbox's sub_widgets only while the checkbox is checked. The "Use system
-- proxy" option needs the opposite: its Proxy field is visible only while the switch is OFF
-- (and hidden/inert while the Windows system proxy is used). Wrap the visibility pass -
-- the same dmf:hook style as the options refresh above - and flip just that one field's
-- hidden flag for our widget set after DMF has run. Templates are rebuilt with the view;
-- this only touches fields that exist and only for mod_name "auto_translate".
local function install_system_proxy_visibility_hook()
    local dmf = get_mod("DMF")
    if not (dmf and type(dmf.hook) == "function") then
        util.log(mod, "proxy field visibility hook unavailable: DMF not loaded")
        return false
    end
    local ok, err = pcall(function()
        dmf:hook(dmf, "update_mod_options_visibility", function(next_func, self, options_templates, mod_name)
            local changed = next_func(self, options_templates, mod_name)
            if mod_name and mod_name ~= "auto_translate" then
                return changed
            end
            local ours = false
            local ok2, err2 = pcall(function()
                local sets = type(options_templates) == "table" and options_templates.dynamic_widget_sets or nil
                local set = type(sets) == "table" and sets.auto_translate or nil
                local widgets = set and set.widgets
                local templates = set and set.templates
                if type(widgets) ~= "table" or type(templates) ~= "table" then
                    return
                end
                local proxy_index
                for _, widget in ipairs(widgets) do
                    if widget.setting_id == "proxy" then
                        proxy_index = widget.index
                        break
                    end
                end
                local template = proxy_index and templates[proxy_index]
                if type(template) ~= "table" then
                    return
                end
                local want_hidden = mod:get("use_system_proxy") == true
                if template.hidden ~= want_hidden then
                    template.hidden = want_hidden
                    ours = true
                    util.log(mod, "proxy field %s (use_system_proxy=%s)",
                        want_hidden and "hidden" or "shown", tostring(want_hidden))
                end
            end)
            if not ok2 then
                util.log(mod, "proxy visibility hook skipped a pass: %s", tostring(err2))
            end
            return changed or ours
        end)
    end)
    if not ok then
        util.info(mod, "could not hook the proxy field visibility: %s", tostring(err))
        return false
    end
    util.log(mod, "proxy field visibility hook installed")
    return true
end
install_system_proxy_visibility_hook()

-- Language we translate INTO (configured, or the game's current language).
local function current_lang()
    return util.target_language(mod)
end

-- ---------------------------------------------------------------------------
-- Should the mod be doing anything at all?
--
-- Two switches, and the *early merge below has to honour both of them*, because that is where option
-- labels and tooltips are written - before DMF caches the localized strings. A switch that is only
-- consulted later cannot stop what the player sees:
--
--   * `apply_translation` is this mod's own master switch in its options;
--   * DMF's toggle in its mod list. `is_togglable` only adds that switch: DMF keeps loading the mod
--     and calls on_enabled/on_disabled, so respecting it is the mod's own job (dmf/modules/core/
--     events.lua documents exactly that). is_enabled() defaults to true and DMF applies the stored
--     state while it initializes, before any mod is loaded, so asking it here is safe.
--
-- Reported from the mod page: with the switch off, and with the mod disabled in DMF, translations
-- were still applied after a restart - both because this hook never asked.
-- ---------------------------------------------------------------------------
local function active()
    if not mod:get("apply_translation") then
        return false, "master switch off"
    end
    local ok, enabled = pcall(function() return mod:is_enabled() end)
    if ok and enabled == false then
        return false, "disabled in DMF"
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Early hook: every mod loaded AFTER us passes through here.
--
-- DMF loads a mod's resources as localization -> data -> script, and localizes
-- the option titles/tooltips while initializing `data` (caching them as plain
-- strings). So we merge our translations into the table right before DMF stores
-- it — otherwise option texts would stay in the source language forever.
--
-- The hook exists from the moment OUR script runs, which is why the load order
-- matters: mods loaded *after* us are covered, mods loaded *before* us are not
-- (their option texts were already localized and cached by the time this line
-- runs). They are still translated - the scan injects their runtime text and
-- options_refresh re-localizes the widgets - but the options screen has to be
-- reopened once to show it. So the right place is the top of mod_load_order.txt,
-- above every other mod. `dmf` and `base` are loaded by the game itself and must
-- not be listed there at all (the file's own header says listing them errors);
-- the descriptor declares load_after = { "dmf" } so that dependency is on record.
-- ---------------------------------------------------------------------------
local hooked = false

-- Was the mod off while the game was loading, and why? The early merge is the only chance to put
-- translations into a mod's localization table before DMF caches the option texts, so a mod that starts
-- inactive cannot merge during loading - but the runtime pass (scan + inject + options_refresh) fixes
-- the option widgets afterwards, which is the route mods loaded before us take as well. What it cannot
-- reach is text a mod cached in its own tables, so a restart can still be needed for that - and that is
-- worth saying when the mod was switched off in DMF, which is the case a player thinks of as "off".
-- nil means "not seen yet" (treated as on).
local started_disabled = nil
local started_disabled_reason = nil
local restart_notice_shown = false

local function install_hook()
    if hooked then
        return true
    end

    local dmf = get_mod("DMF")
    if not (dmf and type(dmf.hook) == "function") then
        util.warn(mod, "DMF hook API unavailable; early merge disabled")
        return false
    end

    local handler = function(next_func, target_mod, loc_table)
        local name
        if target_mod and target_mod.get_name then
            name = target_mod:get_name()
        end

        -- The first call is during loading, which is exactly when the switch state decides whether
        -- this session can merge at all: remember it, and why, before the state can change under us.
        if started_disabled == nil then
            local on, why = active()
            started_disabled = not on
            started_disabled_reason = why
        end

        -- The table is handed to the injector either way: this is the only moment DMF shows us a mod's
        -- localization table, and holding it (without writing anything) is what lets the mod translate
        -- later without re-registering the file - which DMF warns about once per mod, as a popup.
        local on = active()
        local ok, err = pcall(injector.merge, mod, name, loc_table, current_lang(), not on)
        if not ok then
            util.warn(mod, "merge error (%s): %s", tostring(name), tostring(err))
        end

        return next_func(target_mod, loc_table)
    end

    -- dmf:hook(obj, method, handler) is a colon method: use colon syntax so the
    -- implicit self (dmf) and obj (also dmf) are both passed correctly.
    local ok, err = pcall(function()
        dmf:hook(dmf, "initialize_mod_localization", handler)
    end)
    if not ok then
        util.warn(mod, "could not hook initialize_mod_localization: %s", tostring(err))
        return false
    end

    hooked = true
    util.info(mod, "early merge hook installed")
    return true
end

install_hook()

-- Scan options.
--
-- `engine` is always passed: a key the engine in use has already refused three times is
-- *parked* rather than pending, so it stops being retried on every launch (see the refusal
-- budget in modules/online.lua and store.note_refusal). Any other engine - the API, or the
-- other model - picks the key up again, which is what makes switching engines redo the work.
--
-- `redo_local` is the extra step for entries the offline model already *translated*: with
-- an online engine in use, and the option ticked, they are scanned as pending again.
-- Ticking it while a local model is selected would make the model re-translate its own
-- output on every run, so the engine being online is part of the condition, not just the box.
local function scan_opts(lang)
    local engine = engines.resolve(mod, lang)
    local opts = { engine = engine }

    if mod:get("retranslate_local") == true and engine ~= nil and not engines.is_local_engine(engine) then
        opts.redo_local = true
    end

    return opts
end

-- Pauses translation and tells the player when the selected engine is not usable
-- Nothing usable yet: tripped circuit breaker, missing local model, or missing API key.
-- (The free endpoints mean "nothing configured at all" is almost impossible now - they need
-- neither a key nor a download - so the no-engine notice only appears when even they are
-- unavailable for the target language.)
-- `quiet` is for the callers that run because a setting changed: a half-filled custom endpoint is a normal
-- state while somebody is typing into it, and a popup per cleared field is not a diagnostic, it is noise.
-- The run itself still says what is wrong (see the run_pipeline call), and the test button always does.
local function check_engine_settings(lang, quiet)
    -- tripped circuit breaker: stop hammering a failing service
    if engines.is_paused() then
        local _, _, reason = engines.failure_state()
        util.info(mod, "translation paused after repeated engine failures (last: %s)", tostring(reason))
        return false
    end

    local engine = engines.resolve(mod, lang)

    -- Nothing configured and no free provider either.
    if engine == nil then
        util.log(mod, "no translation engine is available (no model downloaded, no API key set, no free provider for this language)")
        util.popup(mod, "no_engine_available")
        return false
    end

    -- local model selected but its files are not downloaded yet
    if engines.is_local_engine(engine) and not engines.model_available(engine) then
        util.log(mod, "engine '%s' is selected but its model is not downloaded", engine)
        -- The path is part of the message, and the message now names the two ways out: the
        -- download this mod can do, or the free endpoints that need no download at all.
        util.popup(mod, "model_missing", tostring(engines.model_dir_in_use(engine)))
        return false
    end

    -- The engine has no provider that can produce this language. Storing the
    -- wrong script would be worse than storing nothing, so refuse and say why.
    local gap = engines.gap(engine, lang)
    if gap then
        util.log(mod, "engine '%s' cannot produce '%s' (would return '%s')", engine, tostring(lang), tostring(gap.actual))
        if not quiet then
            util.popup(mod, "engine_language_gap", engine, tostring(gap.actual), tostring(lang), tostring(gap.actual))
        end
        return false
    end

    if engine ~= "online_api" then
        return true
    end

    -- A described service is configured by fields, not by one key: the custom endpoint by the player's own
    -- request description, LibreTranslate by the address of an instance. What has to be checked is that
    -- configuration - a missing URL or response path is as fatal as a missing key - and neither needs a key
    -- at all.
    --
    -- This named "custom" only, so picking LibreTranslate with the API engine asked for a key that does not
    -- exist and translation never started. services.described() is now the one place that answers it.
    local provider = engines.api_provider(mod)
    if provider == "custom" then
        if not custom then
            return true
        end
        local spec = custom.spec(mod)
        local problem = custom.problem(spec)
        if not problem then
            return true
        end
        util.log(mod, "the %s service is not usable: %s", tostring(provider), problem)
        if not quiet then
            if problem == "custom_url_invalid" then
                util.popup(mod, problem, tostring(spec.url))
            else
                util.popup(mod, problem)
            end
        end
        return false
    end

    local key = mod:get("online_api_key")
    if type(key) == "string" and key ~= "" then
        return true
    end

    util.log(mod, "engine 'online_api' is selected but no API key is set")
    if not quiet then
        util.popup(mod, "api_key_missing")
    end
    return false
end

local function glossary_report(lang)
    local ok, err = glossary.load()
    if not ok then
        util.warn(mod, "glossary unavailable: %s", tostring(err))
        return
    end
    util.info(
        mod,
        "glossary: %d term(s) total, %d usable for '%s'",
        glossary.total(), glossary.count(lang), lang
    )
end

-- Everything stops, and what was merged into other mods' tables is taken back out. Used by both
-- switches: the mod's own master switch and DMF's toggle. The mods whose option texts the game has
-- already drawn keep them until the screen is rebuilt, which is why the options screen is marked
-- stale (and why the log says so).
local function stand_down(reason)
    online.flush(mod)
    online.stop(mod)
    local ok, removed = pcall(injector.unapply, mod)

    -- Put the original text back on the options screen. The widget titles and tooltips were localised
    -- (and cached as strings) while each mod's data initialized, so removing our values from the
    -- localization tables is not enough on its own: the widgets still hold the finished translation.
    -- options_refresh kept the original keys, so re-localising now resolves to the source language
    -- again (DMF falls back to `en` once the target-language entry is gone). The screen rebuilds on
    -- the next open, because clearing its cached templates while it is open breaks its own callbacks.
    local restored, restored_names = 0, 0
    if ok then
        local rok, count, names = pcall(options_refresh.reapply, mod)
        restored = (rok and tonumber(count)) or 0
        restored_names = (rok and tonumber(names)) or 0
    end
    options_refresh.mark_stale(mod)

    if ok then
        util.info(mod, "translation stopped (%s): took back %s injected key(s), restored %d option string(s) and %d mod name(s); reopen the options screen to see it%s",
            reason, tostring(removed), restored, restored_names,
            list_refresh_ok and "" or " (the mod list on the left needs a restart)")
    else
        util.warn(mod, "translation stopped (%s), but taking the injected text back failed: %s (a restart clears it)",
            reason, tostring(removed))
    end
end

-- Set when the "Test the online engine" button stopped a run, cleared when that run has been started again.
--
-- online.probe() stops the queue so its reply cannot be read as a translation's, which is right - but it used to
-- leave the run stopped, so testing a provider mid-run ended the translation and only toggling the switch got it
-- going again (reported by the user). The resume goes through the same entry point the switch uses, because
-- online.start() alone cannot queue anything: it needs a scan report.
local resume_after_test = false


local function run_engine_test()
    local was_running = online.is_running()
    online.probe(mod, current_lang())
    -- Only when the test actually stopped a run: a test refused as "busy" never touched the queue.
    if was_running and not online.is_running() then
        resume_after_test = true
    end
end

local function run_pipeline(reason, quiet)
    -- Any deliberate start (the switch, Reload) supersedes a pending "resume after the test", so the frame loop
    -- does not start a second run once this one finishes.
    resume_after_test = false
    local on, why = active()
    if not on then
        util.info(mod, "nothing to do: %s (%s)", why, reason)
        return
    end

    -- The mod was off while the game loaded, so the early merge never ran and DMF cached the option
    -- texts of the mods it loaded in the source language. That does NOT mean nothing can be done: the
    -- runtime pass injects the translations and options_refresh re-localises the widgets, which is the
    -- same route mods loaded before us take. What it cannot reach is text a mod cached in its own
    -- tables, so the work runs either way and the notice is only for the case that started *disabled in
    -- DMF* - the one a player thinks of as "the mod was off", and the one where a restart may still be
    -- needed for such text. A mod that was merely not applying (its own switch off) is not worth a
    -- notice: it starts translating the moment the switch goes on.
    if started_disabled and started_disabled_reason == "disabled in DMF" and not restart_notice_shown then
        restart_notice_shown = true
        util.popup(mod, "enable_restart_needed")
        util.info(mod, "started disabled in DMF: translating now, a restart may still be needed for text a mod cached while loading (%s)",
            reason)
    end

    local lang = current_lang()
    if lang == "en" then
        util.info(mod, "target language is English; installed mods are English already, nothing to do")
        return
    end

    glossary_report(lang)

    local report = scanner.scan(mod, lang, scan_opts(lang))
    local st = report.stats

    if report.error then
        util.warn(mod, "scan failed: %s", report.error)
        return
    end

    util.info(
        mod,
        "scan (%s) [%s]: mods=%d keys=%d already=%d ready=%d pending=%d stale=%d skipped=%d guarded=%d",
        reason, lang, st.mods_total, st.keys_total, st.already, st.ready, st.pending, st.stale, st.skipped,
        st.guarded or 0
    )
    if st.redo > 0 then
        -- Say it out loud: these are requests against the API quota, and the number is
        -- the whole reason the option exists.
        util.info(mod, "%d key(s) translated by the offline model will be translated again by '%s'",
            st.redo, tostring(engines.resolve(mod, lang)))
    end

    -- The total alone does not say whether a run will take a minute or an hour, so
    -- name the mods the work actually sits in.
    local waiting = {}
    for _, entry in ipairs(report.mods) do
        if #entry.pending > 0 then
            waiting[#waiting + 1] = { name = entry.name, n = #entry.pending }
        end
    end
    table.sort(waiting, function(a, b)
        return a.n > b.n
    end)

    if #waiting > 0 then
        local parts = {}
        for i = 1, math.min(#waiting, 12) do
            parts[#parts + 1] = string.format("%s=%d", waiting[i].name, waiting[i].n)
        end
        util.info(mod, "pending by mod (%d mod(s)): %s%s",
            #waiting, table.concat(parts, ", "),
            #waiting > 12 and string.format(", ... and %d more", #waiting - 12) or "")
    end

    local injected = injector.apply(mod, report, lang)

    -- The option widgets are built from strings DMF cached while the mods loaded, so writing the
    -- translations into the localization tables does not reach them: re-localise from the recorded
    -- keys and have the screen rebuilt. Without this, switching the master switch back on translated
    -- plenty of runtime text but the options screen only changed after some other action re-localised
    -- it - which is what made it look like the switch needed a second click.
    if injected > 0 then
        local ok, refreshed = pcall(options_refresh.reapply, mod)
        if ok and tonumber(refreshed) and tonumber(refreshed) > 0 then
            options_refresh.mark_stale(mod)
            util.info(mod, "%d option string(s) re-localised; the options screen rebuilds on the next open",
                tonumber(refreshed))
        end
    end

    local saved = injector.flush(mod, lang)
    if saved > 0 then
        util.info(mod, "saved %d translation file(s) with backfilled source hashes", saved)
    end

    if mod:get("auto_translate_enabled") then
        if check_engine_settings(lang, quiet) then
            -- One queue driver for every engine. The offline model goes through
            -- online.start() as well; only the way a string travels differs (a
            -- submit/poll pair in the core instead of an HTTP job). Keeping both on
            -- one path is what keeps the anti-misalignment guards in one place.
            local started, why = online.start(mod, report, lang)
            if not started then
                if why then
                    util.info(mod, "translation was not started: %s", tostring(why))
                else
                    util.info(mod, "translation was not started (see the warnings above)")
                end
            end
        else
            util.info(mod, "translation paused: the selected engine is not usable yet")
        end
    else
        util.info(mod, "auto translation paused by setting; %d key(s) left pending", st.pending)
    end
end

-- Per-frame driver for the translation queue (one request in flight at a time).
-- DMF calls this every frame once the mod is loaded.
local injected_upto = 0

local function reinject_finished()
    local lang = current_lang()
    -- The same options as the run that fills the queue, or an entry marked for a redo
    -- would look "ready" here and never be injected while it is being translated.
    local report = scanner.scan(mod, lang, scan_opts(lang))
    if report.error then
        return
    end
    injector.apply(mod, report, lang)
    injector.flush(mod, lang)
    util.info(mod, "re-injected %d newly translated key(s); no restart needed", report.stats.ready)
end

function mod.update(dt)
    -- A mod that has been switched off (its own master switch, or DMF's toggle) does nothing: no
    -- queue to advance.
    if not active() then
        return
    end

    -- Pick the run back up once the test's reply has been handed in. Done in the frame loop rather than in a
    -- reply handler because a test can end in several ways (transport error, HTTP error, a lost placeholder).
    if resume_after_test and not online.busy() and not online.is_running() then
        resume_after_test = false
        local rok, rerr = pcall(run_pipeline, "resumed after the engine test", true)
        if rok then
            util.info(mod, "resumed the run the engine test interrupted")
        else
            util.info(mod, "could not resume after the engine test: %s", tostring(rerr))
        end
    end

    local ok, err = pcall(online.update, mod, dt)
    if not ok then
        util.warn(mod, "online update error: %s", tostring(err))
        return
    end

    -- The transfer runs on its own thread in the core; this only advances the file
    -- sequence and the progress the HUD reads.
    local dok, derr = pcall(download.update, mod)
    if not dok then
        util.warn(mod, "download update error: %s", tostring(derr))
    end

    -- Newly translated keys only reach the game once the merged table is pushed
    -- back into DMF again, so do that when the queue drains.
    local status = online.status()
    if status.finished and status.done > injected_upto then
        injected_upto = status.done
        local iok, ierr = pcall(reinject_finished)
        if not iok then
            util.warn(mod, "could not re-inject finished translations: %s", tostring(ierr))
        end
        -- Pick up the mod names / settings texts the run produced. The options
        -- screen is only asked to rebuild when one of them really changed: a run
        -- that only touched text a mod looks up at runtime needs no rebuild at all,
        -- and once the work is finished nothing here fires again.
        local refreshed = 0
        pcall(function()
            refreshed = options_refresh.reapply(mod)
        end)
        if refreshed > 0 then
            options_refresh.mark_stale(mod)
            util.info(mod, "%d option string(s) refreshed; close and reopen the options screen to see them", refreshed)
        end
    end

end

-- DMF calls this once every mod has finished loading (localization registry ready).
function mod.on_all_mods_loaded()
    -- Quiet as well: nothing was pressed, and the reason is in the log either way.
    local ok, err = pcall(run_pipeline, "startup", true)
    if not ok then
        util.warn(mod, "startup pipeline error: %s", tostring(err))
    end
end

-- Mod options: "Reload translation files"
function mod.reload_translations()
    -- keep whatever has already been translated before tearing the queue down
    -- Save, stop, and forget everything read from disk (online.reload_reset): Reload means "read the
    -- files again", and the store keeps one table per (mod, language) for the whole session - without
    -- the reset a file the player deleted would still be answered from the table read at startup, and
    -- the old engine's text would come back.
    local flushed = online.reload_reset(mod)
    engines.reset(mod) -- give a paused engine another chance
    glossary.load(true)
    if flushed > 0 then
        util.info(mod, "saved %d translation file(s) before reloading", flushed)
    end
    local ok, err = pcall(run_pipeline, "manual reload")
    if not ok then
        util.warn(mod, "reload error: %s", tostring(err))
        return
    end

    -- DMF turned the option titles into plain strings while the game was starting,
    -- so re-localise them from the keys recorded at that moment. Only ask for a
    -- rebuild when something actually changed - with nothing new to show, clearing
    -- the cached options would be pure waste.
    local refreshed = options_refresh.reapply(mod)
    if refreshed > 0 then
        options_refresh.mark_stale(mod)
        util.info(mod, "re-applied %d option string(s); close and reopen the options screen to see them", refreshed)
        if type(mod.notify) == "function" then
            pcall(mod.notify, mod, mod:localize("reload_done", refreshed))
        end
    else
        util.info(mod, "no option text needed re-applying; the options screen is left as it is")
    end
end

-- Mod options: "Refresh network connection"
--
-- The recovery path for the case this button was asked for: the game started before the VPN /
-- proxy was ready (or the proxy was switched off for a moment), three requests failed, and the
-- services were written off as "unreachable this session". Reload does not forget that verdict,
-- so the only cure used to be restarting the game. This forgets the verdict, resets the engine
-- breaker / cooldown / pace and runs the pipeline again. The native core reads the explicit mod
-- proxy option on every request and never uses the Windows system proxy. Pending entries keep
-- their translation files; nothing is deleted.
function mod.refresh_network()
    online.flush(mod)
    online.stop(mod)
    local cleared = online.refresh_network(mod)
    util.info(mod, "network refreshed: cleared %d session verdict(s); retrying with the current proxy settings", tonumber(cleared) or 0)
    local ok, err = pcall(run_pipeline, "network refreshed")
    if not ok then
        util.warn(mod, "network refresh error: %s", tostring(err))
    end
end

-- Mod options: "Test proxy".
-- Sends one tiny request through the route currently selected by the proxy options and
-- reports whether that route works (direct, explicit proxy, or Windows system proxy).
function mod.test_proxy()
    online.test_proxy(mod)
end

-- Mod options: "Test the online engine".
--
-- One sample string through the configured service, with the request, the status and the
-- reply in the chat. A custom endpoint has nine fields and every mistake in them looks the
-- same from the outside ("translation failed"), so this is what makes it configurable at
-- all.
function mod.test_custom_api()
    if online.busy() then
        -- Hand it to the queue driver, which sees the gap between requests. It inserts the test's request between
        -- the run's own, so the run is never stopped and its counters keep counting: nothing to resume afterwards.
        online.request_test(mod, current_lang())
        util.info(mod, "a request is in flight; the test runs as soon as it finishes")
        return
    end
    run_engine_test()
end

-- Mod options: "Clear local translations" (only the current target language)
-- Opens the folder this language's translation files live in.
--
-- The files are plain Lua, one per mod, and an entry without a `src` marker is treated as hand written
-- (never overwritten while its source text is unchanged) - so the folder is what a player needs when
-- the point is to fix a translation by hand, or to hand the files to something else and drop the
-- result back. Opening it is best effort: when the shell will not take the request the log carries the
-- full path, because that is the part the player cannot guess.
function mod.open_translation_folder()
    local lang = current_lang()
    local dir = util.translations_dir_for(lang)

    -- By target language: the folder that already holds this language's files is opened, and a
    -- language that has none yet gets one - the button is for dropping files in, so an empty folder is
    -- the useful answer rather than a path that does not exist. Which of the three happened is logged,
    -- and the check after ensure_dir is what keeps that line honest: ensure_dir is best effort.
    if util.dir_exists(dir) then
        util.info(mod, "opening the '%s' translation folder", tostring(lang))
    else
        util.ensure_dir(dir)
        if util.dir_exists(dir) then
            util.info(mod, "created the '%s' translation folder (nothing translated into it yet)", tostring(lang))
        else
            -- Should not happen (the parent is part of the mod), but opening a path that is not there
            -- would just raise the shell's SE_ERR_FNF again.
            util.info(mod, "no '%s' translation folder and it could not be created; opening the parent", tostring(lang))
            dir = util.TRANSLATIONS_DIR
        end
    end

    -- util.open_folder turns this into an absolute path itself: the shell does not resolve our
    -- relative ones (see there).
    local ok, why = util.open_folder(dir)
    if not ok then
        dir = util.TRANSLATIONS_DIR
        ok, why = util.open_folder(dir)
    end

    local full = util.absolute_path(dir)
    if ok then
        util.info(mod, "opened the translation folder: %s", full)
        return
    end

    -- One notice, and it carries the path: this is a button the player pressed, so silence would just
    -- look like a broken button.
    util.info(mod, "could not open the translation folder (%s): %s", tostring(why), full)
    util.popup(mod, "open_folder_failed", full)
end

-- Mod options: "Clear machine translations".
--
-- The button throws away what an engine wrote and has it redone ("rebuilt on demand"). It must not
-- be the one path in the mod that destroys the player's own text: a hand written entry is protected
-- everywhere else (modules/store.lua), so a file that still holds one is rewritten with just those,
-- and only a file that holds none is removed - which is what this used to do to every file.
--
-- A file the player disabled (`enabled = false`) or one that does not parse is left completely
-- alone: both are the player's own state, and deleting an unreadable file would silently discard
-- text nobody can get back.
function mod.clear_cache()
    local oslib = (Mods and Mods.lua and Mods.lua.os) or os
    local lang = current_lang()
    online.stop(mod)
    online.forget_cache()
    local report = scanner.scan(mod, lang)
    local removed_files, kept_files, removed_entries, kept_entries, skipped_files = 0, 0, 0, 0, 0
    local pending_entries = 0
    for _, entry in ipairs(report.mods) do
        local path = store.path_for(entry.name, lang)
        if util.file_exists(path) then
            local data = store.load(entry.name, lang)
            if type(data) ~= "table" or data.enabled == false then
                skipped_files = skipped_files + 1
            else
                -- A file that still lists keys to translate is kept even with no hand written entry
                -- left: the placeholders are the to-do list (store.drop_machine_entries).
                local removed, kept, kept_pending = store.drop_machine_entries(data)
                if kept + kept_pending == 0 then
                    pcall(oslib.remove, path)
                    removed_files = removed_files + 1
                else
                    store.save(entry.name, lang, data)
                    kept_files = kept_files + 1
                end
                pending_entries = pending_entries + (kept_pending or 0)
                removed_entries = removed_entries + removed
                kept_entries = kept_entries + kept
            end
        end
    end
    -- The files just changed under the session's one-table-per-(mod, language) cache, and the scan
    -- above put the pre-clear tables in it: without this the next run would answer "already
    -- translated" from a file that no longer says that - and could write the cleared entries back.
    store.forget_all()
    util.info(mod, "cleared %d machine translation(s) for '%s': %d file(s) removed, %d kept with %d hand written entr(ies)%s%s",
        removed_entries, lang, removed_files, kept_files, kept_entries,
        pending_entries > 0 and string.format(" and %d key(s) still to translate", pending_entries) or "",
        skipped_files > 0 and string.format(", %d file(s) left alone (disabled or unreadable)", skipped_files) or "")
end

-- Mod options: "Clear unused translations" (maintenance).
--
-- The one action in the mod that removes *hand written* text on purpose. The file is meant to be the
-- mod's own list of strings, so an entry whose key the mod no longer has can never be shown again -
-- but it is also a translation somebody may have written by hand, which is why this is a button and
-- not part of the scan (a mod that drops a key and adds it back would lose it every time).
--
-- What it can see: the mods that are installed. A file for a mod that is not installed at all is left
-- alone - nothing here can tell "removed" from "not loaded this launch", and deleting a file whose keys
-- cannot be checked is how a player loses a translation for a mod they were about to reinstall.
function mod.clear_orphans()
    local lang = current_lang()
    online.flush(mod) -- keep whatever the run finished before touching the files
    online.stop(mod)

    local report = scanner.scan(mod, lang)
    if report.error then
        util.warn(mod, "could not look at the translation files: %s", tostring(report.error))
        util.popup(mod, "clear_orphans_failed", tostring(report.error))
        return
    end

    local removed, files, unchecked = 0, 0, 0
    for _, entry in ipairs(report.mods) do
        local data = store.open(entry.name, lang)
        if type(data) == "table" and type(entry.tbl) == "table" then
            -- Every key the mod has, whatever shape its entry is - that is what "used" means here.
            local live = {}
            for key in pairs(entry.tbl) do
                live[key] = true
            end
            local gone = store.drop_orphans(data, live)
            if gone > 0 and store.save(entry.name, lang, data) then
                removed = removed + gone
                files = files + 1
            end
        elseif type(data) == "table" then
            unchecked = unchecked + 1
        end
    end
    -- The files just changed under the session's one-table-per-(mod, language) cache.
    store.forget_all()

    util.info(mod, "cleared %d unused entr(ies) from %d file(s) for '%s'%s",
        removed, files, lang,
        unchecked > 0 and string.format("; %d file(s) could not be checked (their mod's table was not read)", unchecked) or "")
    util.popup(mod, "clear_orphans_done", removed, files)
end

-- Mod options: "Delete the model files".
--
-- One model per process means the memory of a loaded model cannot be given back, so the
-- notice says a restart is what frees it - otherwise "deleted 1.4 GB" next to an
-- unchanged memory reading looks like a lie.
function mod.delete_model()
    online.stop(mod)
    download.cancel(mod)
    local removed = download.delete(mod)
    util.info(mod, "%d model file(s) removed from %s", removed, tostring(engines.model_dir("local_base")))
    if online.model_in_memory() then
        util.info(mod, "the model loaded in this session stays in memory until the game restarts")
    end
end

-- Mod options: "Translation status" — what the queue is doing right now.
function mod.show_status()
    local s = online.status()
    local core_state, core_reason = online.core_status()

    util.info(mod, "status: running=%s finished=%s engine=%s provider=%s target=%s",
        tostring(s.running), tostring(s.finished), tostring(s.engine), tostring(s.provider), tostring(s.lang))
    util.info(mod, "queue: %d queued, %d left, %d translated (%d live), %d unchanged, %d failed, %d refused, %d skipped",
        s.queued, s.left, s.done, s.live, s.unchanged, s.failed, s.refused, s.skipped)
    if s.cooldown > 0 then
        util.info(mod, "rate limited: resuming in %d s", s.cooldown)
    end
    if s.last_error then
        util.info(mod, "last error: %s", tostring(s.last_error))
    end
    if s.disabled_providers ~= "" then
        util.info(mod, "providers dropped this session: %s", s.disabled_providers)
    end
    util.info(mod, "native core: %s (%s)", core_state, tostring(core_reason or "-"))

    -- What would be used, and whether it can actually produce the target language.
    -- This is what the old "test engine routing" button was for; with one engine
    -- and one provider the per-language table it printed had become the same row
    -- thirteen times, so only the check that can still fail is kept.
    local lang = current_lang()
    util.info(mod, "engine setting: %s -> %s", tostring(mod:get("engine")), tostring(s.engine or "(nothing available)"))

    if mod:get("engine") == "online_api" or s.engine == "online_api" then
        local key = mod:get("online_api_key")
        local has_key = type(key) == "string" and key ~= ""
        util.info(mod, "api service: %s, key: %s", tostring(mod:get("api_provider")), has_key and "set" or "MISSING")

        -- The language codes differ per provider (DeepL wants ZH-HANS where Google
        -- wants zh-CN), and an unsupported pair fails at request time - worth
        -- catching here instead.
        local ffi = Mods and Mods.lua and Mods.lua.ffi
        local handle = online.load_core(mod)
        if handle and ffi and ffi.new then
            local buffer = ffi.new("char[?]", 16)
            local ok, supported = pcall(function()
                return handle.at_online_lang_code_for(engines.api_provider(mod), lang, buffer, 16)
            end)
            if ok then
                util.info(mod, "provider language code for '%s': %s", lang,
                    supported == 1 and ("supported (" .. tostring(ffi.string(buffer)) .. ")")
                        or "NOT SUPPORTED - pick another target language or API service")
            end
        end
    end

    local message = string.format("Auto Translate: %d/%d translated, %d left", s.done, s.queued, s.left)
    if mod.echo then
        pcall(mod.echo, mod, message)
    end
end

-- Mod options: "Test glossary" — shows what the term masking does.
function mod.test_glossary()
    local lang = current_lang()
    local sample = "Keystone: Blitz — Veteran, Ogryn, Psyker, Skitarii"
    local masked, tokens = glossary.mask(sample, lang)
    local restored, missing = glossary.unmask(masked, tokens)

    util.info(mod, "glossary test [%s]:", lang)
    util.info(mod, "  source  : %s", sample)
    util.info(mod, "  masked  : %s", masked)
    util.info(mod, "  restored: %s  (missing placeholders: %d)", restored, missing)
    if mod.echo then
        pcall(mod.echo, mod, string.format("[%s] %s", lang, restored))
    end
end

-- DMF's own switch (its mod list). `is_togglable` in the descriptor is what puts it there, and DMF
-- keeps the mod loaded either way, so these two callbacks are what make the switch mean something.
--
-- The startup calls (initial_call = true) need no work: `active()` already refused the early merge
-- and `on_all_mods_loaded` runs its own check, so a mod that starts disabled starts silent.
function mod.on_disabled(initial_call)
    if initial_call then
        return
    end
    stand_down("disabled in DMF")
end

function mod.on_enabled(initial_call)
    if initial_call then
        return
    end
    local ok, err = pcall(run_pipeline, "enabled in DMF")
    if not ok then
        util.warn(mod, "could not start after being enabled in DMF: %s", tostring(err))
    end
end

mod.on_setting_changed = function(setting_id)
    if setting_id == "download_model" then
        -- The switch is the control: on starts (or continues) the transfer, off cancels it
        -- and keeps whatever arrived. Both halves say what happened, because a 1.4 GB
        -- download that appears to do nothing is indistinguishable from a broken one.
        if mod:get("download_model") then
            download.start(mod)
        else
            download.cancel(mod)
        end
    elseif setting_id == "model_mirror" then
        -- Only affects the *next* transfer; a running one keeps the host it started with.
        util.info(mod, "model downloads will start from %s",
            mod:get("model_mirror") == false and "huggingface.co" or "hf-mirror.com")
    elseif setting_id == "model_threads" then
        -- The thread count is fixed when the model is loaded (CTranslate2 takes it in the
        -- replica pool), so this one cannot be rebuilt into effect like the others: the
        -- model has to be loaded again, which only happens on the next launch. Saying that
        -- is the difference between "the setting did nothing" and "the setting is right,
        -- it needs a restart".
        if online.model_in_memory() then
            util.info(mod, "the core count applies after a restart (models keep their thread pool)")
            util.popup(mod, "model_restart_needed", tostring(mod:get("model_threads")))
        end
    elseif setting_id == "target_language" or setting_id == "engine"
        or setting_id == "online_api_key" or setting_id == "proxy"
        or setting_id == "use_system_proxy"
        or setting_id == "retranslate_local"
        or setting_id:sub(1, 7) == "custom_" or setting_id == "api_provider" then
        -- These all change what the queue should even contain, so stopping is not
        -- enough: the pipeline has to be rebuilt. (Previously this only stopped the
        -- queue and told the player to press "Reload", which looked like nothing
        -- happened at all.)
        if setting_id == "target_language" then
            util.info(mod, "target language set to: %s", tostring(mod:get("target_language")))
        elseif setting_id == "engine" then
            util.info(mod, "engine set to: %s", tostring(mod:get("engine")))
        elseif setting_id == "online_api_key" then
            -- a new key deserves a fresh attempt after a failure streak
            engines.reset(mod)
        end

        -- Everything this session concluded about the *previous* configuration is dropped here
        -- (online.reconfigure): the reuse map (answers carry the engine that produced them, so a key
        -- whose source was in it was "answered" without a request and kept the old wording and src),
        -- the failure breaker (a service that failed three times pauses the whole engine - the new
        -- provider would never be asked), and the rate-limit cooldown plus the learned pace (up to
        -- 300 s and a doubled interval inherited from a provider we just left).
        --
        -- `engine` picks the tier, `api_provider` the service inside it, `custom_*` re-points the
        -- generic provider at another endpoint, and `proxy` / `online_api_key` change the network
        -- route or the credentials - in every case the verdicts about the old configuration must go,
        -- or the rebuilt run would refuse to ask a service this session had already written off.
        if setting_id == "engine" or setting_id == "api_provider" or setting_id == "proxy"
            or setting_id == "use_system_proxy" or setting_id == "online_api_key"
            or setting_id:sub(1, 7) == "custom_" then
            online.reconfigure(mod)
        end

        -- Apply the proxy switch immediately as well, so the log shows the route that
        -- will be used even when translation is paused (run_pipeline will sync again when
        -- it starts, and the downloader also syncs before every download).
        if setting_id == "proxy" or setting_id == "use_system_proxy" then
            online.load_core(mod)
            online.sync_proxy(mod)
        end

        online.flush(mod)
        online.stop(mod)

        if mod:get("auto_translate_enabled") then
            -- Quiet: this is a settings change, not a run the player asked for.
            local ok, err = pcall(run_pipeline, "setting changed", true)
            if not ok then
                util.warn(mod, "could not restart after the setting change: %s", tostring(err))
            end
        else
            check_engine_settings(current_lang(), true)
        end
    elseif setting_id == "auto_translate_enabled" then
        online.flush(mod)
        online.stop(mod)
        if mod:get("auto_translate_enabled") then
            -- turning it on should start work, not wait for another button
            local ok, err = pcall(run_pipeline, "enabled")
            if not ok then
                util.warn(mod, "could not start translation: %s", tostring(err))
            end
        else
            util.info(mod, "translation stopped by setting; %d key(s) already stored", online.status().done)
        end
    elseif setting_id == "apply_translation" then
        if mod:get("apply_translation") then
            local ok, err = pcall(run_pipeline, "master switch")
            if not ok then
                util.warn(mod, "could not re-apply: %s", tostring(err))
            end
        else
            stand_down("master switch off")
        end
    end
end

util.log(mod, "framework loaded (v0.1.0, online engine wired)")
