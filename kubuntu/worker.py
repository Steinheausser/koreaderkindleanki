#!/usr/bin/env python3
"""Always-on headless AnkiWeb <-> Kindle Anki sync worker for the Kubuntu UGREEN SSD.

Single-source-of-truth architecture:
  Phone / Web / Windows Anki / CLI  <-->  AnkiWeb  <-->  Kubuntu Worker  <-->  Syncthing  <-->  Kindle

Watches:
  - /mnt/ugreen-ssd/Anki/anki-kindle/reviews/*.jsonl  (Kindle answers via Syncthing)
  - /mnt/ugreen-ssd/Anki/worker/trigger               (optional instant poke from PC / CLI)
  - AnkiWeb sync_status() every ANKI_ANKIWEB_POLL_SECS (default 120s)

On change (or every 15 min for day rollover / queue refresh):
  1. Archives received Kindle review logs into /mnt/ugreen-ssd/Anki/kindle-inbox/.
  2. Pulls latest changes from AnkiWeb via official col.sync_collection() (never auto-overwrites on FULL_SYNC).
  3. Applies unapplied Kindle answers to /mnt/ugreen-ssd/Anki/Anki2/User 1/collection.anki2.
  4. If Kindle answers were applied, immediately pushes them back to AnkiWeb so PC & phone get them right away.
  5. Renders any missing MathJax formulas to SVG via Node.js (math_node.js + tex-svg-full.js).
  6. Exports a Format 3 pack to /mnt/ugreen-ssd/Anki/anki-kindle/pack/ and nudges Kubuntu's Syncthing.
"""

from __future__ import annotations

import fcntl
import json
import os
import pickle
import shutil
import sqlite3
import subprocess
import sys
import time
import types

HERE = os.path.dirname(os.path.abspath(__file__))
BASE = os.environ.get("ANKI_KUBUNTU_BASE", "/mnt/ugreen-ssd/Anki")
ANKI2 = os.path.join(BASE, "Anki2")
PROFILE = os.environ.get("ANKI_PROFILE", "User 1")
COL_PATH = os.path.join(ANKI2, PROFILE, "collection.anki2")
PREFS_PATH = os.path.join(ANKI2, "prefs21.db")
EXCHANGE = os.path.join(BASE, "anki-kindle")
INBOX = os.path.join(BASE, "kindle-inbox")
USER_FILES = os.path.join(BASE, "user_files")
LOCK_PATH = os.path.join(HERE, "sync.lock")
TRIGGER_PATH = os.path.join(HERE, "trigger")
DAYS_AHEAD = int(os.environ.get("ANKI_DAYS_AHEAD", "4"))
POLL_SECS = 2.0
ANKIWEB_POLL_SECS = float(os.environ.get("ANKI_ANKIWEB_POLL_SECS", "120"))
PERIODIC_SECS = float(os.environ.get("ANKI_PERIODIC_SECS", "900"))
ANKIWEB_SYNC_ENABLED = os.environ.get("ANKI_ANKIWEB_SYNC", "1").strip().lower() not in ("0", "false", "no")

# Load kindle_review submodules without importing __init__.py (which imports aqt)
kr_pkg = types.ModuleType("kindle_review")
kr_pkg.__path__ = [os.path.join(HERE, "kindle_review")]
sys.modules["kindle_review"] = kr_pkg

from anki.collection import Collection  # noqa: E402
from anki.sync import SyncAuth, SyncOutput, SyncStatus  # noqa: E402
from kindle_review import common, export, importer, mathrender, stnudge  # noqa: E402


class NodeMathRenderer:
    """Headless Node.js MathJax SVG renderer matching mathrender.MathRenderer's interface."""

    def __init__(self, script_path: str, vendor_js: str) -> None:
        self.script = script_path
        self.vendor_js = vendor_js

    def render_missing(self, formulas, cache: mathrender.MathCache, batch: int = 200) -> int:
        todo: dict[str, tuple[bool, str]] = {}
        for display, tex in formulas:
            tex = mathrender._unescape_tex(tex)
            key = mathrender.math_key(display, tex)
            if not cache.has(key):
                todo[key] = (display, tex)
        if not todo:
            return 0
        keys = list(todo)
        for i in range(0, len(keys), batch):
            chunk = keys[i:i + batch]
            items = [[todo[k][0], todo[k][1]] for k in chunk]
            res = subprocess.run(
                ["node", self.script, self.vendor_js],
                input=json.dumps(items),
                capture_output=True,
                text=True,
                timeout=120,
                check=True,
            )
            results = json.loads(res.stdout)
            for key, item in zip(chunk, results):
                cache.store(key, (item or {}).get("svg"), (item or {}).get("error"))
        cache.save()
        return len(todo)


