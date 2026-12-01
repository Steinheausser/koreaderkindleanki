# Work log and handover notes

What has been built in this repo so far, how to reach the test Kindle, and where things stand. Rebuilt on
2026-10-24 from the git history, the uncommitted changes and Claude's saved notes on Kindle access. The
README is the user-facing doc. This file is for whoever picks up the work next.

## 1. Accessing the test Kindle

| | |
|---|---|
| Device | Kindle Basic, FW 5.18, armv7l, jailbroken, KOReader 2026.07 at `/mnt/us/koreader` |
| Address | `root@192.168.1.74`, **port 2222** (KOReader's SSH plugin; port 22 is closed) |
| Password | **empty**: key auth fails, so force an empty password |
| IP | from DHCP, so it may change. On 2026-10-24 the connection timed out (Kindle asleep, Wi-Fi off or new IP). |

SSH must be running on the Kindle first: KOReader → Tools (gear) → Network → SSH server → start it
(with "Login without password" on). Wi-Fi must be on and the device awake.

From Windows OpenSSH (PowerShell), give it an empty password through an askpass script:

```powershell
$scratch = "$env:TEMP"   # any folder
Set-Content "$scratch\emptypass.cmd" "@echo." -Encoding ascii
$env:SSH_ASKPASS = "$scratch\emptypass.cmd"; $env:SSH_ASKPASS_REQUIRE = "force"; $env:DISPLAY = "dummy:0"
ssh -o PreferredAuthentications=password,keyboard-interactive -p 2222 root@192.168.1.74 "uname -a"
scp -o PreferredAuthentications=password,keyboard-interactive -P 2222 -r koplugin\ankireview.koplugin root@192.168.1.74:/mnt/us/koreader/plugins/
```

Useful paths on the Kindle:
- Plugin: `/mnt/us/koreader/plugins/ankireview.koplugin`
- User patches: `/mnt/us/koreader/patches/`
- Exchange folder (Syncthing): `/mnt/us/anki-kindle`
- KOReader's Syncthing config (API key, port): `/mnt/us/koreader/settings/syncthing/config.xml`
- KOReader log: `/mnt/us/koreader/crash.log`
- Launcher: `/mnt/us/documents/KOReader.sh`

Running the Lua tests on the device (copy `tests/` across first; each file's header gives its exact args):

```sh
cd /mnt/us/koreader && ./luajit <test.lua> <plugin dir> <scratch dir>
# e.g. ./luajit /mnt/us/tests/test_scheduler.lua /mnt/us/koreader/plugins/ankireview.koplugin
# headless_ui.lua: <plugin dir> <work dir> <exchange folder copy>... [perf=<folder>]  (writes PNG screenshots)
```

Python add-on tests run on the PC: `QT_QPA_PLATFORM=offscreen python -m unittest discover -s tests`
(with Anki's Python, or `pip install aqt` at the matching version).

## 2. What the project is

Offline Anki reviews on a Kindle. The Anki add-on (`addon/kindle_review`) exports due cards to a pack, which
Syncthing (folder ID `anki-kindle`) carries to the Kindle. The KOReader plugin (`koplugin/ankireview.koplugin`)
reviews the cards offline and writes the answers back. The add-on then replays them through Anki's real
scheduler (SM-2/FSRS). File formats and the replay logic are in the README under "How it works".

## 3. History (commits on `main`)

1. **5e80f1f, 2026-10-12: first version.** Add-on (export, importer, MathJax→SVG), plugin (reviewer, scheduler,
   store), tests, plus `kindle-mtp-fix/` (USB MTP keeps working while KOReader runs: private mount namespace and
   a user patch).
2. **db7556e, 2026-10-13: faster, friendlier reviewer; pack format 2.** Card HTML moved out of JSON into
   `pack/cards-<id>.bin` (offset/length per card), incremental scheduling, caching, prefetch, larger buttons,
   tap-to-reveal, font size, stale-pack warning, session summary, undo/wake-timer fixes. Added
   `tests/headless_ui.lua`, `test_store.lua`, `make_format2.lua`.
3. **5e44d37, 2026-10-19: book-cover sleep screen** (`kindle-sleep-cover/`). Patches that unload the stock
   ad screensaver on ad-supported Kindles, default to the book cover, and re-pause the stock window manager.
4. **a90fc4d, 2026-10-21: snappier reviews, guided sync, faster Syncthing.** See section 4.
5. **dfbad7e, 2026-10-21: headless UI perf test** covers next-question prefetch, deferred write and 11 mm buttons.
6. **da4163a, 2026-10-21: find SyncTrayzor's Syncthing config** for the rescan nudge.

## 4. Syncthing work (sync speed)

The data moved is tiny, so most of the sync time was Syncthing's own timers. Changes on both sides:

### PC side (Anki add-on)
- **`addon/kindle_review/stnudge.py`** (new, stdlib only, unit-tested in `tests/test_stnudge.py`): after the
  add-on writes to the exchange folder, it POSTs `/rest/db/scan?folder=<id>` to the PC's Syncthing. Syncthing
  then sends at once instead of after its ~10 s file-watcher delay. It runs in a daemon thread and never raises;
  the result goes to Anki's debug console as `kindle_review: syncthing: ...`.
  - It reads `config.xml` for the GUI address, the API key (`apikey`), TLS, and the folder ID whose path matches
    the configured `folder`. Wildcard hosts (`0.0.0.0`, `::`) become `127.0.0.1`, IPv6 is bracketed, and the
    self-signed cert is not verified.
  - Where it looks for `config.xml`: the `syncthing_config` option first (file or folder), then on Windows
    `%LOCALAPPDATA%\Syncthing`, `%LOCALAPPDATA%\SyncTrayzor\syncthing`, `%APPDATA%\SyncTrayzor\syncthing`,
    `%SCOOP%\persist\synctrayzor\data\syncthing` (SyncTrayzor runs its own Syncthing with its own home). On macOS
    `~/Library/Application Support/Syncthing`; on Linux `$XDG_STATE_HOME/syncthing`, `~/.local/state/syncthing`,
    `~/.config/syncthing`.
- **`content_hash`** in `pack.json`: an unchanged pack isn't rewritten, so Syncthing has nothing to send.
- **`watch_reviews`**: the add-on watches `<folder>/reviews` and applies Kindle answers a few seconds after they
  arrive (3 s debounce, since Syncthing writes a temp file and then renames it). The Kindle's *Sync with PC* can
  then get fresh cards in the same sync.
- New config keys: `watch_reviews`, `syncthing_config` (documented in `addon/kindle_review/config.md`).

### Kindle side (KOReader plugin, `main.lua`)
- It talks to the Syncthing that KOReader's Syncthing plugin runs, through its REST API on `127.0.0.1`, using the
  API key and port from `settings/syncthing/config.xml`. It starts Syncthing through `self.ui.syncthing` if it
  isn't running and waits up to 40 s for `/rest/system/ping`.
- **Sync with PC** is one step-by-step dialog:
  1. Turn on Wi-Fi and start Syncthing.
  2. Find the PC (up to 90 s, via `/rest/system/connections`).
  3. Rescan our folder.
  4. Send the answers.
  5. Wait up to 60 s for Anki to apply them and send cards back.
  6. Show a summary with a *Review now* button.

  Closing the dialog only stops following the sync; Syncthing keeps going.
- **Stopping Syncthing afterwards**: if *Sync with PC* started Syncthing, it stops it (quietly, via the plugin's
  `stopPlugin`) once a device is connected and *every* folder, Books included, is idle with nothing to send or
  receive. If no device connects within 90 s it stops too. If folders are still busy after 15 min it leaves
  Syncthing running. A Syncthing you started yourself is never stopped. The check runs every 10 s, also after
  the dialog is hidden.
- **Speed up Syncthing on this Kindle** (a menu checkbox; asks before changing anything) PATCHes:
  - `/rest/config/options`: `reconnectionIntervalS=10`, `relaysEnabled=false`, `globalAnnounceEnabled=false`,
    `natEnabled=false`, `setLowPriority=false`
  - `/rest/config/folders/anki-kindle`: `fsWatcherEnabled=true`, `fsWatcherDelayS=1`, `ignorePerms=true` (the
    disk is FAT)
  - It restarts Syncthing if `/rest/config/restart-required` says so and saves `syncthing_tuned=true`.
  - Trade-off: the Kindle then only syncs on the same LAN as the PC.
- **Remembering the PC's address**: once tuned, each sync writes the PC's current `tcp://<ipv4>:<port>` ahead of
  `dynamic` in its device entry, so the next sync dials it at once. If the PC dialed in, the port is assumed to
  be 22000.
- Setup requirements: folder ID must be `anki-kindle`, Kindle path `/mnt/us/anki-kindle`, and a `.stignore`
  containing `*.tmp` on both sides.

### Patched Kindle Syncthing binary (`syncthing-arm/`)
Stock Go has no 32-bit ARM (`GOARCH=arm`) assembly for SHA-256, ChaCha20, or Poly1305. `syncthing-arm/` builds a
drop-in static `syncthing` v2.1.2 binary for the Kindle (Cortex-A53 in AArch32 mode) using `go build -overlay`:
- **SHA-256 (`crypto/internal/fips140/sha256`, `blockSHA2`)**: ARMv8 AArch32 crypto extension (`SHA256H`/`SHA256H2`/`SHA256SU0`/`SHA256SU1`), gated on `HWCAP2_SHA2` (17.6 → 379 MB/s).
- **ChaCha20 (`vendor/golang.org/x/crypto/chacha20`, `xorKeyStreamNEON`)**: 3-block (192-byte) interleaved NEON + 1-block (64-byte) NEON tail with `bufSize = 64`, gated on `cpu.ARM.HasNEON` (~12 → 117.2 MB/s).
- **Poly1305 (`vendor/golang.org/x/crypto/internal/poly1305`, `updateASM`)**: ARMv7 `UMULL`/`UMLAL` radix-$2^{32}$ multiply-accumulate with VFPv3 `D`-register key caching, gated on `cpu.ARM.HasVFPv3` (23.9 → 235.3 MB/s).
- **Combined TLS `chacha20poly1305.Open` (16 KiB records)**: 6.8–13.5 → 66.0–67.2 MB/s. During a 128 MiB pull on the Kindle, TLS decryption dropped from 57.8% of Syncthing's CPU (59.2% of a core) to 9.3% of Syncthing's CPU (4.5% of a core), and total Syncthing CPU dropped from 102.8% to 48.6%.
- **On the Kindle (`/mnt/us/koreader/plugins/syncthing.koplugin/`)**:
  - `syncthing`: currently running `syncthing.hwtls` (restarted normally without profiler, connected to PC, `anki-kindle` idle).
  - `syncthing.stock`: original plugin binary.
  - `syncthing.hwsha`: SHA-256-only patched binary.
  - `syncthing.hwtls`: SHA-256 + ChaCha20 NEON + Poly1305 ARM patched binary.

## 5. Uncommitted work: KOReader autostart on boot

`kindle-autostart/` (new, untracked) and the matching README section ("Bonus: start KOReader on boot", modified)
are **not committed yet**:
- `koreader-autostart.conf`: an upstart job, `start on started lab126_gui`. It runs detached, waits 20 s for the
  home screen to settle, waits for `/mnt/us/documents/KOReader.sh`, does nothing if `reader.lua` is already
  running, then runs the launcher (so the MTP fix still applies). Output goes to `/tmp/koreader-autostart.log`.
  Creating `/mnt/us/koreader-no-autostart` skips it.
- `install-autostart.sh` / `uninstall-autostart.sh`: run as root on the Kindle. They check for `lab126_gui.conf`
  and `KOReader.sh`, then `mntroot rw`, copy or remove `/etc/upstart/koreader-autostart.conf`, and `mntroot ro`.
  A firmware update removes the job, so re-run the installer afterwards.
- **Not verified here**: whether it is installed on the test Kindle and has survived a reboot (the device wasn't
  reachable on 2026-10-24). To check:
  `ls -l /etc/upstart/koreader-autostart.conf; cat /tmp/koreader-autostart.log`.

## 6. Other folders
- `kindle-mtp-fix/`: `1-kindle-mtp-coexist.lua` (user patch) and `apply-kindle-mtp-fix.sh` (run as root; safe to
  re-run after reinstalling KOReader).
- `kindle-sleep-cover/`: two user patches; copy them to `/mnt/us/koreader/patches/` and restart KOReader.
- `spike/`: early rendering experiments (math SVG, test pack). Not part of the product.

## 7. Open items
- Commit `kindle-autostart/` and the README change once they are confirmed on the device.
- Check after a reboot that autostart doesn't race the framework (the 20 s delay was a guess), and that it
  works with the MTP fix and the sleep-cover patches.
