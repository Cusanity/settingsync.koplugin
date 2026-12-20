"""Exercise the package and a reversible 0.1.0 upgrade with disposable host data."""

from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from package_plugin import build, FILES
from run import new_runtime


def verify(root):
    package = root / "candidate.zip"
    repeat = root / "repeat.zip"
    build(package)
    build(repeat)
    assert package.read_bytes() == repeat.read_bytes()
    with ZipFile(package) as archive:
        assert archive.namelist() == ["settingsync.koplugin/" + file for file in FILES]
        archive.extractall(root / "plugins")
    plugin = root / "plugins/settingsync.koplugin"
    subprocess.run([sys.executable, "tests/run.py", str(plugin)], check=True)

    # Load the shipped gettext implementation from the exact installed directory.
    for locale in ("en_US", "zh_Hans", "zh_Hant"):
        lua = new_runtime()
        lua.execute("""
            local root, locale = ...
            package.path = root .. "/plugins/settingsync.koplugin/?.lua"
            package.loaded.datastorage = { getDataDir = function() return root end }
            package.loaded.gettext = { current_lang = locale }
            package.loaded.logger = { info = print, dbg = print, err = error }
            local tr = require("settingsync_gettext")
            local meta = require("_meta")
            assert(meta.version == "0.2.1" and meta.name == nil and meta.fullname)
            assert((tr("Sync now") == "Sync now") == (locale == "en_US"))
            for id in pairs(tr.translation) do
                local function formats(s)
                    local list = {}
                    for token in s:gmatch("%%[ds]") do table.insert(list, token) end
                    return table.concat(list)
                end
                assert(formats(id) == formats(tr(id)), id)
            end
        """, root.as_posix(), locale)

    previous = root / "previous"
    previous.mkdir()
    for name in FILES:
        if name.endswith(".lua"):
            (previous / name).write_bytes(subprocess.check_output(
                ["git", "show", "af35c1a09f4ac84a91ea2c5e4b6d6bf3b13aee29:" + name]))
    lua = new_runtime()
    lua.execute("""
        local root, previous, candidate = ...
        local function selectPlugin(path)
            package.path = path .. "/?.lua;../koreader/frontend/?.lua"
            package.loaded.settingsync_diff = nil
            package.loaded.settingsync_devices = nil
        end
        selectPlugin(previous)
        package.loaded["ffi/util"] = { orderedPairs = pairs }
        local Host = assert(loadfile("tests/host.lua"))(root)
        local h = Host.new({ screen = true }, { night_mode = false, device_id = "local" })
        h.app:syncNow()
        local backup = assert(h.backups["A/screen.lua"])
        for _, path in ipairs({ candidate, previous, candidate }) do
            selectPlugin(path)
            h:launch()
            local settings = h.app.settings
            assert(settings:readSetting("sync_server").url == "backup")
            assert(settings:readSetting("device_name") == "A")
            assert(#h.app:getEnabledCategories() == 1 and h.app:getEnabledCategories()[1].id == "screen")
            assert(G_reader_settings.data.device_id == "local" and G_reader_settings.data.night_mode == false)
            h.app:syncNow()
            assert(h.backups["A/screen.lua"] == backup and #h.puts == 1)
        end
    """, root.as_posix(), previous.as_posix(), plugin.as_posix())
    print("PASS reproducible ZIP, installed translations, upgrade, rollback and re-upgrade")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="settingsync-install-") as temp:
        verify(Path(temp))
