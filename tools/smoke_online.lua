-- smoke_online.lua -- load modules/online.lua outside the game and exercise the
-- guards, with LuaJIT (the same runtime the game uses).
--
-- Why: a syntax check is not enough. Moving a helper above the `local` it depends on
-- turns that reference into a global, which is nil at runtime - the file still parses,
-- and the mod only fails when the queue starts:
--   attempt to index global 'CJK_TARGETS' (a nil value)
-- This loads the real module with a stubbed environment, so that class of mistake
-- fails here instead of in game.
--
--   luajit tools/smoke_online.lua
local here = arg[0]:match("^(.*)[/\\][^/\\]*$") or "."
local path = here .. "/../scripts/mods/auto_translate/modules/online.lua"

-- The module touches these only when its functions run; stub enough for the calls
-- made below.
-- The module touches these only when its functions run, so the *real* FFI library is used
-- (LuaJIT is the runtime here anyway) with a `load` that refuses: the DLL is x64 and this
-- tooling may not be able to load it, and nothing below needs it. ffi.new/ffi.copy have to
-- be the real ones - modules/download.lua allocates its checksum buffer with them.
local ffi = require("ffi")
Mods = {
    lua = {
        ffi = setmetatable({}, {
            __index = function(_, key)
                if key == "load" then
                    return function() error("no native core in the smoke test") end
                end
                return ffi[key]
            end,
        }),
    },
}

local chunk, err = loadfile(path)
if not chunk then
    io.stderr:write("could not load the module: ", tostring(err), "\n")
    os.exit(1)
end

local ok, online = pcall(chunk)
if not ok then
    io.stderr:write("the module failed to load: ", tostring(online), "\n")
    os.exit(1)
end

local failures = 0
local function check(label, actual, expected)
    local pass = actual == expected
    if not pass then
        failures = failures + 1
    end
    print(string.format("%-4s %-44s got %-6s want %s",
        pass and "ok" or "FAIL", label, tostring(actual), tostring(expected)))
end

-- The module takes its collaborators through init(); the batch rule below needs a
-- glossary that can unmask, and text_is_safe() is the module's own.
local fake_glossary = {
    unmask = function(text, tokens)
        -- mirrors modules/glossary.lua: a token whose placeholder is absent is "missing"
        local missing = 0
        for i = 1, #(tokens or {}) do
            local placeholder = "\226\159\166" .. (i - 1) .. "\226\159\167"
            if not text:find(placeholder, 1, true) then
                missing = missing + 1
            end
        end
        local restored = text:gsub("\226\159\166(%d+)\226\159\167", function(index)
            local token = (tokens or {})[tonumber(index) + 1]
            return token and token.term or ""
        end)
        return restored, missing
    end,
    -- the characters modules/glossary.lua uses, so the guards can be exercised
    placeholder_open = function() return "⟦" end,
    placeholder_close = function() return "⟧" end,
}
online.init(nil, nil, fake_glossary, nil, nil)

-- The guards the offline model needed: key labels and letter-free strings are not
-- sent to it, because it answers them with an invented sentence rather than the
-- original.
check("is_translatable('[F10]')", online.is_translatable("[F10]", "zh-tw"), false)
check("is_translatable('[TAB]')", online.is_translatable("[TAB]", "zh-tw"), false)
check("is_translatable('[Ctrl+S]')", online.is_translatable("[Ctrl+S]", "zh-cn"), false)
check("is_translatable('12')", online.is_translatable("12", "zh-tw"), false)
check("is_translatable('')", online.is_translatable("", "zh-tw"), false)
check("is_translatable('Ammo')", online.is_translatable("Ammo", "zh-tw"), true)
check("is_translatable('Bar Position')", online.is_translatable("Bar Position", "zh-tw"), true)
-- A Chinese string is refused for every target, not just the Chinese ones: has_letters()
-- looks for an ASCII letter, so a string written entirely in CJK counts as "nothing to
-- translate" before the same-language rule is even reached. That keeps punctuation and
-- symbol-only strings away from the model, at the cost of leaving a CJK-only mod alone -
-- a known limitation, to revisit with the per-mod source language work.
check("is_translatable('弹药', 'zh-cn')", online.is_translatable("弹药", "zh-cn"), false)
check("is_translatable('弹药', 'ja')", online.is_translatable("弹药", "ja"), false)

-- The unknown-token guard: SentencePiece's marker means the model dropped content.
check("text_is_safe('Ammo', '弹药')", online.text_is_safe("Ammo", "弹药"), true)
check("text_is_safe('Ammo', '弹\u{2047}药')", online.text_is_safe("Ammo", "弹\226\129\135药"), false)
check("text_is_safe('%s', '没有任何问题')", online.text_is_safe("%s", "没有任何问题"), false)
check("text_is_safe('%d ms', '%d 毫秒')", online.text_is_safe("%d ms", "%d 毫秒"), true)
-- The offline engine's signature failure: it prefixes its own index. Seen live on 2026-10-08,
-- in 39 of its 165 answers.
check("text_is_safe('Bar direction', '[1] 条纹方向') - added index",
    online.text_is_safe("Bar direction", "[1] 条纹方向"), false)
check("text_is_safe('Bar direction', '条纹方向') - no index",
    online.text_is_safe("Bar direction", "条纹方向"), true)
check("text_is_safe('Press [1] to continue', '按 [1] 继续') - the source had it",
    online.text_is_safe("Press [1] to continue", "按 [1] 继续"), true)
check("text_is_safe('Ammo', '')", online.text_is_safe("Ammo", ""), false)

-- The truncation guard, with the string that got through in game: the offline model
-- returned a quarter of it ("curios" also read as "curiosity"), and nothing refused it
-- because the source carries no format specifiers to compare.
local long_en = "Match curios whose Health blessing is at least this percent (max roll 21). 0 disables this check."
check("text_is_safe(truncated description)",
    online.text_is_safe(long_en, "請與此相關的好奇心相匹配,"), false)
check("text_is_safe(full description, zh-cn)",
    online.text_is_safe(long_en, "匹配生命祝福至少达到此百分比（最大值为21）的圣物。0 禁用此检查。"), true)
-- A genuinely compact target language must still pass: German runs longer than English,
-- Chinese shorter, and the bar has to leave room for both.
check("text_is_safe(short but complete)",
    online.text_is_safe("Shows the thin colored line above the connection values.",
                        "顯示連接數值上方的細彩色線條。"), true)
check("text_is_safe(label unaffected)",
    online.text_is_safe("Ammo", "彈"), true)

-- Two strings the real service translated *completely* and the flat quarter-of-the-source rule
-- refused on 2026-09-24 (BetterBots, both never stored, so both showed English in game). Measured
-- against the live endpoint: 17 characters for 72 (23.6%) and 7 for 30 (23.3%). The bar is a sixth
-- for the compacting targets (zh-cn/zh-tw/ja/ko) now and a quarter for everything else, so the
-- truncation above (12.8%) is still refused while these two are accepted.
check("text_is_safe(complete but compact, 23.6%)",
    online.text_is_safe("Stops several bots from using the same kind of ability at the same time.",
                        "阻止多个机器人同时使用同一种技能。", "zh-cn"), true)
check("text_is_safe(complete but compact, 23.3% and exactly at the exemption edge)",
    online.text_is_safe("Health stations and med-crates", "医疗站和医疗箱", "zh-cn"), true)
check("the same two as ja/ko are compacting targets too",
    online.text_is_safe("Health stations and med-crates", "医療ステーションと医療箱", "ja"), true)
-- Outside those targets the quarter still holds: the *same* strings that pass for zh-cn are refused
-- for a Latin target, because a Latin answer that keeps a quarter of the source dropped content.
check("a non-compacting target keeps the quarter",
    online.text_is_safe("Health stations and med-crates", "医疗站和医疗箱", "de"), false)
check("and one that only dropped a little, too",
    online.text_is_safe("Health stations and med-crates", "Kits", "de"), false)
check("and the truncation is refused for a compacting target as well",
    online.text_is_safe(long_en, "請與此相關的好奇心相匹配,", "zh-cn"), false)
-- The reason says characters and names the target: it used to print byte counts as "characters",
-- so a 17-character Chinese answer read as "51 characters for 72".
check("the refusal reason counts characters, not bytes",
    (select(2, online.text_is_safe(long_en, "請與此相關的好奇心相匹配,", "zh-cn"))):find("13 of 97 characters", 1, true) ~= nil,
    true)

-- ---------------------------------------------------------------------------
-- Batching short strings (the offline engine's answer to "a lone label has no
-- context": measured, "Right" alone came back as "這樣的情況", while the same word
-- inside a numbered batch came back right).
--
-- Both halves are pure functions, and both are load-bearing: if the planner puts a
-- sentence into a batch the model truncates it, and if the splitter mis-attributes a
-- part the wrong text lands in the wrong key - the one failure this module exists to
-- prevent. So they are pinned down here.
-- ---------------------------------------------------------------------------
local lim = online.batch_limits
check("batch limit: items", lim.items, 8)
check("batch limit: chars", lim.chars, 160)
check("batch limit: item chars", lim.item_chars, 24)
check("batch markers stay single digit", lim.items < 10, true)

local function item(text) return { mod_id = "m", key = text, en = text } end
local function plan(texts)
    local items = {}
    for i, t in ipairs(texts) do items[i] = item(t) end
    local groups = online.plan_batch_for_tests(items)
    local shapes = {}
    for i, g in ipairs(groups) do
        local names = {}
        for j, one in ipairs(g) do names[j] = one.en end
        shapes[i] = table.concat(names, "|")
    end
    return table.concat(shapes, " / ")
end

-- a run of short labels is grouped up to the item cap, not beyond it
check("plan: 10 short labels",
    plan({ "Ammo", "Health", "Toughness", "Stamina", "Wounds", "Damage", "Speed", "Reload", "Dodge", "Block" }),
    "Ammo|Health|Toughness|Stamina|Wounds|Damage|Speed|Reload / Dodge|Block")
-- ... and balanced by length as well: 24-character labels fill the 160-character
-- budget after six, so the seventh starts a new batch instead of being squeezed in
check("plan: length budget",
    plan({ string.rep("a", 24), string.rep("b", 24), string.rep("c", 24),
           string.rep("d", 24), string.rep("e", 24), string.rep("f", 24),
           string.rep("g", 24) }),
    string.rep("a", 24) .. "|" .. string.rep("b", 24) .. "|" .. string.rep("c", 24) .. "|" ..
    string.rep("d", 24) .. "|" .. string.rep("e", 24) .. "|" .. string.rep("f", 24) ..
    " / " .. string.rep("g", 24))
-- a sentence is long enough to carry its own context: never batched, and it also
-- breaks the run so the labels after it are not joined across it
check("plan: sentence is alone",
    plan({ "Ammo", string.rep("word ", 8) .. "end", "Block" }),
    "Ammo / " .. string.rep("word ", 8) .. "end / Block")
check("plan: multi-line text is alone",
    plan({ "Ammo\nDetail", "Block" }), "Ammo\nDetail / Block")

local no_batch = item("Right")
no_batch.no_batch = true
check("plan: no_batch item is alone",
    table.concat((function()
        local g = online.plan_batch_for_tests({ no_batch, item("Left") })
        local out = {}
        for i, group in ipairs(g) do
            local names = {}
            for j, one in ipairs(group) do names[j] = one.en end
            out[i] = table.concat(names, "|")
        end
        return out
    end)(), " / "), "Right / Left")

-- The splitter: markers the model kept, and the leading one it sometimes swallows.
local function split(text, count)
    local parts = online.split_batch_for_tests(text, count)
    if not parts then return "nil" end
    return table.concat(parts, "|")
end
check("split: markers kept", split("[1] 左側 [2] 中部 [3] 右側", 3), "左側|中部|右側")
check("split: leading marker swallowed", split("左側 [2] 中部 [3] 右側", 3), "左側|中部|右側")
check("split: extra spaces", split("[1]   Ammo  [2] Health ", 2), "Ammo|Health")
check("split: a middle marker lost", split("[1] 左側 中部 [3] 右側", 3), "nil")
check("split: the last marker lost", split("[1] 左側 [2] 中部", 3), "nil")
check("split: an empty part", split("[1] Ammo [2]  [3] Block", 3), "nil")
check("split: no markers at all", split("左側 中部", 2), "nil")
check("split: single part needs no marker", split("彈藥", 1), "彈藥")
check("split: single empty part", split("   ", 1), "nil")
check("split: no text", split("", 2), "nil")