def load_sync_auth() -> tuple[SyncAuth | None, bool, str | None]:
    """Read AnkiWeb sync credentials from prefs21.db without ever logging secrets."""
    if not ANKIWEB_SYNC_ENABLED:
        return None, False, "disabled"
    if not os.path.isfile(PREFS_PATH):
        return None, False, f"prefs21.db missing at {PREFS_PATH}"
    try:
        con = sqlite3.connect(PREFS_PATH, timeout=10)
        try:
            row = con.execute("SELECT data FROM profiles WHERE name = ?", (PROFILE,)).fetchone()
        finally:
            con.close()
        if not row:
            return None, False, f"profile {PROFILE!r} not found in prefs21.db"
        pdata = pickle.loads(row[0])
        hkey = pdata.get("syncKey")
        if not hkey:
            return None, False, f"no syncKey for profile {PROFILE!r}"
        endpoint = pdata.get("currentSyncUrl") or ""
        sync_media = bool(pdata.get("syncMedia", True))
        return SyncAuth(hkey=hkey, endpoint=endpoint, io_timeout_secs=60), sync_media, None
    except Exception as e:
        return None, False, f"auth load error: {e}"


def _wait_media_sync(col: Collection, timeout_s: float = 45.0) -> None:
    """Wait briefly for background Rust media sync to settle before closing the collection."""
    status_fn = getattr(col, "media_sync_status", None)
    if not callable(status_fn):
        return
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            st = status_fn()
            if not getattr(st, "active", False):
                return
        except Exception:
            return
        time.sleep(0.3)


def sync_ankiweb(col: Collection, auth: SyncAuth | None, sync_media: bool = True) -> tuple[str, bool]:
    """Sync collection with AnkiWeb. Never auto-overwrites on FULL_SYNC.

    Returns (status_label, changed_bool).
    """
    if auth is None:
        return "skipped", False
    try:
        out = col.sync_collection(auth, sync_media=sync_media)
        req = out.required
        if req == SyncOutput.ChangesRequired.NO_CHANGES:
            return "up_to_date", False
        if req == SyncOutput.ChangesRequired.NORMAL_SYNC:
            if sync_media:
                try:
                    col.sync_media(auth)
                    _wait_media_sync(col)
                except Exception as me:
                    print(f"anki-worker: media sync warning: {me}", flush=True)
            return "synced", True
        req_name = SyncOutput.ChangesRequired.Name(req)
        print(
            f"anki-worker: AnkiWeb requires {req_name} — refusing to auto-overwrite. "
            "Resolve once manually or re-mirror from PC.",
            flush=True,
        )
        return f"blocked:{req_name}", False
    except Exception as e:
        print(f"anki-worker: AnkiWeb sync error: {e}", flush=True)
        return f"error:{type(e).__name__}", False


def check_ankiweb_needed() -> str:
    """Lightweight check whether AnkiWeb has pending normal-sync changes."""
    auth, _, err = load_sync_auth()
    if auth is None or not os.path.isfile(COL_PATH):
        return "skip"
    with open(LOCK_PATH, "w") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        col = Collection(COL_PATH)
        try:
            st = col.sync_status(auth)
            return SyncStatus.Required.Name(st.required)
        except Exception as e:
            print(f"anki-worker: sync_status check failed: {e}", flush=True)
            return "error"
        finally:
            col.close()


def archive_reviews() -> None:
    """Copy every review log from exchange/reviews into kindle-inbox so backups are always preserved."""
    os.makedirs(INBOX, exist_ok=True)
    rdir = os.path.join(EXCHANGE, common.REVIEWS_DIR)
    if not os.path.isdir(rdir):
        return
    for name in os.listdir(rdir):
        if not name.endswith(".jsonl"):
            continue
        src = os.path.join(rdir, name)
        dst = os.path.join(INBOX, name)
        try:
            if not os.path.isfile(dst) or os.path.getsize(dst) != os.path.getsize(src):
                tmp = dst + ".tmp"
                shutil.copyfile(src, tmp)
                os.replace(tmp, dst)
        except OSError:
            pass


