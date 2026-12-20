"""Run the Lua suite from the plugin root with Python 3 and lupa.luajit21."""

import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

from lupa.luajit21 import LuaRuntime


def attributes(path, name):
    file = Path(path)
    if not file.exists():
        return None
    if name == "mode":
        return "directory" if file.is_dir() else "file"
    if name == "modification":
        return int(file.stat().st_mtime)
    if name == "size":
        return file.stat().st_size
    raise ValueError(name)


def mkdir(path):
    try:
        os.mkdir(path)
    except OSError as error:
        return None, str(error)
    return True


def rename(src, dst):
    # KOReader targets support POSIX rename over an existing settings file.
    try:
        os.replace(src, dst)
    except OSError as error:
        return None, str(error)
    return True


def new_runtime():
    lua = LuaRuntime(unpack_returned_tuples=True)
    modules = lua.globals().package.loaded
    lua.globals().os.rename = rename
    modules["json"] = lua.table(decode=lambda s: lua.table_from(json.loads(s), recursive=True))
    # Adapt directory entries to lfs.dir's single-value iterator.
    directory = lua.eval("""
        function(names)
            local i = 0
            return function() i = i + 1 return names[i] end
        end
    """)
    modules["lfs"] = lua.table(
        attributes=attributes, mkdir=mkdir,
        dir=lambda path: directory(lua.table_from(os.listdir(path))),
    )
    return lua


def main():
    lua = new_runtime()
    plugin = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
    with TemporaryDirectory(prefix="settingsync-") as root:
        lua.execute(Path("tests/run.lua").read_text(encoding="utf-8"),
                    Path(root).as_posix(), plugin.as_posix(), name="@tests/run.lua")


if __name__ == "__main__":
    main()
