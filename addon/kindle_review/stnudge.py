"""Best-effort nudge of the local Syncthing: rescan the exchange folder right after we wrote to it.

Without it Syncthing's fs-watcher waits ~10 s before sending. Everything here is optional and silent on failure.
No aqt imports: plain stdlib, so it can be unit-tested.
"""

from __future__ import annotations

import os
import ssl
import sys
import threading
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET


def _norm(path: str) -> str:
    return os.path.normcase(os.path.abspath(os.path.expanduser(path.strip())))


def parse_config(xml_text: str, folder: str) -> tuple[str, str, str] | None:
    """(base_url, api_key, folder_id) for the Syncthing folder whose path is `folder`, else None."""
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError:
        return None
    gui = root.find("gui")
    if gui is None:
        return None
    address = (gui.findtext("address") or "").strip()
    api_key = (gui.findtext("apikey") or "").strip()
    if not address or not api_key:
        return None
    host, sep, port = address.rpartition(":")
    if not sep:
        host, port = address, ""
    host = host.strip("[]")
    if host in ("", "0.0.0.0", "::", "*"):
        host = "127.0.0.1"
    elif ":" in host:
        host = "[%s]" % host  # IPv6 literal
    scheme = "https" if (gui.get("tls") or "").lower() == "true" else "http"
    base = "%s://%s%s" % (scheme, host, ":" + port if port else "")
    want = _norm(folder)
    for el in root.findall("folder"):
        path, fid = el.get("path"), el.get("id")
        if path and fid and _norm(path) == want:
            return base, api_key, fid
    return None


def config_candidates(explicit: str = "") -> list[str]:
    """Possible config.xml paths, the explicitly configured one first."""
    out = []
    explicit = (explicit or "").strip()
    if explicit:
        p = os.path.expanduser(explicit)
        out.append(p if p.lower().endswith(".xml") else os.path.join(p, "config.xml"))
    env = os.environ
    home = os.path.expanduser("~")
    if sys.platform == "win32":
        local = env.get("LOCALAPPDATA") or os.path.join(home, "AppData", "Local")
        roaming = env.get("APPDATA") or os.path.join(home, "AppData", "Roaming")
        scoop = env.get("SCOOP") or os.path.join(home, "scoop")
        dirs = [os.path.join(local, "Syncthing"),
                # SyncTrayzor runs its own Syncthing with its own home: installed, or portable via Scoop
                os.path.join(local, "SyncTrayzor", "syncthing"),
                os.path.join(roaming, "SyncTrayzor", "syncthing"),
                os.path.join(scoop, "persist", "synctrayzor", "data", "syncthing")]
    elif sys.platform == "darwin":
        dirs = [os.path.join(home, "Library", "Application Support", "Syncthing")]
    else:
        dirs = [os.path.join(env.get("XDG_STATE_HOME") or os.path.join(home, ".local", "state"), "syncthing"),
                os.path.join(home, ".local", "state", "syncthing"),
                os.path.join(home, ".config", "syncthing")]
    out += [os.path.join(d, "config.xml") for d in dirs]
    return out


def scan(folder: str, explicit: str = "") -> str:
    """POST /rest/db/scan for `folder`; returns a short status line. Raises on failure."""
    for path in config_candidates(explicit):
        if not os.path.isfile(path):
            continue
        with open(path, encoding="utf-8") as f:
            found = parse_config(f.read(), folder)
        if found:
            base, key, fid = found
            req = urllib.request.Request(
                "%s/rest/db/scan?folder=%s" % (base, urllib.parse.quote(fid, safe="")),
                data=b"", method="POST", headers={"X-API-Key": key})
            ctx = None
            if base.startswith("https"):
                ctx = ssl.create_default_context()
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
            with urllib.request.urlopen(req, timeout=2, context=ctx) as r:
                return "scan requested for folder %r (HTTP %s)" % (fid, r.status)
    return "no Syncthing config with this folder found"


def nudge(folder: str, explicit: str = "") -> None:
    """Fire-and-forget scan request in a daemon thread; never raises."""
    def work() -> None:
        try:
            print("kindle_review: syncthing:", scan(folder, explicit))
        except Exception as e:
            print("kindle_review: syncthing nudge failed:", e)

    threading.Thread(target=work, daemon=True).start()
