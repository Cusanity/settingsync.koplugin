"""Build a reproducible SettingSync ZIP in a new file, outside the plugin."""

from hashlib import sha256
from pathlib import Path
import sys
from zipfile import ZipFile, ZipInfo


ROOT = Path(__file__).resolve().parents[1]
FILES = (
    "LICENSE", "README.md", "README_zh.md", "_meta.lua", "main.lua",
    "settingsync_categories.lua", "settingsync_devices.lua", "settingsync_diff.lua",
    "settingsync_gettext.lua", "settingsync_ui.lua", "webdavapi.lua",
    "l10n/zh_CN/koreader.po", "l10n/zh_TW/koreader.po",
)


def build(destination):
    if ROOT in destination.resolve().parents:
        raise ValueError("Use an output path outside the plugin directory")
    with ZipFile(destination, "x") as archive:
        for name in FILES:
            entry = ZipInfo("settingsync.koplugin/" + name)
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, (ROOT / name).read_bytes().replace(b"\r\n", b"\n"))
    with ZipFile(destination) as archive:
        if archive.testzip() is not None:
            raise RuntimeError("Archive verification failed")
    print(sha256(destination.read_bytes()).hexdigest(), destination)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python tests/package_plugin.py OUTPUT.zip")
    build(Path(sys.argv[1]))
