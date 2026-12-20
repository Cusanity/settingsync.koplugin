--[[--
SettingSync – Synchronize KOReader settings across devices via WebDAV.

Provides per-key diffing between local and cloud settings with selective
push/pull so users have full control over which settings are synced.
--]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local KeyValuePage = require("ui/widget/keyvaluepage")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local dump = require("dump")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("settingsync_gettext")

local Categories = require("settingsync_categories")
local Devices = require("settingsync_devices")
local Diff = require("settingsync_diff")
local DiffViewer = require("settingsync_ui")

-- Prioritize SettingSync in the Tools menu without a generic helper module name that can
-- collide with another plugin in Lua's global package.loaded cache.
table.insert(require("ui/elements/reader_menu_order").tools, 1, "settingsync")
table.insert(require("ui/elements/filemanager_menu_order").tools, 1, "settingsync")

local SETTINGS_DIR = DataStorage:getSettingsDir()
local DATA_DIR = DataStorage:getDataDir()
local PLUGIN_SETTINGS_PATH = SETTINGS_DIR .. "/settingsync.lua"
local READER_SETTINGS = DATA_DIR .. "/settings.reader.lua"

-- Temp directory for downloaded cloud files during diff
local TEMP_DIR = DATA_DIR .. "/cache/settingsync"

local function get_webdav_api()
    return require("webdavapi")
end

-- KOReader used to ship a standalone frontend/apps/cloudstorage/syncservice module;
-- newer versions removed it and folded its logic into the cloudstorage.koplugin
-- plugin instance (self.ui.cloudstorage) instead. Support both so this plugin keeps
-- working regardless of which KOReader version the user is on. Returns a table with
-- .getReadablePath(server) and :onShowCloudStorageList(callback), or nil.
local function get_cloud_sync(ui)
    local ok, OldSyncService = pcall(require, "frontend/apps/cloudstorage/syncservice")
    if ok and OldSyncService then
        return {
            getReadablePath = OldSyncService.getReadablePath,
            onShowCloudStorageList = function(_, callback)
                local dialog = OldSyncService:new{}
                dialog.onClose = function(this) UIManager:close(this) end
                dialog.onConfirm = callback
                UIManager:show(dialog)
            end,
        }
    end
    return ui and ui.cloudstorage
end

local SettingSync = WidgetContainer:extend{
    name = "settingsync",
    is_doc_only = false,
}

function SettingSync:init()
    self.settings = LuaSettings:open(PLUGIN_SETTINGS_PATH)
    self.ui.menu:registerToMainMenu(self)
end

--- All sync categories: the static list plus per-plugin settings files discovered on disk.
function SettingSync:getAllCategories()
    return Categories.all()
end

--- Whether a category is currently selected for sync. Categories the user never saw fall
--- back to their last "select/deselect all" choice, so plugins installed later inherit it
--- instead of silently switching themselves on.
local function categoryEnabled(scope, category, default_all)
    local choice = scope[category.id]
    if choice ~= nil then return choice ~= false end
    return default_all ~= false
end

--- The fallback state for categories with no explicit choice yet.
function SettingSync:categoryDefault()
    return self.settings:readSetting("sync_categories_default")
end

--- Return the categories the user has enabled for sync.
function SettingSync:getEnabledCategories()
    local scope = self.settings:readSetting("sync_categories", {})
    local default_all = self:categoryDefault()
    local enabled = {}
    for _i, cat in ipairs(self:getAllCategories()) do
        if categoryEnabled(scope, cat, default_all) then
            table.insert(enabled, cat)
        end
    end
    return enabled
end

function SettingSync:addToMainMenu(menu_items)
    menu_items.settingsync = {
        text = _("SettingSync"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:buildMainMenu() end,
    }
end

local function isWebDAV(server)
    return server and server.type == "webdav" and type(server.address) == "string" and server.address ~= ""
end

--- Build the top-level menu, laid out like a typical consumer sync screen:
--- one primary "Sync now" action, a status line, account/device setup,
--- a "What to sync" chooser, and an "Advanced" drawer for power features.
function SettingSync:buildMainMenu()
    local server_ok = function()
        return isWebDAV(self.settings:readSetting("sync_server")) == true
    end

    return {
        {
            text = _("Sync now"),
            enabled_func = server_ok,
            keep_menu_open = true,
            callback = function(menu) self:syncNow(menu) end,
            hold_callback = function()
                UIManager:show(InfoMessage:new{
                    text = _("Compares this device with the cloud and merges the differences automatically. If a setting has different values on each side, you decide which version to keep."),
                })
            end,
        },
        {
            text_func = function() return self:statusText() end,
            enabled_func = function() return false end,
            separator = true,
        },
        {
            text_func = function()
                local sv = self.settings:readSetting("sync_server")
                return isWebDAV(sv) and (_("Cloud account: ") .. sv.name) or _("Set up cloud account…")
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showCloudConfig(touchmenu_instance)
            end,
        },
        {
            text_func = function()
                return _("This device: ") .. Devices.currentName(self.settings)
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showDeviceSelector(touchmenu_instance)
            end,
        },
        {
            text = _("Devices in cloud…"),
            help_text = _("Every device profile in the cloud folder and what each one has uploaded."),
            enabled_func = server_ok,
            keep_menu_open = true,
            callback = function() self:showCloudDevices() end,
            separator = true,
        },
        {
            text = _("What to sync"),
            sub_item_table_func = function() return self:buildWhatToSyncMenu() end,
            separator = true,
        },
        {
            text = _("Advanced"),
            sub_item_table_func = function() return self:buildAdvancedMenu() end,
        },
    }
end

--- Human-readable sync status shown under the "Sync now" button.
function SettingSync:statusText()
    if not isWebDAV(self.settings:readSetting("sync_server")) then
        return _("Not set up yet")
    end
    local ts = self.settings:readSetting("last_sync")
    if not ts then
        return _("Not synced yet")
    end
    return _("Last synced: ") .. os.date("%Y-%m-%d %H:%M", ts)
end

--- "What to sync": one checkbox per defined category so users can toggle individual groups.
function SettingSync:buildWhatToSyncMenu()
    local scope = self.settings:readSetting("sync_categories", {})
    local function isOn(category)
        return categoryEnabled(scope, category, self:categoryDefault())
    end
    local function toggle(category)
        local updated = {}
        for id, enabled in pairs(scope) do updated[id] = enabled end
        updated[category.id] = not isOn(category)
        if self:saveConfig(function(draft) draft:saveSetting("sync_categories", updated) end) then
            scope = updated
        end
    end
    local function anyEnabled()
        for _i, cat in ipairs(self:getAllCategories()) do
            if isOn(cat) then return true end
        end
        return false
    end
    local items = {
        {
            text_func = function()
                return anyEnabled() and _("Deselect all") or _("Select all")
            end,
            callback = function(touchmenu_instance)
                local enable = not anyEnabled()
                local updated = {}
                for id, enabled in pairs(scope) do updated[id] = enabled end
                for _i, cat in ipairs(self:getAllCategories()) do updated[cat.id] = enable end
                if not self:saveConfig(function(draft)
                    draft:saveSetting("sync_categories", updated)
                    draft:saveSetting("sync_categories_default", enable)
                end) then return end
                scope = updated
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
            keep_menu_open = true,
            separator = true,
        },
    }
    for _i, cat in ipairs(self:getAllCategories()) do
        local c = cat
        table.insert(items, {
            text = c.label,
            help_text = c.description,
            checked_func = function() return isOn(c) end,
            callback = function() toggle(c) end,
        })
    end
    return items
end

--- "Advanced": power-user features kept out of the main flow.
function SettingSync:buildAdvancedMenu()
    local server_ok = function()
        return isWebDAV(self.settings:readSetting("sync_server")) == true
    end
    return {
        {
            text = _("Review and choose each change…"),
            help_text = _("See every differing setting and pick push or pull per item."),
            enabled_func = server_ok,
            callback = function() self:diffAndSync() end,
            separator = true,
        },
        {
            text = _("Restore from another device"),
            help_text = _("Copy a group of settings from another device's backup."),
            enabled_func = server_ok,
            sub_item_table_func = function() return self:buildRestoreMenu() end,
            separator = true,
        },
        {
            text = _("Force upload — overwrite cloud"),
            enabled_func = server_ok,
            callback = function() self:quickSync("push") end,
        },
        {
            text = _("Force download — overwrite this device"),
            enabled_func = server_ok,
            callback = function() self:quickSync("pull") end,
        },
    }
end

--- Per-category restore entries (device-specific groups such as gestures).
function SettingSync:buildRestoreMenu()
    local items = {}
    for _i, cat in ipairs(self:getAllCategories()) do
        local c = cat
        table.insert(items, {
            text = c.label,
            help_text = c.description,
            callback = function() self:syncCategory(c) end,
        })
    end
    if #items == 0 then
        items = { { text = _("Nothing available to restore"), enabled_func = function() return false end } }
    end
    return items
end

--- Ensure the temp directory exists.
local function ensureTempDir()
    if lfs.attributes(TEMP_DIR, "mode") ~= "directory" then
        lfs.mkdir(TEMP_DIR)
    end
end

--- Evaluate a LuaSettings dump as data rather than running it. The file is often a copy
-- just downloaded from the cloud, and this happens during diffing, before the user has
-- approved anything -- dofile() would execute it either way. A dump is nothing but
-- literals, so an empty environment costs a legitimate file nothing and neuters the rest.
-- Returns the table, or nil plus a message.
local function loadDump(path)
    local util = require("util")
    local content = util.readFromFile(path, "rb")
    if not content then return nil, "cannot read file" end
    -- A leading ESC marks a precompiled chunk, which LuaJIT would map in unchecked.
    if content:byte(1) == 27 then return nil, "precompiled chunk rejected" end
    local chunk, err
    if setfenv then
        chunk, err = loadstring(content, "@" .. path)
        if chunk then setfenv(chunk, {}) end
    else
        chunk, err = load(content, "@" .. path, "t", {})
    end
    if not chunk then return nil, err end
    local ok, data = pcall(chunk)
    if not ok then return nil, data end
    return data
end

--- Read a Lua settings file and return its data table.
-- Returns the table plus an `ok` flag. `ok` is false only when the file exists but could
-- not be read or parsed: callers must then skip the category, since an unreadable file is
-- indistinguishable from an empty one and writing it back would truncate it.
local function loadSettingsData(path, category)
    local live = path == READER_SETTINGS and G_reader_settings.data
    if lfs.attributes(path, "mode") ~= "file" then
        return {}, not live or next(live) == nil
    end
    local data, err = loadDump(path)
    if type(data) == "table" then
        -- LuaSettings:flush does not report I/O errors. A stale dump can be
        -- perfectly readable. Compare serialized forms for rounded numbers.
        if live and not Diff.deepEqual(data, live) and dump(data, nil, true) ~= dump(live, nil, true) then
            logger.warn("SettingSync: reader settings did not persist")
            return {}, false
        end
        return data, true
    end
    logger.warn("SettingSync: cannot parse", path, err)
    return {}, false
end

--- True when `path` is the category's own on-device file rather than a downloaded copy.
local function isSourcePath(path, category)
    return path == (category and category.local_path or READER_SETTINGS)
end

--- Cached contents of the on-device source files, for the duration of one sync run.
-- Several categories share settings.reader.lua. Each merge must see the
-- preceding committed changes without another disk read or host flush.
local source_cache = {}

--- Drop the cache at the start of each user-initiated sync, so a run always begins from
-- what is actually on disk.
local function resetSourceCache(plugin)
    source_cache = {}
    plugin.created_dirs = {}
    -- Flush once before reading. Reader/File Manager persist the live global
    -- settings and dirty plugins (Gestures, Progress sync, etc.) save theirs.
    UIManager:flushSettings()
end

local function readSettingsData(path, category)
    if not isSourcePath(path, category) then
        return loadSettingsData(path, category)
    end
    local cached = source_cache[path]
    if not cached then
        local data, ok = loadSettingsData(path, category)
        cached = { data = data, ok = ok }
        source_cache[path] = cached
    end
    return cached.data, cached.ok
end

--- Write a Lua settings table to a file.
local function writeSettingsData(path, data, category)
    local util = require("util")
    local source = isSourcePath(path, category)
    local staged = source and path .. ".settingsync.tmp" or path
    local dir = path:match("(.*/)")
    if dir and lfs.attributes(dir, "mode") ~= "directory" then
        lfs.mkdir(dir)
    end
    -- KOReader's writer can return true after a short write. Verify the staged
    -- dump before replacing a live file or handing an upload to WebDAV.
    local ok = util.writeToFile(dump(data, nil, true), staged, true, true)
    if not ok or not Diff.deepEqual(data, loadDump(staged))
            or (source and not os.rename(staged, path)) then
        os.remove(staged)
        logger.warn("SettingSync: could not save", category.id)
        return false
    end
    if source and path ~= PLUGIN_SETTINGS_PATH then source_cache[path] = { data = data, ok = true } end
    return true
end

-- Keep the active account, scope and status unchanged until persistence
-- succeeds. A wrapped LuaSettings draft has no backing file of its own.
function SettingSync:saveConfig(update)
    local data = {}
    for k, v in pairs(self.settings.data) do data[k] = v end
    update(LuaSettings:wrap(data))
    local config = { id = "settingsync", local_path = PLUGIN_SETTINGS_PATH }
    if not writeSettingsData(PLUGIN_SETTINGS_PATH, data, config) then
        UIManager:show(InfoMessage:new{ text = _("Could not save SettingSync preferences. Check free space and try again.") })
        return false
    end
    self.settings.data = data
    return true
end

--- Mirror a category's merged keys into the live G_reader_settings object.
-- Needed for settings.reader.lua: without this, G_reader_settings:flush() on
-- app exit overwrites the file we just wrote, discarding the sync.
local function syncToGlobalSettings(merged_data)
    for key, val in pairs(merged_data) do
        -- Some Reader modules (e.g. style tweaks) save the same table again
        -- at exit. Keep that reference alive so it cannot undo the pull.
        local live = G_reader_settings:readSetting(key)
        if type(live) == "table" and type(val) == "table" then
            for k in pairs(live) do live[k] = nil end
            for k, v in pairs(val) do live[k] = v end
        else
            G_reader_settings:saveSetting(key, val)
        end
    end
end

--- Set when a pull rewrote a file some other plugin already has open as a LuaSettings
--- object. Only settings.reader.lua is mirrored back into memory (syncToGlobalSettings);
--- for every other file the new values are invisible until restart, and the owning plugin
--- overwrites them when it flushes on exit.
local restart_needed = false

local function showRestartNoticeIfNeeded()
    if not restart_needed then return end
    restart_needed = false
    UIManager:askForRestart(_("Some downloaded settings live in files KOReader already has open. Restart to apply them — otherwise they will be overwritten when you exit."))
end

--- Merge pulled category data back into its source file.
-- Purely additive: pulled keys are added or overwritten, everything already in the file is
-- left alone. A setting that exists only on this device therefore survives even a force
-- pull -- the cloud copy is a backup of another device's setup, not an inventory of what
-- this one is allowed to keep, and the catch-all categories own enough of
-- settings.reader.lua that deleting by absence would reset the device wholesale.
-- Returns false without writing if the source file could not be read.
local function mergeCategoryIntoFile(category, merged_data)
    local path = category.local_path or READER_SETTINGS
    local full, ok = readSettingsData(path, category)
    if not ok then return false end
    local updated = {}
    for key, val in pairs(full) do updated[key] = val end
    for key, val in pairs(merged_data) do updated[key] = val end
    if not writeSettingsData(path, updated, category) then return false end
    if path == READER_SETTINGS then
        syncToGlobalSettings(merged_data)
    else
        restart_needed = true
    end
    return true
end


--- Select this device's identity from cloud profiles or enter a custom name.
function SettingSync:showDeviceSelector(touchmenu_instance)
    local server = self.settings:readSetting("sync_server")
    if not isWebDAV(server) then
        self:showDeviceNameDialog(touchmenu_instance)
        return
    end

    NetworkMgr:runWhenConnected(function()
        UIManager:show(InfoMessage:new{
            text = _("Reading device list from cloud…"),
            timeout = 1,
        })
        UIManager:tickAfterNext(function()
            local names, complete = Devices.listFromCloud(server)
            local current = Devices.currentName(self.settings)
            local buttons = {}
            for _i, name in ipairs(names) do
                local selected_name = name
                table.insert(buttons, {
                    {
                        text = selected_name == current
                            and string.format(_("%s (this device)"), selected_name)
                            or selected_name,
                        callback = function()
                            if not self:saveConfig(function(draft) Devices.setName(draft, selected_name) end) then return end
                            UIManager:close(self._device_selector)
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                            UIManager:show(Notification:new{
                                text = _("Device name saved."),
                                timeout = 2,
                            })
                        end,
                    },
                })
            end
            table.insert(buttons, {
                {
                    text = _("Enter a custom name…"),
                    callback = function()
                        UIManager:close(self._device_selector)
                        self:showDeviceNameDialog(touchmenu_instance)
                    end,
                },
            })
            table.insert(buttons, {
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(self._device_selector) end,
                },
            })

            self._device_selector = ButtonDialog:new{
                title = complete and _("Select this device") or _("Could not list devices. Check your connection and account."),
                buttons = buttons,
            }
            UIManager:show(self._device_selector)
        end)
    end)
end

--- Show the free-text fallback for creating or renaming a device profile.
function SettingSync:showDeviceNameDialog(touchmenu_instance)
    local current = Devices.currentName(self.settings)
    local dialog
    dialog = InputDialog:new{
        title = _("Device name"),
        input = current,
        input_hint = _("e.g. Kindle PW5"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local name = dialog:getInputText()
                        name = name and name:match("^%s*(.-)%s*$")
                        if not Devices.isValidName(name) then
                            UIManager:show(InfoMessage:new{ text = _("Enter a device name without slashes or control characters. Avoid . and ..") })
                            return
                        end
                        if not self:saveConfig(function(draft) Devices.setName(draft, name) end) then return end
                        UIManager:close(dialog)
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                        UIManager:show(Notification:new{
                            text = _("Device name saved."),
                            timeout = 2,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

--- Human label for a file in the cloud, so the device list reads like "What to sync"
--- rather than like a directory listing. A name this device has no category for (a plugin
--- it does not have installed) falls back to the file name.
function SettingSync:remoteLabel(remote_name)
    if not self.remote_labels then
        self.remote_labels = {}
        for _i, cat in ipairs(self:getAllCategories()) do self.remote_labels[cat.remote_name] = cat.label end
    end
    return self.remote_labels[remote_name] or remote_name
end

--- List every device profile in the cloud folder, with what each has backed up.
function SettingSync:showCloudDevices()
    local server = self.settings:readSetting("sync_server")
    if not server then return end

    NetworkMgr:runWhenConnected(function()
        UIManager:show(InfoMessage:new{
            text = _("Reading device list from cloud…"),
            timeout = 1,
        })
        UIManager:tickAfterNext(function()
            local names, complete = Devices.listFromCloud(server)
            if not complete then
                UIManager:show(InfoMessage:new{ text = _("Could not list devices. Check your connection and account.") })
                return
            end
            if #names == 0 then
                UIManager:show(InfoMessage:new{
                    text = _("No device backups found in the cloud yet. Sync once to create one."),
                    timeout = 3,
                })
                return
            end

            local my_name = Devices.currentName(self.settings)
            local kv_pairs = {}
            -- Not "for _, name": `_` is the gettext alias, and shadowing it breaks the
            -- _() calls in this loop body.
            for _i, name in ipairs(names) do
                local labels = {}
                local files, listed = Devices.listUploads(server, name)
                for _j, file in ipairs(files) do
                    table.insert(labels, self:remoteLabel(file))
                end
                table.sort(labels)
                table.insert(kv_pairs, {
                    name == my_name and string.format(_("%s (this device)"), name) or name,
                    not listed and _("Incomplete listing") or
                        (#labels > 0 and string.format(#labels == 1 and _("%d group") or _("%d groups"), #labels) or _("nothing uploaded")),
                    callback = function()
                        UIManager:show(TextViewer:new{
                            title = name,
                            text = not listed and _("Incomplete listing") .. "\n" .. table.concat(labels, "\n")
                                or #labels > 0 and table.concat(labels, "\n")
                                or _("This device has not uploaded anything yet."),
                        })
                    end,
                })
            end

            UIManager:show(KeyValuePage:new{
                title = _("Devices in cloud"),
                kv_pairs = kv_pairs,
            })
        end)
    end)
end

--- Show a dialog letting the user choose which remote device to compare against.
-- Calls callback(device_name) with the chosen name.
function SettingSync:showDevicePicker(available_devices, callback)
    local my_name = Devices.currentName(self.settings)
    local buttons = {}

    for _i, name in ipairs(available_devices) do
        if name ~= my_name then
            local n = name  -- capture
            table.insert(buttons, {
                {
                    text = n,
                    callback = function()
                        UIManager:close(self._device_picker)
                        callback(n)
                    end,
                },
            })
        end
    end

    table.insert(buttons, {
        {
            text = _("Cancel"),
            callback = function() UIManager:close(self._device_picker) end,
        },
    })

    self._device_picker = ButtonDialog:new{
        title = _("Select source device"),
        buttons = buttons,
    }
    UIManager:show(self._device_picker)
end

--- Entry point for syncing a single category.
-- Downloads device list from cloud, then triggers diff workflow.
function SettingSync:syncCategory(category)
    NetworkMgr:runWhenConnected(function()
        local server = self.settings:readSetting("sync_server")
        if not server then return end

        UIManager:show(InfoMessage:new{
            text = _("Reading device list from cloud…"),
            timeout = 1,
        })
        UIManager:tickAfterNext(function()
            local devices, complete = Devices.listFromCloud(server)
            if not complete then
                UIManager:show(InfoMessage:new{ text = _("Could not list devices. Check your connection and account.") })
                return
            end
            local my_name = Devices.currentName(self.settings)
            local others = {}
            for _i, name in ipairs(devices) do
                if name ~= my_name then table.insert(others, name) end
            end

            if #others == 0 then
                UIManager:show(InfoMessage:new{
                    text = _("No backups from other devices were found in the cloud."),
                    timeout = 3,
                })
                return
            end
            self:showDevicePicker(others, function(target)
                self:_doCategorySync(category, target)
            end)
        end)
    end)
end

-- Only a confirmed 404 can start a new backup. A transport or parse failure
-- leaves the remote contents unknown, so the caller must skip this group.
function SettingSync:readCloudCategory(category, profile, allow_missing)
    if category.ambiguous then return nil end
    local remote = Devices.remotePath(profile, category.remote_name)
    local path = TEMP_DIR .. "/" .. category.remote_name:gsub("/", "_")
    local ok, code, etag = self:downloadFromCloud(remote, path)
    local data
    if ok then
        data = loadDump(path)
    elseif allow_missing and code == 404 then
        data = {}
    end
    os.remove(path)
    if type(data) == "table" then return Categories.extract(data, category), etag end
    logger.warn("SettingSync: could not read cloud group", category.id, code)
end

function SettingSync:uploadCategory(category, data, etag)
    if category.ambiguous then return false end
    local remote = Devices.remotePath(Devices.currentName(self.settings), category.remote_name)
    local path = TEMP_DIR .. "/" .. category.remote_name:gsub("/", "_") .. ".push"
    if not writeSettingsData(path, data, category) then return false end
    local ok, uploaded = pcall(function()
        self:ensureRemoteDirs(remote)
        return self:uploadToCloud(path, remote, etag)
    end)
    os.remove(path)
    return ok and uploaded == true
end

local function newResult(smart)
    return { smart = smart, uploaded = 0, downloaded = 0, failed = 0, skipped = 0 }
end

local function recordFailure(result, category)
    result.failed = result.failed + 1
    result.first_failure = result.first_failure or category.label
    logger.warn("SettingSync: failed group", category.id)
end

function SettingSync:showResult(result, stopped)
    local text
    if result.failed > 0 then
        text = string.format(result.failed == 1
            and _("Sync incomplete. %d uploaded, %d downloaded. %d group failed (%s). Check the connection, account and settings files, then retry.")
            or _("Sync incomplete. %d uploaded, %d downloaded. %d groups failed, starting with %s. Check the connection, account and settings files, then retry."),
            result.uploaded, result.downloaded, result.failed, result.first_failure)
        if result.changed then
            text = text .. "\n" .. _("The backup changed during review. Compare again before applying.")
        end
    elseif stopped then
        text = string.format(stopped == 1
            and _("Sync stopped. %d uploaded, %d downloaded. %d group still needs review.")
            or _("Sync stopped. %d uploaded, %d downloaded. %d groups still need review."), result.uploaded, result.downloaded, stopped)
    elseif result.skipped > 0 then
        text = string.format(result.skipped == 1
            and _("Sync incomplete. %d uploaded, %d downloaded. %d group has skipped changes.")
            or _("Sync incomplete. %d uploaded, %d downloaded. %d groups have skipped changes."),
            result.uploaded, result.downloaded, result.skipped)
    elseif result.smart then
        if not self:saveConfig(function(draft) draft:saveSetting("last_sync", os.time()) end) then
            showRestartNoticeIfNeeded()
            return
        end
        if result.menu then result.menu:updateItems() end
        text = result.uploaded + result.downloaded == 0 and _("Everything is already up to date.")
            or string.format(_("Sync complete: %d uploaded, %d downloaded."), result.uploaded, result.downloaded)
    else
        text = _("Sync complete.")
    end
    if result.failed > 0 or stopped or result.skipped > 0 then
        UIManager:show(InfoMessage:new{ text = text })
    else
        UIManager:show(Notification:new{ text = text, timeout = 3 })
    end
    showRestartNoticeIfNeeded()
end

--- Download and diff a category's settings against a remote device.
function SettingSync:_doCategorySync(category, target_device_name)
    ensureTempDir()
    UIManager:show(InfoMessage:new{
        text = _("Downloading settings from cloud…"),
        timeout = 1,
    })

    UIManager:tickAfterNext(function()
        resetSourceCache(self)
        local remote_data = self:readCloudCategory(category, target_device_name)
        if not remote_data then
            UIManager:show(InfoMessage:new{
                text = string.format(_("Could not download %s from device %s."),
                    category.label, target_device_name),
                timeout = 3,
            })
            return
        end

        -- Extract local category data from the category's source file
        local source_path = category.local_path or READER_SETTINGS
        local full_local, readable = readSettingsData(source_path, category)
        if not readable then
            UIManager:show(InfoMessage:new{
                text = string.format(_("Could not read the local file for %s. Skipping it."), category.label),
                timeout = 3,
            })
            return
        end
        local local_data = Categories.extract(full_local, category)

        local diff = Diff.compare(local_data, remote_data)
        local changes = Diff.changesOnly(diff)

        if #changes == 0 then
            UIManager:show(InfoMessage:new{
                text = _("All settings are in sync!"),
                timeout = 3,
            })
            return
        end

        local my_name = Devices.currentName(self.settings)
        local label = string.format(_("Sync: %s"), category.label)

        local viewer = DiffViewer:new{
            diff = diff,
            source_label = label,
            hint = string.format(_("Pull from %s to this device. Push to this device’s backup (%s)."), target_device_name, my_name),
            category = category,
            on_apply = function(selections)
                self:_applyCategorySelections(
                    category, local_data, remote_data, selections, target_device_name)
            end,
        }
        UIManager:show(viewer)
    end)
end

--- Apply category diff selections: push uploads to cloud, pull merges into local file.
function SettingSync:_applyCategorySelections(
        category, local_data, remote_data, selections, target_device_name)
    local result = newResult()
    self:applyDiffSelections({
        source = category, local_data = local_data, remote_data = remote_data,
        profile = target_device_name,
    }, selections, result)
    self:showResult(result)
end

--- Show the cloud service configuration dialog (uses the cloudstorage plugin's picker).
function SettingSync:showCloudConfig(touchmenu_instance)
    local cs = get_cloud_sync(self.ui)
    if not cs then
        UIManager:show(InfoMessage:new{
            text = _("The Cloud storage plugin is required for syncing but isn't available."),
        })
        return
    end
    local server = self.settings:readSetting("sync_server")
    if isWebDAV(server) then
        -- Already configured: show info + edit/delete
        local FFIUtil = require("ffi/util")
        local T = FFIUtil.template
        local dialogue
        dialogue = ButtonDialog:new{
            title = T(_("Cloud service:\n%1\n\nSync folder:\n%2"),
                server.name, cs.getReadablePath(server)),
            buttons = {
                {
                    {
                        text = _("Delete"),
                        callback = function()
                            UIManager:close(dialogue)
                            UIManager:show(ConfirmBox:new{
                                text = _("Remove cloud service configuration?"),
                                ok_text = _("Remove"),
                                ok_callback = function()
                                    if not self:saveConfig(function(draft)
                                        draft:delSetting("sync_server")
                                        draft:delSetting("last_sync")
                                    end) then return end
                                    if touchmenu_instance then touchmenu_instance:updateItems() end
                                end,
                            })
                        end,
                    },
                    {
                        text = _("Change"),
                        callback = function()
                            UIManager:close(dialogue)
                            self:openCloudPicker(touchmenu_instance)
                        end,
                    },
                    {
                        text = _("Close"),
                        callback = function()
                            UIManager:close(dialogue)
                        end,
                    },
                },
            },
        }
        UIManager:show(dialogue)
    else
        self:openCloudPicker(touchmenu_instance)
    end
end

function SettingSync:openCloudPicker(touchmenu_instance)
    local cs = get_cloud_sync(self.ui)
    if not cs then
        UIManager:show(InfoMessage:new{
            text = _("The Cloud storage plugin is required for syncing but isn't available."),
        })
        return
    end
    cs:onShowCloudStorageList(function(sv)
        if not isWebDAV(sv) then
            UIManager:show(InfoMessage:new{ text = _("Choose a WebDAV account and folder to sync settings.") })
            return
        end
        if not self:saveConfig(function(draft)
            draft:delSetting("last_sync")
            draft:saveSetting("sync_server", sv)
        end) then return end
        if touchmenu_instance then touchmenu_instance:updateItems() end
        UIManager:show(Notification:new{
            text = _("Cloud service configured."),
            timeout = 2,
        })
    end)
end
--- Download a single file from cloud. Returns true on success.
function SettingSync:downloadFromCloud(remote_name, local_dest)
    local server = self.settings:readSetting("sync_server")
    if not server then return false end

    local WebDavApi = get_webdav_api()
    local file_url = WebDavApi:getJoinedPath(server.address, server.url or "")
    file_url = WebDavApi:getJoinedPath(file_url, remote_name)

    local ok, code, etag = pcall(WebDavApi.downloadFile, WebDavApi, file_url, server.username, server.password, local_dest)
    if not ok then return false end
    return code == 200, code, code == 200 and etag or nil
end

--- Upload a single file to cloud. Returns true on success.
function SettingSync:uploadToCloud(local_path, remote_name, etag)
    local server = self.settings:readSetting("sync_server")
    if not server then return false end

    local WebDavApi = get_webdav_api()
    local file_url = WebDavApi:getJoinedPath(server.address, server.url or "")
    file_url = WebDavApi:getJoinedPath(file_url, remote_name)

    local code = WebDavApi:uploadFile(file_url, server.username, server.password, local_path, etag)
    return type(code) == "number" and code >= 200 and code < 300
end

--- Ensure remote directories exist for a given remote path.
function SettingSync:ensureRemoteDirs(remote_name)
    self.created_dirs = self.created_dirs or {}
    local server = self.settings:readSetting("sync_server")
    if not server then return end

    local WebDavApi = get_webdav_api()
    local base_url = WebDavApi:getJoinedPath(server.address, server.url or "")

    -- Split remote_name into path segments and create each directory
    local segments = {}
    for seg in remote_name:gmatch("([^/]+)") do
        table.insert(segments, seg)
    end
    -- Remove the filename (last segment)
    table.remove(segments)

    local current_path = base_url
    for _i, seg in ipairs(segments) do
        current_path = WebDavApi:getJoinedPath(current_path, seg)
        -- MKCOL is idempotent for existing dirs (returns 405, which is fine)
        if not self.created_dirs[current_path] then
            local ok, status = WebDavApi:createFolder(current_path .. "/", server.username, server.password)
            local code = status or ok
            if ok == true or code == 201 or code == 405 then
                self.created_dirs[current_path] = true
            end
        end
    end
end

--- Full diff & sync workflow: download all sources from cloud, diff, show UI.
function SettingSync:diffAndSync()
    NetworkMgr:runWhenConnected(function()
        self:_doDiffAndSync()
    end)
end

function SettingSync:_doDiffAndSync()
    ensureTempDir()
    local categories = self:getEnabledCategories()
    if #categories == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No categories enabled. Open \"What to sync\" to choose."),
            timeout = 3,
        })
        return
    end

    -- Download all remote files to temp dir
    UIManager:show(InfoMessage:new{
        text = _("Downloading settings from cloud…"),
        timeout = 1,
    })

    -- Give the progress message a repaint before synchronous WebDAV work.
    UIManager:tickAfterNext(function()
        resetSourceCache(self)
        local result = newResult()
        local diffs = self:compareGroups(categories, result)
        if #diffs == 0 and result.failed == 0 then
            UIManager:show(InfoMessage:new{ text = _("All settings are in sync!"), timeout = 3 })
            return
        end
        self:showDiffChain(diffs, 1, result)
    end)
end

-- Both review and automatic sync must see exactly the same readable groups.
function SettingSync:compareGroups(categories, result)
    local profile = Devices.currentName(self.settings)
    local items = {}
    for _i, cat in ipairs(categories) do
        local full, readable = readSettingsData(cat.local_path or READER_SETTINGS, cat)
        local remote, etag
        if readable then remote, etag = self:readCloudCategory(cat, profile, true) end
        if remote then
            local data = Categories.extract(full, cat)
            local changes = Diff.changesOnly(Diff.compare(data, remote))
            if #changes > 0 then
                table.insert(items, {
                    source = cat, local_data = data, remote_data = remote,
                    changes = changes, selections = {}, etag = etag,
                })
            end
        else
            recordFailure(result, cat)
        end
    end
    return items
end

function SettingSync:showDiffChain(items, index, result)
    local item = items[index]
    if not item then
        self:showResult(result)
        return
    end
    item.reviewed = true
    UIManager:show(DiffViewer:new{
        diff = item.changes,
        source_label = string.format(#item.changes == 1 and _("%s (%d change)") or _("%s (%d changes)"),
            item.source.label, #item.changes),
        category = item.source,
        on_apply = function(selections)
            self:applyDiffSelections(item, selections, result, #item.changes)
            self:showDiffChain(items, index + 1, result)
        end,
        on_skip = function()
            result.skipped = result.skipped + 1
            self:showDiffChain(items, index + 1, result)
        end,
        on_cancel = function() self:showResult(result, #items - index + 1) end,
    })
end

-- Apply only concrete values. Choosing an absent side never deletes a key.
-- Keep committed snapshots current for a subsequent conflict review.
function SettingSync:applyDiffSelections(item, selections, result, total)
    local pulls, pushes = {}, {}
    local category = item.source
    for _i, sel in ipairs(selections) do
        if sel.direction == "pull" and sel.entry.remote_val ~= nil then
            table.insert(pulls, sel)
        elseif sel.direction == "push" and sel.entry.local_val ~= nil then
            table.insert(pushes, sel)
        end
    end
    if #pulls + #pushes < (total or #selections) then
        result.skipped = result.skipped + 1
    end
    -- A dialog may have been open for minutes. Reject a stale comparison
    -- before applying either side, even for servers without validators.
    if item.failed or #selections == 0 then return end
    if item.reviewed then
        local current, etag = self:readCloudCategory(category, Devices.currentName(self.settings), true)
        if not current or not Diff.deepEqual(current, item.remote_data) then
            recordFailure(result, category)
            if current then result.changed = true end
            item.failed = true
            return
        end
        item.etag = etag
    end
    local failed = false
    if #pulls > 0 then
        local updates = Diff.applySelections({}, pulls)
        if mergeCategoryIntoFile(category, updates) then
            result.downloaded = result.downloaded + #pulls
            item.local_data = Diff.applySelections(item.local_data, pulls)
        else
            failed = true
        end
    end
    if #pushes > 0 then
        local profile = Devices.currentName(self.settings)
        local base, etag = item.remote_data, item.etag
        if item.profile and item.profile ~= profile then
            -- The viewer compared a different backup. Preserve our own unselected keys.
            base, etag = self:readCloudCategory(category, profile, true)
        end
        local merged = base and Diff.applySelections(base, pushes)
        if merged and self:uploadCategory(category, merged, etag) then
            result.uploaded = result.uploaded + #pushes
            item.remote_data = merged
        else
            failed = true
        end
    end
    if failed then
        item.failed = true
        recordFailure(result, category)
    end
end

--- Quick sync: push or pull all settings without diff UI.
function SettingSync:quickSync(direction)
    local profile = Devices.currentName(self.settings)
    local msg = direction == "push"
        and string.format(_("Replace backups in %s with the selected non-empty groups from this device?"), profile)
        or string.format(_("Download selected groups from %s? Matching settings will be overwritten. Local-only settings will stay."), profile)

    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = direction == "push" and _("Push") or _("Pull"),
        ok_callback = function()
            NetworkMgr:runWhenConnected(function()
                self:_doQuickSync(direction)
            end)
        end,
    })
end

function SettingSync:_doQuickSync(direction)
    ensureTempDir()
    resetSourceCache(self)
    local categories = self:getEnabledCategories()
    local my_name = Devices.currentName(self.settings)
    local success_count, fail_count = 0, 0
    if #categories == 0 then
        UIManager:show(InfoMessage:new{ text = _("No categories enabled. Open \"What to sync\" to choose.") })
        return
    end
    for _i, cat in ipairs(categories) do
        local ok
        if direction == "push" then
            local full, readable = readSettingsData(cat.local_path or READER_SETTINGS, cat)
            local data = readable and Categories.extract(full, cat)
            if data and next(data) then ok = self:uploadCategory(cat, data)
            elseif not readable then ok = false end
        else
            local data = self:readCloudCategory(cat, my_name)
            if not data then ok = false
            elseif next(data) then ok = mergeCategoryIntoFile(cat, data) end
        end
        if ok then success_count = success_count + 1
        elseif ok == false then fail_count = fail_count + 1 end
    end

    local text
    if fail_count == 0 then
        text = string.format(success_count == 1
            and _("Synced %d settings group successfully.")
            or _("Synced %d settings groups successfully."), success_count)
    else
        text = string.format(success_count == 1
            and _("Synced %d settings group, %d failed.")
            or _("Synced %d settings groups, %d failed."), success_count, fail_count)
    end
    UIManager:show(Notification:new{
        text = text,
        timeout = 3,
    })
    showRestartNoticeIfNeeded()
end

--- Merge one-sided changes automatically. Without a baseline, differing
--- values on both sides always need a choice.
function SettingSync:syncNow(menu)
    if not isWebDAV(self.settings:readSetting("sync_server")) then
        self:showCloudConfig()
        return
    end
    NetworkMgr:runWhenConnected(function()
        self:_doSyncNow(menu)
    end)
end

function SettingSync:_doSyncNow(menu)
    ensureTempDir()
    local categories = self:getEnabledCategories()
    if #categories == 0 then
        UIManager:show(InfoMessage:new{
            text = _("Nothing is selected to sync. Open \"What to sync\" to choose."),
            timeout = 3,
        })
        return
    end

    UIManager:show(InfoMessage:new{ text = _("Syncing…"), timeout = 1 })
    UIManager:tickAfterNext(function()
        resetSourceCache(self)
        local result = newResult(true)
        result.menu = menu
        local items = self:compareGroups(categories, result)
        local conflicts = {}
        for _i, item in ipairs(items) do
            for _j, entry in ipairs(item.changes) do
                if entry.status == Diff.MODIFIED then
                    table.insert(conflicts, { item = item, entry = entry })
                else
                    table.insert(item.selections, {
                        entry = entry, direction = entry.status == Diff.ADDED and "push" or "pull",
                    })
                end
            end
        end
        if #conflicts == 0 then
            self:_finishSyncNow(items, result)
        else
            for _i, item in ipairs(items) do item.reviewed = true end
            self:_resolveConflicts(items, conflicts, result)
        end
    end)
end

function SettingSync:_finishSyncNow(items, result)
    for _i, item in ipairs(items) do
        self:applyDiffSelections(item, item.selections, result)
    end
    self:showResult(result)
end

--- Ask the user how to resolve differing values.
function SettingSync:_resolveConflicts(items, conflicts, result)
    local dialog
    dialog = ButtonDialog:new{
        title = string.format(
            #conflicts == 1
            and _("%d setting differs between this device and the cloud.\n\nWhich version should be kept?")
            or _("%d settings differ between this device and the cloud.\n\nWhich version should be kept?"),
            #conflicts),
        buttons = {
            {{
                text = _("Keep this device"),
                callback = function()
                    UIManager:close(dialog)
                    for _i, c in ipairs(conflicts) do
                        table.insert(c.item.selections, { entry = c.entry, direction = "push" })
                    end
                    self:_finishSyncNow(items, result)
                end,
            }},
            {{
                text = _("Keep cloud"),
                callback = function()
                    UIManager:close(dialog)
                    for _i, c in ipairs(conflicts) do
                        table.insert(c.item.selections, { entry = c.entry, direction = "pull" })
                    end
                    self:_finishSyncNow(items, result)
                end,
            }},
            {{
                text = _("Choose for each…"),
                callback = function()
                    UIManager:close(dialog)
                    self:_reviewConflicts(items, conflicts, result)
                end,
            }},
            {{
                text = _("Skip them"),
                callback = function()
                    UIManager:close(dialog)
                    local skipped = {}
                    for _i, c in ipairs(conflicts) do
                        if not skipped[c.item] then
                            result.skipped = result.skipped + 1
                            skipped[c.item] = true
                        end
                    end
                    self:_finishSyncNow(items, result)
                end,
            }},
            {{
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            }},
        },
    }
    UIManager:show(dialog)
end

--- Apply the automatic (one-sided) changes, then open the diff viewer limited
--- to the conflicting keys so the user can pick a direction per item.
function SettingSync:_reviewConflicts(items, conflicts, result)
    local review = {}
    for _i, item in ipairs(items) do
        self:applyDiffSelections(item, item.selections, result)
        item.changes = {}
    end
    for _i, c in ipairs(conflicts) do
        if not c.item.failed then
            if #c.item.changes == 0 then table.insert(review, c.item) end
            table.insert(c.item.changes, c.entry)
        end
    end
    self:showDiffChain(review, 1, result)
end

return SettingSync