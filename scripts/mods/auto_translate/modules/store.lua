-- store.lua — the local translation library.
--
-- One file per translated mod **and target language**, at:
--     ../mods/auto_translate/translations/<language>/<modid>.lua
-- e.g. translations/zh-cn/ability_timer.lua, translations/ja/ability_timer.lua
--
-- Format (hand editable on purpose). The same explanation is written into every file's header, in
-- full, because the file is what a player hands to an editor - or to an AI - and the one field that
-- looks like a setting but is not is `src`:
--     return {
--         enabled = false,         -- false = skip this mod completely (always written, so it is
--         manual  = false,         -- one word to flip: true = "I have hand checked this file")
--         entries = {
--             ["some_key"] = { text = "译文" },                              -- hand written
--             ["other"]    = { en = "...", hash = "1a2b3c4d", text = "...", src = "deepl", ts = 0 },
--         },
--     }
--
-- `manual = true` is an instruction, not a state: on load the mod reads it as "every entry in this
-- file has been hand checked", drops the `src` line from all of them (whatever it says - an engine
-- name, or "manual" as an outside editor writes it), writes the file back and puts the flag to
-- false again - so nobody has to delete the markers by hand. From then on
-- the marker is what tells the two apart:
--     no `src`   hand written: a machine translation never overwrites it while its source matches
--     `src = X`  written by engine X, and it is the entry's history (the engine re-writes it when
--                the mod's source text changes, which is also how a hand written entry becomes a
--                machine one again: it goes stale, gets re-translated and comes back with a marker)
-- An out of date hand translation is NOT kept. It used to be, in `text_prev` (with `text_prev_src`
-- saying where it came from), and that was wrong for the one case the field existed for: the
-- player had hand checked the entry, the mod's source text then changed, and the file kept showing
-- the old translation next to the new English - text that looks verified and is not. So when a
-- hand written entry goes stale its text goes with it (the entry is translated again, and a
-- translation for a string that is no longer there is worse than none).
--
-- An outside editor that writes `src = "manual"` on every entry is a real case (it happened on the
-- first file a player sent to an AI): those entries are treated as hand written either way, but the
-- file then no longer says which lines a machine wrote, which is the whole point of the field. The
-- file header therefore documents `src` as bookkeeping and asks an AI editor to leave it alone.
local M = {}

local util
local owner_mod
function M.init(u, m)
    util = u
    -- Kept so a write can be reported on its own: the report that made this log necessary was "it writes
    -- Baidu's text back", with no way to tell which of the writers did it.
    owner_mod = m
end

function M.dir_for(lang)
    return util.TRANSLATIONS_DIR .. "/" .. tostring(lang or "en")
end

function M.path_for(mod_id, lang)
    return M.dir_for(lang) .. "/" .. tostring(mod_id) .. ".lua"
end

local function normalize(data)
    if type(data) ~= "table" then
        data = {}
    end
    if type(data.entries) ~= "table" then
        data.entries = {}
    end
    if data.enabled == nil then
        data.enabled = true
    end
    if data.manual == nil then
        data.manual = false
    end
    return data
end

-- Does this entry carry text at all?
local function entry_has_text(entry)
    return type(entry) == "table" and type(entry.text) == "string" and entry.text ~= ""
end

-- A key the scan knows about that has no translation yet: `en` + `hash` and nothing else. The file is
-- the to-do list (see reconcile), so these are entries, not blanks.
local function entry_is_placeholder(entry)
    if type(entry) ~= "table" or entry_has_text(entry) then
        return false
    end
    if type(entry.refused_by) == "string" and entry.refused_by ~= "" then
        return false                     -- a refusal record, which has its own story
    end
    return type(entry.en) == "string" and entry.en ~= ""
end
-- Public: the scan uses it to drop a to-do line for a string that can never be translated (a
-- shortcut label, a symbol, text that is already in the target language) without touching an entry
-- that carries text.
M.is_placeholder = entry_is_placeholder
M.entry_is_placeholder_for_tests = entry_is_placeholder

-- Is this entry hand written, ignoring the file level flag? One rule, used by the two things that
-- ask the question - is_manual() when a translation comes back, and drop_machine_entries() when the
-- player asks for the machine work to be thrown away - so "Clear machine translations" can never
-- delete what is_manual() calls the player's.
local function entry_is_manual(entry)
    if type(entry) ~= "table" then
        return false
    end
    if entry.src == "manual" then
        return true
    end
    -- A refusal record (see note_refusal) keeps the *source* text as its `text`. When that text is
    -- no longer the source, somebody replaced it by hand: that translation is theirs from then on
    -- (a machine must not overwrite it, and the marker goes on the next write).
    if entry.src == "refused" then
        return entry_has_text(entry) and entry.text ~= entry.en
    end
    return (entry.src == nil or entry.src == "") and entry_has_text(entry)
end

