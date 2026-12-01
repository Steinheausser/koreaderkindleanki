"""Mirror Windows/PC Anki2 collection safely to the Kubuntu UGREEN SSD over SSH,
and pull any archived remote Kindle review logs from Kubuntu back to the PC.

Stdlib-only (works on both Windows Anki Desktop and Linux/WSL without rsync).
"""

from __future__ import annotations

import io
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import threading

DEFAULT_HOSTS = ["192.168.1.200", "192.168.1.201", "100.122.93.46"]
DEFAULT_USER = "rinnishakz"
DEFAULT_REMOTE_BASE = "/mnt/ugreen-ssd/Anki"


def find_reachable_host(hosts: list[str] | None = None, port: int = 22) -> str | None:
    for idx, host in enumerate(hosts or DEFAULT_HOSTS):
        timeout = 0.5 if idx < 2 else 1.5
        s = socket.socket()
        s.settimeout(timeout)
        try:
            s.connect((host, port))
            s.close()
            return host
        except OSError:
            s.close()
    return None


def _resolve_ssh() -> str:
    found = shutil.which("ssh")
    if found:
        return found
    if sys.platform == "win32":
        win_ssh = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32", "OpenSSH", "ssh.exe")
        if os.path.isfile(win_ssh):
            return win_ssh
    return "ssh"


def _ssh_base_cmd(host: str, user: str, key_path: str | None = None) -> list[str]:
    cmd = [
        _resolve_ssh(),
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=5",
        "-o", "StrictHostKeyChecking=accept-new",
    ]
    if not key_path:
        default_key = os.path.join(os.path.expanduser("~"), ".ssh", "id_ed25519")
        if os.path.isfile(default_key):
            key_path = default_key
    if key_path and os.path.isfile(key_path):
        cmd += ["-i", key_path, "-o", "IdentitiesOnly=yes"]
    cmd.append(f"{user}@{host}")
    return cmd


def _subprocess_kwargs() -> dict:
    kw: dict = {}
    if sys.platform == "win32":
        si = subprocess.STARTUPINFO()
        si.dwFlags |= subprocess.STARTF_USESHOWWINDOW
        kw["startupinfo"] = si
        kw["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    return kw


def pull_kindle_inbox(local_reviews_dir: str, host: str, user: str = DEFAULT_USER,
                      remote_base: str = DEFAULT_REMOTE_BASE, key_path: str | None = None) -> int:
    """Pull any *.jsonl review logs from Kubuntu's kindle-inbox that aren't already in local_reviews_dir."""
    os.makedirs(local_reviews_dir, exist_ok=True)
    inbox = f"{remote_base}/kindle-inbox"
    cmd = _ssh_base_cmd(host, user, key_path) + [
        f"if [ -d '{inbox}' ]; then tar -cf - -C '{inbox}' . ; fi"
    ]
    res = subprocess.run(cmd, capture_output=True, timeout=30, **_subprocess_kwargs())
    if res.returncode != 0 or not res.stdout:
        return 0
    pulled = 0
    with tarfile.open(fileobj=io.BytesIO(res.stdout), mode="r:*") as tf:
        for member in tf.getmembers():
            if not member.isfile():
                continue
            name = os.path.basename(member.name)
            if not name.endswith(".jsonl"):
                continue
            data = tf.extractfile(member).read()
            dst = os.path.join(local_reviews_dir, name)
            if os.path.isfile(dst) and os.path.getsize(dst) == len(data):
                continue
            tmp = dst + ".tmp"
            with open(tmp, "wb") as f:
                f.write(data)
            os.replace(tmp, dst)
            pulled += 1
    return pulled


def _sqlite_snapshot(src: str, dst: str) -> None:
    """Create a crash-consistent snapshot of an SQLite DB even while Anki has it open."""
    src_con = sqlite3.connect(src, timeout=15)
    try:
        dst_con = sqlite3.connect(dst)
        try:
            src_con.backup(dst_con)
        finally:
            dst_con.close()
    finally:
        src_con.close()


def _remote_media_sizes(host: str, user: str, remote_media: str, key_path: str | None) -> dict[str, int]:
    import base64
    py = (
        f"import os,json\nd={remote_media!r}\n"
        "print(json.dumps({n:os.path.getsize(os.path.join(d,n)) "
        "for n in os.listdir(d) if os.path.isfile(os.path.join(d,n))}) if os.path.isdir(d) else '{}')\n"
    )
    b64 = base64.b64encode(py.encode("utf-8")).decode("ascii")
    cmd = _ssh_base_cmd(host, user, key_path) + [f"python3 -c 'import base64;exec(base64.b64decode(\"{b64}\"))'"]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=20, **_subprocess_kwargs())
    if res.returncode != 0:
        return {}
    try:
        return json.loads(res.stdout.strip() or "{}")
    except ValueError:
        return {}


