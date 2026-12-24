-- auto_translate_data.lua
--
-- The settings are grouped into four top-level `group` widgets: General, Engine,
-- Offline model and Maintenance.
--
-- Why groups rather than a flat list: DMF's own options view draws a `group` as a section
-- header, and a top-level one (depth 0) that has real widgets under it is also what DMF's
-- built-in options tab strip pages on - so these four entries are four readable sections,
-- and become four tabs as soon as DMF decides the list is long enough to need them (it
-- shows the strip when the content overflows). Nothing here depends on another mod: no tab
-- name is declared anywhere, because the title of the group IS the tab, localized like any
-- other setting. If Alf's DMF Extensions happens to be installed it reads these same
-- headers for its own, better-looking tab bar - a bonus, never a requirement.
--
-- Everything below keeps its setting_id, so no stored value moves and no code changes.
local mod = get_mod("auto_translate")

return {
    name = mod:localize("mod_name"),
    description = mod:localize("mod_description"),
    is_togglable = true,
    options = {
        widgets = {
            -- ------------------------------------------------------------------------
            -- General: what gets translated, into what, and what is shown while it runs.
            -- ------------------------------------------------------------------------
            {
                setting_id = "group_general",
                type = "group",
                sub_widgets = {
                    {
                        setting_id = "apply_translation",
                        type = "checkbox",
                        default_value = true,
                    },
                    {
                        setting_id = "auto_translate_enabled",
                        type = "checkbox",
                        -- off by default: the first launch is for configuring engines and models
                        default_value = false,
                    },
                    {
                        setting_id = "target_language",
                        type = "dropdown",
                        default_value = "auto",
                        options = {
                            { text = "lang_auto",   value = "auto" },
                            { text = "lang_zh_cn",  value = "zh-cn" },
                            { text = "lang_zh_tw",  value = "zh-tw" },
                            { text = "lang_ja",     value = "ja" },
                            { text = "lang_ko",     value = "ko" },
                            { text = "lang_ru",     value = "ru" },
                            { text = "lang_de",     value = "de" },
                            { text = "lang_fr",     value = "fr" },
                            { text = "lang_es",     value = "es" },
                            { text = "lang_it",     value = "it" },
                            { text = "lang_pl",     value = "pl" },
                            { text = "lang_pt_br",  value = "pt-br" },
                            { text = "lang_uk",     value = "uk" },
                        },
                    },
                    {
                        setting_id = "progress_hud",
                        type = "checkbox",
                        default_value = true,
                    },
                    {
                        setting_id = "translate_colours",
                        type = "checkbox",
                        default_value = false,
                    },
                },
            },

            -- ------------------------------------------------------------------------
            -- Engine: which service does the work, and how to reach it.
            -- ------------------------------------------------------------------------
            {
                setting_id = "group_engine",
                type = "group",
                sub_widgets = {
                    {
                        setting_id = "engine",
                        type = "dropdown",
                        -- "auto" resolves to: keyed API -> free public endpoints -> downloaded
                        -- offline model. Quality decides the first two steps: the model is the
                        -- weakest option (an in-game run had 105 of 165 answers refused, and 39 more
                        -- carried numbering it invented), while the free hosts return ordinary
                        -- machine translation. The model is there so that a network which cannot
                        -- reach the free hosts still translates, and a tier whose providers have all
                        -- been dropped for the session stops counting as available.
                        -- (Selecting a local engine explicitly still pauses with a notice
                        -- when its model has not been downloaded.)
                        default_value = "auto",
                        options = {
                            { text = "engine_auto",        value = "auto" },
                            { text = "engine_online_api",  value = "online_api" },
                            { text = "engine_online_free", value = "online_free" },
                            { text = "engine_local_base",  value = "local_base" },
                        },
                    },
                    {
                        setting_id = "api_provider",
                        type = "dropdown",
                        default_value = "deepl",
                        options = {
                            -- The indices below are positions in this dropdown's `sub_widgets`, 1-based, and
                            -- DMF resolves them against the widget that owns them:
                            --   1      the preset dropdown
                            --   2..10  the nine request fields (custom endpoint only)
                            --   11     the custom endpoint's own region field
                            --   12     Azure's region field
                            --   13     the test button
                            --   14     Baidu's APP ID (the other half of its signature)
                            -- Honest naming beats counting: a wrong index hides a setting for good, and DMF
                            -- throws outright if one points at nothing.
                            { text = "api_deepl", value = "deepl",
                              show_widgets = { 13 } },
                            { text = "api_google_v2", value = "google_api",
                              show_widgets = { 13 } },
                            { text = "api_azure_v3", value = "azure",
                              show_widgets = { 12, 13 } },
                            { text = "api_baidu", value = "baidu",
                              show_widgets = { 13, 14 } },
                            { text = "api_custom", value = "custom",
                              show_widgets = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13 } },
                        },
                        -- The custom endpoint. Every field here exists because no two services
                        -- agree on anything: the URL, how the key is sent, whether the query goes
                        -- in the body or the query string, what the request looks like, and where
                        -- the translation sits in the reply. The tooltips carry the explanations
                        -- (and one example each); the labels stay short so the list is readable.
                        --
                        -- The fields are pre-filled with DeepL's real parameters, so the section
                        -- as it ships *is* a working DeepL configuration: paste the key and press
                        -- the test button. They double as the reference to edit in place for
                        -- another service - and because they are the settings' own values (not
                        -- hidden substitutions), what the box shows is exactly what is sent.
                        sub_widgets = {
                            {
                                -- Choosing a preset *writes* the nine request fields below, so what the
                                -- screen shows is what the request will send - one source of truth, and no
                                -- second place for them to drift apart. The key and the region are always
                                -- the player's: a preset is a request shape, never a credential.
                                setting_id = "custom_preset",
                                type = "dropdown",
                                default_value = "custom",
                                options = {
                                    { text = "preset_custom", value = "custom" },
                                    { text = "preset_deepl", value = "deepl" },
                                    { text = "preset_google_v2", value = "google_v2" },
                                    { text = "preset_azure_v3", value = "azure_v3" },
                                },
                            },
                            {
                                setting_id = "custom_url",
                                type = "text",
                                default_value = "https://api-free.deepl.com/v2/translate",
                                max_length = 512,
                            },
                            {
                                -- Left empty on purpose: there is no key to pre-fill, and an
                                -- empty key is meaningful for a self-hosted service. When it is
                                -- empty the API key above is used, so the DeepL defaults work
                                -- without pasting the key twice. The tooltip says so.
                                setting_id = "custom_key",
                                type = "text",
                                default_value = "",
                                max_length = 256,
                            },
                            {
                                -- DeepL's header form. The request template below therefore
                                -- carries no key.
                                setting_id = "custom_auth",
                                type = "text",
                                default_value = "Authorization: DeepL-Auth-Key {key}",
                                max_length = 256,
                            },
                            {
                                setting_id = "custom_method",
                                type = "dropdown",
                                default_value = "post",
                                options = {
                                    { text = "method_post_json", value = "post" },
                                    { text = "method_get_query", value = "get" },
                                },
                            },
                            {
                                setting_id = "custom_content_type",
                                type = "text",
                                default_value = "application/x-www-form-urlencoded",
                                max_length = 128,
                            },
                            {
                                setting_id = "custom_body",
                                type = "text",
                                -- DeepL's own parameters. Other services differ: LibreTranslate
                                -- wants q={text}&source={source}&target={target}, Google v2 a
                                -- JSON body.
                                default_value = "text={text}&source_lang={source}&target_lang={target}",
                                max_length = 1024,
                            },
                            {
                                -- Every service spells languages its own way; this is where the
                                -- player says how. The default is DeepL's spelling of the game's
                                -- languages - the same table the built-in DeepL provider uses, so
                                -- both engines agree.
                                setting_id = "custom_langs",
                                type = "text",
                                default_value = "en=EN;; zh-cn=ZH-HANS;; zh-tw=ZH-HANT;; ja=JA;; ko=KO;; ru=RU;; de=DE;; fr=FR;; es=ES;; it=IT;; pl=PL;; pt-br=PT-BR;; uk=UK",
                                max_length = 512,
                            },
                            {
                                setting_id = "custom_headers",
                                type = "text",
                                default_value = "",
                                max_length = 512,
                            },
                            {
                                setting_id = "custom_path",
                                type = "text",
                                default_value = "translations.0.text",
                                max_length = 128,
                            },
                            {
                                -- Azure wants its resource's region in a header of its own; every other
                                -- service leaves this empty.
                                setting_id = "custom_region",
                                type = "text",
                                default_value = "",
                                max_length = 64,
                            },
                            {
                                -- Azure wants its resource's region in a header of its own. Optional for a
                                -- global resource, required for a multi-service one, and harmless either
                                -- way - so it is simply sent when it is filled in.
                                setting_id = "azure_region",
                                type = "text",
                                default_value = "",
                                max_length = 64,
                            },
                            {
                                setting_id = "test_custom_api",
                                type = "button",
                                button_text = "test_custom_api",
                                function_name = "test_custom_api",
                            },
                            {
                                -- Last on purpose: appending keeps every index above it meaning what it
                                -- meant. Three times now a field went in *above* the test button while the
                                -- show_widgets numbers stayed put, which hides a setting for good - the
                                -- smoke asserts these positions by name for exactly that reason.
                                setting_id = "baidu_appid",
                                type = "text",
                                default_value = "",
                                max_length = 32,
                            },
                        },
                    },
                    {
                        setting_id = "online_api_key",
                        type = "text",
                        default_value = "",
                        max_length = 256,
                    },
                    {
                        -- Off by default: with the switch off, the Proxy field below is the only
                        -- proxy route (empty = direct). Turning it on uses the Windows system
                        -- proxy and makes the field below inert and hidden. DMF itself shows a
                        -- checkbox's sub_widgets when checked, so auto_translate.lua flips this
                        -- one checkbox's field in the visibility pass (see the hook there).
                        setting_id = "use_system_proxy",
                        type = "checkbox",
                        default_value = false,
                        sub_widgets = {
                            {
                                setting_id = "proxy",
                                type = "text",
                                default_value = "",
                                max_length = 128,
                            },
                        },
                    },
                    {
                        -- Tests the route currently selected by the checkbox above (direct, the
                        -- explicit proxy, or the Windows system proxy). Kept outside the checkbox's
                        -- sub-widgets so it remains available while "Use system proxy" is on.
                        setting_id = "test_proxy",
                        type = "button",
                        button_text = "test_proxy",
                        function_name = "test_proxy",
                    },
                    {
                        -- How long the queue waits after a service rate limit (HTTP 429) before it
                        -- tries again. The request interval doubles on its own at the same time
                        -- (online.lua), so this is only the breather a player may want to make
                        -- longer on a free plan; after three rate limits in a row the run takes the
                        -- long cooldown instead, whatever this is set to.
                        setting_id = "rate_limit_pause",
                        type = "numeric",
                        default_value = 3,
                        range = { 1, 60 },
                        decimals_number = 0,
                    },
                    {
                        -- The keyless tier is tried in a learnt order, and that order only ever came
                        -- from real translations - so the first strings of a session paid for whichever
                        -- endpoint this network cannot reach (a game log measured 2 min 19 s of
                        -- timeouts). With this on, before the first translation every free
                        -- endpoint is asked for one short string at the same time (parallel
                        -- worker threads); the queue waits and starts with the fastest
                        -- preferred responder, keeping MyMemory as a fallback even if it
                        -- answered first. A scan with nothing to translate starts no check;
                        -- the next scan that finds work does.
                        setting_id = "check_free_services",
                        type = "checkbox",
                        default_value = true,
                    },
                },
            },

            -- ------------------------------------------------------------------------
            -- Offline model: downloading NLLB-200 and how it is allowed to run.
            -- ------------------------------------------------------------------------
            {
                setting_id = "group_offline_model",
                type = "group",
                sub_widgets = {
                    {
                        -- Turning this on downloads the four model files; turning it off
                        -- cancels the transfer and keeps the part that arrived for the next
                        -- attempt.
                        setting_id = "download_model",
                        type = "checkbox",
                        default_value = false,
                    },
                    {
                        -- Which Hugging Face host to start with. The core retries the other
                        -- one once, so this is a preference, not a hard choice.
                        setting_id = "model_mirror",
                        type = "checkbox",
                        default_value = true,
                    },
                    {
                        setting_id = "delete_model",
                        type = "button",
                        button_text = "delete_model",
                        function_name = "delete_model",
                    },
                    {
                        -- How many cores one offline translation may use. The default is
                        -- min(cores/2, 8); "all" is measurably the slowest choice *and* the one
                        -- that takes the machine away from the game, but it stays selectable for
                        -- a machine where the queue matters more than the frame rate.
                        setting_id = "model_threads",
                        type = "dropdown",
                        default_value = "auto",
                        options = {
                            { text = "threads_auto", value = "auto" },
                            { text = "threads_8",    value = "8" },
                            { text = "threads_6",    value = "6" },
                            { text = "threads_4",    value = "4" },
                            { text = "threads_2",    value = "2" },
                            { text = "threads_1",    value = "1" },
                            { text = "threads_all",  value = "all" },
                        },
                    },
                    {
                        -- Offline answers are answers of last resort. With an online engine
                        -- selected, ticking this scans the entries a local model wrote as
                        -- pending again, so adding an API key later really does replace them -
                        -- otherwise the store keeps them forever and a fallback becomes
                        -- permanent.
                        setting_id = "retranslate_local",
                        type = "checkbox",
                        default_value = false,
                    },
                },
            },

            -- ------------------------------------------------------------------------
            -- Maintenance: the buttons that act on the files, plus the log switch.
            -- ------------------------------------------------------------------------
            {
                setting_id = "group_maintenance",
                type = "group",
                sub_widgets = {
                    {
                        setting_id = "show_status",
                        type = "button",
                        button_text = "show_status",
                        function_name = "show_status",
                    },
                    {
                        setting_id = "reload_translations",
                        type = "button",
                        button_text = "reload_translations",
                        function_name = "reload_translations",
                    },
                    {
                        -- Recovery without restarting the game: forget the services this session
                        -- marked unreachable, re-read the proxy settings and retry the pending
                        -- translations. Separate from Reload on purpose - Reload re-reads the files,
                        -- which is not what a player with a newly enabled VPN needs.
                        setting_id = "refresh_network",
                        type = "button",
                        button_text = "refresh_network",
                        function_name = "refresh_network",
                    },
                    {
                        -- The translation files are plain Lua and a hand-written entry is never
                        -- overwritten, so this opens them where they are: to fix a line by hand, or to
                        -- hand the folder to something else.
                        setting_id = "open_translation_folder",
                        type = "button",
                        button_text = "open_translation_folder",
                        function_name = "open_translation_folder",
                    },
                    {
                        -- Machine work only: a hand written entry is protected everywhere else in
                        -- the mod, so this button keeps the files that still hold one. The tooltip
                        -- (`clear_cache_description`, which DMF resolves from the setting id) says
                        -- so, because a kept entry is exactly the one thing the player has to
                        -- delete themselves.
                        setting_id = "clear_cache",
                        type = "button",
                        button_text = "clear_cache",
                        function_name = "clear_cache",
                    },
                    {
                        -- The one action that removes hand written text on purpose: an entry for a
                        -- string the mod no longer has can never be shown again. Deliberately a button
                        -- and not part of the scan (see mod.clear_orphans), so the tooltip is where the
                        -- consequences are spelled out.
                        setting_id = "clear_orphans",
                        type = "button",
                        button_text = "clear_orphans",
                        function_name = "clear_orphans",
                    },
                    {
                        setting_id = "test_glossary",
                        type = "button",
                        button_text = "test_glossary",
                        function_name = "test_glossary",
                    },
                    {
                        setting_id = "debug_logging",
                        type = "checkbox",
                        default_value = false,
                    },
                },
            },
        },
    },
}
