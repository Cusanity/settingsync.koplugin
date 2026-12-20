-- python tests/run.py [plugin-directory] provides a fresh scratch directory.
-- Requires a sibling KOReader checkout for the host dump and LuaSettings modules.
local scratch, plugin = ...
assert(scratch and plugin, "Use python tests/run.py [plugin-directory]")
package.path = plugin .. "/?.lua;../koreader/frontend/?.lua"
package.loaded["ffi/util"] = { orderedPairs = pairs }
local Diff = require("settingsync_diff")

local passed, failed = 0, 0
local function test(name, run)
    local ok, err = xpcall(run, debug.traceback)
    if ok then
        print("PASS", name)
        passed = passed + 1
    else
        print("FAIL", name, err)
        failed = failed + 1
    end
end

-- Compare whole snapshots so extra keys fail as well as missing ones.
local function same(actual, expected, path)
    path = path or "result"
    if type(expected) ~= "table" or type(actual) ~= "table" then
        assert(actual == expected, path .. " expected " .. tostring(expected) .. ", got " .. tostring(actual))
        return
    end
    for key, value in pairs(expected) do
        same(actual[key], value, path .. "." .. tostring(key))
    end
    for key in pairs(actual) do
        assert(expected[key] ~= nil, path .. " has unexpected key " .. tostring(key))
    end
end

