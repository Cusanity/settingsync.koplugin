"""Run from the plugin root with LuaJIT, LuaSocket, WsgiDAV and sibling KOReader."""

from collections import Counter
from io import BytesIO
from pathlib import Path
import socket
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
from wsgiref.simple_server import WSGIRequestHandler, WSGIServer, make_server

from wsgidav.wsgidav_app import WsgiDAVApp


class QuietHandler(WSGIRequestHandler):
    def log_message(self, *args):
        pass


class LoopbackServer(WSGIServer):
    address_family = socket.AF_INET6 if socket.has_ipv6 else socket.AF_INET


def exercise(work, adapter):
    cloud = work / "cloud"
    backup = cloud / "Sync Folder"
    backup.mkdir(parents=True)
    extra = cloud / "Nested" / "devices"
    nested = extra / "Kobo" / "plugin_settings" / "One Two"
    nested.mkdir(parents=True)
    (nested / "example.lua").write_bytes(b"return {}")
    (nested / "ignore.txt").write_bytes(b"")
    deep = extra / "Large" / "plugin_settings"
    for _ in range(9):
        deep.mkdir(parents=True)
        (deep / "group.lua").write_bytes(b"return {}")
        deep = deep / "next"
    app = WsgiDAVApp({
        "provider_mapping": {"/": str(cloud)},
        "simple_dc": {"user_mapping": {"*": True}},
        "verbose": 0,
    })
    requests = Counter()

    def endpoint(environ, start_response):
        method, path = environ["REQUEST_METHOD"], environ["PATH_INFO"]
        requests[method, path] += 1
        attempt = requests[method, path]
        if method == "PUT":
            # Give WsgiDAV a length-limited stream like production WSGI servers.
            environ["wsgi.input"] = BytesIO(environ["wsgi.input"].read(int(environ["CONTENT_LENGTH"])))
        if (method == "PUT" and attempt == 1) or path == "/Offline/devices/":
            start_response("503 Service Unavailable", [])
            return [b"try later"]
        if method == "GET" and attempt == 2:
            # A success status with only a fragment of the advertised body.
            start_response("200 OK", [("Content-Length", "40")])
            return [b"return {"]
        if path == "/Partial/devices/":
            start_response("207 Multi-Status", [("Content-Type", "application/xml")])
            return [b"""<multistatus xmlns="DAV:">
              <response><href>http://example.invalid/Partial/devices/</href>
                <propstat><prop><resourcetype><collection/></resourcetype></prop>
                <status>HTTP/1.1 200 OK</status></propstat></response>
              <response><href>http://example.invalid/Partial/devices/Reader%201/</href>
                <propstat><prop><resourcetype><collection/></resourcetype></prop>
                <status>HTTP/1.1 200 OK</status></propstat></response>
              <response><href>http://example.invalid/Partial/devices/Reader%202/</href>
                <status>HTTP/1.1 503 Unavailable</status></response>
            </multistatus>"""]
        return app(environ, start_response)

    host, url_host = ("::1", "[::1]") if socket.has_ipv6 else ("127.0.0.1", "127.0.0.1")
    with make_server(host, 0, endpoint, server_class=LoopbackServer, handler_class=QuietHandler) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            subprocess.run(["luajit", "tests/webdav.lua", str(work),
                            f"http://{url_host}:{server.server_port}", adapter], check=True, timeout=30)
        finally:
            server.shutdown()
            thread.join()
    stored = backup / "devices" / "Shared + Kobo" / "screen.lua"
    assert stored.read_bytes() == b"return {enabled=false}"
    assert not (work / "temp.lua").exists()
    counts = Counter()
    for (method, path), count in requests.items():
        counts[method] += count
    assert counts == {"GET": 3, "PUT": 4, "MKCOL": 4, "PROPFIND": 25}, counts
    print(adapter, "requests", dict(counts))


if __name__ == "__main__":
    for layout in ("vendored", "v2026.07.2"):
        with TemporaryDirectory(prefix="settingsync-webdav-") as root:
            if layout != "vendored":
                for module in ("apps/cloudstorage/webdavapi", "socketutil", "util"):
                    source = f"{layout}:frontend/{module}.lua"
                    target = Path(root, module + ".lua")
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(subprocess.check_output(["git", "-C", "../koreader", "show", source]))
            exercise(Path(root), layout)