-- Is this entry protected from machine translation?
--
-- No marker at all means hand written: that is the format the file header documents (`{ text = "…" }`),
-- and it is what every entry looks like after `manual = true` has been carried out. The entry has to
-- carry text for that to hold: a parked key (an engine's refusal record) has neither text nor marker,
-- and treating it as hand written would block the translation that ends its refusal story.
local function is_manual(data, entry)
    if data and data.manual == true then
        return true
    end
    return entry_is_manual(entry)
end

-- Returns true when the entry carries a machine marker (the value to write back to the file).
local function machine_src(entry)
    if type(entry) ~= "table" then
        return nil
    end
    local src = entry.src
    if src == "refused" then
        -- The marker means "this text is the source, kept because the engine refused the string".
        -- Once the text is something else the player wrote it: hand written, and the marker goes.
        return entry.text == entry.en and "refused" or nil
    end
    if type(src) == "string" and src ~= "" and src ~= "manual" then
        return src
    end
    return nil
end

-- Carries out a `manual = true` instruction: every entry in the file has been hand checked, so the
-- markers go. Returns how many were removed.
--
-- Any value counts, not just a real engine: a file that came back from an outside calibration pass
-- (an AI, an editor) carries `src = "manual"`, and an editor that wrote `src = ""` is no different.
-- The state the header documents for a hand written entry is *no* src line, so leaving "manual"
-- behind made the instruction look like it had done nothing - reported by a player whose file still
-- had all 80 markers after flipping the flag.
--
-- A refusal record is the one entry the instruction *removes* rather than cleans: its `text` is the
-- source string, not a translation, so "I have hand checked this file" cannot cover it, and keeping
-- the English text as if it were hand written would freeze the key for ever. Dropping it puts the
-- key back to pending, which is what a player asking to start over means.
local function strip_markers(data)
    local stripped = 0
    local drop = nil
    for key, entry in pairs(data.entries) do
        if type(entry) == "table" and entry.src == "refused" then
            drop = drop or {}
            drop[#drop + 1] = key
            stripped = stripped + 1
        elseif type(entry) == "table" and type(entry.src) == "string" and entry.src ~= "" then
            entry.src = nil
            -- Retired with the field itself (see drop_text_prev): a file that still carries the pair
            -- should not keep it just because the player hand checked it.
            entry.text_prev = nil
            entry.text_prev_src = nil
            stripped = stripped + 1
        end
    end
    for _, key in ipairs(drop or {}) do
        data.entries[key] = nil
    end
    return stripped
end

-- Told about a store whose `manual = true` instruction was carried out (see load). Set by the mod so
-- the player hears about it from whichever caller happened to read the file first.
local notifier = nil
function M.set_notifier(fn)
    notifier = fn
end

-- The comment block every file starts with.
--
-- Built here rather than inline in serialize() so that a file written by an older version can be
-- compared against it and brought up to date (see refresh_header): the explanation is the part a
-- player reads - and hands to an AI - and a stale one is worse than none. Changing the prose is
-- therefore enough; there is no version number to forget.
--
-- The prose is PER TARGET LANGUAGE, because the player who opens this file is the one translating
-- *into* that language. The field names (`text`, `en`, `hash`, `src`, `manual`, `ts`) are code and
-- stay as they are in every language - a check enforces that they all survive the translation, since
-- a header that stops naming the fields stops being useful.
--
-- English is NOT one of the languages: when the target language is English the mod has nothing to do
-- (the mods are in English already) and writes no file at all - run_pipeline returns before the scan,
-- so there is no store to put a header in. The English block is only the last resort for a
-- *community* language this table does not cover yet; such a file does exist, and its reader still
-- gets an explanation they can read.
--
-- The block is deliberately short: it used to be 35 lines / ~2.4 kB in every single file, which is
-- 8.8% of the whole store folder and far more than a player needs. Everything that is not needed to
-- edit the file, or to hand it to an AI, is gone.
local HEADER_MARK = "-- Auto Translate"

-- The language as it calls itself. Shown on the first line, so a file says which language it is
-- without the reader knowing the code: `zh-cn` would mean nothing to the player who opens it.
-- `en` is here for the fallback body only; it is not a language this mod translates into.
local LANG_NAMES = {
    en = "English",
    ["zh-cn"] = "简体中文",
    ["zh-tw"] = "繁體中文",
    ja = "日本語",
    ko = "한국어",
    ru = "Русский",
    de = "Deutsch",
    fr = "Français",
    es = "Español",
    it = "Italiano",
    pl = "Polski",
    ["pt-br"] = "Português (Brasil)",
    uk = "Українська",
}

-- The fallback body: used only for a language with no block of its own (see the note above - English
-- as a *target* language never reaches this file).
local HEADER_FALLBACK = {
    "",
    "-- Auto Translate: one mod, one language. Plain Lua text, editable by hand;",
    "-- the mod rewrites this file when it translates new entries. The field to edit is \"text\".",
    "-- An entry with only en and hash, no text, is not translated yet - fill in text and it becomes yours, never overwritten.",
    "",
    "--   enabled = false   skip this mod",
    "--   manual  = true    \"I checked this file\": on game start all src lines are removed and the value goes back to false.",
    "--          One shot: set it, start the game once, done.",
    "",
    "-- No src line = hand written. src only records which engine wrote text, it is bookkeeping, not a setting. Leave en, hash and ts alone.",
    "-- src = \"refused\" means every engine failed to translate it and text is English again;",
    "-- another engine will try again, and a translation you write there becomes a hand written entry.",
    "",
    "-- If the file is handed to an AI or an agent, the following is required reading:",
    "-- Change only text; if text is missing, the mod has not translated the entry yet and you must write it yourself.",
    "-- When translating, keep the game's official names for weapons, talents, enemies and places whenever possible;",
    "-- those names come from the game's official terminology - never replace them with a generic synonym.",
}

-- One body per target language, after the identifying first line. A language with no body gets
-- HEADER_FALLBACK - never an empty block, so a store file can not end up without an explanation.
local HEADER_BODY = {}

HEADER_BODY["zh-cn"] = {
    "",
    "-- 自动翻译：一个模组、一种语言。纯 Lua 文本，可手改；",
    "-- 模组翻出新条目时会重写这份文件。要改的是 “text”。",
    "-- 只有 en 和 hash、没有 text 的条目表示“还没翻译”——自己填上 text 它就归你，不会被覆盖。",
    "",
    "--   enabled = false   跳过这个模组",
    "--   manual  = true    代表“我已人工核对这份文件”：游戏启动时会自动删除所有 src 行，并把该值改回 false。",
    "--          这是一次性的：设置后，进一次游戏，结束。",
    "",
    "-- 没有 src 行 = 人工写的。src 记录是哪个引擎写的，只是账本，不是开关。en、hash、ts 请保持原文。",
    "-- src = \"refused\" 表示每个引擎都翻译不了它、text 已退回英文；",
    "-- 换个引擎会再试，你在那儿手动写上译文它就会被识别为人工条目。",
    "",
    "-- 如果需要交给 AI 或 Agent 翻译，以下为 AI 或 Agent 必读：",
    "-- 只需要修改 text；如果没有 text，说明还没有被模组翻译，需要自己写上。",
    "-- 翻译时请尽量保留游戏官方译名（武器、天赋、敌人、地点用游戏里的叫法）；",
    "-- 这些翻译来自游戏官方的术语，不要换成同义泛称。",
}

HEADER_BODY["zh-tw"] = {
    "",
    "-- 自動翻譯：一個模組、一種語言。純 Lua 文字，可手改；",
    "-- 模組翻出新條目時會重寫這份檔案。要改的是 “text”。",
    "-- 只有 en 和 hash、沒有 text 的條目表示“還沒翻譯”——自己填上 text 它就歸你，不會被覆蓋。",
    "",
    "--   enabled = false   跳過這個模組",
    "--   manual  = true    代表「我已人工核對這份檔案」：遊戲啟動時會自動刪除所有 src 行，並把該值改回 false。",
    "--          這是一次性的：設定後，進一次遊戲，結束。",
    "",
    "-- 沒有 src 行 = 人工寫的。src 記錄是哪個引擎寫的，只是帳本，不是開關。en、hash、ts 請保持原文。",
    "-- src = \"refused\" 表示每個引擎都無法翻譯它、text 已退回英文；",
    "-- 換個引擎會再試，你在那兒手動寫上譯文，它就會被識別為人工條目。",
    "",
    "-- 如果需要交給 AI 或 Agent 翻譯，以下為 AI 或 Agent 必讀：",
    "-- 只需要修改 text；如果沒有 text，表示還沒有被模組翻譯，需要自己寫上。",
    "-- 翻譯時請盡量保留遊戲官方譯名（武器、天賦、敵人、地點用遊戲裡的叫法）；",
    "-- 這些翻譯來自遊戲官方的術語，不要換成同義泛稱。",
}

HEADER_BODY["ru"] = {
    "",
    "-- Автоперевод: один мод, один язык. Обычный текст Lua, можно редактировать вручную;",
    "-- мод перепишет этот файл, когда появятся новые переводы. Редактировать нужно поле \"text\".",
    "-- Запись только с en и hash, без text, ещё не переведена — впишите text, и она станет вашей и больше не будет перезаписана.",
    "",
    "--   enabled = false   пропустить этот мод",
    "--   manual  = true    «Я проверил этот файл»: при запуске игры удаляются все строки src, а значение возвращается в false.",
    "--          Одноразово: установите, запустите игру один раз — готово.",
    "",
    "-- Нет строки src = перевод написан вручную; src лишь отмечает, какой движок его записал, и это не настройка. Не меняйте en, hash и ts.",
    "-- src = \"refused\" означает, что все движки не смогли перевести текст и text вернулся к английскому;",
    "-- при смене движка запись попробуют снова, а вписанный вручную перевод станет ручной записью.",
    "",
    "-- Если перевод нужно поручить ИИ или агенту, ниже обязательные правила для ИИ/агента:",
    "-- Меняйте только text; если text нет, мод ещё не перевёл эту строку — впишите перевод сами.",
    "-- При переводе сохраняйте официальные названия игры (оружие, таланты, враги, места — как в игре);",
    "-- эти названия взяты из официальной терминологии игры, не заменяйте их синонимами.",
}

HEADER_BODY["ja"] = {
    "",
    "-- 自動翻訳：1 つの MOD、1 つの言語。プレーンな Lua テキストで、手で編集できます。",
    "-- MOD が新しい項目を翻訳すると、このファイルは書き直されます。編集するのは \"text\" です。",
    "-- en と hash だけあって text がない項目は「未翻訳」です。text を自分で書けば、それはあなたの訳文として扱われ、上書きされません。",
    "",
    "--   enabled = false   この MOD をスキップ",
    "--   manual  = true    「このファイルを確認済み」：ゲーム起動時に src 行をすべて削除し、この値を false に戻します。",
    "--          一度きりです。設定してゲームを一度起動すれば完了です。",
    "",
    "-- src 行がない = 手書きの訳文。src はどのエンジンが書いたかを記録するだけで、設定ではありません。en、hash、ts はそのままにしてください。",
    "-- src = \"refused\" は、どのエンジンも翻訳できず、text が英語に戻っている項目です。",
    "-- 別のエンジンに切り替えると再試行され、そこに訳文を手で書くと手書き項目として認識されます。",
    "",
    "-- AI や Agent に翻訳を任せる場合は、以下が AI／Agent 向けの必読事項です：",
    "-- 編集するのは text だけです。text がなければまだ MOD が翻訳できていないので、自分で書いてください。",
    "-- 翻訳するときは、武器・タレント・敵・場所の公式名称（ゲーム内の呼び方）をできるだけ残してください。",
    "-- 公式の訳語はゲームの用語に基づくものなので、同義の言い換えにしないでください。",
}

HEADER_BODY["ko"] = {
    "",
    "-- 자동 번역: 모드 하나, 언어 하나. 순수 Lua 텍스트이며 직접 편집할 수 있습니다.",
    "-- 모드가 새 항목을 번역하면 이 파일을 다시 씁니다. 편집할 곳은 \"text\"입니다.",
    "-- en과 hash만 있고 text가 없는 항목은 '아직 번역되지 않음'을 뜻합니다. text를 직접 적으면 이 항목은 내 것으로 인식되어 덮어쓰지 않습니다.",
    "",
    "--   enabled = false   이 모드 건너뛰기",
    "--   manual  = true    '이 파일을 확인했다'는 뜻: 게임 시작 시 모든 src 줄을 지우고 값을 false로 되돌립니다.",
    "--          일회성입니다. 설정하고 게임을 한 번 시작하면 끝입니다.",
    "",
    "-- src 줄이 없으면 직접 작성한 번역입니다. src는 어떤 엔진이 썼는지 기록하는 회계일 뿐 설정이 아닙니다. en, hash, ts는 원래대로 두세요.",
    "-- src = \"refused\"는 모든 엔진이 번역하지 못해 text가 영어로 돌아간 항목입니다.",
    "-- 다른 엔진으로 바꾸면 다시 시도하며, 거기에 번역을 직접 적으면 직접 작성 항목으로 인식됩니다.",
    "",
    "-- AI 또는 Agent에게 번역을 맡길 경우, 아래 내용은 AI/Agent가 반드시 읽어야 합니다:",
    "-- 수정은 text만 하세요. text가 없으면 모드가 아직 번역하지 않은 것이므로 직접 적어야 합니다.",
    "-- 번역할 때는 무기, 특성, 적, 장소의 공식 명칭(게임에서 쓰는 이름)을 최대한 유지하세요.",
    "-- 공식 번역은 게임 용어에 기반한 것이므로 동의어로 바꾸지 마세요.",
}

HEADER_BODY["de"] = {
    "",
    "-- Automatische Übersetzung: ein Mod, eine Sprache. Reiner Lua-Text, von Hand editierbar;",
    "-- der Mod schreibt diese Datei neu, wenn neue Einträge übersetzt sind. Geändert wird \"text\".",
    "-- Einträge mit nur en und hash, ohne text, sind noch nicht übersetzt — trage text ein, dann gehört der Eintrag dir und wird nicht überschrieben.",
    "",
    "--   enabled = false   diesen Mod überspringen",
    "--   manual  = true    „Ich habe diese Datei geprüft“: beim Spielstart werden alle src-Zeilen entfernt und der Wert auf false zurückgesetzt.",
    "--          Einmalig: setzen, einmal das Spiel starten, fertig.",
    "",
    "-- Keine src-Zeile = von Hand geschrieben. src vermerkt nur, welcher Dienst den Text geschrieben hat, und ist keine Einstellung. en, hash und ts unverändert lassen.",
    "-- src = \"refused\" heißt: Kein Dienst konnte den Text übersetzen, text steht wieder auf Englisch;",
    "-- mit einem anderen Dienst wird er erneut versucht, und ein dort eingetragener Text gilt danach als handgeschrieben.",
    "",
    "-- Wenn du die Übersetzung an eine KI oder einen Agenten gibst, muss dieser Abschnitt beachtet werden:",
    "-- Nur text ändern; fehlt text, ist der Eintrag noch nicht übersetzt und muss selbst eingetragen werden.",
    "-- Behalte möglichst die offiziellen Spielnamen für Waffen, Talente, Gegner und Orte bei;",
    "-- diese Namen stammen aus der offiziellen Spielterminologie, nicht durch Synonyme ersetzen.",
}

HEADER_BODY["fr"] = {
    "",
    "-- Traduction automatique : un mod, une langue. Texte Lua brut, modifiable à la main ;",
    "-- le mod réécrit ce fichier quand il traduit de nouvelles entrées. Le champ à modifier est \"text\".",
    "-- Une entrée avec seulement en et hash, sans text, n'est pas encore traduite — ajoutez text et elle vous appartient, elle ne sera plus écrasée.",
    "",
    "--   enabled = false   ignorer ce mod",
    "--   manual  = true    « J'ai vérifié ce fichier » : au démarrage du jeu, toutes les lignes src sont supprimées et la valeur repasse à false.",
    "--          Une seule fois : réglez-le, lancez le jeu une fois, terminé.",
    "",
    "-- Pas de ligne src = texte écrit à la main. src indique seulement quel moteur a écrit le texte, ce n'est pas un réglage. Ne modifiez pas en, hash ni ts.",
    "-- src = \"refused\" signifie qu'aucun moteur n'a pu traduire ce texte et que text est revenu à l'anglais ;",
    "-- changer de moteur relance l'essai, et un texte que vous y écrivez devient une entrée écrite à la main.",
    "",
    "-- Si vous confiez la traduction à une IA ou à un agent, ce qui suit est à lire obligatoirement :",
    "-- Ne modifiez que text ; si text est absent, l'entrée n'a pas encore été traduite par le mod et doit être remplie vous-même.",
    "-- En traduisant, gardez autant que possible les noms officiels du jeu (armes, talents, ennemis, lieux) ;",
    "-- ces noms viennent de la terminologie officielle du jeu : ne les remplacez pas par des synonymes.",
}

HEADER_BODY["es"] = {
    "",
    "-- Traducción automática: un mod, un idioma. Texto Lua plano, editable a mano;",
    "-- el mod reescribe este archivo cuando traduce entradas nuevas. El campo que se edita es \"text\".",
    "-- Una entrada con solo en y hash, sin text, aún no está traducida: escribe text y pasa a ser tuya, sin que se sobrescriba.",
    "",
    "--   enabled = false   omitir este mod",
    "--   manual  = true    «He revisado este archivo»: al iniciar el juego se borran todas las líneas src y el valor vuelve a false.",
    "--          Es una sola vez: actívalo, inicia el juego una vez y listo.",
    "",
    "-- Sin línea src = escrito a mano. src solo registra qué motor escribió el texto, no es un ajuste. No cambies en, hash ni ts.",
    "-- src = \"refused\" significa que ningún motor pudo traducir el texto y text volvió al inglés;",
    "-- al cambiar de motor se reintenta, y una traducción escrita ahí se reconoce como entrada escrita a mano.",
    "",
    "-- Si encargas la traducción a una IA o a un agente, esto es de lectura obligada:",
    "-- Modifica solo text; si falta text, el mod aún no ha traducido la entrada y debes escribirla tú.",
    "-- Al traducir, conserva en lo posible los nombres oficiales del juego (armas, talentos, enemigos, lugares);",
    "-- esos nombres vienen de la terminología oficial del juego: no los sustituyas por sinónimos.",
}

HEADER_BODY["it"] = {
    "",
    "-- Traduzione automatica: un mod, una lingua. Testo Lua semplice, modificabile a mano;",
    "-- il mod riscrive questo file quando traduce voci nuove. Il campo da modificare è \"text\".",
    "-- Una voce con solo en e hash, senza text, non è ancora tradotta: inserisci text e diventa tua, senza più essere sovrascritta.",
    "",
    "--   enabled = false   salta questo mod",
    "--   manual  = true    «Ho controllato questo file»: all'avvio del gioco vengono rimosse tutte le righe src e il valore torna false.",
    "--          Una sola volta: impostalo, avvia il gioco una volta, fatto.",
    "",
    "-- Nessuna riga src = scritto a mano. src indica solo quale motore ha scritto il testo, non è un'impostazione. Non cambiare en, hash e ts.",
    "-- src = \"refused\" significa che nessun motore è riuscito a tradurre il testo e text è tornato in inglese;",
    "-- cambiando motore riprova, e una traduzione scritta lì viene riconosciuta come voce scritta a mano.",
    "",
    "-- Se affidi la traduzione a un'IA o a un agente, quanto segue è da leggere per forza:",
    "-- Modifica solo text; se manca text, il mod non ha ancora tradotto la voce e devi scriverla tu.",
    "-- Traducendo, mantieni per quanto possibile i nomi ufficiali del gioco (armi, talenti, nemici, luoghi);",
    "-- questi nomi vengono dalla terminologia ufficiale del gioco: non sostituirli con sinonimi.",
}

HEADER_BODY["pl"] = {
    "",
    "-- Tłumaczenie automatyczne: jeden mod, jeden język. Zwykły tekst Lua, można edytować ręcznie;",
    "-- mod przepisze ten plik, gdy przetłumaczy nowe wpisy. Pole do edycji to \"text\".",
    "-- Wpis z samym en i hash, bez text, nie jest jeszcze przetłumaczony — wpisz text, a stanie się twój i nie zostanie nadpisany.",
    "",
    "--   enabled = false   pomiń ten mod",
    "--   manual  = true    „Sprawdziłem ten plik”: przy starcie gry wszystkie linie src są usuwane, a wartość wraca do false.",
    "--          Jednorazowo: ustaw, uruchom grę raz, gotowe.",
    "",
    "-- Brak linii src = wpis pisany ręcznie. src tylko zapisuje, który silnik napisał tekst, to nie ustawienie. Nie zmieniaj en, hash i ts.",
    "-- src = \"refused\" oznacza, że żaden silnik nie potrafił przetłumaczyć tekstu i text wrócił do angielskiego;",
    "-- po zmianie silnika wpis zostanie ponowiony, a wpisany tam tekst będzie traktowany jako ręczny.",
    "",
    "-- Jeśli powierzasz tłumaczenie AI lub agentowi, poniższe jest obowiązkową lekturą:",
    "-- Zmieniaj tylko text; jeśli text nie ma, mod jeszcze tego nie przetłumaczył i trzeba wpisać go samemu.",
    "-- Tłumacząc, zachowuj możliwie oficjalne nazwy gry (broń, talenty, wrogowie, miejsca);",
    "-- te nazwy pochodzą z oficjalnej terminologii gry — nie zastępuj ich synonimami.",
}

HEADER_BODY["pt-br"] = {
    "",
    "-- Tradução automática: um mod, um idioma. Texto Lua simples, editável à mão;",
    "-- o mod reescreve este arquivo quando traduz entradas novas. O campo a editar é \"text\".",
    "-- Uma entrada só com en e hash, sem text, ainda não foi traduzida — preencha text e ela passa a ser sua, sem ser sobrescrita.",
    "",
    "--   enabled = false   ignorar este mod",
    "--   manual  = true    “Revisei este arquivo”: ao iniciar o jogo, todas as linhas src são removidas e o valor volta para false.",
    "--          É uma vez só: marque, inicie o jogo uma vez, pronto.",
    "",
    "-- Sem linha src = escrito à mão. src só registra qual mecanismo escreveu o texto, não é uma configuração. Não altere en, hash nem ts.",
    "-- src = \"refused\" significa que nenhum mecanismo conseguiu traduzir o texto e text voltou ao inglês;",
    "-- trocar de mecanismo tenta de novo, e uma tradução escrita ali passa a ser reconhecida como entrada escrita à mão.",
    "",
    "-- Se for entregar a tradução a uma IA ou a um agente, o texto a seguir é leitura obrigatória:",
    "-- Altere só text; se faltar text, o mod ainda não traduziu a entrada e você precisa escrevê-la.",
    "-- Ao traduzir, mantenha ao máximo os nomes oficiais do jogo (armas, talentos, inimigos, lugares);",
    "-- esses nomes vêm da terminologia oficial do jogo: não os substitua por sinônimos.",
}

HEADER_BODY["uk"] = {
    "",
    "-- Автопереклад: один мод, одна мова. Звичайний текст Lua, його можна редагувати вручну;",
    "-- мод перепише цей файл, коли перекладе нові записи. Редагувати потрібно поле \"text\".",
    "-- Запис лише з en і hash, без text, ще не перекладено — впишіть text, і він стане вашим і його більше не перезапишуть.",
    "",
    "--   enabled = false   пропустити цей мод",
    "--   manual  = true    «Я перевірив цей файл»: під час запуску гри видаляються всі рядки src, а значення повертається на false.",
    "--          Одноразово: увімкніть, запустіть гру один раз — готово.",
    "",
    "-- Немає рядка src = переклад написано вручну; src лише позначає, який рушій написав текст, і не є налаштуванням. Не змінюйте en, hash і ts.",
    "-- src = \"refused\" означає, що жоден рушій не зміг перекласти текст і text повернувся до англійської;",
    "-- після зміни рушія запис спробують знову, а вписаний вручну переклад стане ручним записом.",
    "",
    "-- Якщо переклад доручено ШІ або агенту, нижче — обов'язкові вказівки для нього:",
    "-- Змінюйте лише text; якщо text немає, мод ще не переклав запис і його треба вписати самому.",
    "-- Перекладаючи, зберігайте офіційні назви гри (зброя, таланти, вороги, місця — як в грі);",
    "-- ці назви походять із офіційної термінології гри, не замінюйте їх синонімами.",
}

local function header_lines(mod_id, lang)
    local body = HEADER_BODY[lang] or HEADER_FALLBACK
    local out = {
        string.format("%s · %s · %s", HEADER_MARK, tostring(mod_id), LANG_NAMES[lang] or tostring(lang)),
    }
    for i = 1, #body do
        out[#out + 1] = body[i]
    end
    return out
end

-- The text of that block, ending exactly where the table begins.
local function header_text(mod_id, lang)
    return table.concat(header_lines(mod_id, lang), "\n") .. "\n"
end

-- Reported by tools/smoke_store.lua: the block has to name the fields in every language, and only a
-- language we have actually written may keep its own prose (the rest fall back to English on purpose).
M.header_for_tests = header_lines
M.header_body_for_tests = HEADER_BODY
M.header_fallback_for_tests = HEADER_FALLBACK
M.header_mark = HEADER_MARK
M.lang_name = function(lang) return LANG_NAMES[lang] or tostring(lang) end


-- Brings the comment block of a file up to date. Returns true when the file was rewritten.
--
-- Two shapes have to end the same way - the file carries today's explanation - and neither may touch
-- a single byte the player wrote:
--
--   * an older header of ours: the block above `return {` is ours by definition, so it is replaced,
--     and everything from `return {` on is written back byte for byte (a note inside an entry, a
--     different order, whatever an external editor left there);
--   * no header at all - an editor or an AI that "cleaned up the comments" - : ours is *prepended*,
--     so the player's own note at the top survives underneath it.
--
-- The file has already parsed by the time this runs, so prepending comments is always safe.
local function refresh_header(mod_id, lang, path)
    local raw = util.read_file(path)
    if type(raw) ~= "string" or raw == "" then
        return false
    end
    local header = header_text(mod_id, lang)
    if raw:sub(1, #header) == header then
        return false                                   -- already current
    end
    if raw:sub(1, #HEADER_MARK) ~= HEADER_MARK then
        return util.write_file_atomic(path, header .. raw) and true or false
    end
    local body_at = raw:find("\nreturn {", 1, true)
    if not body_at then
        return false
    end
    return util.write_file_atomic(path, header .. raw:sub(body_at + 1)) and true or false
end

-- Drops the retired `text_prev` / `text_prev_src` pair from every entry. Returns how many entries
-- carried it.
--
-- The fields are gone from the format (see the note at the top of this file), but files written by an
-- older version still have them, and a player who opens such a file reads an old translation next to
-- the *new* English - the exact thing that made the pair wrong. Cleaning happens here, once, on load:
-- nothing is written until the file is written for some other reason anyway, so a read-only pass does
-- not touch the disk.
local function drop_text_prev(data)
    local dropped = 0
    for _, entry in pairs(data.entries) do
        if type(entry) == "table" and (entry.text_prev ~= nil or entry.text_prev_src ~= nil) then
            entry.text_prev = nil
            entry.text_prev_src = nil
            dropped = dropped + 1
        end
    end
    return dropped
end

function M.load(mod_id, lang)
    local path = M.path_for(mod_id, lang)
    if not util.file_exists(path) then
        return nil
    end
    local data, err = util.load_lua_file(path)
    if not data then
        return nil, err
    end
    data = normalize(data)

    -- Retired fields first, so the write below (or any later save) drops them from the file.
    local dropped = drop_text_prev(data)
    data.text_prev_dropped = dropped > 0 and dropped or nil

    -- The hand-checking instruction is carried out here rather than at the next save, so the file
    -- the player opens is already free of markers, and the flag goes back to false: leaving it set
    -- would strip the marker off every entry the engine re-writes later, which is exactly the
    -- distinction this is for.
    local wrote = false
    if data.manual == true then
        local stripped = strip_markers(data)
        data.manual = false
        data.manual_stripped = stripped
        -- Written back even when there was no marker to remove: the flag itself has to reach the
        -- file. Skipping the write when nothing was stripped left `manual = true` in a file that
        -- had already been cleaned by hand, so the instruction stayed armed for the next start -
        -- and then stripped the marker off whatever the engine wrote in between.
        M.save(mod_id, lang, data)
        wrote = true
        if stripped > 0 and notifier then
            pcall(notifier, mod_id, lang, stripped)
        end
    end

    -- A file an older version wrote keeps that version's explanation until something rewrites it, and
    -- a file an editor or an AI stripped the comments from has none at all. Both get today's - "the
    -- player reads this, and hands it to an AI" is exactly why it has to be there. Skipped when the
    -- instruction above already wrote the file, which writes the header too.
    if not wrote then
        if dropped > 0 then
            -- The file carried the retired pair: write it once, which takes the header with it. (Doing
            -- it the other way round - refresh_header first, which writes the raw body back - kept the
            -- pair on disk, and the next load dropped it again: one write per start, for ever.)
            wrote = M.save(mod_id, lang, data) or false
        else
            data.header_refreshed = refresh_header(mod_id, lang, path) or nil
        end
    end
    return data
end

-- ---------------------------------------------------------------------------
-- One table per (mod, language) for the whole session
--
-- Three components write these files: the scanner (as it decides what is pending), the injector (it
-- backfills bookkeeping while merging) and the queue (it stores translations in batches). Each of
-- them used to call M.load and get its *own* copy, so every writer wrote the whole file and the last
-- one won. That worked only because run_pipeline happens to call them in one order; the order is an
-- accident, and it stops being enough once a file holds every key of a mod - a scan that writes the
-- pending placeholders, an engine that fills them in, a merge that re-reads the disk.
--
-- So: one table, handed out by `open`. `forget` drops it when the file changed under us (deleted, or
-- edited by the player) and the next `open` reads the disk again. `load` stays a plain read for the
-- tools and for the merge path, which has to see what is on disk *now*.
-- ---------------------------------------------------------------------------
local open_cache = {}
-- The size of the file as `open` read it. The queue compares it with the file on disk to spot an edit
-- the player made while the game runs (online.edited_since_load), and with one shared table it is the
-- *open* that saw the disk - taking the size when the queue first asks would hide an edit made
-- between startup and that moment.
local open_size = {}
-- Sentinel, not nil: "we asked and there is no file" is an answer worth caching as well - otherwise
-- every scan of a mod without a store would stat the disk again.
local MISSING = {}

-- Every file operation has to go through util (the game's Lua has no `io`), and this is only a size -
-- the content is read anyway by load, but that happens inside util.load_lua_file, which does not
-- report it.
local function size_of(path)
    if type(util.read_file) ~= "function" then return nil end
    local content = util.read_file(path)
    if type(content) ~= "string" then return nil end
    return #content
end

local function open_key(mod_id, lang)
    return tostring(mod_id) .. "\0" .. tostring(lang)
end

-- The shared table for (mod, lang), or nil when there is no file. Read errors are logged by `load`
-- and end up as nil as well: a file that cannot be parsed is not a file this session can use.
function M.open(mod_id, lang)
    local key = open_key(mod_id, lang)
    local path = M.path_for(mod_id, lang)
    local cached = open_cache[key]
    if cached == MISSING then
        -- The file may have been dropped in since (the "open the folder, put a file there, Reload"
        -- flow): a cached "there is nothing" must not outlive the disk.
        if util.file_exists(path) then
            open_cache[key] = nil
        else
            return nil
        end
    elseif cached ~= nil then
        -- Deleted under us (the player deletes one mod's file to have it redone): answering from the
        -- table we read at startup is exactly what made the file come back with the old text.
        if util.file_exists(path) then
            return cached
        end
        open_cache[key] = nil
        open_size[key] = nil
        return nil
    end
    local data, err = M.load(mod_id, lang)
    if data then
        open_cache[key] = data
        open_size[key] = size_of(path)
        return data
    end
    open_cache[key] = MISSING
    return nil, err
end

function M.forget(mod_id, lang)
    local key = open_key(mod_id, lang)
    open_cache[key] = nil
    open_size[key] = nil
end

function M.forget_all()
    open_cache = {}
    open_size = {}
end

-- The file size at the moment `open` read it, or nil when there is no file. The queue compares it with
-- the size on disk; a difference means the player edited the file under us.
function M.size_at_open(mod_id, lang)
    return open_size[open_key(mod_id, lang)]
end

-- Reported by tools/smoke_store.lua: two opens must be the same table, and forget must re-read.
M.is_cached_for_tests = function(mod_id, lang)
    local cached = open_cache[open_key(mod_id, lang)]
    return cached ~= nil and cached ~= MISSING
end

local function lua_quote(s)
    s = tostring(s or "")
    s = s:gsub("\\", "\\\\"):gsub("\"", "\\\""):gsub("\n", "\\n"):gsub("\r", "")
    return "\"" .. s .. "\""
end

-- Serializes a store table back to Lua source (stable ordering, human editable).
function M.serialize(mod_id, lang, data)
    data = normalize(data)

    local out = header_lines(mod_id, lang)
    out[#out + 1] = "return {"
    out[#out + 1] = string.format("    enabled = %s,", tostring(data.enabled == true))
    out[#out + 1] = string.format("    manual = %s,", tostring(data.manual == true))
    out[#out + 1] = "    entries = {"

    local keys = {}
    for k in pairs(data.entries) do
        keys[#keys + 1] = k
    end
    table.sort(keys)

    for _, k in ipairs(keys) do
        local e = data.entries[k]
        if type(e) == "table" and type(e.text) == "string" and e.text ~= "" then
            out[#out + 1] = "        [" .. lua_quote(k) .. "] = {"
            if type(e.en) == "string" and e.en ~= "" then
                out[#out + 1] = "            en = " .. lua_quote(e.en) .. ","
            end
            if type(e.hash) == "string" and e.hash ~= "" then
                out[#out + 1] = "            hash = " .. lua_quote(e.hash) .. ","
            end
            out[#out + 1] = "            text = " .. lua_quote(e.text) .. ","
            -- Only a real machine marker is written: an entry that has none is hand written, and
            -- inventing `src = "local"` for it (which this used to do) made the two indistinguishable.
            local src = machine_src(e)
            if src then
                out[#out + 1] = "            src = " .. lua_quote(src) .. ","
                -- A refusal record also carries who gave up and how often; without them the next
                -- start would spend the budget again (and the file would not say why the text is
                -- the source).
                if src == "refused" and type(e.refused_by) == "string" and e.refused_by ~= "" then
                    out[#out + 1] = "            refused_by = " .. lua_quote(e.refused_by) .. ","
                    out[#out + 1] = "            refusals = " .. tostring(math.floor(tonumber(e.refusals) or 0)) .. ","
                end
            end
            if tonumber(e.ts) and tonumber(e.ts) > 0 then
                out[#out + 1] = "            ts = " .. tostring(math.floor(e.ts)) .. ","
            end
            out[#out + 1] = "        },"
        elseif type(e) == "table" and type(e.refused_by) == "string" and e.refused_by ~= "" then
            -- A key an engine gave up on: no text, but the refusal count has to survive
            -- the run or every launch would try the same strings again.
            out[#out + 1] = "        [" .. lua_quote(k) .. "] = {"
            if type(e.en) == "string" and e.en ~= "" then
                out[#out + 1] = "            en = " .. lua_quote(e.en) .. ","
            end
            if type(e.hash) == "string" and e.hash ~= "" then
                out[#out + 1] = "            hash = " .. lua_quote(e.hash) .. ","
            end
            out[#out + 1] = "            refused_by = " .. lua_quote(e.refused_by) .. ","
            out[#out + 1] = "            refusals = " .. tostring(math.floor(tonumber(e.refusals) or 0)) .. ","
            if tonumber(e.ts) and tonumber(e.ts) > 0 then
                out[#out + 1] = "            ts = " .. tostring(math.floor(e.ts)) .. ","
            end
            out[#out + 1] = "        },"
        elseif type(e) == "table" and type(e.en) == "string" and e.en ~= "" then
            -- A key that still needs a translation: `en` and `hash`, no `text`, no `ts` (nothing was
            -- written yet). This is what makes the file complete - a player, an editor or another AI
            -- opens it and sees the work that is left, not only the work that is done.
            out[#out + 1] = "        [" .. lua_quote(k) .. "] = {"
            out[#out + 1] = "            en = " .. lua_quote(e.en) .. ","
            if type(e.hash) == "string" and e.hash ~= "" then
                out[#out + 1] = "            hash = " .. lua_quote(e.hash) .. ","
            end
            out[#out + 1] = "        },"
        end
    end

    out[#out + 1] = "    },"
    out[#out + 1] = "}"
    out[#out + 1] = ""
    return table.concat(out, "\n")
end

function M.save(mod_id, lang, data)
    util.ensure_dir(M.dir_for(lang))
    local path = M.path_for(mod_id, lang)

    -- Every write is reported, with the provenance of what goes into it.
    --
    -- This exists because a player's translation file kept coming back with the previous engine's text and
    -- three attempts at reasoning about it from the outside were all wrong. `src=` shows what is being
    -- written and the traceback names the caller - the two facts that settle it in one look.
    if util.info then
        local counts, total = {}, 0
        local entries = (type(data) == "table" and type(data.entries) == "table") and data.entries or {}
        for _, entry in pairs(entries) do
            total = total + 1
            local s = (type(entry) == "table" and entry.src) or nil
            if s == nil or s == "" then
                -- No marker: hand written, unless there is no text at all - that is a placeholder, the
                -- to-do line the scan writes (counting it as "hand" made a file of 435 to-do keys read
                -- as 435 hand written ones).
                s = entry_has_text(entry) and "hand" or "pending"
            end
            counts[s] = (counts[s] or 0) + 1
        end
        local parts = {}
        for s, n in pairs(counts) do parts[#parts + 1] = string.format("%s=%d", tostring(s), n) end
        table.sort(parts)
        local trace = "no debug library"
        if type(debug) == "table" and debug.traceback then
            trace = tostring(debug.traceback("", 2)):gsub("%s+", " ")
            trace = trace:sub(1, 300)
        end
        util.info(owner_mod, "store.save %s [%s]: %d entr(ies) %s | %s",
            tostring(mod_id), tostring(lang), total, table.concat(parts, " "), trace)

        -- And every entry, by key: the summary above says a file holds three entries written by baidu, which
        -- leaves open whether the keys the run just translated are among them. This answers that directly.
        local listed = {}
        for key, entry in pairs(entries) do
            local s = (type(entry) == "table" and entry.src) or nil
            if s == nil or s == "" then
                s = entry_has_text(entry) and "hand" or "pending"
            end
            listed[#listed + 1] = string.format("%s(%s)", tostring(key), tostring(s))
        end
        table.sort(listed)
        util.info(owner_mod, "store.save %s [%s] keys: %s", tostring(mod_id), tostring(lang),
            table.concat(listed, ", "):sub(1, 700))
    end

    local text = M.serialize(mod_id, lang, data)
    local ok = util.write_file_atomic(path, text)
    -- The size the queue compares against (edit detection) is the one this write produced: without this
    -- the scan's own to-do-list write looked like a player edit, and the next flush re-read the file and
    -- logged "was edited" (seen in a real session, on every launch).
    if ok then
        open_size[open_key(mod_id, lang)] = #text
    end
    return ok
end

-- Returns the usable translation for a source text, or nil.
-- A manual entry always wins; a machine entry is dropped when the source changed.
-- Third return value is true when the entry lacks bookkeeping (en/hash) and the
-- caller should backfill it on the next save.
function M.lookup(data, key, en, hash)
    if type(data) ~= "table" or type(data.entries) ~= "table" then
        return nil
    end
    local e = data.entries[key]
    if type(e) ~= "table" or type(e.text) ~= "string" or e.text == "" then
        return nil
    end

    -- A refusal record keeps the source text so the entry is visible and hand-editable (see
    -- note_refusal). It is not a translation, so nothing is served from it - unless the text is no
    -- longer the source, which means the player replaced it: then it is a hand written entry.
    if e.src == "refused" and e.text == e.en then
        return nil, "refused by " .. tostring(e.refused_by or "?")
    end

    -- No marker means hand written (see the file header): that is how the engine tells its own work
    -- from the player's, and it is what keeps a hand written entry from being overwritten.
    local src = e.src
    if src == nil or src == "" or src == "refused" then
        src = "manual"
    end

    if e.hash == nil or e.hash == "" then
        return e.text, src, true
    end
    if e.hash ~= hash then
        return nil, "source changed"
    end
    return e.text, src
end

local function now()
    local oslib = (Mods and Mods.lua and Mods.lua.os) or os
    return (oslib and oslib.time and oslib.time()) or 0
end

-- Adds or updates an entry.
--
-- Manual entries are protected while they still match the source text. When the
-- source hash changed the hand written text is out of date, so the new translation
-- is accepted and the old one is *dropped* (see the note at the top of the file: for
-- the case this field existed for - a hand checked entry whose source changed - keeping
-- the old text was worse than dropping it). Missing bookkeeping is always filled in.
--
-- The file level `manual` flag is deliberately left alone here: it is the player's instruction
-- ("I have hand checked this file") and store.load is what carries it out. Clearing it on the first
-- machine write is how an instruction set while the game runs used to be dropped silently.
function M.set_entry(data, key, en, hash, text, src, ts)
    data = normalize(data)
    local prev = data.entries[key]

    if type(prev) == "table" then
        local protected = is_manual(data, prev)
        local stale = type(prev.hash) == "string" and prev.hash ~= "" and prev.hash ~= hash

        if protected and not stale then
            if (prev.en == nil or prev.en == "") and en then
                prev.en = en
            end
            if (prev.hash == nil or prev.hash == "") and hash then
                prev.hash = hash
            end
            return true
        end

        prev.en = en
        prev.hash = hash
        prev.text = text
        prev.src = src or prev.src or "local"
        prev.ts = ts or now()
        -- A stored translation ends the key's history as a failure: whatever engine gave
        -- up on it before, this text is what the player sees now.
        prev.refused_by = nil
        prev.refusals = nil
        return true
    end

    data.entries[key] = {
        en = en,
        hash = hash,
        text = text,
        src = src or "local",
        ts = ts or now(),
    }
    return true
end

-- Brings a store in line with a scan: every key that still needs a translation is written down, and a
-- translation whose source text changed is dropped.
--
-- Why it exists: the file used to hold only what had been translated, so "which strings are left" lived
-- in memory only and could not be handed to anything. The file is what a player opens - and what they
-- hand to an editor or another AI - so a key that is known but untranslated is written as
-- `{ en = ..., hash = ... }`: no `text`, no `ts`, nothing invented.
--
-- The rules, in one place because they must not fight set_entry's:
--
--   * no entry                                  -> a placeholder;
--   * an entry with text, and its hash changed  -> the text is dropped, the entry becomes a placeholder
--     (it is a translation for a string that is no longer there - see the note at the top of this file);
--   * an entry with text, and the hash matches  -> left alone. The scan only lists keys that need work,
--     so this is the redo_local case: the old text stays until a better one is stored, because a failing
--     API must cost requests, never data;
--   * a refusal record                          -> left alone (its text is the source, its counts are the
--     budget that stops the same strings being asked for on every launch);
--   * a placeholder                             -> en/hash refreshed.
--
-- Returns how many were created, how many texts were dropped, and how many were refreshed - the caller
-- writes the file only when one of them is non-zero, so an unchanged scan does not touch the disk.
function M.reconcile(data, items)
    data = normalize(data)
    local created, dropped, refreshed = 0, 0, 0
    for _, item in ipairs(items or {}) do
        local key, en, hash = item.key, item.en, item.hash
        if type(key) == "string" and key ~= "" and type(en) == "string" and en ~= "" then
            local entry = data.entries[key]
            if type(entry) ~= "table" then
                data.entries[key] = { en = en, hash = hash }
                created = created + 1
            elseif type(entry.refused_by) == "string" and entry.refused_by ~= "" then
                -- A refusal record: the next engine asks again (the scan already decided that), and its
                -- bookkeeping stays until either a translation arrives or the player clears it.
            elseif entry_has_text(entry) then
                local stale = type(entry.hash) == "string" and entry.hash ~= "" and entry.hash ~= hash
                if stale then
                    entry.text = nil
                    entry.src = nil
                    entry.ts = nil
                    entry.en = en
                    entry.hash = hash
                    dropped = dropped + 1
                end
            else
                -- A placeholder: keep it in step with the source text.
                if entry.en ~= en or entry.hash ~= hash then
                    entry.en = en
                    entry.hash = hash
                    refreshed = refreshed + 1
                end
            end
        end
    end
    return created, dropped, refreshed
end

-- Removes every entry whose key is not in `keys` (the keys the mod has right now) and returns how
-- many went.
--
-- This is the only place in the mod that throws a *hand written* translation away, and it is behind a
-- button the player presses themselves (mod.clear_orphans, "Clear unused translations"): an entry for a
-- string the mod no longer has can never be shown again, so keeping it costs nothing but confusion -
-- the file is supposed to be the mod's own list of strings, and the scan reports orphans precisely so
-- the player can decide. Deliberately not automatic: a mod that drops a key and adds it back would
-- lose its translation every time.
function M.drop_orphans(data, keys)
    if type(data) ~= "table" or type(data.entries) ~= "table" or type(keys) ~= "table" then
        return 0
    end
    local removed = 0
    for key in pairs(data.entries) do
        if not keys[key] then
            data.entries[key] = nil
            removed = removed + 1
        end
    end
    return removed
end

function M.count(data)
    local n = 0
    if type(data) == "table" and type(data.entries) == "table" then
        for _, e in pairs(data.entries) do
            if type(e) == "table" and type(e.text) == "string" and e.text ~= "" then
                n = n + 1
            end
        end
    end
    return n
end

-- Throws away everything an engine wrote and keeps the hand written entries. Returns how many
-- entries were dropped and how many were kept; the caller decides what to do with a file whose kept
-- count is zero (the mod's "Clear machine translations" button removes it).
--
-- This exists because "clear the translations" must not be the one path in the mod that destroys a
-- player's own text: everywhere else a hand written entry is protected (set_entry), and the button's
-- job is to have the *machine* work redone. The rule is exactly the one set_entry uses, so an entry
-- an outside editor marked `src = "manual"` counts as hand written here too. A parked key (a refusal
-- record) has no text and no marker, and it *is* machine bookkeeping - it goes, or a cleared key
-- would stay parked for the engine that gave up on it.
--
-- An entry an engine rewrote used to keep the old hand written text in `text_prev`; that field is
-- gone (the text is dropped when the source changes), so nothing is restored here.
--
-- Placeholders (a key the scan wrote down, `en` + `hash`, no text) are *kept*: clearing the machine
-- translations is not the same as throwing away the to-do list, and a file that still lists what is
-- left is exactly what the button's owner wants to look at. They are counted separately (third return
-- value) so the caller can tell "kept because it is the player's text" from "kept because it is the
-- list of work".
function M.drop_machine_entries(data)
    if type(data) ~= "table" or type(data.entries) ~= "table" then
        return 0, 0, 0
    end
    local removed, kept, kept_pending = 0, 0, 0
    for key, entry in pairs(data.entries) do
        if entry_is_manual(entry) and entry_has_text(entry) then
            kept = kept + 1
        elseif entry_is_placeholder(entry) then
            kept_pending = kept_pending + 1
        else
            data.entries[key] = nil
            removed = removed + 1
        end
    end
    return removed, kept, kept_pending
end

-- ---------------------------------------------------------------------------
-- Keys an engine gave up on
--
-- A refusal is a content problem: the model cannot translate this string, and asking
-- again does not help. Retrying it on every run forever wastes the only thing the queue
-- has (time) and keeps the "refused" counter meaningless. So the count is written to the
-- file: after the third refusal the key is *parked* for that engine, and it is picked up
-- again by any other engine - which is what makes switching to the API redo the work
-- instead of silently keeping the old result.
--
-- The marker lives on the entry's `text`: a refusal keeps the *source* string there and marks it
-- with `src = "refused"`, so the entry shows up in the file (and can be hand-edited) while lookup()
-- still refuses to serve it. Only the scanner reads the marker, and only to decide "pending" versus
-- "parked for the engine in use".
-- ---------------------------------------------------------------------------

-- Records one refusal of `key` by `engine` and returns the total for that engine.
-- The count restarts when a different engine refuses the same key.
function M.note_refusal(data, key, en, hash, engine)
    data = normalize(data)
    if type(key) ~= "string" or key == "" or type(engine) ~= "string" or engine == "" then
        return 0
    end

    local entry = data.entries[key]
    if type(entry) ~= "table" then
        entry = {}
        data.entries[key] = entry
    end

    if entry.refused_by ~= engine then
        entry.refused_by = engine
        entry.refusals = 0
    end
    entry.refusals = (tonumber(entry.refusals) or 0) + 1
    entry.en = en or entry.en
    entry.hash = hash or entry.hash
    -- The source text is kept as the entry's `text` with `src = "refused"` saying it is not a
    -- translation. That is what a player asked for: the refusal shows up in the file (the game shows
    -- the English either way), the entry is there to hand-edit, and the pair of markers says who
    -- gave up and how often. lookup() never serves it, so nothing is injected from it.
    if type(entry.en) == "string" and entry.en ~= "" then
        entry.text = entry.en
        entry.src = "refused"
    end
    entry.ts = now()
    return entry.refusals
end

-- The engine that gave up on this key, or nil. Only reported while the entry carries no
-- translation - no text at all (the shape written before 0.2.7) or the source text kept as a
-- refusal marker (note_refusal) - and while the source text is unchanged: a changed source
-- deserves a fresh attempt, and a stored translation is not a failure any more.
function M.parked_for(data, key, hash)
    if type(data) ~= "table" or type(data.entries) ~= "table" then
        return nil
    end
    local e = data.entries[key]
    if type(e) ~= "table" then
        return nil
    end
    if type(e.text) == "string" and e.text ~= "" and e.text ~= e.en then
        return nil
    end
    if type(e.hash) == "string" and e.hash ~= "" and e.hash ~= hash then
        return nil
    end
    if type(e.refused_by) == "string" and e.refused_by ~= "" then
        return e.refused_by, tonumber(e.refusals) or 0
    end
    return nil
end

return M