test("diff sorts, omits unchanged values on review and keeps originals", function()
    local entries = Diff.compare({ d = 3, c = { false }, a = false }, { b = false, c = { false }, d = 5 })
    same(entries, {
        { key = "a", status = Diff.ADDED, local_val = false },
        { key = "b", status = Diff.REMOVED, remote_val = false },
        { key = "c", status = Diff.UNCHANGED, local_val = { false }, remote_val = { false } },
        { key = "d", status = Diff.MODIFIED, local_val = 3, remote_val = 5 },
    })
    local changes = Diff.changesOnly(entries)
    assert(#changes == 3 and changes[1] == entries[1] and changes[2] == entries[2] and changes[3] == entries[4])
    same(Diff.prettyValue("漢字", 5), '"漢…')
end)

test("nested JSON shows changed leaves including false and transfers the original bytes", function()
    local first = '{"rules": [false, true, 2], "keep":1}'
    local second = ' { "rules":[true,false,2,false], "keep":1 }'
    local a, b, structured = Diff.displayValues(first, second)
    assert(structured)
    same(Diff.valueRows(a, b), {
        { path = "rules[1]", local_val = false, remote_val = true },
        { path = "rules[2]", local_val = true, remote_val = false },
        { path = "rules[4]", remote_val = false },
    })
    local entry = Diff.compare({ raw = first }, { raw = second })[1]
    same(Diff.applySelections({}, { { entry = entry, direction = "pull" } }), { raw = second })
    same(Diff.applySelections({}, { { entry = entry, direction = "push" } }), { raw = first })
end)

test("plugin dump with array and named keys is sortable", function()
    local entries = Diff.compare({ [10] = 1, [2] = 2, name = "preset" }, { [1] = true })
    same({ entries[1].key, entries[2].key, entries[3].key, entries[4].key }, { 1, 2, 10, "name" })
end)

local Host = assert(loadfile("tests/host.lua"))(scratch)
local function checkReader(host, expected)
    same(G_reader_settings.data, expected, "live")
    same(host:read("settings.reader.lua"), expected, "disk")
    G_reader_settings:flush()
    host:launch()
    same(G_reader_settings.data, expected, "reopened")
    host:checkCleanup()
end

test("first sync creates only on confirmed absence, next sync is unchanged", function()
    local h = Host.new({ screen = true }, { night_mode = false, device_id = "synthetic" })
    h.app:syncNow()
    same(h.gets, { "A/screen.lua" })
    same(h.puts, { "A/screen.lua" })
    same(h:cloud("A/screen.lua"), { night_mode = false })
    checkReader(h, { night_mode = false, device_id = "synthetic" })
    assert(h.app.settings:readSetting("last_sync"))
    h.app:syncNow()
    same(#h.puts, 1)
    h:checkCleanup()
end)

for _, status in ipairs({ "timeout", 503, "invalid dump" }) do
    test("no upload or sync timestamp after GET " .. status, function()
        local h = Host.new({ screen = true }, { night_mode = false }, { ["A/screen.lua"] = { fullscreen = true } })
        if status == "invalid dump" then h.backups["A/screen.lua"] = "return {"
        else h.get_error["A/screen.lua"] = status end
        local original = h.backups["A/screen.lua"]
        h.app:syncNow()
        same(h.puts, {})
        same(h.backups["A/screen.lua"], original)
        same(h.app.settings:readSetting("last_sync"), nil)
        checkReader(h, { night_mode = false })
    end)
end

test("partially failed sync reports successful keys only, retry converges", function()
    local h = Host.new({ screen = true, language = true },
        { night_mode = false, language = "en" }, { ["A/screen.lua"] = { fullscreen = true } })
    h.put_error["A/screen.lua"] = 507
    h.app:syncNow()
    same(h:cloud("A/screen.lua"), { fullscreen = true })
    same(h:cloud("A/language.lua"), { language = "en" })
    assert(h.dialog.text:find("1 uploaded, 1 downloaded") and h.dialog.text:find("1 group failed"))
    checkReader(h, { night_mode = false, fullscreen = true, language = "en" })
    same(h.app.settings:readSetting("last_sync"), nil)
    h.put_error["A/screen.lua"] = nil
    h.app:syncNow()
    same(h:cloud("A/screen.lua"), { fullscreen = true, night_mode = false })
    same(h.puts, { "A/screen.lua", "A/language.lua", "A/screen.lua" })
    assert(h.app.settings:readSetting("last_sync"))
end)

test("a failed local write does not leak into a later category sharing the same file", function()
    local h = Host.new({ screen = true, language = true }, { untouched = 7 },
        { ["A/screen.lua"] = { night_mode = true }, ["A/language.lua"] = { language = "en" } })
    local util = require("util")
    util.fail_write = function(path, bytes)
        if path:find("settings.reader.lua", 1, true) and bytes:find("night_mode", 1, true) then
            util.fail_write = nil
            return true
        end
    end
    h.app:syncNow()
    checkReader(h, { untouched = 7, language = "en" })
    same(h.app.settings:readSetting("last_sync"), nil)
    h.app:syncNow()
    checkReader(h, { untouched = 7, language = "en", night_mode = true })
end)

local function conflicts()
    local h = Host.new({ screen = true },
        { night_mode = false, fullscreen = false, screen_dpi = 200 },
        { ["A/screen.lua"] = { color_rendering = true, fullscreen = true, screen_dpi = 300 } })
    h.app:syncNow()
    return h
end

test("one and multiple conflicts use matching titles and review counts", function()
    local single = Host.new({ language = true }, { duration_format = "modern" },
        { ["A/language.lua"] = { duration_format = "classic" } })
    single.app:syncNow()
    assert(single.dialog.title:find("^1 setting differs "))
    single:press("Choose for each…")
    same(single.dialog.source_label, "Language (1 change)")
    single.dialog:onClose()
    assert(single.dialog.text:find("1 group still needs review"))

    local multiple = conflicts()
    assert(multiple.dialog.title:find("^2 settings differ "))
    multiple:press("Choose for each…")
    assert(multiple.dialog.source_label:find("(2 changes)", 1, true))
    multiple.dialog:onSkip()
    assert(multiple.dialog.text:find("1 group has skipped changes"))
end)

test("device listings and gestures distinguish one from many", function()
    local h = Host.new({})
    local devices = require("settingsync_devices")
    local listUploads = devices.listUploads
    devices.listUploads = function(server, name)
        return name == "A" and { "screen.lua" } or { "screen.lua", "language.lua" }, true
    end
    h.app:showCloudDevices()
    devices.listUploads = listUploads
    same(h.dialog.kv_pairs[1][2], "1 group")
    same(h.dialog.kv_pairs[2][2], "2 groups")
    local format = h.categories.GESTURES.value_formatters
    same(format.gesture_fm({ tap = true }), "1 gesture defined")
    same(format.gesture_reader({}), "0 gestures defined")
    same(format.custom_multiswipes({ "left" }), "1 custom multiswipe")
    same(format.custom_multiswipes({ "left", "right" }), "2 custom multiswipes")
end)

test("mixed review keeps both automatic and reviewed changes through restart and repeat sync", function()
    local h = conflicts()
    h:press("Choose for each…")
    local viewer = h.dialog
    same(#viewer.changes, 2)
    same(viewer.changes[1].key, "fullscreen")
    same(viewer.changes[2].key, "screen_dpi")
    viewer:cycleSelection(1)
    viewer:cycleSelection(2)
    viewer:cycleSelection(2)
    viewer:onApply()
    local expected = { night_mode = false, color_rendering = true, fullscreen = false, screen_dpi = 300 }
    same(h:cloud("A/screen.lua"), expected)
    checkReader(h, expected)
    assert(h.app.settings:readSetting("last_sync"))
    h.puts = {}
    h.app:syncNow()
    same(h.puts, {})
    assert(h.dialog.text:find("up to date"))
end)

for _, choice in ipairs({ "Keep this device", "Keep cloud" }) do
    test(choice .. " also merges one-sided changes", function()
        local h = conflicts()
        h:press(choice)
        local cloud = choice == "Keep cloud"
        local expected = { night_mode = false, color_rendering = true,
            fullscreen = cloud, screen_dpi = cloud and 300 or 200 }
        same(h:cloud("A/screen.lua"), expected)
        checkReader(h, expected)
        assert(h.app.settings:readSetting("last_sync"))
    end)
end

for _, choice in ipairs({ "Skip them", "skip group", "close swipe" }) do
    test(choice .. " preserves committed automatic changes without marking review complete", function()
        local h = conflicts()
        if choice == "Skip them" then h:press(choice)
        else
            h:press("Choose for each…")
            same(h.app.settings:readSetting("last_sync"), nil)
            if choice == "skip group" then h.dialog:onSkip()
            else h.dialog:onSwipe(nil, { direction = "south" }) end
        end
        same(h:cloud("A/screen.lua"), { night_mode = false, color_rendering = true, fullscreen = true, screen_dpi = 300 })
        checkReader(h, { night_mode = false, color_rendering = true, fullscreen = false, screen_dpi = 200 })
        same(h.app.settings:readSetting("last_sync"), nil)
    end)
end

test("Cancel from the conflict dialog leaves both sides untouched", function()
    local h = conflicts()
    h:press("Cancel")
    same(h.puts, {})
    checkReader(h, { night_mode = false, fullscreen = false, screen_dpi = 200 })
    same(h.app.settings:readSetting("last_sync"), nil)
end)

test("row direction cycle, bulk choices, clear and scroll offset survive redraw", function()
    local h = Host.new({ screen = true }, { night_mode = false }, { ["A/screen.lua"] = { fullscreen = true } })
    h.app:diffAndSync()
    local viewer = h.dialog
    viewer.scrollable._scroll_offset_y = 120
    for i, first in ipairs({ "pull", "push" }) do
        viewer:cycleSelection(i)
        same(viewer.selections[i], first)
        viewer:cycleSelection(i)
        same(viewer.selections[i], first == "pull" and "push" or "pull")
        viewer:cycleSelection(i)
        same(viewer.selections, {})
    end
    viewer:selectAll("push")
    same(viewer.selections, { "push", "push" })
    viewer:selectAll("pull")
    same(viewer.selections, { "pull", "pull" })
    viewer:clearSelections()
    same(viewer.selections, {})
    same(viewer.scrollable._scroll_offset_y, 120)
    assert(viewer.cropping_widget == viewer.scrollable)
    viewer:onClose()
    same(h.puts, {})
    checkReader(h, { night_mode = false })
end)

test("restore pulls from B, pushes only selected settings into A and preserves both backups", function()
    local b = { night_mode = true, fullscreen = true, screen_dpi = 300 }
    local h = Host.new({ screen = true }, { night_mode = false, fullscreen = false, screen_dpi = 200 },
        { ["B/screen.lua"] = b, ["A/screen.lua"] = { color_rendering = false, screen_dpi = 240 } })
    h.app:syncCategory(h.categories.SCREEN)
    h:press("B")
    local viewer = h.dialog
    same(viewer.changes[1].key, "fullscreen")
    same(viewer.changes[2].key, "night_mode")
    viewer:cycleSelection(1)
    viewer:cycleSelection(2)
    viewer:cycleSelection(2)
    viewer:onApply()
    same(h.puts, { "A/screen.lua" })
    same(h:cloud("A/screen.lua"), { fullscreen = false, color_rendering = false, screen_dpi = 240 })
    same(h:cloud("B/screen.lua"), b)
    checkReader(h, { night_mode = true, fullscreen = false, screen_dpi = 200 })
end)

test("two isolated data folders sharing a profile exchange changes through review", function()
    local a = Host.new({ screen = true }, { night_mode = true, device_id = "a" })
    a.app:syncNow()
    local b = Host.new({ screen = true }, { device_id = "b" })
    b.backups = a.backups
    b.app:diffAndSync()
    b.dialog:cycleSelection(1)
    b.dialog:onApply()
    checkReader(b, { night_mode = true, device_id = "b" })
    G_reader_settings:saveSetting("night_mode", false)
    b.app:diffAndSync()
    b.dialog:selectAll("push")
    b.dialog:onApply()
    checkReader(b, { night_mode = false, device_id = "b" })
    a:launch()
    a.app:diffAndSync()
    a.dialog:selectAll("pull")
    a.dialog:onApply()
    checkReader(a, { night_mode = false, device_id = "a" })
    same(a:cloud("A/screen.lua"), { night_mode = false })
    a.app:syncNow()
    assert(a.dialog.text:find("up to date"))
end)

test("lazy Tools menu, disabled status and cloud gates reflect configuration", function()
    local h = Host.new({ screen = true })
    for _, family in ipairs({ "filemanager", "reader" }) do
        same(require("ui/elements/" .. family .. "_menu_order").tools[1], "settingsync")
    end
    local items = {}
    h.app:addToMainMenu(items)
    local menu = items.settingsync.sub_item_table_func()
    same(menu[1].text, "Sync now")
    assert(menu[1].enabled_func() and not menu[2].enabled_func())
    same(menu[2].text_func(), "Not synced yet")
    menu[1].callback()
    assert(menu[2].text_func():find("Last synced"))
    h.app.settings:delSetting("sync_server")
    assert(not menu[1].enabled_func())
    same(menu[2].text_func(), "Not set up yet")
    for _, item in ipairs(menu[#menu].sub_item_table_func()) do assert(not item.enabled_func()) end
end)

test("reader keys have one owner and excluded paths stay on the device", function()
    local h = Host.new({})
    local c = h.categories
    local keys = {
        future_feature = "reader_other", future_api_key = "reader_secrets",
        xray_sync_server = "xray", screensaver_new = "screen", screensaver_image = false,
        device_id = false, lastfile = false, ko_version = false, source_path = false,
        ["/book"] = false, ["D:/books"] = false,
    }
    for key, owner in pairs(keys) do
        local found = {}
        for _, cat in ipairs(c.all()) do
            if cat.local_path == c.SCREEN.local_path and c.owns(cat, key) then
                table.insert(found, cat.id)
            end
        end
        same(found, owner and { owner } or {}, key)
    end
    same(c.extract({ Home_paths = true, lastfloor = true }, c.WIFI_NETWORKS), { Home_paths = true, lastfloor = true })
    same(c.extract({ upload_dir = "local", cs_servers = { "demo" } }, c.CLOUD_STORAGE), { cs_servers = { "demo" } })
end)

test("discovery respects suffixes, handwritten exclusions and scope after restart", function()
    local h = Host.new({ screen = true })
    h.app:buildWhatToSyncMenu()[1].callback() -- Deselect all
    assert(require("lfs").mkdir(h.dir .. "/settings/nested"))
    h:write("settings/nested/cache_policy.lua", { enabled = true })
    h:write("settings/bookinfo_cache.lua", { count = 2 })
    h:write("settings/gestures.lua", {})
    require("util").writeToFile("--[[source]]\nreturn {}", h.dir .. "/settings/manual.lua")
    h:launch()
    local discovered = h.categories.discoverPluginSettings()
    same(#discovered, 1)
    same(discovered[1].local_path, h.dir .. "/settings/nested/cache_policy.lua")
    same(h.app:getEnabledCategories(), {})
    h.app:syncNow()
    same(h.gets, {})
    same(h.app.settings:readSetting("last_sync"), nil)
    local menu = h.app:buildWhatToSyncMenu()
    menu[1].callback() -- Select all
    menu[2].callback() -- explicitly exclude Screen
    h:write("settings/new.lua", { enabled = true })
    h:launch()
    local enabled = {}
    for _, c in ipairs(h.app:getEnabledCategories()) do enabled[c.id] = true end
    assert(enabled.pluginsettings_new and not enabled.screen)
end)

test("force pull is confirmed, additive and ignores excluded keys from older cloud copies", function()
    local h = Host.new({ screen = true }, { night_mode = false, fullscreen = true, screensaver_image = "original" },
        { ["A/screen.lua"] = { night_mode = true, screensaver_image = "wrong", language = "wrong" } })
    h.app:quickSync("pull")
    same(h.gets, {})
    require("ui/uimanager"):close(h.dialog)
    same(h.gets, {})
    h.app:quickSync("pull")
    h.dialog.ok_callback()
    same(h.dialog.text, "Synced 1 settings group successfully.")
    checkReader(h, { night_mode = true, fullscreen = true, screensaver_image = "original" })
    h.app:quickSync("push")
    same(h.puts, {})
    h.dialog.ok_callback()
    same(h:cloud("A/screen.lua"), { night_mode = true, fullscreen = true })
    h:checkCleanup()
end)

test("two non-reader files persist on disk and request one restart", function()
    local h = Host.new({ gestures = true, defaults_custom = true }, {}, {
        ["A/gestures.lua"] = { gesture_reader = { swipe = "next" } },
        ["A/defaults.custom.lua"] = { TEST_FLAG = false },
    })
    h.app:syncNow()
    same(h.restarts, 1)
    for _ = 1, 2 do
        h:launch()
        same(h:read("settings/gestures.lua"), { gesture_reader = { swipe = "next" } })
        same(h:read("defaults.custom.lua"), { TEST_FLAG = false })
    end
    h:checkCleanup()
end)

test("LAN-only WebDAV works without Internet connectivity", function()
    local h = Host.new({ screen = true }, { night_mode = false })
    local network = require("ui/network/manager")
    local online = network.runWhenOnline
    network.runWhenOnline = function() end
    h.app:syncNow()
    network.runWhenOnline = online
    same(h:cloud("A/screen.lua"), { night_mode = false })
end)

test("account and profile changes reset status and reject unsupported choices", function()
    local h = Host.new({ screen = true })
    h.app:syncNow()
    local devices = require("settingsync_devices")
    assert(not devices.setName(h.app.settings, "a/b"))
    assert(h.app.settings:readSetting("last_sync"))
    assert(devices.setName(h.app.settings, "Shared + Kobo"))
    same(h.app:statusText(), "Not synced yet")
    h.app:syncNow()
    local selected
    h.app.ui.cloudstorage = {
        onShowCloudStorageList = function(self, callback) selected = callback end,
    }
    h.app:openCloudPicker()
    selected({ type = "dropbox" })
    assert(h.app.settings:readSetting("last_sync"))
    same(h.app.settings:readSetting("sync_server").type, "webdav")
    selected({ type = "webdav", address = "https://example.invalid", url = "another", name = "Other" })
    same(h.app:statusText(), "Not synced yet")
end)

test("live reader table references retain pulls when the owner saves on close", function()
    local h = Host.new({ reader_other = true }, { style_tweaks = { old = true } },
        { ["A/reader_other.lua"] = { style_tweaks = { new = true } } })
    local active = G_reader_settings:readSetting("style_tweaks")
    h.app:syncNow()
    h:press("Keep cloud")
    G_reader_settings:saveSetting("style_tweaks", active)
    checkReader(h, { style_tweaks = { new = true } })
end)

test("ambiguous flattened plugin paths cannot share a backup", function()
    local h = Host.new({ pluginsettings_foo_bar = true })
    assert(require("lfs").mkdir(h.dir .. "/settings/foo"))
    h:write("settings/foo/bar.lua", { nested = true })
    h:write("settings/foo_bar.lua", { flat = true })
    h:launch()
    h.app:syncNow()
    assert(h.dialog.text:find("Sync incomplete"))
    same(h.puts, {})
    same(h.app.settings:readSetting("last_sync"), nil)
    h.app:quickSync("push")
    h.dialog.ok_callback()
    same(h.puts, {})
end)

test("a change during review cannot be overwritten by applying a stale selection", function()
    local h = Host.new({ screen = true }, { fullscreen = true }, { ["A/screen.lua"] = { fullscreen = false } })
    h.app:diffAndSync()
    local updated = { fullscreen = false, night_mode = true }
    h:seed("A/screen.lua", updated)
    h.dialog:cycleSelection(1)
    h.dialog:onApply()
    same(h:cloud("A/screen.lua"), updated)
    same(h.puts, {})
    assert(h.dialog.text:find("Sync incomplete"))
    h.app:syncNow()
    h:press("Keep this device")
    same(h:cloud("A/screen.lua"), { fullscreen = true, night_mode = true })
end)

test("a failed host flush never uploads a stale reader setting", function()
    local h = Host.new({ language = true }, { duration_format = "classic" })
    G_reader_settings:saveSetting("duration_format", "modern")
    require("util").fail_write = function(path) return path == h.dir .. "/settings.reader.lua" end
    h.app:syncNow()
    same(h.puts, {})
    same(h.app.settings:readSetting("last_sync"), nil)
    assert(h.dialog.text:find("Sync incomplete"))
end)

test("failed setup writes keep the active profile and scope through restart", function()
    local h = Host.new({ screen = true })
    require("util").fail_write = function(path) return path:find("settings/settingsync.lua", 1, true) end
    h.app:showDeviceSelector()
    h:press("B")
    same(h.app.settings:readSetting("device_name"), "A")
    h.app:buildWhatToSyncMenu()[1].callback()
    same(#h.app:getEnabledCategories(), 1)
    h:launch()
    same(h.app.settings:readSetting("device_name"), "A")
    same(#h.app:getEnabledCategories(), 1)
end)

print(string.format("%d passed, %d failed", passed, failed))
assert(failed == 0, "SettingSync regression failures")
