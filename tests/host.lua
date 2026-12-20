-- File-backed KOReader settings with synchronous UI and in-memory WebDAV.
-- Only synthetic data enters this harness. No network or host profile is used.
local scratch = ...
local loaded = package.loaded
local lfs = require("lfs")
local dump = require("dump")
local function noop() end

local util = {}
function util.readFromFile(path, mode)
    local f = io.open(path, mode or "rb")
    if not f then return nil end
    local bytes = f:read("*a")
    f:close()
    return bytes
end

function util.writeToFile(bytes, path, force_flush, lua_ready)
    if util.fail_write and util.fail_write(path, bytes) then return nil, "simulated write failure" end
    if lua_ready then bytes = "-- " .. path .. "\nreturn " .. bytes .. "\n" end
    local f = assert(io.open(path, "wb"))
    assert(f:write(bytes))
    assert(f:close())
    return true
end

loaded.util = util
loaded.logger = { dbg = noop, info = noop, warn = noop, err = noop }
loaded["libs/libkoreader-lfs"] = lfs
local LuaSettings = require("luasettings")

-- Use real DiffViewer methods with fixed widget measurements. No claims about rendering.
local Widget = {}
function Widget:extend(fields)
    return setmetatable(fields, { __index = self })
end
function Widget:new(fields)
    local widget = self:extend(fields or {})
    widget.ges_events = {}
    if widget.init then widget:init() end
    return widget
end
function Widget:getScrollbarWidth() return 18 end
function Widget:getSize() return { w = 200, h = 30 } end
for _, name in ipairs({
    "buttondialog", "buttontable", "confirmbox", "container/centercontainer",
    "container/framecontainer", "container/inputcontainer", "container/scrollablecontainer",
    "container/widgetcontainer", "horizontalgroup", "horizontalspan", "infomessage",
    "inputdialog", "keyvaluepage", "linewidget", "notification", "textboxwidget",
    "textviewer", "textwidget", "verticalgroup", "verticalspan",
}) do
    loaded["ui/widget/" .. name] = Widget
end
loaded["ui/geometry"], loaded["ui/gesturerange"] = Widget, Widget
loaded["ui/font"] = { getFace = noop }
loaded["ui/size"] = {
    margin = { default = 10 }, padding = { default = 10, large = 20 },
    line = { thin = 1, thick = 3 }, span = { vertical_default = 10 },
    radius = { window = 5 }, border = { window = 2 },
}
loaded["ffi/blitbuffer"] = {}
loaded.device = { hasKeys = function() return false end, screen = {
    getWidth = function() return 600 end,
    getHeight = function() return 800 end,
    getSize = function() return { w = 600, h = 800 } end,
} }
local function connected(self, fn) fn() end
loaded["ui/network/manager"] = { runWhenConnected = connected, runWhenOnline = connected }
loaded["socket.http"], loaded.socket, loaded.ltn12, loaded.socketutil = {}, {}, {}, {}
loaded.settingsync_gettext = function(text) return text end

local server = { type = "webdav", name = "Test", address = "https://example.invalid", url = "backup" }
local base = server.address .. "/backup/devices/"
local function remoteKey(url)
    assert(url:sub(1, #base) == base, "wrong destination " .. url)
    return url:sub(#base + 1)
end

local function transport(host)
    local api = {}
    function api:getJoinedPath(address, path) return address .. "/" .. path end
    function api:createFolder() return true end
    function api:downloadFile(url, user, pass, path)
        local key = remoteKey(url)
        table.insert(host.gets, key)
        local bytes = host.backups[key]
        local status = host.get_error[key] or (bytes and 200 or 404)
        -- HTTP errors can still leave a response body or partial download.
        util.writeToFile(status == 200 and bytes or "incomplete", path)
        return status
    end
    function api:uploadFile(url, user, pass, path)
        local key = remoteKey(url)
        table.insert(host.puts, key)
        if host.put_error[key] then return host.put_error[key] end
        host.backups[key] = assert(util.readFromFile(path))
        return 200
    end
    return api
end

local Host = {}
local serial = 0
function Host.new(scope, reader, backups)
    serial = serial + 1
    local host = setmetatable({
        dir = scratch .. "/" .. serial,
        gets = {}, puts = {}, backups = {}, get_error = {}, put_error = {},
    }, { __index = Host })
    util.fail_write = nil
    assert(lfs.mkdir(host.dir))
    assert(lfs.mkdir(host.dir .. "/cache"))
    assert(lfs.mkdir(host.dir .. "/settings"))
    host:write("settings/settingsync.lua", {
        sync_server = server, device_name = "A",
        sync_categories_default = false, sync_categories = scope,
    })
    host:write("settings.reader.lua", reader or {})
    for name, data in pairs(backups or {}) do host:seed(name, data) end
    host:launch()
    return host
end

function Host:write(name, data)
    assert(util.writeToFile(dump(data), self.dir .. "/" .. name, true, true))
end
function Host:seed(name, data)
    self.backups[name] = "return " .. dump(data)
end
local function parse(bytes)
    return setfenv(assert(loadstring(bytes)), {})()
end
function Host:read(name)
    return parse(assert(util.readFromFile(self.dir .. "/" .. name)))
end
function Host:cloud(name)
    return parse(assert(self.backups[name], "missing " .. name))
end
function Host:launch()
    for _, module in ipairs({ "main", "settingsync_categories", "settingsync_ui" }) do
        loaded[module] = nil
    end
    loaded["ui/elements/filemanager_menu_order"] = { tools = {} }
    loaded["ui/elements/reader_menu_order"] = { tools = {} }
    loaded.datastorage = {
        getDataDir = function() return self.dir end,
        getSettingsDir = function() return self.dir .. "/settings" end,
    }
    loaded.webdavapi = transport(self)
    -- The separate WebDAV suite exercises actual PROPFIND listing and URL encoding.
    require("settingsync_devices").listFromCloud = function() return { "A", "B" }, true end
    self.restarts = 0
    loaded["ui/uimanager"] = {
        show = function(manager, dialog) self.dialog = dialog end,
        close = function(manager, dialog) if self.dialog == dialog then self.dialog = nil end end,
        scheduleIn = function(manager, delay, action, ...) action(...) end,
        tickAfterNext = function(manager, action, ...) action(...) end,
        flushSettings = function() G_reader_settings:flush() end,
        askForRestart = function() self.restarts = self.restarts + 1 end,
        setDirty = noop,
    }
    G_reader_settings = LuaSettings:open(self.dir .. "/settings.reader.lua")
    self.app = require("main"):new{ ui = { menu = { registerToMainMenu = noop } } }
    self.categories = require("settingsync_categories")
end

function Host:press(label)
    for _, row in ipairs(self.dialog.buttons) do
        for _, button in ipairs(row) do
            if button.text == label then return button.callback() end
        end
    end
    error("missing button " .. label)
end

function Host:checkCleanup()
    local path = self.dir .. "/cache/settingsync"
    if lfs.attributes(path, "mode") then
        for name in lfs.dir(path) do
            assert(name == "." or name == "..", "leftover transfer " .. name)
        end
    end
end

return Host
