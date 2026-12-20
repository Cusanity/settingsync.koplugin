--[[--
Device profile management for SettingSync.

A device profile is a user-assigned name for the current device
(e.g. "Kindle PW5", "Kobo Elipsa", "PC").  Device-specific settings are
stored in the cloud under  devices/{device_name}/  so each device keeps
its own copy and can be compared against any other device.
--]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local util = require("util")
local logger = require("logger")

local Devices = {}

Devices.DEFAULT_NAME = "default"

--- Return the current device name stored in plugin settings.
function Devices.currentName(plugin_settings)
    return plugin_settings:readSetting("device_name") or Devices.DEFAULT_NAME
end

--- A profile occupies one path segment. Spaces inside a name are fine.
function Devices.isValidName(name)
    return type(name) == "string" and name:find("%S") ~= nil
        and name ~= "." and name ~= ".." and not name:find("[/\\%c]")
end

--- Save the current device name to plugin settings. nil restores the default.
function Devices.setName(plugin_settings, name)
    if name ~= nil and not Devices.isValidName(name) then return false end
    if Devices.currentName(plugin_settings) ~= (name or Devices.DEFAULT_NAME) then
        plugin_settings:delSetting("last_sync")
    end
    plugin_settings:saveSetting("device_name", name)
    plugin_settings:flush()
    return true
end

--- Build the remote path for a device-specific category file.
-- e.g. Devices.remotePath("kindle", "gestures.lua") → "devices/kindle/gestures.lua"
function Devices.remotePath(device_name, remote_name)
    return "devices/" .. device_name .. "/" .. remote_name
end

local PROPFIND_BODY =
    [[<?xml version="1.0"?><a:propfind xmlns:a="DAV:"><a:prop><a:resourcetype/></a:prop></a:propfind>]]

local function decodedPath(url)
    local path = url:match("^https?://[^/]*(.*)$") or url
    return (util.urlDecode(path):gsub("^/+", ""):gsub("/+$", ""))
end

--- Depth-1 PROPFIND returns a listing and a completeness flag, or nil and an HTTP
-- code on failure. Host listFolder drops unsupported files and hides error codes.
local function propfindNames(url, user, pass)
    if url:sub(-1) ~= "/" then url = url .. "/" end
    local sink = {}
    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    local ok, response, code, headers = pcall(http.request, {
        url      = url,
        method   = "PROPFIND",
        headers  = {
            ["Content-Type"]   = "application/xml",
            ["Depth"]          = "1",
            ["Content-Length"] = #PROPFIND_BODY,
        },
        user     = user,
        password = pass,
        source   = ltn12.source.string(PROPFIND_BODY),
        sink     = socketutil.table_sink(sink),
    })
    socketutil:reset_timeout()
    if not ok or not response or not headers or code ~= 207 then
        local status = ok and response and type(code) == "number" and code or nil
        logger.dbg("SettingSync: PROPFIND failed", status or "network error")
        return nil, status
    end

    local self_path = decodedPath(url)
    local result = { files = {}, folders = {} }
    -- Servers may use a prefix or a default DAV namespace, and absolute
    -- URLs or paths. Compare decoded paths so the folder itself never appears.
    local xml = table.concat(sink):gsub("(<%/?)[%w_.%-]+:", "%1")
    local complete = xml:find("<multistatus[%s>]") ~= nil and xml:find("</multistatus>") ~= nil
    local found_self = false
    for item in xml:gmatch("<response%f[%s>][^>]*>(.-)</response>") do
        local href = item:match("<href[^>]*>%s*(.-)%s*</href>")
        local path = href and decodedPath(util.htmlEntitiesToUtf8(href))
        local is_folder = item:find("<collection[%s/>]")
        local status = item:match("<status[^>]*>%s*HTTP/[%d.]+%s+(%d%d%d)")
        if not path or not item:find("<resourcetype[%s/>]") or (status and status:sub(1, 1) ~= "2") then
            complete = false
        elseif path == self_path then
            found_self = is_folder ~= nil
        else
            local name = path:sub(#self_path + 2)
            if path:sub(1, #self_path + 1) == self_path .. "/" and Devices.isValidName(name) then
                table.insert(is_folder and result.folders or result.files, name)
            else
                complete = false
            end
        end
    end
    return result, complete and found_self
end

--- Return sorted profile names and whether the list is complete. A missing
-- devices/ collection is normal before the first upload.
function Devices.listFromCloud(server)
    local WebDavApi = require("webdavapi")
    local base_url = WebDavApi:getJoinedPath(server.address, server.url or "")
    local url = WebDavApi:getJoinedPath(base_url, "devices")
    local listing, complete = propfindNames(url, server.username, server.password)
    if not listing then return {}, complete == 404 end
    table.sort(listing.folders)
    return listing.folders, complete
end

--- List what a device has uploaded, as remote names relative to its folder
--- ("gestures.lua", "plugin_settings/xray.lua"). Sub-folders are walked
--- within a request budget. The second result is false for incomplete counts.
function Devices.listUploads(server, device_name)
    local WebDavApi = require("webdavapi")
    local base_url = WebDavApi:getJoinedPath(server.address, server.url or "")
    local device_url = WebDavApi:getJoinedPath(base_url, Devices.remotePath(device_name, ""))

    local files, budget, complete = {}, 8, true
    local function walk(url, prefix)
        if budget <= 0 then
            complete = false
            return
        end
        budget = budget - 1
        local listing, ok = propfindNames(url, server.username, server.password)
        if not listing or not ok then complete = false end
        if not listing then return end
        for _, name in ipairs(listing.files) do
            if name:match("%.lua$") then table.insert(files, prefix .. name) end
        end
        for _, name in ipairs(listing.folders) do
            if prefix ~= "" or name == "plugin_settings" then
                walk(WebDavApi:getJoinedPath(url, name), prefix .. name .. "/")
            end
        end
    end
    walk(device_url, "")

    table.sort(files)
    return files, complete
end

return Devices