def run_once(renderer: NodeMathRenderer, reason: str = "manual") -> None:
    os.makedirs(USER_FILES, exist_ok=True)
    os.makedirs(HERE, exist_ok=True)
    with open(LOCK_PATH, "w") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        if not os.path.isfile(COL_PATH):
            print(f"anki-worker: waiting for collection at {COL_PATH}", flush=True)
            return
        archive_reviews()
        auth, pref_media, auth_err = load_sync_auth()
        if auth is None and auth_err and auth_err != "disabled":
            print(f"anki-worker: AnkiWeb auth unavailable ({auth_err})", flush=True)

        col = Collection(COL_PATH)
        try:
            # 1. Pull latest changes from AnkiWeb BEFORE applying Kindle answers
            pull_status, pulled = sync_ankiweb(col, auth, sync_media=pref_media)

            # 2. Apply any new Kindle answers
            ledger = importer.Ledger(os.path.join(USER_FILES, "ledger.json"))
            res = importer.apply_entries(col, EXCHANGE, ledger)
            applied_ids = importer.write_ack(EXCHANGE, ledger)

            # 3. If Kindle answers were applied and AnkiWeb isn't blocked, push right back to AnkiWeb
            push_status = "none"
            if res.applied > 0 and auth is not None and not pull_status.startswith("blocked:"):
                push_status, _ = sync_ankiweb(col, auth, sync_media=pref_media)

            # 4. Export Format 3 pack for Kindle
            render_cache = export.RenderCache(os.path.join(USER_FILES, "render_cache.json"))
            data = export.collect(col, DAYS_AHEAD, render_cache)
            math_cache = mathrender.MathCache(os.path.join(USER_FILES, "mathcache"))
            try:
                rendered = renderer.render_missing(export.all_math(data), math_cache)
            except Exception as e:
                rendered = 0
                print(f"anki-worker: math render warning: {e}", flush=True)

            bundle_cache_path = os.path.join(USER_FILES, "bundle_cache.json")
            stats = export.write_pack(col, data, EXCHANGE, math_cache, applied_ids, bundle_cache_path)

            changed = (
                not stats.get("unchanged")
                or stats.get("media_copied")
                or res.applied
                or res.skipped
                or pulled
            )
            if changed:
                try:
                    msg = stnudge.scan(EXCHANGE)
                except Exception as e:
                    msg = f"nudge err: {e}"
                print(
                    f"anki-worker[{reason}]: pull={pull_status} applied={res.applied} "
                    f"skipped={len(res.skipped)} push={push_status} cards={stats['cards']} "
                    f"math_new={rendered} unchanged={stats.get('unchanged')} | {msg}",
                    flush=True,
                )
        finally:
            col.close()


def trigger_mtime() -> float:
    try:
        return os.path.getmtime(TRIGGER_PATH)
    except OSError:
        return 0.0


def main() -> None:
    once = "--once" in sys.argv
    renderer = NodeMathRenderer(
        os.path.join(HERE, "math_node.js"),
        os.path.join(HERE, "kindle_review", "vendor", "tex-svg-full.js"),
    )
    if once:
        run_once(renderer, reason="once")
        return

    print(
        f"anki-worker: starting (col={COL_PATH}, exchange={EXCHANGE}, "
        f"ankiweb_sync={ANKIWEB_SYNC_ENABLED}, poll={ANKIWEB_POLL_SECS}s)",
        flush=True,
    )
    last_rev = common.snapshot_reviews(EXCHANGE)
    last_trig = trigger_mtime()
    last_run = 0.0
    last_aw_check = 0.0

    # Initial run on startup
    try:
        run_once(renderer, reason="startup")
        last_run = time.time()
        last_aw_check = last_run
    except Exception as e:
        print(f"anki-worker: initial run failed: {e}", flush=True)

    while True:
        time.sleep(POLL_SECS)
        cur_rev = common.snapshot_reviews(EXCHANGE)
        cur_trig = trigger_mtime()
        now = time.time()
        reason = None
        if common.reviews_changed(last_rev, cur_rev):
            time.sleep(2.0)  # debounce Syncthing burst
            cur_rev = common.snapshot_reviews(EXCHANGE)
            reason = "reviews"
        elif cur_trig != last_trig:
            reason = "trigger"
        elif ANKIWEB_SYNC_ENABLED and (now - last_aw_check >= ANKIWEB_POLL_SECS):
            last_aw_check = now
            st = check_ankiweb_needed()
            if st == "NORMAL_SYNC":
                reason = "ankiweb-change"
            elif st == "FULL_SYNC":
                print("anki-worker: AnkiWeb poll detected FULL_SYNC required (manual resolution needed)", flush=True)
        elif now - last_run >= PERIODIC_SECS:
            reason = "periodic"

        if reason:
            last_rev = cur_rev
            last_trig = cur_trig
            last_run = time.time()
            last_aw_check = last_run
            try:
                run_once(renderer, reason=reason)
            except Exception as e:
                print(f"anki-worker: run ({reason}) failed: {e}", flush=True)


if __name__ == "__main__":
    main()