def mirror_anki2(anki2_dir: str, profile: str = "User 1", host: str | None = None,
                 hosts: list[str] | None = None, user: str = DEFAULT_USER,
                 remote_base: str = DEFAULT_REMOTE_BASE, key_path: str | None = None,
                 trigger_worker: bool = True) -> dict:
    """Safely snapshot and mirror Anki2 collection + incremental media to Kubuntu UGREEN SSD over SSH."""
    target = host or find_reachable_host(hosts)
    if not target:
        return {"ok": False, "error": "Kubuntu unreachable on LAN/Tailscale"}

    prof_dir = os.path.join(anki2_dir, profile)
    col_src = os.path.join(prof_dir, "collection.anki2")
    if not os.path.isfile(col_src):
        return {"ok": False, "error": f"collection not found: {col_src}"}

    remote_anki2 = f"{remote_base}/Anki2"
    remote_prof = f"{remote_anki2}/{profile}"
    remote_media = f"{remote_prof}/collection.media"

    # Build a tar stream containing:
    # 1. Crash-consistent SQLite snapshots of collection.anki2 & prefs21.db (written to .mirror.tmp then atomic mv!)
    # 2. Any new/changed files in collection.media/
    tmp_dir = tempfile.mkdtemp(prefix="anki_mirror_")
    try:
        col_snap = os.path.join(tmp_dir, "collection.anki2")
        _sqlite_snapshot(col_src, col_snap)

        prefs_src = os.path.join(anki2_dir, "prefs21.db")
        prefs_snap = None
        if os.path.isfile(prefs_src):
            prefs_snap = os.path.join(tmp_dir, "prefs21.db")
            _sqlite_snapshot(prefs_src, prefs_snap)

        local_media = os.path.join(prof_dir, "collection.media")
        remote_sizes = _remote_media_sizes(target, user, remote_media, key_path)
        changed_media: list[tuple[str, str]] = []
        if os.path.isdir(local_media):
            for name in os.listdir(local_media):
                p = os.path.join(local_media, name)
                if os.path.isfile(p) and remote_sizes.get(name) != os.path.getsize(p):
                    changed_media.append((name, p))

        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz", compresslevel=5) as tf:
            tf.add(col_snap, arcname=f"{profile}/collection.anki2.mirror.tmp")
            if prefs_snap:
                tf.add(prefs_snap, arcname="prefs21.db.mirror.tmp")
            for name, p in changed_media:
                tf.add(p, arcname=f"{profile}/collection.media/{name}")
        payload = buf.getvalue()

        # Extract atomically on Kubuntu; hold worker lockfile so worker never reads mid-replace.
        lock = f"{remote_base}/worker/sync.lock"
        trig = f"{remote_base}/worker/trigger"
        remote_script = (
            f"set -e; mkdir -p '{remote_media}' '{remote_base}/worker'; "
            f"exec 9>'{lock}'; flock 9; "
            f"tar -xzf - -C '{remote_anki2}'; "
            f"rm -f '{remote_prof}/collection.anki2-wal' '{remote_prof}/collection.anki2-shm'; "
            f"mv -f '{remote_prof}/collection.anki2.mirror.tmp' '{remote_prof}/collection.anki2'; "
            f"if [ -f '{remote_anki2}/prefs21.db.mirror.tmp' ]; then "
            f"  mv -f '{remote_anki2}/prefs21.db.mirror.tmp' '{remote_anki2}/prefs21.db'; fi; "
            + (f"date +%s > '{trig}'; " if trigger_worker else "")
        )
        cmd = _ssh_base_cmd(target, user, key_path) + [remote_script]
        res = subprocess.run(cmd, input=payload, capture_output=True, timeout=120, **_subprocess_kwargs())
        if res.returncode != 0:
            return {"ok": False, "host": target, "error": res.stderr.decode("utf-8", "replace").strip()}
        return {
            "ok": True,
            "host": target,
            "bytes": len(payload),
            "media_uploaded": len(changed_media),
        }
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def mirror_async(anki2_dir: str, profile: str = "User 1", hosts: list[str] | None = None,
                 user: str = DEFAULT_USER, remote_base: str = DEFAULT_REMOTE_BASE,
                 key_path: str | None = None, log_path: str | None = None) -> None:
    def _log(msg: str) -> None:
        print(msg)
        if log_path:
            try:
                import time as _t
                os.makedirs(os.path.dirname(os.path.abspath(log_path)), exist_ok=True)
                with open(log_path, "a", encoding="utf-8") as f:
                    f.write(f"{_t.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
            except OSError:
                pass

    def work() -> None:
        try:
            r = mirror_anki2(anki2_dir, profile=profile, hosts=hosts, user=user,
                             remote_base=remote_base, key_path=key_path)
            _log(f"kindle_review: kubuntu mirror: {r}")
        except Exception as e:
            _log(f"kindle_review: kubuntu mirror failed: {e!r}")

    threading.Thread(target=work, daemon=True).start()


if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser(description="Mirror Anki2 collection to Kubuntu UGREEN SSD over SSH.")
    ap.add_argument("--anki2", required=True, help="Local Anki2 directory")
    ap.add_argument("--profile", default="User 1")
    ap.add_argument("--reviews", default="", help="Local anki-kindle/reviews dir to pull remote logs into")
    ap.add_argument("--host", default="")
    ap.add_argument("--user", default=DEFAULT_USER)
    ap.add_argument("--remote-base", default=DEFAULT_REMOTE_BASE)
    ap.add_argument("--key", default="")
    args = ap.parse_args()
    h = args.host or find_reachable_host()
    if not h:
        print("ERROR: Kubuntu unreachable")
        sys.exit(1)
    if args.reviews:
        n = pull_kindle_inbox(args.reviews, h, args.user, args.remote_base, args.key or None)
        print(f"Pulled {n} remote review log(s) from Kubuntu ({h})")
    res = mirror_anki2(args.anki2, args.profile, host=h, user=args.user,
                       remote_base=args.remote_base, key_path=args.key or None)
    print(json.dumps(res))
    sys.exit(0 if res.get("ok") else 1)