-- Does a long string get split before a trailing unit, so the unit is translated on its own
-- and the meaning changes? No, and this is the pair of rules that says so:
--   * split_lines() breaks *only* at line breaks, so a single-line string is one piece however
--     long it is - "Increases damage by 15% per stack" goes to the engine whole;
--   * a piece that carries no letters is not translated at all (translatable() -> false) and is
--     kept verbatim, so a multi-line string whose last line is just a counter word (个) or a
--     number does not have that piece sent off on its own.
local long_line = "Increases damage by 15% per stack, up to a maximum of 5 stacks"
local pieces = online.split_lines_for_tests(long_line)
check("split: a long single-line string is one piece", #pieces, 1)
check("split: and it is that string, unbroken", pieces[1], long_line)

pieces = online.split_lines_for_tests("Increases damage by 15%\n个")
check("split: only the line break splits", #pieces, 2)
check("split: the second piece is the unit", pieces[2], "个")
check("split: a lone unit is never translated on its own",
    online.is_translatable("个", "zh-cn"), false)
check("split: nor is a unit with its number", online.is_translatable("5 个", "zh-cn"), false)
check("split: while the sentence before it still is",
    online.is_translatable("Increases damage by 15%", "zh-cn"), true)

-- Styled asset names are left in English: a colour swatch, and a font-picker entry. The font
-- case came from a live run - two mods wrap each font name as {#font(id)}Proxima Nova Bold
-- {#reset()}, and asking a service to translate that produced refusals (the markup
-- placeholders were dropped) instead of an answer, on the tier that is rate limited.
-- Measured: 26 of 41 queued keys in one run were these.
local is_asset = online.is_asset_entry_for_tests

-- The colour-name rule, from the report that five-word names slipped through: NumericUI's list showed
-- "Ui Hud 绿色超轻款" for "Ui Hud Green Super Light" while its four-word neighbours stayed English.
check("a five word colour name is a swatch", online.is_asset_entry_for_tests(
    "{#color(216,237,190)}Ui Hud Green Super Light{#reset()}"), true)
check("and so is a six word style name", online.is_asset_entry_for_tests(
    "{#color(113,126,103)}Terminal Text Body Sub Header{#reset()}"), true)
check("a styled instruction is not", online.is_asset_entry_for_tests(
    "{#color(255,0,0)}Reload your weapon and fire{#reset()}"), false)
check("a styled sentence is not", online.is_asset_entry_for_tests(
    "{#color(255,0,0)}This sentence is styled.{#reset()}"), false)
check("a list of two swatches is not one name", online.is_asset_entry_for_tests(
    "{#color(1,1,1)}Fire{#reset()} and {#color(2,2,2)}Ice{#reset()}"), false)
-- A whole-string font run is a style name whatever it says: that is structural, and it is why this one is
-- skipped. (The case, length and punctuation guesses this rule used to make were removed once the game's
-- colour table turned out to cover every case they did - measured, 0 entries over 19 store files.)
check("a font run is a style name", online.is_asset_entry_for_tests(
    "{#font(giant)}Pick up the ammo now{#reset()}"), true)

-- The regression that followed: requiring Title Case translated every lower-case colour name in
-- true_level.lua's palette (476 entries, 431 of them colour names). A name is all Title Case OR all
-- lower case; only a mixture is a sentence.
-- The game's colour table (scripts/foundation/utilities/color.lua) is the rule's hardest signal: every mod
-- with a colour picker iterates Color.list, which is why their lists are identical. The stub stands in for
-- it here, and has to be in place before the asset assertions below. Names are underscored in the table,
-- spaced in the strings.
Color = { list = { "alice_blue", "citadel_agrax_earthshade", "cheeseburger", "tan", "maroon", "medium_purple",
    "ui_health_default", "terminal_background_selected", "item_rarity_desaturated_1" } }

check("a lower-case colour name is a swatch", online.is_asset_entry_for_tests(
    "{#color(240,248,255)}alice blue{#reset()}"), true)
check("and a lower-case paint name", online.is_asset_entry_for_tests(
    "{#color(90,87,63)}citadel agrax earthshade{#reset()}"), true)
check("a mixed-case instruction is still translated", online.is_asset_entry_for_tests(
    "{#color(255,0,0)}Pick up the ammo now{#reset()}"), false)

-- The pattern the user spotted in true_level.lua's palette: most of the names that had been translated
-- start with a UI or asset word (citadel 163, ui 68, terminal 30, item 18). That settles it outright,
-- whatever the length or the capitalisation.
check("an asset prefix decides it", online.is_asset_entry_for_tests(
    "{#color(114,73,30)}citadel xv88{#reset()}"), true)
check("however long the name is", online.is_asset_entry_for_tests(
    "{#color(1,1,1)}terminal background gradient selected{#reset()}"), true)
check("a sentence is still a sentence", online.is_asset_entry_for_tests(
    "{#color(255,0,0)}your team is going down fast{#reset()}"), false)

check("a game colour name is a swatch", online.is_asset_entry_for_tests(
    "{#color(240,248,255)}alice blue{#reset()}"), true)
check("even one the heuristics would let through", online.is_asset_entry_for_tests(
    "{#color(1,1,1)}terminal background selected{#reset()}"), true)
check("and one that is really an instruction is still a sentence", online.is_asset_entry_for_tests(
    "{#color(255,0,0)}your team is going down fast{#reset()}"), false)
check("a font entry is a name", online.is_asset_entry_for_tests(
    "{#font(giant)}Ammo{#reset()}"), true)
check("asset: a colour swatch is left alone",
    is_asset("{#color(162,158,145)}Medium Purple{#reset()}"), true)
check("asset: a font-picker entry is left alone",
    is_asset("{#font(mono_tide_bold)}Mono Tide Bold{#reset()}"), true)
check("asset: another font entry, with a raw id inside the tag",
    is_asset("{#font(itc_novarese_medium)}Itc Novarese Medium{#reset()}"), true)
check("asset: two styled runs are real text, not an asset name",
    is_asset("{#color(1,2,3)}Fire{#reset()} and {#color(4,5,6)}Ice{#reset()}"), false)
check("asset: plain interface text is untouched",
    is_asset("Reload Speed"), false)
check("asset: an unstyled colour name is not an asset entry either",
    is_asset("Rakarth Flesh"), false)
-- A styled *name* with nothing around it is still skipped (that is the swatch shape).
-- A styled word the game's table does not know and that carries no asset prefix is translated now: the
-- shape alone stopped being enough when the case, length and punctuation guesses were removed. (Measured:
-- no such string exists in any store on this machine - the guesses marked 0 entries the table did not.)
check("asset: a styled word outside the table is not a name on shape alone",
    is_asset("{#color(14,127,120)}Cragtown{#reset()}"), false)
-- What the user asked about: a sentence that merely *carries* colour must be translated, not skipped.
check("asset: a coloured sentence is translated, not skipped",
    is_asset("{#color(255,0,0)}Warning: the reactor is failing{#reset()}"), false)
check("asset: a coloured sentence with no punctuation is still a sentence",
    is_asset("{#color(255,0,0)}your team is going down fast{#reset()}"), false)
check("asset: prose outside the styled run is translated too",
    is_asset("{#color(14,127,120)}Citadel Coelia Greenshade{#reset()} is a colour"), false)
check("asset: a font tag that is not the whole string, with prose, is translated",
    is_asset("{#font(arial)}Reload Speed{#reset()} now"), false)
check("asset: a tag with no colour or font function is not a reason to skip",
    is_asset("{#reset()}Reload Speed"), false)
-- The trade this rule makes, stated rather than discovered later: a whole string wrapped in one
-- font run is treated as the font's name even if the text inside it happens to be a label. That
-- is the same trade the colour rule has always made (a label wrapped in a colour tag is skipped
-- too), and the "Translate colour names" option takes both on for a player who wants them.
check("asset: a whole-string font run is skipped, label or not",
    is_asset("{#font(arial)}Reload Speed{#reset()}"), true)

-- The rule that keeps a batch from ever being worse than a solo request. Measured: the-- batch left "EXIT" and "BUY" in English while the same strings, alone, came back as
-- "退出" and "購買" - so an unchanged part has to be refused, not stored as "unchanged".
local refusal = online.batch_part_refusal_for_tests
check("batch part: translated -> usable",
    refusal({ en = "EXIT" }, "EXIT", "退出", {}) == nil, true)
check("batch part: unchanged -> refused",
    refusal({ en = "EXIT" }, "EXIT", "EXIT", {}) ~= nil, true)
check("batch part: dropped placeholder -> refused",
    refusal({ en = "Health" }, "\226\159\1660\226\159\167", "生命力", { { term = "生命" } }) ~= nil, true)
check("batch part: placeholder kept -> usable",
    refusal({ en = "Health" }, "\226\159\1660\226\159\167", "\226\159\1660\226\159\167",
        { { term = "生命" } }) == nil, true)
check("batch part: format specifier lost -> refused",
    refusal({ en = "Mastery %s" }, "Mastery %s", "掌握", {}) ~= nil, true)

-- What a batched *online* request says. The free endpoints are rate limited and easily cut
-- off, so one request per several short labels is the difference between finishing a run and
-- being throttled out of it; the trade is that the service has to copy the markers back.
-- Measured on all four endpoints (clients5, gtx, MyMemory, DeepL): "[1] Reload Speed [2] Ammo
-- [3] Damage [4] Cancel" came back with every marker intact and each part translated.
do
    online.state.lang = "zh-cn"
    -- masks one known term, leaves the rest alone: the point is that each item is masked on
    -- its own, so its placeholder numbers belong to its own token list
    online.init(nil, nil, {
        mask = function(text)
            if text == "Reload Speed" then
                return "\226\159\1660\226\159\167", { { term = "裝彈速度" } }
            end
            return text, {}
        end,
    }, nil, nil)

    local items = { { en = "Reload Speed" }, { en = "Ammo" }, { en = "Damage" } }
    local text, parts, tokens = online.join_batch_for_tests(items, "google_clients5")
    check("batch request: numbered, one part per item",
        text, "[1] \226\159\1660\226\159\167 [2] Ammo [3] Damage")
    check("batch request: three parts", #parts, 3)
    check("batch request: each part is masked on its own", parts[1], "\226\159\1660\226\159\167")
    check("batch request: and its own token list comes with it", #tokens[1], 1)
    check("batch request: an unmasked item keeps its text", parts[2], "Ammo")

    local single, single_parts = online.join_batch_for_tests({ { en = "Ammo" } }, "google_clients5")

-- A line break is hidden from the service like a term (services collapse blank lines: bing turned
-- a tooltip's `\n\n` into `\n`, and once removed both breaks). The online text must therefore
-- contain no raw newline, and the break must sit in the token list as a raw token.
local two_lines = { { mod_id = "m", key = "k", en = "first line\n\nsecond line", hash = "h" } }
local joined_text, _, joined_tokens = online.join_batch_for_tests(two_lines, "bing")
check("breaks: the masked text carries no raw newline",
    joined_text:find("\n", 1, true) == nil, true)
local raw_tokens = 0
for _, token in ipairs(joined_tokens[1] or {}) do
    if token.raw and token.term == "\n" then raw_tokens = raw_tokens + 1 end
end
check("breaks: both breaks are tokens", raw_tokens, 2)
local plain = { { mod_id = "m", key = "k2", en = "one line only", hash = "h" } }
local plain_text, _, plain_tokens = online.join_batch_for_tests(plain, "bing")
check("breaks: a single-line item is untouched", plain_text:find("\n", 1, true) == nil, true)
check("breaks: and gets no extra tokens", #(plain_tokens[1] or {}), 0)
    check("batch request: one item has no marker", single, "Ammo")
    check("batch request: and one part", #single_parts, 1)
end

-- When the whole free tier is down, the run waits and tries the tier again instead of ending:
-- that tier is the fallback for a player with no key and no model, so stopping helps nobody.
-- Bounded, so a machine that is simply offline gets three 5-minute chances and then the usual
-- "every provider was unreachable" stop.
do
    local notices = {}
    online.init({ popup = function(_, key, ...) notices[#notices + 1] = { key = key, args = { ... } } end,
                  info = function() end, warn = function() end, log = function() end },
                nil, fake_glossary, { api_provider = function() return "deepl" end,
                                      resolve = function() return "online_free" end,
                                      providers_for = function() return { "google_clients5" } end }, nil)
    online.state.engine = "online_free"

    local _, limit, cooldown = online.tier_retry_for_tests()
    check("tier retry: five minutes, three attempts", cooldown, 300)
    check("tier retry: the bound is three", limit, 3)

    local item = { mod_id = "m", key = "k", en = "Reload Speed", hash = "" }
    check("tier retry: a failing tier waits instead of ending the run",
        online.retry_whole_tier_for_tests({}, item, "unreachable"), true)
    check("tier retry: and the wait is visible", online.status().cooldown > 0, true)
    check("tier retry: the notice names the attempt",
        notices[1] and notices[1].key, "free_tier_retry")
    check("tier retry: and the item is back in the queue", online.status().left > 0, true)

    online.retry_whole_tier_for_tests({}, item, "unreachable")
    check("tier retry: a third wait is still allowed",
        online.retry_whole_tier_for_tests({}, item, "unreachable"), true)
    check("tier retry: but not a fourth", 
        online.retry_whole_tier_for_tests({}, item, "unreachable"), false)

    -- A provider answering again clears the budget, so a later outage gets its own three waits.
    local note_success = online.note_provider_success_for_tests
    if note_success then
        note_success("google_clients5")
        check("tier retry: a working provider resets the attempts",
            online.tier_retry_for_tests() == 0, true)
    end
end

-- Which way a batch travels. A provider with its own multi-text form (DeepL: `text=a&text=b`)
-- carries the labels as separate parameters - nothing extra to bill, nothing to copy back - and
-- the reply is read by position. Everything else joins them with [n] markers, which is what a
-- *custom* endpoint gets: the player described that endpoint, and a generic marker request works
-- with any of them.
do
    online.set_core_for_tests({
        at_online_supports_multi_text = function(provider)
            return provider == "deepl" and 1 or 0
        end,
    })
    check("batch mode: the API uses its own multi-text form",
        online.native_batch_for_tests("deepl", 3), true)
    check("batch mode: a single string is not a batch",
        online.native_batch_for_tests("deepl", 1), false)
    check("batch mode: the free hosts keep markers",
        online.native_batch_for_tests("google_clients5", 3), false)
    check("batch mode: so does a custom endpoint",
        online.native_batch_for_tests("custom", 3), false)
    online.set_core_for_tests(nil)
    check("batch mode: with no core loaded at all, markers",
        online.native_batch_for_tests("deepl", 3), false)
end

-- Pacing: the free endpoints are the ones a burst gets cut off on, so they have to be the
-- slower of the two - a whole second between requests, against a quarter of a second for a
-- paid API. This is a rule about which tier is fragile, so it is pinned here rather than left
-- to whoever edits the tuning block next.
check("free requests are a second apart or slower",
    online.min_interval_for_tests("online_free") >= 1.0, true)
check("the paid API is allowed to be faster",
    online.min_interval_for_tests("online_api") < 1.0, true)
check("and the free tier is the slower one",
    online.min_interval_for_tests("online_free") > online.min_interval_for_tests("online_api"), true)

-- The balance that keeps a sentence out of a batch. An item is eligible only when it is short
-- (<= 24 characters, counted in UTF-8 characters rather than bytes), has no line break, and was
-- not part of a batch that already failed; a batch stops at 8 items *and* at 160 characters, so
-- a handful of longer phrases cannot be pushed into one request either. plan_batch_for_tests()
-- drives the real queue and the real take_batch(), so this is what dispatch() does - and the
-- online engines take the same route, which is why these rules cover them too.
do
    local function batch_items(texts)
        local out = {}
        for i, text in ipairs(texts) do
            out[i] = { en = text, key = "k" .. i, mod_id = "m", hash = "" }
        end
        return out
    end

    local long = string.rep("x", 120)
    local groups = online.plan_batch_for_tests(batch_items({ "Ammo", long, "Damage" }))
    check("balance: a long string is not batched", #groups, 3)
    check("balance: and it travels alone", #groups[2], 1)

    groups = online.plan_batch_for_tests(batch_items({ "Ammo", "line one\nline two", "Damage" }))
    check("balance: a multi-line string is not batched", #groups, 3)
    check("balance: and it travels alone too", #groups[2], 1)

    -- 24 characters each: six fit inside 160, the seventh would make 168
    local wide = {}
    for i = 1, 8 do
        wide[i] = string.rep("w", 24)
    end
    groups = online.plan_batch_for_tests(batch_items(wide))
    check("balance: the character cap splits the batch", #groups, 2)
    check("balance: six of 24 characters fit in 160", #groups[1], 6)

    -- short labels: the item cap is what binds
    groups = online.plan_batch_for_tests(batch_items({ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" }))
    check("balance: the item cap splits too", #groups, 2)
    check("balance: eight per batch", #groups[1], 8)

    -- an item that already came back unusable from a batch is never regrouped
    local mixed = batch_items({ "Ammo", "Damage", "Cancel" })
    mixed[2].no_batch = true
    groups = online.plan_batch_for_tests(mixed)
    check("balance: an item marked no_batch is not regrouped", #groups, 3)
end

-- ---------------------------------------------------------------------------
-- Multi-line strings (the mask-once, translate-each-line, join-back-verbatim path)
--
-- Real mod text carries line breaks (Enhanced_descriptions joins descriptions with
-- .."\n"), and a model given the whole block as one request moves or drops them. The
-- split has to keep the exact separator so the reassembled string is byte-identical
-- outside the translated pieces - including the literal backslash-n form, which the
-- game expands later and which must therefore survive as written.
-- ---------------------------------------------------------------------------
local function lines(text)
    local segments, separators = online.split_lines_for_tests(text)
    return table.concat(segments, "|") .. " ## " .. table.concat(separators, ",")
end

check("has_line_break('a\\nb')", online.has_line_break_for_tests("a\nb"), true)
check("has_line_break('a\\\\nb') as text", online.has_line_break_for_tests("a\\nb"), true)
check("has_line_break('a\\r\\nb')", online.has_line_break_for_tests("a\r\nb"), true)
check("has_line_break('single line')", online.has_line_break_for_tests("single line"), false)
check("has_line_break('')", online.has_line_break_for_tests(""), false)

check("split_lines: two real breaks", lines("On Energised Attacks:\nHeavy Melee Damage,\nStacks 3 times."),
    "On Energised Attacks:|Heavy Melee Damage,|Stacks 3 times. ## \n,\n")
check("split_lines: CRLF is preserved", lines("first\r\nsecond"), "first|second ## \r\n")
check("split_lines: the literal form", lines("line one\\nline two"), "line one|line two ## \\n")
check("split_lines: trailing break keeps the empty piece", lines("only line\n"), "only line| ## \n")
check("split_lines: no break at all", lines("plain"), "plain ## ")
check("split_lines: placeholder-only line survives",
    lines("\226\159\1660\226\159\167\nSome text"), "\226\159\1660\226\159\167|Some text ## \n")

-- A multi-line string must never take part in a batch: its lines are the unit of work.
check("plan: a multi-line string is alone",
    plan({ "Ammo", "On Energised Attacks:\nDamage", "Block" }),
    "Ammo / On Energised Attacks:\nDamage / Block")
check("plan: the literal \\n form is alone too",
    plan({ "Ammo", "one\\ntwo", "Block" }), "Ammo / one\\ntwo / Block")

-- ---------------------------------------------------------------------------
-- The refusal budget and the parked-key marker
--
-- A refusal is a content problem, so the same model asked the same way answers the same
-- way: retrying it forever wastes the run and makes the "refused" counter meaningless.
-- After three refusals the key is parked for that engine, and any other engine picks it up
-- again - which is what makes "switch to the API" redo the work. Two things can go wrong
-- here and both are destructive in different ways: parking a key for *every* engine (it
-- would never be translated again) or losing the counter (it would be retried forever).
-- ---------------------------------------------------------------------------
local retry = online.retry_after_refusal_for_tests
check("refusal budget: 3 tries", online.max_local_refusals, 3)
check("refusal budget: 1st refusal retries", retry(1), true)
check("refusal budget: 2nd refusal retries", retry(2), true)
check("refusal budget: 3rd refusal parks", retry(3), false)
check("refusal budget: later refusals stay parked", retry(9), false)
check("refusal budget: a missing count retries", retry(nil), true)

local store_mod = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/store.lua"))()
store_mod.init({ TRANSLATIONS_DIR = ".", file_exists = function() return false end })

local data = {}
check("store: first refusal counts 1", store_mod.note_refusal(data, "k", "Hello", "h1", "local_base"), 1)
check("store: second refusal counts 2", store_mod.note_refusal(data, "k", "Hello", "h1", "local_base"), 2)
check("store: third refusal counts 3", store_mod.note_refusal(data, "k", "Hello", "h1", "local_base"), 3)
check("store: parked for that engine", (store_mod.parked_for(data, "k", "h1")), "local_base")
check("store: lookup still says untranslated", store_mod.lookup(data, "k", "Hello", "h1"), nil)
-- another engine gets a fresh count, and a changed source is not parked at all
check("store: another engine starts over",
    store_mod.note_refusal(data, "k", "Hello", "h1", "deepl"), 1)
check("store: now parked for the other engine", (store_mod.parked_for(data, "k", "h1")), "deepl")
check("store: a changed source is not parked", store_mod.parked_for(data, "k", "h2"), nil)
-- a stored translation ends the failure story
check("store: storing clears the marker", (function()
    store_mod.set_entry(data, "k", "Hello", "h1", "你好", "local_base")
    return store_mod.parked_for(data, "k", "h1")
end)(), nil)
check("store: and the text is there", store_mod.lookup(data, "k", "Hello", "h1"), "你好")
-- the marker has to survive a save, or every launch would retry the same strings
local parked_text = store_mod.serialize("m", "zh-tw", { entries = {
    k = { en = "Hello", hash = "h1", refused_by = "local_base", refusals = 3 },
} })
check("store: the marker is written to the file",
    parked_text:find("refused_by = \"local_base\"", 1, true) ~= nil
        and parked_text:find("refusals = 3", 1, true) ~= nil, true)

-- Round trip through a real file: the count is the whole point of writing it down, so
-- "serialize looks right" is not enough - it has to load back as a parked key.
do
    local path = os.tmpname()
    local f = assert(io.open(path, "wb"))
    f:write(parked_text)
    f:close()
    local reloaded = assert(loadfile(path))()
    os.remove(path)
    check("store: the marker survives a save/load round trip",
        store_mod.parked_for(reloaded, "k", "h1"), "local_base")
    check("store: and the count came back", select(2, store_mod.parked_for(reloaded, "k", "h1")), 3)
end

print(string.format("%d failure(s)", failures))

-- ---------------------------------------------------------------------------
-- scanner.lua: which stored answers count as "came from an offline model"
--
-- The redo pass (scanner.M.scan with opts.redo_local) moves those entries back to
-- pending so an online engine replaces them. Getting the predicate wrong either
-- overwrites hand-written translations or re-translates the local model's own output
-- forever, so it is pinned here.
-- ---------------------------------------------------------------------------
local scanner = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/scanner.lua"))()
scanner.init(nil, nil)
check("scanner: local_base is offline", scanner.is_local_source("local_base"), true)
check("scanner: local_large is offline", scanner.is_local_source("local_large"), true)
check("scanner: unmasked is offline", scanner.is_local_source("unmasked"), true)
check("scanner: deepl is not", scanner.is_local_source("deepl"), false)
check("scanner: manual is not", scanner.is_local_source("manual"), false)
check("scanner: unchanged is not", scanner.is_local_source("unchanged"), false)
check("scanner: nil is not", scanner.is_local_source(nil), false)

-- The test button stops the run to keep its reply separate; the frame loop needs to ask "is anything in flight
-- yet?" before it can start that run again.
do
    local onl = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/online.lua"))()
    check("busy: exported", type(onl.busy), "function")
    check("busy: nothing in flight reads false", onl.busy(), false)
    -- A test asked for mid-run is queued rather than refused; the queue driver runs it at the next gap.
    check("test: request_test is exported", type(onl.request_test), "function")
    check("test: nothing queued to begin with", onl.test_pending(), false)
    onl.request_test({}, "zh-cn")
    check("test: a request is queued", onl.test_pending(), true)
end

-- ---------------------------------------------------------------------------
-- An edit made in game has to survive the next flush.
--
-- The store keeps one table per mod and language for the whole session, and the flush writes that table back. So
-- a translation edited on disk while the game was running was silently reverted - the user found editing a
-- translation in game was pointless. The flush now notices that the file changed (its size, which is cheap) and
-- re-reads it before writing, merging:
--
--   * a hand written entry on disk (no src line) always wins - that is the file''s own contract;
--   * a key that exists only on disk is the player''s and is taken;
--   * anything else this run produced is kept.
-- ---------------------------------------------------------------------------
do
    local onl = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/online.lua"))()
    local merge = onl.merge_from_disk_for_tests
    check("edit: the merge is exported", type(merge), "function")

    local function fresh()
        return { entries = {
            a = { en = "A", hash = "h", text = "运行时译文", src = "deepl" },
            c = { en = "C", hash = "h", text = "仅内存", src = "deepl" },
        } }
    end
    local disk = { entries = {
        a = { en = "A", hash = "h", text = "磁盘上的旧文", src = "baidu" },
        b = { en = "B", hash = "h", text = "磁盘新加的", },
        c = { en = "C", hash = "h", text = "玩家改过的", },
    } }

    -- This session wrote none of these, so every entry on disk is the player's and every one of them wins.
    local m1 = fresh()
    local taken = merge(m1, disk, {})
    check("edit: the disk wins when this session wrote nothing", m1.entries.a.text, "磁盘上的旧文")
    check("edit: the hand written one too", m1.entries.c.text, "玩家改过的")
    check("edit: and a disk-only key is taken", m1.entries.b.text, "磁盘新加的")
    check("edit: the count reports how many", taken, 3)

    -- This session wrote a and c. The disk now holds different text for both, which is an edit: it wins.
    local m2 = fresh()
    local took2 = merge(m2, disk, { a = "运行时译文", c = "仅内存" })
    check("edit: an edit over a key this session wrote still wins", m2.entries.a.text, "磁盘上的旧文")
    check("edit: and likewise for the other", m2.entries.c.text, "玩家改过的")
    check("edit: a disk-only key is taken too", m2.entries.b.text, "磁盘新加的")
    check("edit: three taken", took2, 3)

    -- But when the disk still holds exactly what this session wrote, there is no edit and ours stays.
    local m3 = fresh()
    local disk_same = { entries = {
        a = { en = "A", hash = "h", text = "运行时译文", src = "deepl" },
    } }
    check("edit: unchanged disk text leaves ours alone", merge(m3, disk_same, { a = "运行时译文" }), 0)
    check("edit: and the text is still ours", m3.entries.a.text, "运行时译文")

    check("edit: an empty disk table is a no-op", merge(fresh(), { entries = {} }, {}), 0)
end

-- ---------------------------------------------------------------------------
-- Percent escapes survive a round trip through the service.
--
-- Three FpsDoctor strings were refused three times each with "translation has 1 stray '%' the source does not
-- have". The cause was not the guard: their source contains "%%" - a format escape, because DMF passes every
-- translation through string.format - and DeepL tidied it into a single "%", which is not an escape but a syntax
-- error waiting for the first localize() call.
--
-- So the service is shown a plain percent and the reply is escaped back. Real specifiers are left alone.
-- ---------------------------------------------------------------------------
do
    local onl = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/online.lua"))()
    local P = onl._pct_for_tests
    check("percent: the helpers are exported", type(P), "table")

    local cases = {
        { "92%% at 90%%", "92% at 90%",    "92%% at 90%%" },
        { "1%% low",      "1% low",        "1%% low" },
        { "100%",         "100%",          "100%%" },
        { "%s and %d",    "%s and %d",     "%s and %d" },
        { "%.2f sec",     "%.2f sec",      "%.2f sec" },
        { "no percent",   "no percent",    "no percent" },
    }
    for _, c in ipairs(cases) do
        check("percent: " .. c[1] .. " leaves as " .. c[2], P.unescape(c[1]), c[2])
        check("percent: and returns as " .. c[3], P.escape(c[2]), c[3])
    end
    -- what the guard must see: the escaped form, which matches the source
    check("percent: a dropped escape comes back", P.escape("92% at 90%"), "92%% at 90%%")
end

-- ---------------------------------------------------------------------------
-- A space between two Chinese characters is the service carrying English word spacing into Chinese.
--
-- The counter-example is in the user''s own store: "Cancel Edit" - cancel is a term (取消), edit is prose - was
-- stored by DeepL as "取消 编辑". This rule was written, removed and written again; the removal rested on a
-- corpus count of zero that was only zero because those files held Baidu''s output at the time.
--
-- Both halves are asserted, because the two are easy to confuse and only one belongs here: a space after an
-- English colon ("Language: 简体中文") and a space beside Latin or a digit are English spacing and stay.
-- ---------------------------------------------------------------------------
do
    local g = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/glossary.lua"))()
    g.init({ MOD_DIR = ".", file_exists = function() return false end,
             load_lua_file = function() return nil, "stub" end, log = function() end })

    check("cjk space: two Chinese characters are joined", g.tidy("取消 编辑", "zh-cn"), "取消编辑")
    check("cjk space: a Chinese full stop too", g.tidy("迷路了。 其他", "zh-cn"), "迷路了。其他")
    check("cjk space: an English colon keeps its space", g.tidy("Language: 简体中文", "zh-cn"), "Language: 简体中文")
    check("cjk space: Latin keeps its space", g.tidy("在 HUD 上显示", "zh-cn"), "在 HUD 上显示")
    check("cjk space: a digit keeps its space", g.tidy("即使为 1 或 0", "zh-cn"), "即使为 1 或 0")
    check("cjk space: Korean is not touched", g.tidy("탄약 수", "ko"), "탄약 수")
    check("cjk space: Russian is not touched", g.tidy("боезапас счет", "ru"), "боезапас счет")
    -- Japanese is where the general version failed: the game writes a space after the middle dot.
    check("cjk space: Japanese keeps its own spacing", g.tidy("ビッグボックス・ オブ・ハート", "ja"),
        "ビッグボックス・ オブ・ハート")
    check("cjk space: and a Japanese phrase with a space", g.tidy("ダム労働者ハブ デルタ-9", "ja"),
        "ダム労働者ハブ デルタ-9")
end

-- ---------------------------------------------------------------------------
-- A string that is nothing but terms is answered from the terms.
--
-- Measured with Baidu: a string of bare markers comes back as rubbish - "[a] [b]" as "a ____ b", brackets gone
-- and the gap filled with underscores - and while the guard refuses that answer, the key then never gets
-- translated at all. When every word is a term of ours there is nothing to send: the terms' own values are the
-- whole answer. "Psyker Scream" (灵能者 尖叫) is the shape the user asked about, and two Chinese terms are
-- joined without the space English puts between words.
-- ---------------------------------------------------------------------------
do
    local g = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/glossary.lua"))()
    g.init({ MOD_DIR = here .. "/..",
             file_exists = function(path)
                 local f = io.open(path, "rb"); if f then f:close(); return true end; return false end,
             load_lua_file = function(path) return assert(loadfile(path))(), nil end,
             log = function() end })
    assert(g.load())

    local function terms_only(text)
        local m, tk = g.mask(text, "zh-cn", true)
        return #tk > 0 and m:find("[%a]") == nil, g.glue_cjk(g.unmask(m, tk, m))
    end

    local only, composed = terms_only("Plasma Gun")
    check("terms only: a whole string that is one term is composed locally", only, true)
    check("terms only: and the term is the answer", composed, "等离子枪")
    local only2, composed2 = terms_only("Reload Speed")
    check("terms only: Reload Speed likewise", only2, true)
    check("terms only: with the game's own word for it", composed2, "装弹速度")

    -- A word that is not a term keeps the string going to the service, because part of it is prose.
    local mixed = g.mask("Psyker Scream", "zh-cn", true)
    check("terms only: a word that is not a term still leaves prose behind", mixed:find("[%a]") ~= nil, true)

    -- Two Chinese neighbours are glued; a Chinese term next to a Latin one keeps its space.
    check("terms only: two Chinese terms are joined", g.glue_cjk("灵能者 尖叫"), "灵能者尖叫")
    check("terms only: a Latin neighbour keeps the space", g.glue_cjk("Show 浩劫任务"), "Show 浩劫任务")
end

-- ---------------------------------------------------------------------------
-- A space the service inserts between two placeholders that were adjacent in the source.
--
-- The user''s last find, with the distribution that made it actionable: DeepL does not do this, Baidu does.
-- "{#color(144,155,136)}[X]{#reset()}" was stored as "{#color(144,155,136)} [X]{#reset()}" - a leading space in
-- a tooltip. The earlier space rule could not see it: that one wants a Chinese neighbour, and this side is
-- "[X]", a source glyph we masked ourselves.
--
-- The rule compares with the source rather than guessing: only a space between two placeholders that are
-- adjacent in the source is the service''s. A space the source itself had is left where it is.
-- ---------------------------------------------------------------------------
do
    local g = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/glossary.lua"))()
    g.init({ MOD_DIR = ".", file_exists = function() return false end,
             load_lua_file = function() return nil, "stub" end, log = function() end })
    local O, C = g.placeholder_open(), "⟧"
    local function ph(i) return O .. tostring(i) .. C end

    local source = "{#color(144,155,136)}[X]{#reset()}"
    local masked, tokens = g.mask(source, "zh-cn", true)
    local inserted = masked:gsub("(" .. O .. "%d+" .. C .. ")", "%1 ", 1)
    check("service space: a space the source did not have is removed",
        g.unmask(inserted, tokens, masked), source)
    check("service space: and the untouched reply is unchanged",
        g.unmask(masked, tokens, masked), source)

    -- A space between two placeholders the source kept apart stays where it is. This is the ordinary English
    -- case - two terms side by side have a space between them ("Psyker Scream" - 灵能者 尖叫) - and the rule
    -- must not touch it, which is exactly why it compares with the source instead of looking at the characters.
    local apart = ph(0) .. " " .. ph(1)
    check("service space: a source space between two terms survives",
        g.unmask(apart, {}, apart), apart)

    -- The real shape of that case, with the *real* glossary doing the tokenising: a term next to a word keeps
    -- the space that was between them, and a term that fills the whole string simply becomes the term.
    --
    -- The block above uses a stubbed glossary (no terms at all) because the placeholder-level rule does not need
    -- one; these two do, so they load the shipped table.
    do
        local real = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/glossary.lua"))()
        real.init({ MOD_DIR = here .. "/..",
                    file_exists = function(path)
                        local f = io.open(path, "rb"); if f then f:close(); return true end; return false end,
                    load_lua_file = function(path) return assert(loadfile(path))(), nil end,
                    log = function() end })
        check("service space: the shipped glossary loads", real.load(), true)
        check("service space: and has terms", real.total() > 1000, true)
        for _, case in ipairs({ { "Psyker Scream", "灵能者 Scream" }, { "Reload Speed", "装弹速度" } }) do
            local m, tk = real.mask(case[1], "zh-cn", true)
            check("service space: " .. case[1] .. " restores to " .. case[2],
                real.unmask(m, tk, m), case[2])
        end
    end
end

-- ---------------------------------------------------------------------------
-- The in-memory reuse map does not outlive the engine that filled it.
--
-- The user switched DeepL -> Baidu and got a file with two entries still reading src = "deepl" and DeepL's
-- wording. Those keys were never sent: reused answers are stored as { text, src }, and the map survived the
-- switch, so a key whose source text was already in it was "answered" from DeepL''s text - engine marker and
-- all. Clearing it costs nothing but the shortcut; the store is untouched and no other mod is affected.
-- ---------------------------------------------------------------------------
do
    local onl = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/online.lua"))()
    local m = onl.shared_text_for_tests
    m.clear()
    m.remember("SomeMod", "zh-cn", "Reload Speed", "装填速度", "deepl")
    check("reuse: an answer is remembered with its engine",
        m.get("SomeMod", "zh-cn", "Reload Speed").src, "deepl")
    check("reuse: and is not shared across mods", m.get("Other", "zh-cn", "Reload Speed"), nil)
    check("reuse: the engine change clears it", type(onl.clear_shared_text), "function")
    -- and every run clears it, because the store can be edited between runs: three entries were removed from a
    -- file so the mod would redo them with a new term, and two came back with the old engine's wording out of
    -- this map. The log said "queued: 1 key" where three were expected.
    check("reuse: starting a run clears it", type(onl.start), "function")
    onl.clear_shared_text()
    check("reuse: so the next engine is asked for real",
        m.get("SomeMod", "zh-cn", "Reload Speed"), nil)
end

-- ---------------------------------------------------------------------------
-- A translation file deleted while the game runs stays deleted.
--
-- The user's flow, and the last piece of the report: delete one mod's file during a session, press Reload - and
-- the file came back with the previous engine's text while the new engine''s work had nowhere to go. The store's
-- table is cached for the session, and the cache answered for a file that no longer existed: the flush wrote the
-- old table back to disk and the run saved the old entries into it.
--
-- The cache is dropped when the file is gone, so the run starts from an empty store and writes the new engine''s
-- translations into a file that is created fresh.
-- ---------------------------------------------------------------------------
do
    local onl = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/online.lua"))()
    local exists, loaded = true, 0
    local function read_store()
        loaded = loaded + 1
        if not exists then return nil end
        return { enabled = true, entries = { k = { en = "e", text = "t", src = "baidu" } } }
    end
    local st = {
        path_for = function(mod_id, lang) return mod_id .. "." .. lang .. ".lua" end,
        -- the real store returns nil for a file that is not there, which is the whole point
        load = read_store,
        -- store.open is the production path. The queue keeps its own cache on top of it, so answering
        -- exactly like load is right here (and the counting below stays honest).
        open = read_store,
        forget = function() end,
        save = function() return true end,
    }
    onl.init({ file_exists = function() return exists end, log = function() end, info = function() end, warn = function() end },
             st, nil, nil, nil, nil)

    local first = onl.data_for_for_tests("SomeMod", "zh-cn")
    check("deleted file: the store is loaded once", loaded, 1)
    check("deleted file: and its entry is there", first.entries.k.src, "baidu")
    check("deleted file: the cache answers while the file exists",
        onl.data_for_for_tests("SomeMod", "zh-cn"), first)

    -- the player deletes it mid-session: at that instant it is "deleted since load" - and once the cache has
    -- been dropped it deliberately no longer is, because from then on the run is creating the file anew
    exists = false
    check("deleted file: it reads as deleted before the cache is dropped",
        onl.deleted_since_load_for_tests("SomeMod", "zh-cn"), true)
    local after = onl.data_for_for_tests("SomeMod", "zh-cn")
    check("deleted file: the cache is dropped", after ~= first, true)
    check("deleted file: and a fresh, empty store is started", next(after.entries), nil)

    -- A mod with no file at all is the ordinary first run, and its work has to be saved. Treating "no file" as
    -- "deleted" made every new mod's translations vanish, which is a report this test now prevents.
    local fresh = onl.data_for_for_tests("NoFileYet", "zh-cn")
    check("no file yet: an empty store is started", type(fresh.entries), "table")
    check("no file yet: and it is not treated as deleted",
        onl.deleted_since_load_for_tests("NoFileYet", "zh-cn"), false)
    check("deleted file: and after the drop it is a file to create, not one to mourn",
        onl.deleted_since_load_for_tests("SomeMod", "zh-cn"), false)
end

-- ---------------------------------------------------------------------------
-- Only what is missing gets translated.
--
-- The user was explicit about this after an earlier attempt of mine: switching engines must not re-translate the
-- mods that are already done. What they want is per mod - delete one mod's file, switch engine, and that one is
-- redone while the other 36 are untouched. So a store entry counts for whatever engine runs next, and the
-- missing entries are what a run works on.
--
-- The other half of their report - a redone mod must actually replace what is on screen - is the is_ours() pair
-- asserted above: our own text is not mistaken for the mod author's, and a store translation may replace it.
-- ---------------------------------------------------------------------------
do
    local st = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/store.lua"))()
    local data = { entries = { k = { en = "Reload Speed", hash = "h1", text = "装填速度", src = "baidu" } } }
    check("only-missing: an existing entry counts, whichever engine wrote it",
        st.lookup(data, "k", "Reload Speed", "h1"), "装填速度")
    check("only-missing: and a key with no entry is the one that gets work",
        st.lookup(data, "absent", "Reload Speed", "h1"), nil)
end

-- ---------------------------------------------------------------------------
-- The "delete the file, switch engine, reload" path.
--
-- Reported by the user: a store translated by Baidu, deleted, the engine switched to DeepL, and the file came
-- back with Baidu's text. Two causes, both asserted here - our own text in the mod's table was counted as the
-- mod author's own translation, so the new engine never saw those keys, and merge() would not apply a store
-- translation over a value that was already filled, even when the value was ours.
--
-- And the case the user corrected: a deleted file alone must NOT clear what is on screen. The signal for
-- "redo this with the other engine" is the engine change, which is what forget_injected() is called on.
-- ---------------------------------------------------------------------------
do
    local inj = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/injector.lua"))()
    local files = {
        SomeMod = { enabled = true, manual = false, entries = {
            hello = { en = "Reload Speed", hash = "h1", text = "装填速度", src = "baidu" },
        } },
    }
    local fake_store = {
        load = function(name) return files[name] end,
        open = function(name) return files[name] end,
        forget = function() end,
        lookup = function(data, key, en, hash)
            local e = data and data.entries[key]
            if e and e.hash == hash then return e.text, e.src, false end
            return nil, "missing"
        end,
        set_entry = function() end,
        save = function() return true end,
    }
    -- the real path hashes the source text; the fixture key carries "h1", so hash to that
    local quiet = { info = function() end, log = function() end, warn = function() end,
                    hash = function() return "h1" end }
    inj.init(quiet, fake_store)

    local tbl = { hello = { en = "Reload Speed" } }
    inj.merge(quiet, "SomeMod", tbl, "zh-cn", false)
    check("redo: the first engine's text lands in the table", tbl.hello["zh-cn"], "装填速度")
    check("redo: and is remembered as ours", inj.is_ours("SomeMod", "hello"), true)
    check("redo: an untouched key is not ours", inj.is_ours("SomeMod", "anything"), false)

    files.SomeMod.entries.hello.text = "重装速度"
    files.SomeMod.entries.hello.src = "deepl"
    inj.merge(quiet, "SomeMod", tbl, "zh-cn", false)
    check("redo: the new engine's text replaces ours", tbl.hello["zh-cn"], "重装速度")


    files.SomeMod = nil
    inj.merge(quiet, "SomeMod", tbl, "zh-cn", false)
    check("redo: a deleted file clears nothing on screen", tbl.hello["zh-cn"], "重装速度")
end

-- Line breaks are structural, like the [n] markers: a service that collapses a blank line changes what
-- the text looks like (measured: two AutoMark tooltips came back from bing with "source 2, text 1").
local safe_lb, why_lb = online.text_is_safe("a\nb", "x\ny")
check("text: matching line breaks are fine", safe_lb, true)
local unsafe_lb, reason_lb = online.text_is_safe("a\n\nb", "x\ny")
check("text: a lost line break is refused", unsafe_lb, false)
check("text: and the reason says so",
    reason_lb ~= nil and reason_lb:find("line breaks") ~= nil, true)

-- A marquee title: one colour tag per character, wrapping a mod's name. The screenshot that prompted
-- this is the game's own heading for Alfs_DMF_Extensions, and asking a service to keep 25 placeholders
-- in order is how such strings end up refused and parked.
local marquee = "{#color(200,140,20)} {#color(255,255,0)}A{#color(255,241,13)}l{#color(255,228,26)}f"
    .. "{#color(255,214,40)}'{#color(255,201,53)}s{#color(255,187,67)} {#color(255,174,80)}D"
    .. "{#color(255,161,93)}M{#color(255,147,107)}F{#color(255,134,120)} {#color(255,120,134)}E"
    .. "{#color(255,107,147)}x{#color(255,93,161)}t{#color(255,80,174)}e{#color(255,67,187)}n"
    .. "{#color(255,53,201)}s{#color(255,40,214)}i{#color(255,26,228)}o{#color(255,13,241)}n"
    .. "{#color(255,0,255)}s{#reset()}"
check("asset: a marquee title is skipped", is_asset(marquee), true)
check("asset: but a two-run list is still translated",
    is_asset("{#color(1,2,3)}Fire{#reset()} and {#color(4,5,6)}Ice{#reset()}"), false)
check("asset: and a single coloured sentence is still translated",
    is_asset("{#color(255,0,0)}Warning: the reactor is failing{#reset()}"), false)


-- The two things check_stores.lua calls a broken entry, as guards. Measured: an AutoMark tooltip
-- with several colour runs was stored with a leftover placeholder and a changed tag list, and the
-- game showed it.
local safe_ph = online.text_is_safe("Run {#color(1,2,3)}fast{#reset()}",
    "走 {#color(1,2,3)}快{#reset()} ⟦0⟧")
check("text: a leftover mask placeholder is refused", safe_ph, false)
local safe_tag = online.text_is_safe("Run {#color(1,2,3)}fast{#reset()}",
    "走 {#color(9,9,9)}快{#reset()}")
check("text: a changed rich-text tag is refused", safe_tag, false)
local safe_tags = online.text_is_safe("Run {#color(1,2,3)}fast{#reset()}",
    "走 {#color(1,2,3)}快{#reset()}")
check("text: identical rich-text tags are fine", safe_tags, true)




-- Another provider is worth a try in exactly two cases: the connection failed (another host may
-- answer) or a placeholder did not come back (engine-specific - bing dropped the "tab" token from
-- a five-placeholder tooltip on every try). A content refusal would meet the same answer everywhere.
local worth = online.worth_another_provider_for_tests
check("advance: a transport failure tries the next provider", worth(true, nil), true)
check("advance: a lost placeholder tries the next provider", worth(false, "tokens"), true)
check("advance: a content refusal does not", worth(false, "unsafe"), false)
check("advance: nor do lost line breaks", worth(false, "lines"), false)


-- Plan A: a term a service keeps dropping is sent as plain text on the retry, and the remaining
-- placeholders are renumbered so they still match the token list (online.lua's relax_mask).
local relax_text, relax_tokens = online.relax_mask_for_tests(
    "A " .. "\226\159\1660\226\159\167" .. " B " .. "\226\159\1661\226\159\167" .. " C",
    { { term = "alpha" }, { term = "beta" } }, { [1] = true })
check("relax: the relaxed term is plain text", relax_text:find("alpha", 1, true) ~= nil, true)
local _, relax_left = relax_text:gsub("\226\159\166%d+\226\159\167", "")
check("relax: exactly one placeholder is left", relax_left, 1)
check("relax: the other placeholder is renumbered to 0",
    relax_text:find("\226\159\1660\226\159\167", 1, true) ~= nil, true)
check("relax: and the token list is compacted", #relax_tokens, 1)
local same_text, same_tokens = online.relax_mask_for_tests("x", { { term = "y" } }, nil)
check("relax: nothing relaxed changes nothing", same_text == "x" and #same_tokens == 1, true)

print(string.format("%d failure(s) in total", failures))

-- ---------------------------------------------------------------------------
-- util.lua's logging wrapper
--
-- DMF formats every log message a second time (logging.lua: pcall(string.format,
-- str, ...)), so a message containing a '%' used to raise
--   (logging) string.format: bad argument #2 to 'format' (value expected)
-- and the message itself - the refusal reason - was lost. The stub below formats the
-- way DMF does, which is what makes this a real test.
-- ---------------------------------------------------------------------------
local util_path = here .. "/../scripts/mods/auto_translate/modules/util.lua"
local util_chunk = loadfile(util_path)
if not util_chunk then
    io.stderr:write("could not load util.lua\n")
    os.exit(1)
end
local util = util_chunk()

-- ---------------------------------------------------------------------------
-- the "open translation folder" button's helpers
--
-- open_folder talks to shell32 through FFI; this harness's ffi.load refuses on purpose (see the top of
-- this file), so what is checked here is the path the button lands on and the failure branch - a
-- button that cannot open a folder has to return a reason instead of looking broken.
-- ---------------------------------------------------------------------------
check("the folder for one language", util.translations_dir_for("zh-cn"), util.TRANSLATIONS_DIR .. "/zh-cn")
check("and without a language", util.translations_dir_for(nil), util.TRANSLATIONS_DIR .. "/en")
-- The button decides between "open it" and "make it first" with this; the harness has no FFI, so this
-- also covers the rename fallback.
-- dir_exists() answers through kernel32 when the FFI is available, and falls back to os.rename(path, path)
-- when it is not. That fallback cannot see a path that exists on Windows - renaming onto an existing name
-- fails, which is indistinguishable from "no such file" - so it can only ever answer "no". This was a hard
-- check and went red the moment ffi.load stopped answering in this harness, which says nothing about the
-- mod: in the game the FFI is always there.
do
    -- Probed through dir_exists() itself, not through require("ffi"): the module reads the FFI from
    -- Mods.lua.ffi (what the game injects), and this harness replaces that one, so asking the real require()
    -- answered "the FFI is fine" while dir_exists() was quietly on its fallback. The working directory always
    -- exists, so it is the honest probe.
    if util.dir_exists(".") then
        check("an existing folder is seen", util.dir_exists(here), true)
    else
        print("  note dir_exists() cannot see even the working directory here, so it is on its rename")
        print("       fallback, and Windows cannot rename onto an existing name - not asserted")
    end
end
check("one that is not there is not seen", util.dir_exists(here .. "/no-such-folder"), false)
local opened, open_why = util.open_folder(util.translations_dir_for("zh-cn"))
check("opening says so when it cannot", opened, false)
check("with a reason", type(open_why) == "string" and #open_why > 0, true)
-- Both routes are named in the reason: inside the game the shell refused a folder that exists, so
-- "which route answered what" is the whole diagnosis when this button does not open a window.
check("naming both routes", open_why:find("WinExec") ~= nil, true)
check("and an absolute path never raises", type(util.absolute_path(util.TRANSLATIONS_DIR)), "string")

local dmf_like = {
    info = function(_, str, ...) return string.format(str, ...) end,
    warning = function(_, str, ...) return string.format(str, ...) end,
    get = function(_, key) return key == "debug_logging" end,
}

local function check_logging(label, fn)
    local ok, err = pcall(fn)
    if ok then
        print(string.format("ok   %s", label))
    else
        failures = failures + 1
        print(string.format("FAIL %s -> %s", label, tostring(err)))
    end
end

check_logging("util.info with '%d' after formatting", function()
    util.info(dmf_like, "format placeholder '%s' is missing or changed", "%d")
end)
check_logging("util.info with a stray '%%'", function()
    util.info(dmf_like, "translation has %d stray '%%%%' the source does not have", 1)
end)
check_logging("util.warn with a percent", function()
    util.warn(dmf_like, "100%% done")
end)
check_logging("util.log with a percent", function()
    util.log(dmf_like, "engine '%s' cannot produce '%s'", "deepl", "zh-tw")
end)

-- util.popup sends each notice exactly once. Sending it to mod.notify() *and* mod.echo()
-- is what made the player see every message twice ("including the delete one").
do
    local seen = {}
    local stub = {
        localize = function(_, key) return key end,
        notify = function(_, msg) seen[#seen + 1] = "notify:" .. msg end,
        echo = function(_, msg) seen[#seen + 1] = "echo:" .. msg end,
    }
    util.popup(stub, "model_download_done")
    check("popup: one visible message", #seen, 1)
    check("popup: and it is the toast", seen[1], "notify:model_download_done")

    seen = {}
    stub.notify = nil
    util.popup(stub, "model_download_done")
    check("popup: falls back to chat without a toast", seen[1], "echo:model_download_done")

    seen = {}
    util.popup({ notify = stub.echo }, "x")   -- no localize(): must not raise
    check("popup: a mod without localize is ignored", #seen, 0)
end

-- Every notice also leaves one log line. The popups write nothing themselves, so a screenful of them
-- could only ever be explained from a screenshot, and "only say it when it matters" could not be
-- checked against anything.
do
    local logged = {}
    local stub = {
        localize = function(_, key) return key end,
        info = function(_, fmt, ...) logged[#logged + 1] = string.format(fmt, ...) end,
        notify = function() end,
    }
    util.popup(stub, "no_engine_available")
    check("popup: the notice is in the log", logged[1], "[AT] notice [no_engine_available]: no_engine_available")
    util.popup({ notify = function() end }, "x")   -- no info() either: tracing must not raise
    check("popup: a mod without info is still ignored", logged[2], nil)
end

-- ---------------------------------------------------------------------------
-- engine priority (modules/engines.lua)
--
-- A key has to win over a downloaded model: measured, the offline models are weaker on
-- longer text. This rule was the other way round until that was noticed, and it decides
-- what every player with both gets by default, so it is worth pinning down.
-- ---------------------------------------------------------------------------
local engines_path = here .. "/../scripts/mods/auto_translate/modules/engines.lua"
local engines_chunk = loadfile(engines_path)
if not engines_chunk then
    io.stderr:write("could not load engines.lua\n")
    os.exit(1)
end
local engines = engines_chunk()
engines.init({ MOD_DIR = ".", file_exists = function() return false end }, {})

-- The keyless providers, in the order a run tries them. yandex joined 2026-10-10 and sits second: it
-- answered eleven of the twelve targets, took twelve requests in a row without throttling and works
-- from China and from outside it, which is what the list is for. The twelfth (Traditional Chinese) it
-- refuses in every spelling, and at_online_lang_code_for drops it there - that side is pinned in
-- at_cli.c, where the real language table lives.
check("free providers: bing first, then yandex, mymemory last",
    engines.FREE_PROVIDERS[1] == "bing" and engines.FREE_PROVIDERS[2] == "yandex" and
        engines.FREE_PROVIDERS[5] == "mymemory" and #engines.FREE_PROVIDERS == 5, true)

-- Which models are "on disk", so the rule can be exercised on its own. The 600M tier
-- is gone: the smallest local model is the 1.3B, and it is what a player with no API
-- key gets.
local available = { local_base = true }
engines.model_available = function(name) return available[name] == true end

local function resolve_with(key, engine)
    local fake_mod = {
        get = function(_, id)
            if id == "online_api_key" then return key end
            if id == "engine" then return engine end
            return nil
        end,
    }
    return engines.resolve(fake_mod, "zh-tw")
end

check("resolve(key, auto) prefers the API", resolve_with("sk-test", "auto"), "online_api")
check("resolve(no key, auto, model downloaded) prefers the free tier",
    resolve_with("", "auto"), "online_free")
check("resolve(nil key, auto, model downloaded) does the same",
    resolve_with(nil, "auto"), "online_free")
-- ...and once every free provider has been dropped for the session, the model takes over: that is
-- the case the 1.3B download exists for.
engines.provider_usable = function() return false end
check("resolve(no key, auto, model downloaded, free tier dead)",
    resolve_with("", "auto"), "local_base")
engines.provider_usable = nil
check("resolve(key, explicit local) obeys the choice",
    resolve_with("sk-test", "local_base"), "local_base")
-- The 3.3B tier was measured and removed: three times the memory and 2.2x the time for
-- answers that differ but are not better, while it lost the batch markers in 10 of 15
-- batches (against 1 of 15). A settings file that still says "local_large" has to keep
-- working, which is what the alias covers.
check("resolve(key, legacy local_large) maps to the 1.3B",
    resolve_with("sk-test", "local_large"), "local_base")
available = {}
check("resolve(key, auto, no models)", resolve_with("sk-test", "auto"), "online_api")
-- With no key and no model there is still the free tier: that is the whole reason it is back
-- in the options, and it makes "nothing configured" nearly impossible.
check("resolve(no key, auto, no models) falls back to the free endpoints",
    resolve_with("", "auto"), "online_free")
check("resolve(nil key, auto, no models) does the same", resolve_with(nil, "auto"), "online_free")
check("resolve(key, explicit free) obeys the choice",
    resolve_with("sk-test", "online_free"), "online_free")

-- Which notice a failure picks: a configured service (API key / custom endpoint) and the keyless
-- free endpoints are different problems and get different text (2026-12-16).
local function configured_service_with(settings)
    local m = { get = function(_, id) return settings[id] end }
    return engines.configured_service_for_tests(m)
end
check("notice: API engine is a configured service", configured_service_with({ engine = "online_api" }), true)
check("notice: a saved key is the configured-service wording, whichever engine is picked",
    configured_service_with({ engine = "online_free", online_api_key = "k" }), true)
check("notice: free engine without a key is the free-tier wording",
    configured_service_with({ engine = "online_free" }), false)
check("notice: auto with a key is a configured service",
    configured_service_with({ engine = "auto", online_api_key = "k" }), true)
check("notice: auto without a key is the free tier", configured_service_with({ engine = "auto" }), false)

-- The free tier itself: the five keyless endpoints, in the order a run tries them, and no
-- stale language gap left over (MyMemory was listed as unable to do zh-cn; measured, it
-- answers in Simplified, so the entry only cost the player a provider).
check("the free engine is implemented", engines.is_implemented("online_free"), true)
check("five free providers", #engines.providers_for("online_free", "zh-cn"), 5)
-- Bing is first because it is the one that answers on the networks the others are blocked on
-- (measured in the game log: with the Google hosts first, a China session spent 2 min 19 s
-- timing out - 3 x 20 s per host - before reaching this one). The game log's own numbers are the
-- reason the order is not "best quality first".
check("bing is tried first (the one that answers where the others are blocked)",
    engines.providers_for("online_free", "zh-cn")[1], "bing")
-- yandex is second: the only keyless channel measured to take a burst without throttling, from
-- China and from outside it, on eleven of the twelve targets.
check("then yandex (the channel that was not already throttled)",
    engines.providers_for("online_free", "zh-cn")[2], "yandex")
check("then Google's dictionary host",
    engines.providers_for("online_free", "zh-cn")[3], "google_clients5")
check("my memory is last (a translation memory, measured junk for some labels)",
    engines.providers_for("online_free", "zh-cn")[5], "mymemory")
check("no provider is left out for a game language", (function()
    -- Eleven languages see all five. Traditional Chinese sees four: yandex has no code for it (the
    -- endpoint refuses every spelling of it with HTTP 400), which is declared in PROVIDER_GAPS and
    -- enforced in providers_for, and the core's language table refuses the pair as well.
    for _, lang in ipairs({ "zh-cn", "ja", "ko", "ru", "de", "fr", "es", "it", "pl", "pt-br", "uk" }) do
        if #engines.providers_for("online_free", lang) ~= 5 then
            return lang
        end
    end
    local traditional = engines.providers_for("online_free", "zh-tw")
    if #traditional ~= 4 then
        return "zh-tw count"
    end
    for _, name in ipairs(traditional) do
        if name == "yandex" then
            return "yandex is still offered for zh-tw"
        end
    end
    return "all 12"
end)(), "all 12")
check("and therefore no language gap", engines.gap("online_free", "zh-cn"), nil)
check("the api engine has no providers of its own here",
    #engines.providers_for("online_api", "zh-cn"), 0)

-- A settings file written before the 600M tier was removed still says "local_small".
-- It has to keep working (as the 1.3B), or the saved choice selects an engine that no
-- longer exists and the queue silently never starts.
check("legacy 'local_small' means the 1.3B", engines.canonical("local_small"), "local_base")
check("legacy 'local_large' means the 1.3B too", engines.canonical("local_large"), "local_base")
check("legacy engine is still a local engine", engines.is_local_engine("local_small"), true)
check("unknown engine stays unknown", engines.is_local_engine("no_such_engine"), false)
check("legacy engine maps to the model directory",
    engines.model_dir("local_small"), engines.model_dir("local_base"))
check("the model lives directly in models/",
    engines.model_dir("local_base"):match("/models$") ~= nil, true)

-- ---------------------------------------------------------------------------
-- download.lua: the file list, the checksums and the sequence
--
-- The transfer is native, but what is fetched and when is Lua, and that is the part that
-- can quietly do the wrong thing: fetching a file that is already complete (1.4 GB
-- again), skipping the one that is missing, or dropping the checksum that makes a
-- truncated mirror answer detectably wrong.
-- ---------------------------------------------------------------------------
local dl = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/download.lua"))()
local dl_files = dl.files()

-- What the fake machine believes is on disk (name -> size), and the hashing that the skip
-- check performs: a file is only skipped when its checksum matches, which is what makes a
-- corrupt-but-right-sized file get fetched again instead of being trusted forever.
local disk = {}
for _, file in ipairs(dl_files) do
    disk[file.name] = -1
end

local last_url = nil
local fake_core = {
    at_file_size64 = function(path)
        for _, file in ipairs(dl_files) do
            if path:find(file.name, 1, true) then
                return disk[file.name] or -1
            end
        end
        return -1
    end,
    at_download_start = function(url) last_url = url; return 1 end,
    at_download_status = function() return 0 end,
    at_download_received = function() return 0 end,
    at_download_total = function() return 0 end,
    at_download_cancel = function() return 1 end,
    at_download_error = function() return "" end,
    at_delete_file = function() return 1 end,
    at_proxy_in_use = function() return "127.0.0.1:7890" end,
    at_download_route_is_proxied = function(url)
        -- same rule as the core: the mirror direct, huggingface.co through the proxy
        return url:find("hf%-mirror") and 0 or 1
    end,
    at_sha256_file = function(path, hex, cap)
        for _, file in ipairs(dl_files) do
            if path:find(file.name, 1, true) and disk[file.name] == file.size then
                ffi.copy(hex, file.sha256, #file.sha256)
                return 1
            end
        end
        return 0
    end,
}

-- The core is loaded lazily, so the downloader must ask for it at the point of use.
-- The first version captured it at init and crashed on every button press.
local core_loaded = true
local fake_online = {
    core = function() return core_loaded and fake_core or nil end,
    load_core = function() return core_loaded and fake_core or nil, "not loaded" end,
}
local fake_engines = { model_dir = function() return "." end }
local fake_mod = {
    get = function(_, key) return key == "model_mirror" end,
    localize = function(_, key, ...) return string.format(key, ...) end,
    notify = function() end,
    echo = function() end,
}
local popups = {}
local fake_util = {
    ensure_dir = function() end,
    info = function() end,
    warn = function() end,
    log = function() end,
    -- The real util.popup sends exactly one visible message; the key it was called with is
    -- what the tests below assert on.
    popup = function(_, key) popups[#popups + 1] = key end,
}

dl.init(fake_mod, fake_util, fake_online, fake_engines)

local files = dl.files()
check("download: four files", #files, 4)
check("download: model.bin is in the list", files[#files].name, "model.bin")
check("download: smallest first, biggest last",
    files[1].size < files[2].size and files[2].size < files[3].size and files[3].size < files[#files].size,
    true)
check("download: every file has a 64-character checksum", (function()
    for _, file in ipairs(files) do
        if type(file.sha256) ~= "string" or #file.sha256 ~= 64 then
            return false
        end
    end
    return true
end)(), true)
check("download: the model.bin checksum is the pinned one",
    files[#files].sha256, "8ddec65e4b3cfe07d687353743b4721e5e62afcd34cde21f0a68fb8d935ef08b")
check("download: the mirror is the default host",
    dl.hosts().mirror:find("hf%-mirror%.com") ~= nil, true)
check("download: both hosts serve the same path",
    dl.hosts().mirror:gsub("^https://[^/]+", ""), dl.hosts().direct:gsub("^https://[^/]+", ""))

-- Everything already on disk and verifying: nothing is fetched, and the state says so.
for _, file in ipairs(files) do
    disk[file.name] = file.size
end
dl.start(fake_mod)
check("download: a complete model needs no transfer", dl.status().active, false)
check("download: and is reported as done", dl.status().done, true)

-- One file missing: exactly that one is started.
disk["shared_vocabulary.json"] = -1
last_url = nil
dl.start(fake_mod)
check("download: only the missing file is started",
    last_url ~= nil and last_url:find("shared_vocabulary.json", 1, true) ~= nil, true)
check("download: the transfer is marked active", dl.status().active, true)

-- Right size, wrong content: the checksum decides, not the size. The state machine is
-- driven by update() in the mod, so a test that pokes start() has to clear it first
-- (start() is a no-op while a transfer is marked active).
local state = dl.state_for_tests()
state.active, state.index, state.done = false, 0, false
disk["shared_vocabulary.json"] = files[3].size
local real_hash = fake_core.at_sha256_file
fake_core.at_sha256_file = function(path, hex, cap)
    for _, file in ipairs(dl_files) do
        if path:find(file.name, 1, true) and disk[file.name] == file.size then
            if file.name == "shared_vocabulary.json" then
                -- Same length, different digest: exactly the case a size check misses.
                ffi.copy(hex, string.rep("0", 64), 64)
            else
                ffi.copy(hex, file.sha256, #file.sha256)
            end
            return 1
        end
    end
    return 0
end
last_url = nil
dl.start(fake_mod)
check("download: a corrupt file is fetched again",
    last_url ~= nil and last_url:find("shared_vocabulary.json", 1, true) ~= nil, true)
fake_core.at_sha256_file = real_hash

-- Finishing that file completes the model.
disk["shared_vocabulary.json"] = files[3].size
fake_core.at_download_status = function() return 2 end
dl.update(fake_mod)
check("download: finishing the last file ends the run", dl.status().active, false)
check("download: and reports done", dl.status().done, true)

-- The route is logged, so a player whose download will not start can see whether the
-- mirror went direct (it must) or through their VPN (which breaks it).
do
    local logged = {}
    fake_util.info = function(_, fmt, ...)
        logged[#logged + 1] = string.format(fmt, ...)
    end
    local state = dl.state_for_tests()
    state.active, state.index, state.done = false, 0, false
    disk["config.json"] = -1
    last_url = nil
    dl.start(fake_mod)
    local line = logged[1] or ""
    check("download: the log names the mirror and says direct",
        line:find("from hf-mirror.com, direct", 1, true) ~= nil, true)
    state.active, state.index, state.done = false, 0, false
end
fake_util.info = function() end

-- Cancelling says so exactly once (through util.popup, the single visible channel).
do
    local state = dl.state_for_tests()
    state.active = true          -- cancel only does something while a transfer is running
    popups = {}
    dl.cancel(fake_mod)
    check("download: cancelling raises one notice", #popups, 1)
    check("download: and it is the cancelled one", popups[1], "model_download_cancelled")
    state.active, state.index, state.done = false, 0, false
end

-- And when the native core is not available at all, the downloader has to *say* so
-- instead of indexing a nil handle (that was the crash the screenshots showed).
core_loaded = false
check("download: start without a core is refused", dl.start(fake_mod), false)
check("download: delete without a core deletes nothing", dl.delete(fake_mod), 0)
check("download: cancel without a core is a no-op", dl.cancel(fake_mod), false)
core_loaded = true

-- ---------------------------------------------------------------------------
-- custom.lua: the request a user-described endpoint gets
--
-- This is the module that turns nine settings into an HTTP request, and every part of it
-- has a way to be silently wrong: a placeholder that is not substituted, a quote that
-- breaks the JSON, a key that ends up escaped in an auth header, a response path read from
-- the wrong place. The service itself cannot be tested here, so the strings can.
-- ---------------------------------------------------------------------------
local cu = assert(loadfile(here .. "/../scripts/mods/auto_translate/modules/custom.lua"))()

local settings = {}
local function fake_mod_with(values)
    return {
        get = function(_, key) return values[key] end,
        localize = function(_, key) return key end,
    }
end

local spec = cu.spec(fake_mod_with({
    custom_url = "https://api.example.com/v1/chat?x=1",
    custom_key = "sk-test",
    custom_auth = "Authorization: Bearer {key}",
    custom_method = "post",
    custom_content_type = "application/json",
    custom_body = '{"text":"{text}","from":"{source}","to":"{target}"}',
    custom_headers = "x-a: 1;; x-b: 2",
    custom_path = "choices.0.message.content",
}))
check("custom: spec reads every field", spec.url, "https://api.example.com/v1/chat?x=1")
check("custom: URL splits into host and path",
    table.concat({ cu.split_url(spec.url) }, "|"), "https://api.example.com|/v1/chat?x=1")
check("custom: a URL without a scheme is refused", cu.split_url("api.example.com/x"), nil)
check("custom: a URL without a path still works",
    table.concat({ cu.split_url("https://api.example.com") }, "|"), "https://api.example.com|/")
check("custom: nothing missing in a complete spec", cu.problem(spec), nil)

local values = cu.values(spec, "Reload Speed", "en", "zh-tw")
check("custom: the body substitutes everything",
    cu.build(spec, values),
    '{"text":"Reload Speed","from":"en","to":"zh-tw"}')
-- quotes and newlines have to survive inside a JSON string
local nasty = cu.values(spec, 'say "hi"\nnow', "en", "zh-tw")
check("custom: a quote and a newline are escaped",
    cu.build(spec, nasty):find('"text":"say \\"hi\\"\\nnow"', 1, true) ~= nil, true)
check("custom: the auth header carries the raw key",
    cu.build_headers(spec, values), "Authorization: Bearer sk-test\r\nx-a: 1\r\nx-b: 2\r\n")

local get_spec = cu.spec(fake_mod_with({
    custom_url = "https://api.example.com/translate",
    custom_method = "get",
    custom_body = "q={text}&source={source}&target={target}",
    custom_path = "translatedText",
}))
check("custom: a GET query is percent-encoded",
    cu.query_for(get_spec, cu.values(get_spec, "Reload Speed!", "en", "zh-tw")),
    "q=Reload%20Speed%21&source=en&target=zh-tw")
check("custom: the query is appended to the path",
    cu.append_query("/translate", "q=x"), "/translate?q=x")
-- A URL that already carries a query keeps it and the template is appended: rewriting the
-- query would silently drop whatever the player put in the URL.
check("custom: an existing query gets an ampersand",
    cu.append_query("/translate?key=1", "q=x"), "/translate?key=1&q=x")

-- What is missing has to be reported as its own key, or the player gets "translation
-- failed" for four different mistakes.
check("custom: no URL is its own problem",
    cu.problem(cu.spec(fake_mod_with({}))), "custom_url_missing")
check("custom: a broken URL is its own problem",
    cu.problem(cu.spec(fake_mod_with({ custom_url = "not a url", custom_path = "x" }))), "custom_url_invalid")
-- An empty field is a mistake to name, not a value to guess at: the defaults are the
-- settings' own default_value, so these only happen after the player clears something.
local bare = { custom_url = "https://a.example.com/x" }
check("custom: no response path is its own problem",
    cu.problem(cu.spec(fake_mod_with(bare))), "custom_path_missing")
check("custom: an empty body is its own problem",
    cu.problem(cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x",
                                       custom_path = "translations.0.text" }))), "custom_body_missing")

-- The shipped default is one working configuration, and it is DeepL's: parameters in a form
-- body, the key in the auth header rather than a parameter, the translation under
-- translations.0.text.
local defaults = cu.defaults()
check("custom: the default body is the DeepL shape",
    defaults.body:find("text={text}", 1, true) ~= nil
        and defaults.body:find("source_lang={source}", 1, true) ~= nil
        and defaults.body:find("target_lang={target}", 1, true) ~= nil, true)
check("custom: the default body carries no key (DeepL wants it in the header)",
    defaults.body:find("{key}", 1, true), nil)
check("custom: the default path is translations.0.text", defaults.path, "translations.0.text")
check("custom: the default content type is a form",
    defaults.content_type, "application/x-www-form-urlencoded")

-- The settings file's own default_value entries have to be a *complete* configuration, not
-- just plausible-looking ones: a field left empty while the module expects it filled is the
-- failure this catches. auto_translate_data.lua is loaded here with a stubbed get_mod, the
-- same way DMF loads it.
--
-- The option tree is grouped - four top-level groups, which DMF draws as section headers
-- and pages its own built-in options tab strip on (Alf's DMF Extensions, when installed,
-- reads the same headers for its tab bar; nothing here requires it) - so anything looking
-- for a setting has to walk `sub_widgets` too.
local function flatten_widgets(widgets, into)
    into = into or {}
    for _, widget in ipairs(widgets or {}) do
        into[#into + 1] = widget
        if type(widget.sub_widgets) == "table" then
            flatten_widgets(widget.sub_widgets, into)
        end
    end
    return into
end

local function shipped_defaults(widgets)
    local shipped = {}
    for _, widget in ipairs(flatten_widgets(widgets)) do
        if widget.setting_id and widget.default_value ~= nil then
            shipped[widget.setting_id] = widget.default_value
        end
    end
    return shipped
end

do
    local real_get_mod = get_mod
    get_mod = function() return { localize = function(_, key) return key end } end
    local chunk = loadfile(here .. "/../scripts/mods/auto_translate/auto_translate_data.lua")
    local data = chunk and chunk()
    get_mod = real_get_mod

    local shipped = shipped_defaults(data and data.options and data.options.widgets)

    check("settings: the custom URL ships with DeepL's endpoint",
        shipped.custom_url, "https://api-free.deepl.com/v2/translate")
    check("settings: the auth header ships as DeepL's",
        shipped.custom_auth, "Authorization: DeepL-Auth-Key {key}")
    check("settings: the body ships as DeepL's",
        shipped.custom_body, "text={text}&source_lang={source}&target_lang={target}")
    check("settings: the language codes ship in DeepL's spelling",
        shipped.custom_langs ~= nil
            and shipped.custom_langs:find("zh-cn=ZH-HANS", 1, true) ~= nil
            and shipped.custom_langs:find("pt-br=PT-BR", 1, true) ~= nil, true)
    -- Measured against the live endpoint: en=EN-US is refused as a *source* language
    -- ("Value for 'source_lang' not supported"), and the mod only ever sends English as the
    -- source. One mapping serves both positions, so the English entry has to be the base code.
    check("settings: the language codes avoid the source-only trap (en=EN, not EN-US)",
        shipped.custom_langs and shipped.custom_langs:find("en=EN-US", 1, true), nil)

    -- The whole point of pre-filled fields: the shipped values, untouched, describe a spec
    -- the module can actually send.
    shipped.online_api_key = "key-from-the-settings-above"
    local shipped_spec = cu.spec(fake_mod_with(shipped))
    check("settings: the shipped defaults are a usable configuration", cu.problem(shipped_spec), nil)
    check("settings: and the key lands in the header, not the body",
        cu.build_headers(shipped_spec, cu.values(shipped_spec, "Ammo", "en", "zh-cn")),
        "Authorization: DeepL-Auth-Key key-from-the-settings-above\r\n")
    check("settings: and the body says what DeepL expects",
        cu.build(shipped_spec, cu.values(shipped_spec, "Ammo", "en", "zh-cn")),
        "text=Ammo&source_lang=EN&target_lang=ZH-HANS")

    -- The tree itself. A setting that ends up outside every group is one DMF's tab strip
    -- cannot page to, and a duplicated setting_id makes DMF refuse the mod's options
    -- outright, so both are worth pinning here rather than finding them in the log.
    local top_level = (data and data.options and data.options.widgets) or {}
    local by_id, duplicates = {}, 0

    for _, widget in ipairs(flatten_widgets(top_level)) do
        if by_id[widget.setting_id] then
            duplicates = duplicates + 1
        end
        by_id[widget.setting_id] = widget
    end

    check("settings: no setting_id is defined twice", duplicates, 0)
    check("settings: every top-level widget is a group - this is what the tabs page on",
        #top_level == 4 and top_level[1].type == "group" and top_level[2].type == "group"
            and top_level[3].type == "group" and top_level[4].type == "group", true)
    check("settings: the four groups are general, engine, offline model and maintenance",
        by_id.group_general ~= nil and by_id.group_engine ~= nil
            and by_id.group_offline_model ~= nil and by_id.group_maintenance ~= nil, true)
    check("settings: every group holds settings (DMF refuses an empty one)",
        by_id.group_general.sub_widgets[1] ~= nil and by_id.group_engine.sub_widgets[1] ~= nil
            and by_id.group_offline_model.sub_widgets[1] ~= nil
            and by_id.group_maintenance.sub_widgets[1] ~= nil, true)

    -- The nine custom-endpoint fields live under the API-service dropdown, so DMF only
    -- draws them while that dropdown says "custom". Every index in show_widgets has to
    -- point at one of them - DMF throws on a dangling index - and the list has to cover
    -- all ten (the button included), or a field would be permanently invisible.
    local provider = by_id.api_provider
    local custom_option = provider and provider.options and provider.options[5]   -- Custom is the fifth now

    -- Twelve since 0.3.10: the preset dropdown joined them, and it has to be first so that DMF draws it
    -- above the fields it governs.
    -- Thirteen since 0.3.10: the Azure region joined the twelve the custom endpoint already had.
    check("settings: the API service dropdown owns the custom-endpoint widgets",
        provider ~= nil and provider.sub_widgets ~= nil and #provider.sub_widgets == 14, true)
    check("settings: the services are offered",
        provider ~= nil and provider.options ~= nil and #provider.options == 5, true)
    -- Five, not six: ModernMT was built and dropped before its release (its own site says it sunsets at the
    -- end of 2026), and LibreTranslate was dropped after the user tried it - the Argos models behind it are
    -- free but the weakest of the options, and a provider players cannot rely on is worse than none.
    check("settings: and they are the five services, in order",
        provider ~= nil and provider.options ~= nil
            and provider.options[1].value == "deepl" and provider.options[2].value == "google_api"
            and provider.options[3].value == "azure" and provider.options[4].value == "baidu"
            and provider.options[5].value == "custom", true)
    -- Index 13 is the test button (1 is the preset, 2..10 the fields, 11 the custom region, 12 Azure's,
    -- every service can be tested, and only Azure and Custom have a region.
    -- The positions, named. A show_widgets index is a number into this list, and a wrong one hides a
    -- setting for good (DMF throws on a dangling index, but it cannot tell that 13 meant "the test
    -- button" when 13 is now LibreTranslate's address). Twice in one session a field was inserted above
    -- the button and the indices were not moved with it - so the positions are asserted, not assumed.
    local POSITIONS = {
        [1] = "custom_preset", [2] = "custom_url", [3] = "custom_key", [4] = "custom_auth",
        [5] = "custom_method", [6] = "custom_content_type", [7] = "custom_body", [8] = "custom_langs",
        [9] = "custom_headers", [10] = "custom_path", [11] = "custom_region", [12] = "azure_region",
        [13] = "test_custom_api", [14] = "baidu_appid",
    }
    local misplaced = 0
    for index, setting_id in pairs(POSITIONS) do
        local widget = provider.sub_widgets[index]
        if not widget or widget.setting_id ~= setting_id then
            misplaced = misplaced + 1
        end
    end
    check("settings: the fourteen sub-widgets are where the indices say", misplaced, 0)
    check("settings: and the test button is the thirteenth",
        provider.sub_widgets[13] ~= nil and provider.sub_widgets[13].setting_id == "test_custom_api", true)
    check("settings: every service can be tested",
        provider.options[1].show_widgets[1] == 13 and provider.options[2].show_widgets[1] == 13
            and provider.options[3].show_widgets[1] == 12 and provider.options[4].show_widgets[1] == 13
            and provider.options[5].show_widgets[1] == 1, true)
    check("settings: the first of them is the preset dropdown",
        provider ~= nil and provider.sub_widgets ~= nil and provider.sub_widgets[1] ~= nil
            and provider.sub_widgets[1].setting_id == "custom_preset", true)
    -- Twelve: the preset dropdown first, then the nine request fields, the region and the test button. The
    -- test button matters - a list that stops at eleven would make it permanently invisible.
    check("settings: picking Custom asks DMF for its twelve widgets",
        custom_option ~= nil and custom_option.value == "custom"
            and custom_option.show_widgets ~= nil and #custom_option.show_widgets == 12, true)
    -- A dropdown's show_widgets are resolved against *its own* sub_widgets (core/options.lua:325) and DMF
    -- throws on a dangling index, so the preset's own options must not carry a list: they own nothing.
    local preset_widget = provider and provider.sub_widgets and provider.sub_widgets[1]
    local preset_options_clean = preset_widget ~= nil and preset_widget.options ~= nil
    if preset_options_clean then
        for _, option in ipairs(preset_widget.options) do
            if option.show_widgets ~= nil then
                preset_options_clean = false
            end
        end
    end
    check("settings: the preset options own no widgets of their own", preset_options_clean, true)

    if provider and custom_option then
        local dangling = 0

        for _, index in ipairs(custom_option.show_widgets) do
            if provider.sub_widgets[index] == nil then
                dangling = dangling + 1
            end
        end

        check("settings: every show_widgets index points at a real sub_widget", dangling, 0)

        local shown = {}

        for _, index in ipairs(custom_option.show_widgets) do
            local widget = provider.sub_widgets[index]

            if widget then
                shown[widget.setting_id] = true
            end
        end

        check("settings: and the twelve are the preset, the nine fields, the region and the test button",
            shown.custom_preset and shown.custom_url and shown.custom_key and shown.custom_auth
                and shown.custom_method and shown.custom_content_type and shown.custom_body
                and shown.custom_langs and shown.custom_headers and shown.custom_path
                and shown.custom_region and shown.test_custom_api, true)
    end
end

-- One key, entered once: an empty 'Custom: key' falls back to the API key, which is what
-- makes the pre-filled DeepL defaults runnable without pasting the key twice.
-- ---------------------------------------------------------------------------
-- The per-provider options (Azure's region, Baidu's appid) are handed to the core by one helper, and every
-- place that builds a request has to call it. This is a source-level assertion on purpose: the bug it
-- guards against was invisible to every runtime test we have. The appid was handed over in the free-tier
-- probe only, so at_cli (which sets it directly) passed while a real run could not build a Baidu request at
-- all - and a Lua-level test cannot catch that, because the core is a local inside the module.
-- ---------------------------------------------------------------------------
do
    local file = io.open("scripts/mods/auto_translate/modules/online.lua", "r")
    local src = file and file:read("*a") or ""
    if file then file:close() end

    local function count(needle)
        local n, at = 0, 1
        while true do
            local i = src:find(needle, at, true)
            if not i then return n end
            n, at = n + 1, i + #needle
        end
    end

    check("handover: the core setters are called in exactly one place (the helper)",
        count("core.at_online_set_region(") == 1 and count("core.at_online_set_appid(") == 1, true)
    -- The run, the free-tier probe and the test button.
    check("handover: and every request builder calls that helper",
        count("hand_over_provider_options(mod, provider)") >= 3, true)
end

-- ---------------------------------------------------------------------------
-- Which wire form a provider gets.
--
-- Measured against Baidu 2026-10-12: with a circled digit the endpoint decides there is nothing to translate
-- and returns the string untouched - "Show ①" came back as "Show ①" and "Show ① ②" as itself, which is how a
-- store entry ended up reading "Show 浩劫任务" (the glossary term was restored, the word beside it never was
-- translated). The identical string with a bracket came back translated: "Show [a]" -> "显示[a]". Baidu is
-- the provider that is switched; the others keep the circled digits measured in 0.3.8.
-- ---------------------------------------------------------------------------
do
    local onl = assert(loadfile("scripts/mods/auto_translate/modules/online.lua"))()
    local wf = onl.wire_for_for_tests
    check("wire: the variant chooser is exported", type(wf), "function")
    if type(wf) == "function" then
        check("wire: Baidu gets bracketed labels", wf("baidu"), "labels")
        check("wire: DeepL keeps the circled digits", wf("deepl"), nil)
        check("wire: the custom endpoint keeps them too", wf("custom"), nil)
    end
end

-- ---------------------------------------------------------------------------
-- The request interval, per provider.
--
-- Baidu's free tier is 1 QPS, so the API engine's 0.25 s sent four requests a second and the endpoint
-- answered 54003 - measured: seven back-to-back requests failed, the same seven 1.6 s apart all succeeded.
-- The interval is now a floor rather than a per-engine value, at 1.5 s for Baidu (the limit plus half a
-- second, the user's suggestion). Whichever is slower wins, so this can only make a provider gentler.
-- ---------------------------------------------------------------------------
do
    local onl = assert(loadfile("scripts/mods/auto_translate/modules/online.lua"))()
    local mi = onl.min_interval_for_tests
    check("pace: the interval probe is exported", type(mi), "function")
    if type(mi) == "function" then
        check("pace: the API engine plus Baidu waits 1.5 s", mi("online_api", "baidu"), 1.5)
        check("pace: the API engine plus DeepL keeps 0.25 s", mi("online_api", "deepl"), 0.25)
        check("pace: and so does Azure", mi("online_api", "azure"), 0.25)
        check("pace: the free tier keeps its own 1 s", mi("online_free", "bing"), 1)
    end
end

-- ---------------------------------------------------------------------------
-- What Automatic picks, behaviourally.
--
-- engines.resolve() decides which tier a run uses, and "is the API usable" used to mean "is a key set". That
-- left a keyless service (a LibreTranslate instance you host yourself) unused on Automatic, and the first
-- attempt to fix it added the assignment without the init parameter, so it went on being unused while the
-- change looked applied. Only calling resolve() says which it is.
-- ---------------------------------------------------------------------------
do
    local eng = assert(loadfile("scripts/mods/auto_translate/modules/engines.lua"))()
    eng.init(nil, nil)

    local function mod_with(values)
        return { get = function(_, id) return values[id] end, localize = function(_, id) return id end }
    end
    local cases = {
        { "automatic + DeepL, no key -> the free tier",         { engine = "auto", api_provider = "deepl" }, "online_free" },
        { "automatic + DeepL, with a key -> the API tier",      { engine = "auto", api_provider = "deepl", online_api_key = "k" }, "online_api" },
        { "automatic + custom, no key -> the free tier",        { engine = "auto", api_provider = "custom" }, "online_free" },
        { "automatic + baidu, no key -> the free tier",         { engine = "auto", api_provider = "baidu" }, "online_free" },
    }
    for _, case in ipairs(cases) do
        check("resolve: " .. case[1], eng.resolve(mod_with(case[2]), "zh-cn"), case[3])
    end
end

-- ---------------------------------------------------------------------------
-- The wire form, in both variants, round-trip.
--
-- This is here because the round-trip caught a real bug the moment it was written: a bracketed label goes
-- into gsub as a Lua *character class* - "[a]" matches the letter a - so "Set to [a] 0[b] Reload Speed" came
-- back as "Set to [⟦0⟧] 0[⟦1⟧] Relo⟦0⟧d Speed", with the a of
-- "Reload" replaced too. Circled glyphs need no escaping, so the default form never showed it.
--
-- (Written literally: LuaJIT is Lua 5.1 and has no \u escapes.)

do
    local g = assert(loadfile("scripts/mods/auto_translate/modules/glossary.lua"))()
    local masked = "Set to ⟦0⟧ 0⟦1⟧ Reload Speed"

    for _, variant in ipairs({ "circled", "labels" }) do
        local v = (variant == "labels") and "labels" or nil
        local wire = g.to_wire(masked, nil, v)
        check("wire " .. variant .. ": swaps the internal form out", wire:find("⟦", 1, true) == nil, true)
        check("wire " .. variant .. ": and swaps it back exactly", g.to_internal(wire, nil, v), masked)
    end
    check("wire: the default form is still a circled digit", g.to_wire("⟦0⟧", nil, nil), "①")
    check("wire: the label form is bracketed", g.to_wire("⟦0⟧", nil, "labels"), "[a]")
    check("wire: a label next to a digit survives the swap",
        g.to_internal("Set to 0[a] Reload Speed", nil, "labels"), "Set to 0⟦0⟧ Reload Speed")

    -- A bracketed single letter is one of our label spellings *and* something the game writes itself:
    -- "[X]" is a hotkey label. The pool claimed it, to_internal() converted it to a placeholder no token
    -- owned, and unmask dropped it - measured on a real store, which came back as
    -- "{#color(144,155,136)}{#reset()}". Masking it like a source glyph, and keeping the pool away from it,
    -- is what fixes that; this is the case that was wrong.
    g.init({ MOD_DIR = ".", file_exists = function() return false end,
             load_lua_file = function() return nil, "stub" end, log = function() end })
    for _, variant in ipairs({ "circled", "labels" }) do
        local v = (variant == "labels") and "labels" or nil
        local source = "{#color(144,155,136)}[X]{#reset()}"
        local masked, tokens = g.mask(source, "zh-cn", true)
        local reserved = g.wire_reserved(tokens)
        local wire = g.to_wire(masked, reserved, v)
        local restored = g.unmask(g.to_internal(wire, reserved, v), tokens, masked)
        check("wire " .. variant .. ": a source [X] survives the whole swap", restored, source)
    end
    check("wire: and the pool never hands out a label the source used",
        g.to_wire(g.mask("[X] Reload Speed", "zh-cn", true), nil, "labels"):find("[X]", 1, true) == nil, true)
end

check("custom: an empty key falls back to the API key",
    cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x",
                            online_api_key = "from-the-api-field" })).key, "from-the-api-field")
check("custom: a key of its own wins over the API key",
    cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x",
                            custom_key = "own-key",
                            online_api_key = "from-the-api-field" })).key, "own-key")
check("custom: with no key anywhere the field stays empty",
    cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x" })).key, "")

-- Escaping follows the body format, not the method: a form body with a space or an
-- ampersand in the text must be percent-encoded, or the request says something else.
local form = cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x",
                                     custom_method = "post",
                                     custom_content_type = "application/x-www-form-urlencoded",
                                     custom_body = "text={text}&target_lang={target}",
                                     custom_path = "translations.0.text" }))
check("custom: a form body is percent-encoded",
    cu.build(form, cu.values(form, "Ammo & More", "en", "zh-tw")),
    "text=Ammo%20%26%20More&target_lang=zh-tw")
local json_spec = cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x",
                                          custom_method = "post",
                                          custom_content_type = "application/json",
                                          custom_body = '{"q":"{text}"}',
                                          custom_path = "translations.0.text" }))
check("custom: a JSON body is JSON-escaped",
    cu.build(json_spec, cu.values(json_spec, 'Ammo "X"', "en", "zh-tw")),
    '{"q":"Ammo \\"X\\""}')
-- {system} is gone with the prompt field: a template that still uses it keeps it literal
-- rather than silently sending an empty string where an instruction was expected.
check("custom: {system} is not a placeholder any more",
    cu.build(cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x",
                                     custom_body = "s={system}&text={text}" })), values)
        :find("{system}", 1, true) ~= nil, true)

-- Services spell languages their own way, so the mapping is what makes a DeepL-pointed
-- custom engine send "ZH-HANT" instead of the game's "zh-tw".
local mapped = cu.spec(fake_mod_with({
    custom_url = "https://api-free.deepl.com/v2/translate",
    custom_body = "text={text}&target_lang={target}",
    custom_path = "translations.0.text",
    custom_langs = "zh-cn=ZH-HANS;; zh-tw=ZH-HANT",
}))
check("custom: a mapped target language is translated",
    cu.values(mapped, "Ammo", "en", "zh-tw").target, "ZH-HANT")
check("custom: an unmapped code passes through",
    cu.values(mapped, "Ammo", "en", "ja").target, "ja")
check("custom: the source language is mapped the same way",
    cu.values(cu.spec(fake_mod_with({ custom_url = "https://a.example.com/x",
                                      custom_langs = "en=EN-US" })), "Ammo", "en", "ja").source,
    "EN-US")
check("custom: the body carries the mapped code",
    cu.build(mapped, cu.values(mapped, "Ammo", "en", "zh-tw")),
    "text=Ammo&target_lang=ZH-HANT")

check("custom: 401/403 is named as an auth problem", cu.error_key(401), "custom_auth_failed")
check("custom: 404 is named as a URL problem", cu.error_key(404), "custom_not_found")
check("custom: 429 is named as rate limiting", cu.error_key(429), "custom_rate_limited")
check("custom: 500 is named as a server error", cu.error_key(500), "custom_server_error")
check("custom: 400 has no special name", cu.error_key(400), nil)

-- The service's own sentence about a failed request. Measured against the live DeepL
-- endpoint: a 400 answers "Bad request. Reason: Value for 'source_lang' not supported.",
-- and the mod used to report the response path instead - naming neither the parameter nor
-- the value. The reply is the diagnosis; the status code is not.
local err_buf = ffi.new("char[512]")
local deepl_error = "{\"message\":\"Bad request. Reason: Value for 'source_lang' not supported.\"}"
local message_core = {
    -- Mirrors the real core: 1 means "found" (not a length), and the buffer is NUL-terminated.
    at_json_string_at = function(body, path, out)
        local said = body:match('"message"%s*:%s*"(.-)"')
        if path ~= "message" or not said then
            return 0
        end
        ffi.copy(out, said)
        return 1
    end,
}
check("custom: the service's own error sentence is read out",
    cu.error_message(message_core, deepl_error, err_buf, 512, ffi.string),
    "Bad request. Reason: Value for 'source_lang' not supported.")
check("custom: a reply with no error sentence yields nothing",
    cu.error_message({ at_json_string_at = function() return 0 end },
                     "<html><body>502 Bad Gateway</body></html>", err_buf, 512, ffi.string), nil)
check("custom: an empty body yields nothing",
    cu.error_message(message_core, "", err_buf, 512, ffi.string), nil)

-- string_at() is the one place that knows the core's contract: at_json_string_at() answers 1
-- for "found" - a flag, not a length - and NUL-terminates the buffer. Reading the buffer with
-- that 1 as a length truncated every custom translation to its first byte, which no parser
-- test could see because the parsers were right.
local flag_core = {
    at_json_string_at = function(body, path, out)
        if path ~= "translations.0.text" then
            return 0
        end
        ffi.copy(out, "Reload Speed")
        return 1
    end,
}
check("custom: string_at reads the whole NUL-terminated string",
    cu.string_at(flag_core, "translations.0.text", '{"translations":[{"text":"Reload Speed"}]}',
                 err_buf, 512, ffi.string), "Reload Speed")
check("custom: string_at measures it as a real length",
    #(cu.string_at(flag_core, "translations.0.text", "{}", err_buf, 512, ffi.string)), 12)
check("custom: string_at reports a wrong path as nothing",
    cu.string_at(flag_core, "translations.9.text", "{}", err_buf, 512, ffi.string), nil)
check("custom: string_at reports an empty body as nothing",
    cu.string_at(flag_core, "translations.0.text", "", err_buf, 512, ffi.string), nil)

-- ---------------------------------------------------------------------------
-- The public API: every online.<name> the rest of the mod calls has to exist
--
-- A missing field on the module is invisible to a syntax check and fails as
-- "attempt to call field 'probe' (a nil value)" the moment a button is pressed - which is
-- exactly what happened when a scripted edit silently did nothing. This reads the call
-- sites out of the main file and asserts each one is a function here.
-- ---------------------------------------------------------------------------
-- The test button has to be callable and to say why it cannot run instead of crashing -
-- that is the failure the player hit ("attempt to call field 'probe' (a nil value)").
do
    local probe_popups = {}
    online.set_core_for_tests(nil)
    online.init({ popup = function(_, key) probe_popups[#probe_popups + 1] = key end,
                  info = function() end, warn = function() end, log = function() end },
                nil, fake_glossary, nil, nil)
    check("probe without a native core returns false", online.probe(fake_mod, "zh-tw"), false)
    check("probe says why it cannot run", probe_popups[1], "custom_test_failed")
end

-- ---------------------------------------------------------------------------
-- The test button's reply has to be collected even though no *run* is in progress
--
-- M.probe() stops the run before it sends, and M.update() used to return immediately when
-- no run was in progress - so the reply was never read. The request went out, the player saw
-- nothing, and every later press answered "a request is already in flight" (that is what the
-- game log showed: the request line, then nothing but that message). This drives the whole
-- path against a fake core that has its answer ready.
-- ---------------------------------------------------------------------------
do
    local seen = {}
    local probe_util = {
        popup = function(_, key, ...) seen[#seen + 1] = { key = key, args = { ... } } end,
        info = function() end, warn = function() end, log = function() end,
    }
    local probe_glossary = { mask = function(text) return text, {} end }
    local probe_engines = { api_provider = function() return "custom" end,
                            model_dir = function() return "." end,
                            resolve = function() return "custom" end,
                            providers_for = function() return {} end }

    local reply_text = "\233\135\141\232\163\133\233\128\159\229\186\166"    -- 重装速度
    local ready = false
    local status = 200
    local posted = nil
    -- The session half of the stub: false until a page that carries the block is parsed.
    local session_ready = false
    local parsed_page = nil
    -- The named extractor is kept so the 400 case can borrow the core and hand it back.
    local function extract_translation(body, path, out)
        if path ~= "translations.0.text" then
            return 0
        end
        ffi.copy(out, reply_text)
        return 1
    end
    local fake_http_core = {
        at_http_post = function(host, path, content_type, headers, body)
            posted = { host = host, path = path, headers = headers, body = body }
            ready = true
            return 7
        end,
        -- Answers with whatever reply_text/status the case under test set up.
        at_http_poll = function(id, result, code, body, cap, len)
            if not ready then
                return 0
            end
            ready = false
            id[0], result[0], code[0] = 7, 0, status
            local payload = status == 200
                and ('{"translations":[{"text":"' .. reply_text .. '"}]}')
                or reply_text
            ffi.copy(body, payload)
            len[0] = #payload
            return 1
        end,
        at_poll = function() return 0 end,
        at_error = function() return "" end,
        at_online_error = function() return "" end,
        at_proxy_in_use = function() return "" end,
        at_proxy_hint = function() return "" end,
        at_json_string_at = function(body, path, out)
            return extract_translation(body, path, out)
        end,
        -- The session flow (Bing). The stub starts out needing a session and holding none, so
        -- the gate has something to refuse; the case that exercises it flips `session_ready`.
        at_online_bootstrap_needed = function(provider)
            return provider == "bing" and 1 or 0
        end,
        at_online_host = function(provider, api_key, out, cap)
            if provider ~= "bing" then return 0 end
            ffi.copy(out, "www4.bing.com")
            return 1
        end,
        -- The per-provider header block the core sends (a browser User-Agent, plus the key for
        -- DeepL). The session test below asserts that the page fetch carries it.
        at_online_headers = function(provider, api_key, out, cap)
            ffi.copy(out, provider == "bing" and "User-Agent: Edge-Smoke\r\n"
                                               or "User-Agent: Chrome-Smoke\r\n")
            return 1
        end,
        at_http_get_ex = function(host, path, headers)
            ready = true
            return 9
        end,
        at_online_bootstrap_path = function(provider, out, cap)
            if provider ~= "bing" then return 0 end
            ffi.copy(out, "/translator")
            return 1
        end,
        at_online_bootstrap_parse = function(page)
            -- The core passes its own body buffer here, not a Lua string.
            parsed_page = ffi.string(page)
            if not string.find(parsed_page, "params_AbusePreventionHelper", 1, true) then
                return 0
            end
            session_ready = true
            return 1
        end,
        at_online_bootstrap_ready = function()
            return session_ready and 1 or 0
        end,
        at_online_bootstrap_clear = function()
            session_ready = false
        end,
    }

    local shipped = {}
    do
        local real_get_mod = get_mod
        get_mod = function() return { localize = function(_, key) return key end } end
        local data = assert(loadfile(here .. "/../scripts/mods/auto_translate/auto_translate_data.lua"))()
        get_mod = real_get_mod
        shipped = shipped_defaults(data.options and data.options.widgets)
    end
    shipped.online_api_key = "key-from-the-settings"

    local probe_mod = {
        get = function(_, key) return shipped[key] end,
        localize = function(_, key) return key end,
    }

    online.set_core_for_tests(fake_http_core)
    online.init(probe_util, nil, probe_glossary, probe_engines, nil, cu)
    online.state.running = false

    check("probe: the button is accepted with no run in progress",
        online.probe(probe_mod, "zh-cn"), true)
    check("probe: it built a DeepL request from the shipped defaults",
        posted ~= nil and posted.host == "https://api-free.deepl.com"
            and posted.headers:find("DeepL-Auth-Key key-from-the-settings", 1, true) ~= nil
            and posted.body:find("target_lang=ZH-HANS", 1, true) ~= nil, true)

    -- Nothing is visible yet: the answer is only collected by update().
    check("probe: no notice before update runs", #seen, 0)
    online.update(probe_mod, 0.016)
    check("probe: update collects the reply with the run stopped", #seen, 1)
    check("probe: and shows it as the successful test", seen[1] and seen[1].key, "custom_test_ok")
    check("probe: with the sample and the translation",
        seen[1] and seen[1].args[1] == "Reload Speed" and seen[1].args[2] == "重装速度", true)

    -- The slot is free again, so a second press is not refused as "already in flight".
    ready = false
    check("probe: a second press is accepted", online.probe(probe_mod, "zh-cn"), true)
    online.update(probe_mod, 0.016)
    check("probe: and reported too", #seen, 2)

    -- A 400 with a service sentence on it: what the player sees is that sentence, not the
    -- response path.
    -- Key, provider, reason: the popup names the service as well as the sentence, because a bare
    -- "HTTP 400: ja is not supported" reads as the mod being broken (reported exactly that way, when it was
    -- the instance missing that language's model).
    local sentences = {}
    online.init({ popup = function(_, key, ...) sentences[#sentences + 1] = { key, select(1, ...), select(2, ...) } end,
                  info = function() end, warn = function() end, log = function() end },
                nil, probe_glossary, probe_engines, nil, cu)
    status = 400
    reply_text = '{"message":"Bad request. Reason: Value for \'source_lang\' not supported."}'
    fake_http_core.at_json_string_at = function(body, path, out)
        local said = body:match('"message"%s*:%s*"(.-)"')
        if path ~= "message" or not said then
            return 0
        end
        ffi.copy(out, said)
        return 1
    end
    online.probe(probe_mod, "zh-cn")
    online.update(probe_mod, 0.016)
    check("probe: a 400 names the provider that failed", sentences[1] and sentences[1][1],
        "custom_test_failed_provider")
    check("probe: a 400 shows the service's own sentence", sentences[1] and sentences[1][3],
        "HTTP 400: Bad request. Reason: Value for 'source_lang' not supported.")
    fake_http_core.at_json_string_at = extract_translation

    -- "Test proxy": sends the Cloudflare 204 URL through the route the proxy options
    -- select and reports whether it works. Direct, explicit proxy and failure are
    -- distinguished by the popup key and arguments.
    do
        local saved_get = fake_http_core.at_http_get
        local saved_poll = fake_http_core.at_http_poll
        local saved_in_use = fake_http_core.at_proxy_in_use
        local saved_hint = fake_http_core.at_proxy_hint
        local saved_proxy_flag = fake_http_core.at_set_use_system_proxy
        local saved_proxy_addr = fake_http_core.at_set_proxy
        local proxy_seen = {}
        local route = "none (direct connection; Windows system proxy is ignored)"
        local sent = nil
        local got_code = 204
        local got_result = 0
        fake_http_core.at_proxy_in_use = function() return route end
        fake_http_core.at_proxy_hint = function() return "" end
        fake_http_core.at_set_use_system_proxy = function(flag) return 1 end
        fake_http_core.at_set_proxy = function(addr) return 1 end
        fake_http_core.at_http_get = function(host, path)
            sent = { host = ffi.string(host), path = ffi.string(path) }
            ready = true
            return 81
        end
        fake_http_core.at_http_poll = function(id, result, code, body, cap, len)
            if not ready then return 0 end
            ready = false
            id[0], result[0], code[0], len[0] = 81, got_result, got_code, 0
            return 1
        end
        online.init({ popup = function(_, key, ...) proxy_seen[#proxy_seen + 1] = { key = key, args = { ... } } end,
                      info = function() end, warn = function() end, log = function() end },
                    nil, probe_glossary, probe_engines, nil, cu)
        online.state.running = false
        shipped.proxy = ""
        shipped.use_system_proxy = false
        check("proxy test: button is accepted", online.test_proxy(probe_mod), true)
        check("proxy test: goes to Cloudflare's 204 endpoint",
            sent ~= nil and sent.host == "https://cp.cloudflare.com" and sent.path == "/generate_204", true)
        online.update(probe_mod, 0.016)
        check("proxy test: direct success is reported",
            proxy_seen[#proxy_seen] and proxy_seen[#proxy_seen].key, "proxy_test_ok_direct")
        check("proxy test: direct success carries the HTTP code",
            proxy_seen[#proxy_seen] and proxy_seen[#proxy_seen].args[1], 204)
        route = "127.0.0.1:7890 (set in the mod options)"
        shipped.proxy = "127.0.0.1:7890"
        online.test_proxy(probe_mod)
        online.update(probe_mod, 0.016)
        check("proxy test: explicit proxy success names the address",
            proxy_seen[#proxy_seen] and proxy_seen[#proxy_seen].key == "proxy_test_ok_proxy"
                and proxy_seen[#proxy_seen].args[1] == "127.0.0.1:7890"
                and proxy_seen[#proxy_seen].args[2] == 204, true)
        got_code = 403
        online.test_proxy(probe_mod)
        online.update(probe_mod, 0.016)
        check("proxy test: HTTP 403 is a failed proxy test",
            proxy_seen[#proxy_seen] and proxy_seen[#proxy_seen].key, "proxy_test_failed_proxy")
        check("proxy test: the failure carries HTTP 403",
            proxy_seen[#proxy_seen] and proxy_seen[#proxy_seen].args[2], "HTTP 403")
        fake_http_core.at_http_get = saved_get
        fake_http_core.at_http_poll = saved_poll
        fake_http_core.at_proxy_in_use = saved_in_use
        fake_http_core.at_proxy_hint = saved_hint
        fake_http_core.at_set_use_system_proxy = saved_proxy_flag
        fake_http_core.at_set_proxy = saved_proxy_addr
    end


    -- The reply buffer, matching at_core.c's AT_MAX_BODY (asserted on that side too, from the
    -- selftest). Too small is not a theoretical concern: Bing's translator page measured
    -- 645,986 bytes with its session block at offset 579,411, and a 256 KB buffer cut the block
    -- off the end, which no stub could have shown.
    check("the reply buffer fits a whole translator page",
        online.body_cap_for_tests() >= 1024 * 1024 and online.body_cap_for_tests() >= 645986 + 4096, true)

    -- The session flow (Bing). Three things matter: a provider that needs a session is not
    -- sent a request before it has one; the fetch goes to the page the core names (through the
    -- same async GET as everything else, so the frame never waits); and a page that does not
    -- carry the block is a failure rather than a session.
    do
        local gets = {}
        local real_get = fake_http_core.at_http_get
        local real_get_ex = fake_http_core.at_http_get_ex
        local real_poll = fake_http_core.at_http_poll
        fake_http_core.at_http_get = function(host, path)
            -- The core hands these over as char buffers, not Lua strings.
            gets[#gets + 1] = { host = ffi.string(host), path = ffi.string(path) }
            ready = true
            return 9
        end
        -- The session fetch goes through at_http_get_ex now: it is the one that can carry the
        -- per-provider headers, so this records those too.
        fake_http_core.at_http_get_ex = function(host, path, headers)
            gets[#gets + 1] = { host = ffi.string(host), path = ffi.string(path),
                                headers = headers and ffi.string(headers) or nil }
            ready = true
            return 9
        end

        session_ready = false
        parsed_page = nil
        check("session: a provider that needs no session is ready",
            online.session_ready_for_tests("google_clients5"), true)
        check("session: bing is not, before its page is read",
            online.session_ready_for_tests("bing"), false)

        -- The gate starts the fetch, and the item is NOT turned into a translation request.
        check("session: starting the fetch reports that work is in flight",
            online.start_bootstrap_for_tests(probe_mod, "bing"), true)
        check("session: and the fetch goes to the translator page",
            gets[1] and gets[1].path == "/translator", true)
        -- The page carries the same per-provider header block as the translation request, so every
        -- request this mod sends to a service looks like the same browser.
        check("session: and it carries the provider's user agent",
            gets[1] ~= nil and gets[1].headers ~= nil and
                string.find(gets[1].headers, "User-Agent:", 1, true) ~= nil, true)
        check("session: nothing is translated before the session is ready",
            online.session_ready_for_tests("bing"), false)

        -- The page arrives: update() hands it to the core and the gate opens.
        fake_http_core.at_http_poll = function(id, result, code, body, cap, len)
            if not ready then return 0 end
            ready = false
            id[0], result[0], code[0] = 9, 0, 200
            local page = "<script>IG:\"abc\",params_AbusePreventionHelper = [1,\"tok\",3]</script>"
            ffi.copy(body, page)
            len[0] = #page
            return 1
        end
        online.update(probe_mod, 0.016)
        check("session: the page is parsed into a session",
            parsed_page ~= nil and string.find(parsed_page, "params_AbusePreventionHelper", 1, true) ~= nil, true)
        check("session: and the gate is open afterwards",
            online.session_ready_for_tests("bing"), true)

        -- A page that arrives for a request we are not waiting for belongs to a run that was
        -- stopped or replaced: it must be discarded, not parsed into a session.
        session_ready = false
        parsed_page = nil
        online.start_bootstrap_for_tests(probe_mod, "bing")
        fake_http_core.at_http_poll = function(id, result, code, body, cap, len)
            if not ready then return 0 end
            ready = false
            id[0], result[0], code[0] = 7, 0, 200          -- 7, not the 9 we are waiting for
            local page = "<script>IG:\"abc\",params_AbusePreventionHelper = [1,\"tok\",3]</script>"
            ffi.copy(body, page)
            len[0] = #page
            return 1
        end
        online.update(probe_mod, 0.016)
        check("session: a page for another request is discarded, not parsed",
            parsed_page == nil and online.session_ready_for_tests("bing") == false, true)

        -- A page without the block: no session, and the provider is counted against.
        session_ready = false
        online.start_bootstrap_for_tests(probe_mod, "bing")
        fake_http_core.at_http_poll = function(id, result, code, body, cap, len)
            if not ready then return 0 end
            ready = false
            id[0], result[0], code[0] = 9, 0, 200
            local page = "<html>no session here</html>"
            ffi.copy(body, page)
            len[0] = #page
            return 1
        end
        online.update(probe_mod, 0.016)
        check("session: a page without the block leaves the gate shut",
            online.session_ready_for_tests("bing"), false)

        fake_http_core.at_http_get = real_get
        fake_http_core.at_http_get_ex = real_get_ex
        -- Both halves go back: the probe cases further down use the reply-shaped poll this
        -- block replaced, and leaving the session one in place made three of them fail.
        fake_http_core.at_http_poll = real_poll
    end

-- ---------------------------------------------------------------------------
-- the startup check of the keyless tier (online.tier_probe_step and friends)
--
-- What a player can feel: the check runs at most once a session, a failed endpoint is ranked down but
-- not disabled (a network that is not up yet when the game starts must not cost an endpoint all
-- session), and an endpoint that answers becomes the one a run starts with.
-- ---------------------------------------------------------------------------
do
    local tier = online.tier_probe_for_tests
    local settings = {}
    local check_mod = {
        get = function(_, key) return settings[key] end,
        set = function(_, key, value) settings[key] = value end,
        localize = function(_, key) return key end,
    }
    local previous_engine = online.state.engine
    local previous_providers_for = probe_engines.providers_for
    -- The check asks the engines module which endpoints this language may use; here it is the smoke
    -- that decides, so the recording rules are what is under test. The module needs that engines
    -- object in place, which is what this re-init does.
    probe_engines.providers_for = function() return { "bing", "mymemory" } end
    online.init(probe_util, nil, probe_glossary, probe_engines, nil, cu)

    tier.reset()
    check("tier check: on unless the player turned it off", tier.enabled(check_mod), true)
    settings.check_free_services = false
    check("tier check: the setting turns it off", tier.enabled(check_mod), false)
    check("tier check: and nothing is started", tier.begin(check_mod, "zh-cn"), false)
    settings.check_free_services = true

    online.state.engine = "online_free"
    tier.reset()
    check("tier check: it starts for the keyless tier", tier.begin(check_mod, "zh-cn"), true)
    check("tier check: the state knows how many are left", tier.state() ~= nil, true)

    tier.record(check_mod, "mymemory", false, "the smoke's reason")
    local disabled, failures = online.provider_health()
    check("tier check: a failure counts against the endpoint", failures.mymemory, 1)
    check("tier check: but does not disable it", disabled.mymemory, nil)

    tier.record(check_mod, "bing", true)
    check("tier check: an answer is remembered as the first endpoint",
        settings.free_provider_first, "bing")
    check("tier check: and clears that endpoint's failures", failures.bing, 0)

    tier.finish(check_mod)
    check("tier check: it is over", tier.state(), nil)
    check("tier check: and does not run twice in a session", tier.begin(check_mod, "zh-cn"), false)

    failures.mymemory = nil
    settings.free_provider_first = nil
    online.state.engine = previous_engine
    probe_engines.providers_for = previous_providers_for
    tier.reset()
end

-- The startup check must actually queue its probes. When the sender was accidentally deleted,
-- nothing exercised tier_probe_step, so the suite stayed green while the check could only
-- fail with a nil call on the one path that reached it.
--
-- The batch is parallel in the native core; here a fake core records both GETs before any
-- result is delivered, proving the Lua side queues every provider at once and attributes
-- each returned job id to its own provider.
do
    local tier = online.tier_probe_for_tests
    local previous_engine = online.state.engine
    local previous_providers_for = probe_engines.providers_for
    local sent = {}
    local results = {}
    local next_job = 100
    local probe_core = {
        at_online_needs_key = function() return 0 end,
        at_online_bootstrap_needed = function() return 0 end,
        at_online_host = function(provider, api_key, out, cap)
            ffi.copy(out, provider == "mymemory" and "api.mymemory.translated.net" or "clients5.google.com")
            return 1
        end,
        at_online_path = function(provider, api_key, src, dst, text, out, cap)
            ffi.copy(out, "/get?q=test")
            return 1
        end,
        at_online_headers = function(provider, api_key, out, cap)
            ffi.copy(out, "User-Agent: Smoke\r\n")
            return 1
        end,
        at_online_uses_post = function() return 0 end,
        at_http_get_ex = function(host, path, headers)
            next_job = next_job + 1
            sent[#sent + 1] = { id = next_job, host = ffi.string(host) }
            return next_job
        end,
        at_http_poll = function(id_out, result_out, code_out, body_out, cap, len_out, win_out)
            local r = table.remove(results, 1)
            if not r then return 0 end
            id_out[0] = r.id
            result_out[0] = 0
            code_out[0] = 200
            local body = r.body or "{}"
            ffi.copy(body_out, body)
            len_out[0] = #body
            return 1
        end,
        at_online_parse = function(provider, body, out, cap)
            local text = "translated"
            ffi.copy(out, text)
            return #text
        end,
        at_poll = function() return 0 end,
        at_model_error = function() return "" end,
        at_error = function() return "" end,
        at_online_error = function() return "" end,
        at_proxy_in_use = function() return "" end,
        at_proxy_hint = function() return "" end,
    }
    local settings = { check_free_services = true }
    local check_mod = {
        get = function(_, key) return settings[key] end,
        set = function(_, key, value) settings[key] = value end,
        localize = function(_, key) return key end,
    }

    probe_engines.providers_for = function() return { "mymemory", "google_clients5" } end
    online.init(probe_util, nil, probe_glossary, probe_engines, nil, cu)
    online.set_core_for_tests(probe_core)
    online.state.engine = "online_free"
    online.state.lang = "zh-cn"
    pcall(online.stop, check_mod)
    tier.reset()
    local queue_order = { "mymemory", "google_clients5" }
    check("tier step: the check starts for two providers",
        tier.begin(check_mod, "zh-cn", queue_order), true)
    check("tier step: status tells the HUD the provider check is active",
        online.status().checking_providers, true)
    local ok, err = pcall(tier.step, check_mod)
    check("tier step: launching the parallel batch does not throw", ok, true)
    if not ok then print("       error: " .. tostring(err)) end
    check("tier step: both providers are sent before any result arrives", #sent, 2)
    check("tier step: the batch has two pending jobs",
        tier.state() and tier.state().pending_count, 2)
    check("tier step: the first job id is mapped to its provider",
        tier.state() and tier.state().pending[101] and tier.state().pending[101].name, "mymemory")
    check("tier step: the second job id is mapped to its provider",
        tier.state() and tier.state().pending[102] and tier.state().pending[102].name, "google_clients5")
    check("tier step: busy is true while the batch is pending", online.busy(), true)

    results[#results + 1] = { id = 101, body = "{}" }
    check("tier step: the poll takes one finished probe", tier.poll(check_mod), true)
    check("tier step: that provider is recorded", #tier.state().answered, 1)
    check("tier step: and the other job stays pending", tier.state().pending_count, 1)
    check("tier step: an early MyMemory answer is not promoted yet",
        settings.free_provider_first, nil)

    results[#results + 1] = { id = 102, body = "{}" }
    tier.poll(check_mod)
    check("tier step: the batch finishes after the last result", tier.state(), nil)
    check("tier step: the fastest preferred provider becomes the remembered preference",
        settings.free_provider_first, "google_clients5")
    check("tier step: the queue is reordered to put that provider first",
        queue_order[1], "google_clients5")
    check("tier step: and demotes MyMemory even though it answered first",
        queue_order[2], "mymemory")
    check("tier step: the status provider is the same winner",
        online.state.provider, "google_clients5")
    check("tier step: and the HUD can leave the checking state",
        online.status().checking_providers, false)
    check("tier step: and is no longer busy", online.busy(), false)

    -- MyMemory is still the fallback when every preferred service failed: it is better than
    -- no provider at all, just not the first choice when a preferred one answered.
    settings.free_provider_first = nil
    probe_engines.providers_for = function() return { "mymemory" } end
    tier.reset()
    local fallback_order = { "google_clients5" }
    tier.begin(check_mod, "zh-cn", fallback_order)
    tier.step(check_mod)
    results[#results + 1] = { id = 103, body = "{}" }
    tier.poll(check_mod)
    check("tier step: MyMemory is promoted when it is the only one that answered",
        settings.free_provider_first, "mymemory")
    check("tier step: and the queue falls back to it", fallback_order[1], "mymemory")

    -- Drop any remaining probe state and put the fixtures back for the tests that follow.
    pcall(online.stop, check_mod)
    online.set_core_for_tests(fake_http_core)
    online.init(probe_util, nil, probe_glossary, probe_engines, nil, cu)
    probe_engines.providers_for = previous_providers_for
    online.state.engine = previous_engine
    tier.reset()
end

-- ---------------------------------------------------------------------------
-- one English string, several keys (the reuse map behind scanner.lua's pass)
--
-- A mod with per-screen settings repeats a label under ten keys, and each repeat would otherwise cost
-- an item against the service's rate limit. What matters is that the key includes the mod and the
-- language: nothing may be reused across mods (their terms differ) or across languages.
-- ---------------------------------------------------------------------------
do
    local shared = online.shared_text_for_tests

    shared.clear()
    shared.remember("true_level", "zh-cn", "Havoc Assignment Icon", "\231\131\173\138\171\228\187\187\229\138\161\229\155\190\230\160\135", "deepl")
    check("reuse: the text is remembered",
        shared.get("true_level", "zh-cn", "Havoc Assignment Icon") ~= nil, true)
    check("reuse: and comes back with its bookkeeping",
        shared.get("true_level", "zh-cn", "Havoc Assignment Icon").src, "deepl")
    check("reuse: another mod never sees it",
        shared.get("BetterBots", "zh-cn", "Havoc Assignment Icon"), nil)
    check("reuse: nor does another language",
        shared.get("true_level", "uk", "Havoc Assignment Icon"), nil)
    check("reuse: nor a different string",
        shared.get("true_level", "zh-cn", "Havoc Assignment Icon "), nil)

    -- The provider echoing the source back is not a translation to share (that is the "unchanged" case,
    -- which the run marks as such).
    shared.remember("true_level", "zh-cn", "Brunt", "Brunt", "bing")
    check("reuse: an unchanged answer is not shared",
        shared.get("true_level", "zh-cn", "Brunt"), nil)

    -- First writer wins, so a hand-written translation stored earlier is not displaced by a later
    -- machine answer for the same string.
    shared.remember("true_level", "zh-cn", "Cragtown", "\230\137\139\229\134\153\233\149\135", nil)
    shared.remember("true_level", "zh-cn", "Cragtown", "\230\156\186\231\191\187\232\175\145", "deepl")
    check("reuse: an earlier hand-written answer is kept",
        shared.get("true_level", "zh-cn", "Cragtown").text, "\230\137\139\229\134\153\233\149\135")
    check("reuse: and stays hand-written",
        shared.get("true_level", "zh-cn", "Cragtown").src, nil)
    shared.clear()
end

    -- -----------------------------------------------------------------------
    -- The learned free-tier order
    -- -----------------------------------------------------------------------
    -- A fixed order cannot be right for both networks (Google's hosts are blocked in China, where
    -- cn.bing.com answers, and the reverse behind a VPN exit), and the game log measured what a
    -- wrong guess costs: 2 min 19 s of timeouts before the first key. So the order is ranked -
    -- the endpoint that last answered first, then the untried ones, then anything that has
    -- already failed in this session.
    do
        local stored = {}
        local writes = 0
        local remembering = {
            get = function(_, key) return stored[key] end,
            set = function(_, key, value) stored[key] = value; writes = writes + 1 end,
        }
        local blank = { get = function() return nil end }

        -- The probe stub's engines module returns no providers at all, so the tier's own order
        -- is supplied here (the same list modules/engines.lua ships).
        online.init(probe_util, nil, probe_glossary, {
            providers_for = function()
                return { "bing", "google_clients5", "google_gtx", "mymemory" }
            end,
        }, nil, cu)

        check("order: an endpoint that answers is remembered",
            (function()
                local previous = online.state.engine
                online.state.engine = "online_free"
                online.provider_answered_for_tests(remembering, "google_clients5")
                online.state.engine = previous
                return stored.free_provider_first
            end)(), "google_clients5")
        check("order: and written once, not on every later success",
            (function()
                local previous = online.state.engine
                local first = writes
                online.state.engine = "online_free"
                online.provider_answered_for_tests(remembering, "google_clients5")
                online.state.engine = previous
                return writes - first
            end)(), 0)
        -- The paid API reports success through the same hook and its provider name is not a free
        -- endpoint: a real settings file held `free_provider_first = "deepl"`, which left the learnt
        -- order with nothing to prefer.
        check("order: an API run leaves the free-tier preference alone",
            (function()
                local previous = online.state.engine
                online.state.engine = "online_api"
                online.provider_answered_for_tests(remembering, "deepl")
                online.state.engine = previous
                return stored.free_provider_first
            end)(), "google_clients5")

        check("order: the remembered endpoint is tried first",
            online.providers_for_tests(remembering, "online_free", "zh-cn")[1], "google_clients5")

        -- The failure table is module state that earlier cases have already touched, so it is
        -- cleared for these assertions and put back afterwards (the code itself mutates it in
        -- place - retry_whole_tier clears it exactly like this).
        local disabled, failures = online.provider_health()
        local saved = {}
        local saved_disabled = {}
        for name, count in pairs(failures) do
            saved[name] = count
            failures[name] = nil
        end
        for name, why in pairs(disabled) do
            saved_disabled[name] = why
        end

        check("order: with nothing remembered and nothing failed, the measured order stands",
            online.providers_for_tests(blank, "online_free", "zh-cn")[1], "bing")

        failures["bing"] = 1
        check("order: one failure demotes it below the untried ones",
            online.providers_for_tests(blank, "online_free", "zh-cn")[1], "google_clients5")
        -- And the session's evidence outranks the memory, or a network that changed would keep
        -- trying the endpoint that just failed.
        check("order: which also beats the remembered one",
            online.providers_for_tests(remembering, "online_free", "zh-cn")[1], "google_clients5")

        -- The order above is only built once per run, so the choice has to be made per attempt or
        -- the counting would not act inside a run at all: an item with everything ahead of it
        -- untried must skip the host that has already timed out for the items before it.
        local function item_with(index)
            return { mod_id = "m", key = "k", en = "k",
                     providers = { "bing", "google_clients5", "google_gtx", "mymemory" },
                     provider_index = index or 1 }
        end

        local fresh = item_with()
        check("pick: a fresh item skips the host that already failed",
            online.pick_provider_for_tests(fresh), "google_clients5")
        check("pick: and remembers where it went", fresh.provider_index, 2)

        failures["bing"] = nil
        local again = item_with()
        check("pick: with nothing failed it takes the first entry",
            online.pick_provider_for_tests(again), "bing")

        -- An item that has already passed a provider does not go back to it, even when the
        -- ranking would prefer it: fail_item advanced past it for a reason.
        local advanced = item_with(3)
        check("pick: an item never goes back to a provider it already passed",
            online.pick_provider_for_tests(advanced), "google_gtx")

        -- Nothing usable at all is what the whole-tier wait is for; the pick reports it.
        for _, name in ipairs({ "bing", "google_clients5", "google_gtx", "mymemory" }) do
            disabled[name] = "unreachable"
        end
        check("pick: with every provider disabled there is nothing to pick",
            online.pick_provider_for_tests(item_with()), nil)
        -- And the wait re-arms them and puts the item back at the top of the list, so the re-armed
        -- providers are reachable for it again. The wait budget is shared state, so a success is
        -- reported first - the same thing that resets it after an outage.
        local rearmed = item_with(4)
        online.note_provider_success_for_tests("bing")
        online.retry_whole_tier_for_tests(probe_mod, rearmed, "every provider was unreachable")
        check("tier retry: re-arms the providers and resets the item's position",
            disabled["bing"] == nil and rearmed.provider_index == 1, true)
        check("tier retry: so the pick works again", online.pick_provider_for_tests(rearmed), "bing")

        -- Put the provider health back the way it was found.
        for name in pairs(failures) do
            failures[name] = nil
        end
        for name, count in pairs(saved) do
            failures[name] = count
        end
        for name in pairs(disabled) do
            disabled[name] = nil
        end
        for name, why in pairs(saved_disabled) do
            disabled[name] = why
        end

        for name in pairs(failures) do
            failures[name] = nil
        end
        for name, count in pairs(saved) do
            failures[name] = count
        end

        online.init(probe_util, nil, probe_glossary, probe_engines, nil, cu)
    end

    -- -----------------------------------------------------------------------
    -- A failed *batch* (this crashed inside update() in the game)
    -- -----------------------------------------------------------------------
    -- The planner pops several short labels into one request, so that inflight has `items` and
    -- no `item`. When the provider then timed out, the failure path - written for a single item -
    -- read item.provider_index and threw "attempt to index local 'item' (a nil value)" from
    -- inside M.update(). The items had already been popped, so each timeout silently ate the
    -- batch, and the log showed exactly two lines: the update error, then the provider being
    -- skipped. Both halves are pinned here.
    do
        local function make_item(key)
            return {
                mod_id = "some_mod", key = key, en = key,
                providers = { "google_clients5", "google_gtx", "bing" },
                provider_index = 1,
            }
        end

        local first, second = make_item("first_key"), make_item("second_key")
        local before = online.status().left
        local disabled, failures = online.provider_health()
        local failures_before = failures["google_clients5"] or 0
        local disabled_before = disabled["google_clients5"]

        local ok, err = pcall(online.fail_item_for_tests, probe_mod,
            { kind = "online_batch", provider = "google_clients5", items = { first, second } },
            "network error -13 (the operation timed out)", 0, true)

        check("a failed batch does not throw inside update", ok, true)
        if not ok then
            print("       error: " .. tostring(err))
        end
        check("both of its items go back to the queue",
            online.status().left - before, 2)
        check("and both advanced past the provider that failed",
            first.provider_index == 2 and second.provider_index == 2, true)
        -- One failed request, not one per string: counting it twice would disable the provider
        -- after a single timeout instead of after three.
        check("the provider is counted once for the whole batch",
            (failures["google_clients5"] or 0) - failures_before, 1)
        check("and it is not skipped yet",
            disabled["google_clients5"], disabled_before)

        -- The defensive half: a failure with nothing to attribute it to is said out loud, not
        -- thrown - an error here lands in the middle of update().
        local quiet, quiet_err = pcall(online.fail_item_for_tests, probe_mod,
            { kind = "online_batch", provider = "google_clients5" }, "no items at all", 0, true)
        check("a failure carrying no item at all is reported, not thrown", quiet, true)
        if not quiet then
            print("       error: " .. tostring(quiet_err))
        end
    end

    -- -----------------------------------------------------------------------
    -- A sample the glossary covers entirely masks down to a bare placeholder
    --
    -- That is what the game log recorded: a 69-byte reply whose entire translation was "⟦0⟧",
    -- which the player reported as mojibake (the chat font has no glyph for the placeholder).
    -- A real run answers such a string from the token table instead of sending it
    -- (is_fully_protected), so a test that sends it proves nothing about the endpoint.
    -- -----------------------------------------------------------------------
    status = 200
    local PLACEHOLDER = "\226\159\166" .. "0" .. "\226\159\167"      -- ⟦0⟧
    local mask_calls, unmask_calls = {}, {}
    local term_glossary = {
        mask = function(text)
            mask_calls[#mask_calls + 1] = text
            return PLACEHOLDER, { { term = "裝彈速度" } }
        end,
        unmask = function(text, tokens)
            unmask_calls[#unmask_calls + 1] = text
            return (text:gsub(PLACEHOLDER, "裝彈速度")), 0
        end,
    }
    local term_popups = {}
    online.init({ popup = function(_, key, ...) term_popups[#term_popups + 1] = { key, ... } end,
                  info = function() end, warn = function() end, log = function() end },
                nil, term_glossary, probe_engines, nil, cu)

    posted, ready = nil, false
    online.probe(probe_mod, "zh-cn")
    check("probe: a fully masked sample is replaced by the plain one",
        mask_calls[1] == "Reload Speed" and posted ~= nil
            and posted.body:find("text=Reload", 1, true) ~= nil
            and posted.body:find("%E2%9F%A6", 1, true) == nil, true)
    reply_text = "重装速度"
    online.update(probe_mod, 0.016)
    check("probe: and its answer is shown as it came back",
        term_popups[1] and term_popups[1][3], "重装速度")

    -- A partly masked sample keeps its placeholders, and the reply is unmasked before the
    -- player sees it (otherwise the chat line is placeholders, which is the "garbled" report).
    term_glossary.mask = function(text)
        return PLACEHOLDER .. " Speed", { { term = "裝彈速度" } }
    end
    posted, ready = nil, false
    online.probe(probe_mod, "zh-cn")
    check("probe: a partly masked sample keeps its placeholder in the request",
        posted ~= nil and posted.body:find("Speed", 1, true) ~= nil
            and posted.body:find("%E2%9F%A6", 1, true) ~= nil, true)
    reply_text = PLACEHOLDER .. " 速度"
    online.update(probe_mod, 0.016)
    check("probe: and the placeholder in the reply is put back",
        term_popups[2] and term_popups[2][3], "裝彈速度 速度")

    online.set_core_for_tests(nil)
end

do
    local main = io.open(here .. "/../scripts/mods/auto_translate/auto_translate.lua", "rb")
    local source = main and main:read("*a") or ""
    if main then
        main:close()
    end

    local wanted, seen = {}, {}
    -- Only call sites: "online.lua" appears in paths and comments, "online.start(" does not.
    for name in source:gmatch("online%.([A-Za-z_][A-Za-z0-9_]*)%s*%(") do
        if not seen[name] then
            seen[name] = true
            wanted[#wanted + 1] = name
        end
    end
    table.sort(wanted)

    for _, name in ipairs(wanted) do
        check("online." .. name .. " exists", type(online[name]), "function")
    end
    check("the check found the call sites", #wanted > 5, true)
end

-- The refusal budget belongs to every engine now. The offline model always had it; the API and the
-- keyless endpoints used to count a refusal and move on, so a string the guards refuse was asked for
-- again on every launch (measured: two BetterBots strings, refused by DeepL on every run). One
-- budget, and the park keeps the source text as a marker in the file (store.note_refusal).
do
    local calls, counts = {}, {}
    local stub_store = {
        load = function() return { enabled = true, entries = {} } end,
        open = function() return { enabled = true, entries = {} } end,
        forget = function() end,
        note_refusal = function(_, key, en, hash, engine)
            calls[#calls + 1] = { key = key, engine = engine }
            counts[key] = (counts[key] or 0) + 1
            return counts[key]
        end,
    }
    local lines = {}
    online.init({ info = function(_, fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end,
                  warn = function() end, log = function() end, popup = function() end },
                stub_store, fake_glossary, { api_provider = function() return "deepl" end,
                                             resolve = function() return "online_api" end }, nil, nil)
    online.state.engine = "online_api"
    online.state.parked = 0
    online.state.refused = 0

    check("refusals: one budget, shared by every engine", online.max_refusals, 3)
    check("refusals: two tries still retry", online.retry_after_refusal_for_tests(2), true)
    check("refusals: the third parks", online.retry_after_refusal_for_tests(3), false)

    local item = { mod_id = "m", key = "k", en = "Health stations and med-crates", hash = "h30" }
    check("refusals: the first one puts the item back",
        online.budget_refusal_for_tests({}, item, "the translation dropped most of the text"), true)
    check("refusals: so does the second",
        online.budget_refusal_for_tests({}, item, "the translation dropped most of the text"), true)
    check("refusals: the third parks it",
        online.budget_refusal_for_tests({}, item, "the translation dropped most of the text"), false)
    check("refusals: every try was recorded against the engine in use",
        #calls == 3 and calls[1].engine == "online_api" and calls[3].key == "k", true)
    check("refusals: the run counts one parked key", online.state.parked, 1)
    local said_parked = false
    for _, line in ipairs(lines) do
        if line:find("source text is stored and marked", 1, true) then
            said_parked = true
        end
    end
    check("refusals: and the park says the source text is kept and marked", said_parked, true)

    -- The HUD line used to show the English reason verbatim (that is written for the log: it carries
    -- the numbers, and a service's sentence cannot be translated by us). What the player sees is now
    -- a localization key, so it reads in their own language.
    check("reason: a too-short refusal maps to its key",
        online.reason_key("the translation dropped most of the text (17 of 97 characters, target zh-cn)"),
        "hud_reason_too_short")
    check("reason: placeholders (any of the three wordings)",
        online.reason_key("format placeholder '%d' is missing or changed"), "hud_reason_placeholders")
    check("reason: and the stray-percent one",
        online.reason_key("translation has 2 stray '%' the source does not have"), "hud_reason_placeholders")
    check("reason: placeholders that differ", online.reason_key("format placeholders differ (source 2, translation 1)"),
        "hud_reason_placeholders")
    check("reason: the glossary guard", online.reason_key("3 glossary term(s) were dropped by the service"),
        "hud_reason_glossary")
    check("reason: a batch left unchanged", online.reason_key("the batch left it unchanged"), "hud_reason_unchanged")
    check("reason: the offline model", online.reason_key("offline model: the core refused the text"),
        "hud_reason_model")
    check("reason: an empty answer", online.reason_key("empty translation"), "hud_reason_empty")
    check("reason: a missing key", online.reason_key("no API key"), "hud_reason_no_key")
    check("reason: no provider left", online.reason_key("no usable provider left"), "hud_reason_no_provider")
    -- A service's own sentence, or a WinHTTP error, has no translation here: it becomes the generic
    -- line and the exact text stays in the log.
    check("reason: a service sentence falls back to the generic line",
        online.reason_key("Bad request. Reason: Value for 'source_lang' not supported."), "hud_error_generic")
    check("reason: and so does a network error", online.reason_key("12029 cannot connect"), "hud_error_generic")
    check("reason: nothing to say stays nothing", online.reason_key(nil), nil)
    check("reason: an exhausted quota", online.reason_key("the service's character quota is used up"),
        "hud_reason_quota")

    -- The rate-limit path (0.2.7): a 429 waits the slider's seconds and slows the request pace
    -- instead of sleeping five minutes, and the pace comes back after a run of answers.
    local rl = online.rate_limit_for_tests
    rl.reset()
    check("rate limit: the slider decides the wait", rl.pause({ get = function() return 7 end }), 7)
    check("rate limit: a hand-edited 0 is clamped up", rl.pause({ get = function() return 0 end }), 1)
    check("rate limit: an absurd value is clamped down", rl.pause({ get = function() return 99999 end }),
        rl.defaults.max_pause)
    check("rate limit: a missing setting uses the default", rl.pause({}), rl.defaults.pause)
    check("rate limit: a raising getter does not raise", rl.pause({ get = function() error("boom") end }),
        rl.defaults.pause)
    check("rate limit: the first 429 does not take the long cooldown", rl.note(), false)
    check("rate limit: and doubles the API interval", online.min_interval_for_tests("online_api"), 0.5)
    check("rate limit: the free tier backs off with it", online.min_interval_for_tests("online_free"), 2.0)
    local _, _, streak
    rl.note()
    check("rate limit: a second 429 doubles it again", online.min_interval_for_tests("online_api"), 1.0)
    check("rate limit: the third one asks for the long cooldown", rl.note(), true)
    check("rate limit: the interval is capped", online.min_interval_for_tests("online_api"), 2.0)
    rl.ok()
    _, _, streak = rl.state()
    check("rate limit: an answer clears the streak", streak, 0)
    check("rate limit: one answer does not restore the pace", online.min_interval_for_tests("online_api"), 2.0)
    for _ = 1, rl.defaults.decay_after - 1 do rl.ok() end
    check("rate limit: a run of answers halves it", online.min_interval_for_tests("online_api"), 1.0)
    for _ = 1, rl.defaults.decay_after do rl.ok() end
    check("rate limit: and the next run halves it again", online.min_interval_for_tests("online_api"), 0.5)
    for _ = 1, rl.defaults.decay_after * 4 do rl.ok() end
    check("rate limit: never below the engine's own interval", online.min_interval_for_tests("online_api"), 0.25)
    rl.reset()
end

-- ---------------------------------------------------------------------------
-- Engine preference order (2026-10-08): the offline model is the last tier, not the second.
--
-- The order used to be key -> offline model -> free endpoints, on the reasoning that the model needs no
-- network. A measured run says its answers are far worse (105 of 165 refused, 39 more with invented
-- numbering), so quality decides: key -> free endpoints -> model. The model is still chosen when every
-- free provider has been dropped for the session, which is the case it exists for.
local engines_path = here .. "/../scripts/mods/auto_translate/modules/engines.lua"
local engines_ok, engines = pcall(function() return assert(loadfile(engines_path))() end)
if not engines_ok then
    check("engines.lua loads", tostring(engines), "ok")
else
    -- engines.model_available() reads util.MOD_DIR and util.file_exists, so it needs the same kind of
    -- stub the module gets in the game. The dir does not exist here, which is what makes the model
    -- unavailable - exactly the machine these assertions describe.
    engines.init({
        MOD_DIR = here .. "/../nonexistent-mod-dir",
        file_exists = function() return false end,
        info = function() end,
        warn = function() end,
        log = function() end,
    }, nil)

    local function settings(values)
        return { get = function(_, key) return values[key] end }
    end

    local with_key = settings({ engine = "auto", online_api_key = "abc" })
    check("order: a key wins", engines.resolve(with_key, "zh-cn"), "online_api")

    engines.provider_usable = nil
    local freeable = engines.free_tier_usable("zh-cn")
    check("order: the free tier counts as usable by default", freeable, true)
    if freeable then
        check("order: no key and no model resolves to the free tier",
            engines.resolve(settings({ engine = "auto" }), "zh-cn"), "online_free")
    end

    -- Every free provider dropped for the session: the tier stops counting. With no model on this
    -- machine that leaves nil - the point is that it is not the free tier any more.
    engines.provider_usable = function() return false end
    check("order: a tier with every provider dropped is not usable",
        engines.free_tier_usable("zh-cn"), false)
    check("order: it no longer resolves to the free tier",
        engines.resolve(settings({ engine = "auto" }), "zh-cn") == "online_free", false)
    engines.provider_usable = nil

    check("order: an explicit choice is left alone",
        engines.resolve(settings({ engine = "local_base" }), "zh-cn"), "local_base")

    -- online.lua is what tells engines.lua which providers are still alive: wire_engine_health() is
    -- what M.start() calls, and with nothing dropped yet every provider answers usable.
    if type(online.wire_engine_health) == "function" then
        online.wire_engine_health(engines)
        check("the health hook installs", type(engines.provider_usable), "function")
        check("and an untouched provider is usable", engines.provider_usable("mymemory"), true)
    else
        check("online.wire_engine_health exists", type(online.wire_engine_health), "function")
    end
end

-- ---------------------------------------------------------------------------
-- Switching engine tier or API service: the verdict about the old one must not carry over.
--
-- Reported by the user after they switched API <-> free and the text followed correctly. The three
-- things that live *outside* the translation files are the ones that would not: the reuse map, the
-- failure breaker, and the rate-limit cooldown plus the pace it taught. Each of them was a report:
--   * the map answered for keys the new service never saw (old wording, old src);
--   * the breaker stopped the whole engine after three failures of the *previous* service, so the new
--     provider was never asked at all;
--   * a 300 s cooldown / doubled interval inherited from a provider the player had just left.
do
    local out = {}
    local function log(fmt, ...) out[#out + 1] = string.format(fmt, ...) end
    local reset_calls = 0
    local eng = { reset = function(mod) reset_calls = reset_calls + 1 end }
    local st = { path_for = function(id, lang) return id .. "." .. lang end,
                 open = function() return nil end, forget = function() end }
    online.init({ info = log, log = log, warn = log, popup = function() end }, st, nil, eng, nil, nil)
    online.state.lang = "zh-cn"

    -- an answer the reuse map is holding: written by "baidu", for a key the new service must see
    online.shared_text_for_tests.remember("SomeMod", "zh-cn", "Reload Speed", "装填速度", "baidu")
    check("switch: the reuse map holds the old answer",
        online.shared_text_for_tests.get("SomeMod", "zh-cn", "Reload Speed").src, "baidu")

    -- a rate limit taught the queue to wait and to slow down
    online.rate_limit_for_tests.note()
    online.rate_limit_for_tests.note()
    local backoff_before = online.min_interval_for_tests("online_api", "baidu")
    online.rate_limit_for_tests.set_cooldown(1e9)          -- the 300 s quota cooldown
    check("switch: a cooldown is running", online.status().cooldown > 0, true)

    online.reconfigure(nil)

    check("switch: the old answer is gone",
        online.shared_text_for_tests.get("SomeMod", "zh-cn", "Reload Speed"), nil)
    check("switch: the breaker was reset", reset_calls, 1)
    check("switch: the cooldown is gone", online.status().cooldown, 0)
    check("switch: and the pace came back", online.min_interval_for_tests("online_api", "baidu") < backoff_before, true)
    check("switch: the cooldown clock is cleared", online.rate_limit_for_tests.cooldown_until(), 0)

    -- Without reconfigure the same state is still there, so the checks above are measuring it.
    online.shared_text_for_tests.remember("SomeMod", "zh-cn", "Reload Speed", "装填速度", "deepl")
    online.rate_limit_for_tests.set_cooldown(1e9)
    check("switch: (control) the map keeps it when nothing resets",
        online.shared_text_for_tests.get("SomeMod", "zh-cn", "Reload Speed").src, "deepl")
    check("switch: (control) and so does the cooldown", online.status().cooldown > 0, true)
    online.rate_limit_for_tests.set_cooldown(0)

    -- The per-session provider verdicts go with the old configuration too. Before this a provider
    -- dropped at startup stayed dropped for the whole session - even after the proxy was fixed.
    local disabled, failures = online.provider_health()
    disabled.bing = "unreachable"
    failures.bing = 2
    online.reconfigure(nil)
    check("switch: a dropped provider is asked again after reconfigure", disabled.bing, nil)
    check("switch: its failure count is gone too", failures.bing, nil)
    check("switch: and the engine reset ran again", reset_calls, 2)

    -- "Refresh network connection": clears the verdicts and resets the breaker/cooldown/pace, and
    -- reports how many verdicts it cleared (the button logs that number).
    disabled.deepl = "unreachable"
    failures.deepl = 3
    local cleared = online.refresh_network(nil)
    check("network refresh: cleared the session verdicts", cleared, 2)
    check("network refresh: the provider is asked again", disabled.deepl, nil)
    check("network refresh: the failure count is gone", failures.deepl, nil)
    check("network refresh: the engine breaker was reset", reset_calls, 3)

    -- The notice wording follows the configuration: online_api is a configured service, and a saved
    -- API key counts as configured whichever engine is picked; without either it is the free tier.
    local function notice_mod(settings)
        return { get = function(_, id) return settings[id] end }
    end
    check("notice pick: API engine", online.service_is_keyed(notice_mod({}), "online_api"), true)
    check("notice pick: free engine with a key saved still uses the configured-service wording",
        online.service_is_keyed(notice_mod({ online_api_key = "k" }), "online_free"), true)
    check("notice pick: free engine without a key",
        online.service_is_keyed(notice_mod({}), "online_free"), false)
    check("notice pick: auto with a key",
        online.service_is_keyed(notice_mod({ online_api_key = "k" }), "auto"), true)
    check("notice pick: auto without a key",
        online.service_is_keyed(notice_mod({}), "auto"), false)
end

-- ---------------------------------------------------------------------------
-- What is not worth a to-do line in the translation file.
--
-- A player opened a file and found it full of strings nobody will ever translate: shortcut labels,
-- symbols, colour swatch names, and mods that build their text with the game's Localize() (their `en`
-- field is then already Chinese). The scan asks this predicate before writing a line.
do
    local function reason(text, lang, colours) return online.todo_skip_reason(text, lang, colours) end
    check("skip: a shortcut label", reason("[F10]", "zh-cn"), "untranslatable")
    check("skip: a symbol", reason("+", "zh-cn"), "untranslatable")
    check("skip: text already in the target language", reason("法务官", "zh-cn"), "untranslatable")
    -- ...and the same text for a target that is *not* CJK: the source is not English, whatever the
    -- target, so a service asked for "English to Russian" would be fed Chinese.
    check("skip: a CJK source for a non-CJK target", reason("法务官", "ru"), "untranslatable")
    check("skip: ...and a mixed one", reason("法务官 (Adamant)", "ru"), "untranslatable")
    -- No target keeps it: a CJK source is the game's own language (a mod's Localize()), not a source
    -- string - there is no mod whose `en` really is Chinese, so "Chinese into Japanese" cannot happen
    -- legitimately.
    check("skip: ...and for Japanese too", reason("法务官 (Adamant)", "ja"), "untranslatable")
    check("skip: a Cyrillic source is left translatable (a Russian mod's own text)",
        reason("Перевести (Translate)", "zh-cn"), nil)
    -- The real shape: a colour name wrapped in the game's own colour tag (NumericUI / true_level).
    local swatch = "{#color(240,248,255)}Alice Blue{#reset()}"
    check("skip: a colour swatch", reason(swatch, "zh-cn"), "colour")
    check("skip: ...unless colour names were asked for", reason(swatch, "zh-cn", true), nil)
    check("skip: a real label is kept", reason("Reload Speed", "zh-cn"), nil)
    check("skip: and so is a sentence", reason("Press %s to continue", "ja"), nil)
end

-- ---------------------------------------------------------------------------
-- A free provider's HTTP 403 is that endpoint refusing this client, not a bad API key.
--
-- Bing's keyless translator answered 403 to the Edge User-Agent this mod used to send
-- (measured 2026-12-24; Tolk #75 and Readest #9144 found the same rule, and fixing the UA
-- restores Bing). The old branch treated any 403 as "check your API key" and held the whole
-- free tier for 300 s, so a player with no key was told to check a key and the healthy
-- keyless providers behind Bing were never tried. The keyed services keep the old 403
-- handling.
-- ---------------------------------------------------------------------------
do
    local popups, logs = {}, {}
    local test_util = {
        popup = function(_, key) popups[#popups + 1] = key end,
        info = function() end,
        warn = function(_, fmt, ...) logs[#logs + 1] = string.format(fmt, ...) end,
        log = function(_, fmt, ...) logs[#logs + 1] = string.format(fmt, ...) end,
    }
    local test_mod = {
        get = function() return nil end,
        set = function() end,
        localize = function(_, key) return key end,
    }
    local test_engines = { reset = function() end }

    online.init(test_util, nil, fake_glossary, test_engines, nil, nil)
    online.reconfigure(test_mod)
    online.state.engine = "online_free"

    local item = {
        mod_id = "some_mod", key = "free_403", en = "free_403", hash = "h",
        providers = { "bing", "yandex" }, provider_index = 1,
    }
    local before = online.status().left
    online.fail_item_for_tests(test_mod,
        { kind = "online", provider = "bing", item = item }, "HTTP 403", 403, true)

    check("free 403: advances to the next provider", item.provider_index, 2)
    check("free 403: puts the item back for that provider", online.status().left - before, 1)
    check("free 403: does not hold the whole tier for 300 s", online.status().cooldown, 0)
    check("free 403: does not show the API-key notice", #popups, 0)

    -- Control: the same status on a keyed service still means the key (or its permissions)
    -- and keeps its five-minute pause plus the notice that explains it.
    online.state.engine = "online_api"
    local api_item = {
        mod_id = "some_mod", key = "api_403", en = "api_403", hash = "h",
        providers = { "deepl" }, provider_index = 1,
    }
    online.fail_item_for_tests(test_mod,
        { kind = "online", provider = "deepl", item = api_item }, "HTTP 403", 403, true)

    check("API 403: still holds the run", online.status().cooldown > 0, true)
    check("API 403: still shows the API-key notice", popups[#popups], "key_refused_notice")
    check("API 403: does not advance a provider", api_item.provider_index, 1)
end

print(string.format("%d failure(s) in total", failures))
os.exit(failures == 0 and 0 or 1)


-- ---------------------------------------------------------------------------
-- custom.lua: the presets
--
-- Each preset is the nine-field request shape of a service, verified against that service's own
-- documentation. What is checked here is that the shape survives the module: the fields arrive, the
-- placeholders are substituted (including in a header, where the first version left them literal), and
-- the JSON body stays valid with a quote in the text.
-- ---------------------------------------------------------------------------
check("presets: the three names are offered", #cu.PRESET_ORDER, 3)
check("presets: in the promised order", cu.PRESET_ORDER[2], "google_v2")

local google = cu.preset("google_v2")
check("presets: google keeps the key in the query", google.url:find("?key={key}", 1, true) ~= nil, true)
check("presets: google asks for plain text", google.body:find("format=text", 1, true) ~= nil, true)
check("presets: google reads the v2 wrapper", google.path, "data.translations.0.translatedText")

local azure_values = { custom_preset = "azure_v3", custom_key = "AZKEY", custom_region = "westeurope" }
local azure = cu.spec(fake_mod_with(azure_values))
local azure_values_built = cu.values(azure, 'He said "hi"', "en", "zh-cn")
check("presets: azure sends the api-version", azure.url:find("api-version=3.0", 1, true) ~= nil, true)
local azure_headers = cu.build_headers(azure, azure_values_built)
check("presets: azure sends the key header",
    azure_headers:find("Ocp-Apim-Subscription-Key: AZKEY", 1, true) ~= nil, true)
check("presets: and the region, substituted rather than literal",
    azure_headers:find("Ocp-Apim-Subscription-Region: westeurope", 1, true) ~= nil, true)
check("presets: azure reads the reply from an array", azure.path, "0.translations.0.text")
check("presets: and the JSON body escapes a quote",
    cu.build(azure, azure_values_built), [==[[{"Text":"He said \"hi\""}]]==])

-- sync_preset writes the selected preset into the fields the screen shows, so the two cannot disagree.
-- It is idempotent, and it does nothing when the player is on Custom.
do
    local saved = { custom_preset = "google_v2", custom_url = "https://api-free.deepl.com/v2/translate",
        custom_body = "text={text}&source_lang={source}&target_lang={target}" }
    local mod = {
        get = function(_, key) return saved[key] end,
        set = function(_, key, value) saved[key] = value end,
    }
    check("presets: syncing writes the fields", cu.sync_preset(mod) > 0, true)
    check("presets: ...and the url becomes the preset's", saved.custom_url,
        cu.preset("google_v2").url)
    check("presets: ...and it is idempotent", cu.sync_preset(mod), 0)
    saved.custom_preset = "custom"
    check("presets: on Custom it changes nothing", cu.sync_preset(mod), 0)

-- The watcher, which is what makes picking a preset fill the fields without the player doing anything else:
-- the first version only synced on a test or at run start, so a player who picked a preset and restarted
-- still saw the old service in the fields.
do
    local saved = {
        custom_preset = "azure_v3",
        custom_url = "https://api-free.deepl.com/v2/translate",
        custom_body = "text={text}&source_lang={source}&target_lang={target}",
    }
    local logged = {}
    local mod = {
        get = function(_, key) return saved[key] end,
        set = function(_, key, value) saved[key] = value end,
        info = function(_, fmt, ...) logged[#logged + 1] = string.format(fmt, ...) end,
        warning = function(_, fmt, ...) logged[#logged + 1] = string.format(fmt, ...) end,
    }
    check("presets: the watcher fills the fields", cu.watch_preset(mod) > 0, true)
    check("presets: ...with the selected preset's url", saved.custom_url, cu.preset("azure_v3").url)
    check("presets: ...and says so once", #logged > 0, true)
    check("presets: a frame with no change writes nothing", cu.watch_preset(mod), 0)
    saved.custom_preset = "google_v2"
    check("presets: switching preset fills them again", cu.watch_preset(mod) > 0, true)
    check("presets: ...with google's url now", saved.custom_url, cu.preset("google_v2").url)
end
end

-- A preset is a request shape, never a credential: with no key typed, the auth line is empty and
-- nothing is sent that the player did not enter.
local keyless = cu.spec(fake_mod_with({ custom_preset = "google_v2" }))
check("presets: no key means no key", keyless.key, "")

-- The shipped DeepL defaults and PRESETS.deepl have to say the same thing, or switching preset
-- silently changes what "Custom, untouched" does. The data file is checked as text, whitespace
-- flattened, so a reflow does not break it.
local data_path = here .. "/../scripts/mods/auto_translate/auto_translate_data.lua"
local data_text = (io.open(data_path, "rb"):read("*a")):gsub("%s+", " ")
local deepl = cu.preset("deepl")
for _, field in ipairs({ "url", "body", "path" }) do
    local value = (deepl[field]:gsub("%s+", " "))
    check("presets: the shipped default matches the preset (" .. field .. ")",
        data_text:find(value, 1, true) ~= nil, true)
end
