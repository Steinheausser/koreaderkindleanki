"""Kindle review: offline Anki reviews in KOReader, exchanged through a Syncthing folder.

Imports answers recorded on the Kindle (replayed through Anki's scheduler), then exports a fresh pack of due cards.
"""

from __future__ import annotations

import os

from aqt import gui_hooks, mw

if mw is not None:  # not when the logic modules are imported by tests
    from anki.collection import OpChanges
    from aqt.operations import CollectionOp, QueryOp
    from aqt.qt import QAction, QFileSystemWatcher, QTimer
    from aqt.utils import showWarning, tooltip

    from . import common, export, importer, kubuntu_sync, mathrender, stnudge

    ADDON_DIR = os.path.dirname(os.path.abspath(__file__))
    USER_FILES = os.path.join(ADDON_DIR, "user_files")
    DEBOUNCE_MS = 3000  # Syncthing writes temp files, then renames: wait for the burst to end
    RETRY_MS = 30000    # while reviewing in Anki / another run is in progress
    _state = {"running": False, "renderer": None, "timer": None,
              "watcher": None, "watched": None, "snapshot": {}, "debounce": None}

    def _config() -> dict:
        return mw.addonManager.getConfig(__name__) or {}

    def _done(msg: str | None = None, error: str | None = None, manual: bool = False, notable: bool = False) -> None:
        """Automatic runs only show a tooltip when `notable` (answers imported/skipped) or on error."""
        _state["running"] = False
        _rewatch()
        if error:
            if manual:
                showWarning("Kindle review: " + error)
            else:
                tooltip("Kindle review: " + error, period=6000)
        elif msg and (manual or notable):
            tooltip(msg, period=5000)

    def _plural(n: int, word: str) -> str:
        return "%d %s%s" % (n, word, "" if n == 1 else "s")

    def run(manual: bool = False) -> None:
        cfg = _config()
        folder = (cfg.get("folder") or "").strip()
        if mw.col is None or _state["running"]:
            return
        if not cfg.get("enabled", True) and not manual:
            return
        if not folder or not os.path.isdir(folder):
            if manual:
                showWarning("Kindle review: set \"folder\" in Tools → Add-ons → Kindle review → Config "
                            "to your Syncthing 'anki-kindle' folder.")
            return
        _state["running"] = True
        _rewatch()
        result: dict = {}

        def do_import(col) -> OpChanges:
            ledger = importer.Ledger(os.path.join(USER_FILES, "ledger.json"))
            if cfg.get("kubuntu_mirror"):
                try:
                    hosts = cfg.get("kubuntu_hosts") or kubuntu_sync.DEFAULT_HOSTS
                    user = cfg.get("kubuntu_user") or kubuntu_sync.DEFAULT_USER
                    rbase = cfg.get("kubuntu_remote_base") or kubuntu_sync.DEFAULT_REMOTE_BASE
                    host = kubuntu_sync.find_reachable_host(hosts)
                    if host:
                        kubuntu_sync.pull_kindle_inbox(
                            os.path.join(folder, common.REVIEWS_DIR), host, user, rbase)
                except Exception as e:
                    print("kindle_review: pull kindle-inbox failed:", e)

            def backup() -> None:
                col.create_backup(backup_folder=mw.pm.backupFolder(), force=True, wait_for_completion=True)

            def ack_state() -> tuple:
                ack = common.read_json(os.path.join(folder, common.ACK_FILE), None)
                return (ack.get("applied"), ack.get("skipped")) if isinstance(ack, dict) else None

            before = ack_state()
            res = importer.apply_entries(col, folder, ledger, backup)
            result["import"] = res
            if cfg.get("kubuntu_mirror") and cfg.get("kubuntu_only_pack_writer"):
                result["applied_ids"] = []
                result["ack_changed"] = False
            else:
                result["applied_ids"] = importer.write_ack(folder, ledger)
                result["ack_changed"] = ack_state() != before
            return OpChanges(card=True, study_queues=True, browser_table=True)

        def _kick_kubuntu_mirror() -> None:
            if not cfg.get("kubuntu_mirror"):
                return
            anki2_dir = mw.pm.base
            profile = mw.pm.name or "User 1"
            kubuntu_sync.mirror_async(
                anki2_dir,
                profile=profile,
                hosts=cfg.get("kubuntu_hosts") or kubuntu_sync.DEFAULT_HOSTS,
                user=cfg.get("kubuntu_user") or kubuntu_sync.DEFAULT_USER,
                remote_base=cfg.get("kubuntu_remote_base") or kubuntu_sync.DEFAULT_REMOTE_BASE,
                log_path=os.path.join(USER_FILES, "kubuntu_mirror.log"),
            )

        def after_import(_changes) -> None:
            if cfg.get("kubuntu_mirror") and cfg.get("kubuntu_only_pack_writer"):
                res: importer.ImportResult = result["import"]
                _kick_kubuntu_mirror()
                parts = []
                if res.applied:
                    parts.append("Kindle: %s applied in Anki" % _plural(res.applied, "answer"))
                if res.skipped:
                    reasons = "; ".join(sorted(set(res.skipped.values())))
                    parts.append("%s skipped (%s)" % (
                        _plural(len(res.skipped), "answer" if res.applied else "Kindle answer"), reasons))
                if not parts:
                    parts.append("Kindle: mirrored Anki to Kubuntu")
                else:
                    parts.append("mirroring to Kubuntu")
                _done(" · ".join(parts), manual=manual, notable=bool(res.applied or res.skipped or res.errors))
                if res.applied and cfg.get("sync_after_import", True) and mw.pm.sync_auth():
                    mw.on_sync_button_clicked()
                return
            render_cache = export.RenderCache(os.path.join(USER_FILES, "render_cache.json"))
            QueryOp(parent=mw, op=lambda col: export.collect(col, int(cfg.get("days_ahead", 4)), render_cache),
                    success=after_collect).failure(fail).run_in_background()

        def after_collect(data) -> None:
            cache = mathrender.MathCache(os.path.join(USER_FILES, "mathcache"))
            try:
                if _state["renderer"] is None:
                    _state["renderer"] = mathrender.MathRenderer(os.path.join(ADDON_DIR, "vendor"))
                _state["renderer"].render_missing(export.all_math(data), cache)
            except Exception as e:  # math stays as TeX source on the Kindle
                result["math_error"] = str(e)
            bundle_cache_path = os.path.join(USER_FILES, "bundle_cache.json")
            QueryOp(parent=mw,
                    op=lambda col: export.write_pack(col, data, folder, cache, result["applied_ids"], bundle_cache_path),
                    success=after_write).failure(fail).run_in_background()

        def after_write(stats) -> None:
            _kick_kubuntu_mirror()
            res: importer.ImportResult = result["import"]
            if not stats.get("unchanged") or stats.get("media_copied") or result.get("ack_changed"):
                stnudge.nudge(folder, str(cfg.get("syncthing_config") or ""))  # send now, not after ~10 s
            parts = []
            if res.applied:
                parts.append("Kindle: %s applied in Anki" % _plural(res.applied, "answer"))
            if res.skipped:
                reasons = "; ".join(sorted(set(res.skipped.values())))
                parts.append("%s skipped (%s)" % (
                    _plural(len(res.skipped), "answer" if res.applied else "Kindle answer"), reasons))
            if res.errors:
                parts.append("unreadable: " + ", ".join(res.errors))
            if not parts:
                parts.append("Kindle: no new answers")
            n = stats["cards"]
            if stats.get("unchanged"):
                parts.append("Kindle cards already up to date (%s)" % _plural(n, "card"))
            else:
                parts.append("%s sent to the Kindle" % _plural(n, "card"))
            if result.get("math_error"):
                parts.append("math not rendered: " + result["math_error"])
            _done(" · ".join(parts), manual=manual, notable=bool(res.applied or res.skipped or res.errors))
            if res.applied and cfg.get("sync_after_import", True) and mw.pm.sync_auth():
                mw.on_sync_button_clicked()

        def fail(exc: Exception) -> None:
            _done(error=str(exc), manual=manual)

        CollectionOp(parent=mw, op=do_import).success(after_import).failure(fail).run_in_background()

    def _on_timer() -> None:
        if mw.state != "review":  # don't reshuffle the queue under someone reviewing in Anki
            run(False)

    # --- react quickly to answers synced from the Kindle -------------------------------------------------

    def _teardown_watcher() -> None:
        w = _state["watcher"]
        if w is not None:
            w.deleteLater()
        d = _state["debounce"]
        if d is not None:
            d.stop()
            d.deleteLater()
        _state.update(watcher=None, debounce=None, watched=None, snapshot={})

    def _rewatch() -> None:
        """Make the watcher point at <configured folder>/reviews (or nothing, if disabled / not there yet)."""
        try:
            cfg = _config()
            folder = (cfg.get("folder") or "").strip()
            rdir = os.path.join(folder, common.REVIEWS_DIR) if folder else ""
            if mw.col is None or not cfg.get("watch_reviews", True) or not rdir or not os.path.isdir(rdir):
                rdir = ""
            if not rdir:
                if _state["watched"] is not None:
                    _teardown_watcher()
                return
            if _state["watcher"] is None:
                w = QFileSystemWatcher(mw)
                w.directoryChanged.connect(_on_dir_changed)
                d = QTimer(mw)
                d.setSingleShot(True)
                d.timeout.connect(_on_debounce)
                _state.update(watcher=w, debounce=d)
            w = _state["watcher"]
            if _state["watched"] != rdir:
                if w.directories():
                    w.removePaths(w.directories())
                _state.update(watched=rdir, snapshot=common.snapshot_reviews(folder))  # existing logs don't trigger
            if rdir not in w.directories():  # also re-adds a directory that was deleted and recreated
                w.addPath(rdir)
        except Exception as e:  # the watcher is a nicety; the timer / menu still work
            print("kindle_review: watcher setup failed:", e)

    def _on_dir_changed(_path: str) -> None:
        _rewatch()
        d = _state["debounce"]
        if d is not None:
            d.start(DEBOUNCE_MS)  # restart on each event

    def _on_debounce() -> None:
        _rewatch()
        cfg = _config()
        folder = (cfg.get("folder") or "").strip()
        d = _state["debounce"]
        if d is None or not folder or mw.col is None:
            return
        cur = common.snapshot_reviews(folder)
        if not common.reviews_changed(_state["snapshot"], cur):
            _state["snapshot"] = cur  # deletions only: nothing to apply
            return
        if not cfg.get("enabled", True):
            _state["snapshot"] = cur
            return
        if mw.state == "review" or _state["running"]:
            d.start(RETRY_MS)  # snapshot kept, so the retry still sees the change
            return
        _state["snapshot"] = cur
        run(False)

    def _on_profile_open() -> None:
        minutes = int(_config().get("auto_interval_minutes", 10))
        if minutes > 0 and _state["timer"] is None:
            _state["timer"] = mw.progress.timer(minutes * 60 * 1000, _on_timer, True, parent=mw)
        _rewatch()
        mw.progress.single_shot(5000, lambda: run(False))

    def _on_profile_close() -> None:
        _teardown_watcher()
        if _state["timer"] is not None:
            _state["timer"].stop()
            _state["timer"] = None

    def _setup_menu() -> None:
        action = QAction("Kindle review: apply answers && update cards now", mw)
        action.triggered.connect(lambda: run(True))
        mw.form.menuTools.addAction(action)

    gui_hooks.profile_did_open.append(_on_profile_open)
    gui_hooks.profile_will_close.append(_on_profile_close)
    gui_hooks.sync_did_finish.append(lambda: run(False))
    _setup_menu()
