-- Run via tests/webdav.py. Use real HTTP, LuaSocket, KOReader URL helpers
-- and timeouts. Supply only the non-network dependencies of the host.
local work, address, adapter = ...
local frontend = adapter == "vendored" and "../koreader/frontend" or work
package.path = "./?.lua;" .. frontend .. "/?.lua;" .. package.path
local loaded = package.loaded
local function noop() end
loaded.device = {}
loaded.version = { getShortVersion = noop }
loaded["ssl.https"] = {}
loaded["ffi/utf8proc"], loaded["ffi/sha2"], loaded.gettext = {}, {}, {}
loaded["ffi/util"] = {
    template = function() return "SettingSync-Test" end,
    basename = function(path) return path:match("([^/]+)/?$") end,
}
loaded["libs/libkoreader-lfs"] = {
    attributes = function(path, attribute)
        assert(attribute == "size")
        local file = assert(io.open(path, "rb"))
        local size = file:seek("end")
        file:close()
        return size
    end,
}
loaded["document/documentregistry"] = { hasProvider = noop }
loaded.logger = { dbg = noop, warn = noop, info = noop }
G_reader_settings = { isTrue = noop }

local Devices = require("settingsync_devices")
local api = require("webdavapi")
assert((api == loaded["apps/cloudstorage/webdavapi"]) == (adapter ~= "vendored"))
local server = { address = address, url = "/Sync Folder/" }
local profile = "Shared + Kobo"
assert(Devices.isValidName(profile))
for _, invalid in ipairs({ "", " ", ".", "..", "a/b", "a\\b", "x\ny" }) do
    assert(not Devices.isValidName(invalid))
end
local base = api:getJoinedPath(address, server.url)
local remote = api:getJoinedPath(base, Devices.remotePath(profile, "screen.lua"))
assert(remote == address .. "/Sync%20Folder/devices/Shared%20%2B%20Kobo/screen.lua")
local names, complete = Devices.listFromCloud(server)
assert(#names == 0 and complete, "404 before the first backup should be a confirmed empty list")
for _, folder in ipairs({ "devices", "devices/" .. profile }) do
    local url = api:getJoinedPath(base, folder) .. "/"
    local code = api:createFolder(url)
    assert(code == true or code == 201)
    local result, status = api:createFolder(url)
    assert((status or result) == 405, "already-existing collection must retain MKCOL status")
end
local temp = work .. "/temp.lua"
assert(api:downloadFile(remote, nil, nil, temp) == 404)
local payload = "return {enabled=false}"
local file = assert(io.open(temp, "wb"))
assert(file:write(payload))
assert(file:close())
assert(api:uploadFile(remote, nil, nil, temp) == 503)
local status = api:uploadFile(remote, nil, nil, temp)
assert(status == 200 or status == 201)
assert(os.remove(temp))
local interrupted = api:downloadFile(remote, nil, nil, temp)
assert(interrupted ~= 200 and interrupted ~= 404)
assert(os.remove(temp))
local downloaded, etag = api:downloadFile(remote, nil, nil, temp)
assert(downloaded == 200 and etag)
assert(api:uploadFile(remote, nil, nil, temp, '"obsolete"') == 412)
local replaced = api:uploadFile(remote, nil, nil, temp, etag)
assert(replaced == 200 or replaced == 204, replaced)
assert(require("util").readFromFile(temp, "rb") == payload)
assert(os.remove(temp))
local folders = api:listFolder(base, nil, nil, "devices")
assert(#folders == 1 and folders[1].text == profile .. "/")
local socket = require("socket")
local elapsed, uploads = {}
for trial = 1, 5 do
    local start = socket.gettime()
    names, complete = Devices.listFromCloud(server)
    assert(complete and #names == 1 and names[1] == profile)
    uploads, complete = Devices.listUploads(server, profile)
    assert(complete and #uploads == 1 and uploads[1] == "screen.lua")
    elapsed[trial] = (socket.gettime() - start) * 1000
end
table.sort(elapsed)
print(string.format("%s listing (n=5) median %.2f ms, worst %.2f ms", adapter, elapsed[3], elapsed[5]))

server.url = "Offline"
names, complete = Devices.listFromCloud(server)
assert(#names == 0 and complete == false)
server.url = "Partial"
names, complete = Devices.listFromCloud(server)
assert(#names == 1 and names[1] == "Reader 1" and complete == false)
server.url = "Nested"
uploads, complete = Devices.listUploads(server, "Kobo")
assert(complete and #uploads == 1 and uploads[1] == "plugin_settings/One Two/example.lua")
uploads, complete = Devices.listUploads(server, "Large")
assert(#uploads == 7 and complete == false)
