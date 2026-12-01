**folder**: full path of the Syncthing folder shared with the Kindle (e.g. `C:\Users\you\anki-kindle`).

**days_ahead**: how many days of upcoming reviews (and new cards, at each deck's daily limit) to put on the
Kindle, so you can keep reviewing offline that long.

**enabled**: run automatically (when the profile opens, after each sync, and every `auto_interval_minutes`).
The Tools menu entry always works.

**sync_after_import**: after Kindle reviews are applied, start a normal AnkiWeb sync.

**auto_interval_minutes**: how often to check for new Kindle reviews while Anki is open (0 = only on profile
open and after syncs).

**watch_reviews**: apply Kindle answers within seconds of Syncthing delivering them (watches `<folder>/reviews`),
instead of waiting for the next interval. Waits while you review in Anki. Needs `enabled`.

**syncthing_config**: optional path to Syncthing's `config.xml` (or its folder). After writing, the add-on asks the
local Syncthing to rescan the folder so it sends at once instead of after ~10 s. Empty = look in the standard
locations; if none is found nothing happens.

**kubuntu_mirror**: mirror this PC's Anki2 collection (crash-consistent SQLite snapshot + incremental media) to a
remote Linux/Kubuntu host over SSH after each run, and pull any remote Kindle review logs from `kindle-inbox/` first.

**kubuntu_hosts / kubuntu_user / kubuntu_remote_base**: SSH target list (tried in order, e.g. LAN cable, LAN Wi-Fi,
Tailscale IP), SSH username, and remote base directory (e.g. `/mnt/ugreen-ssd/Anki`).

**kubuntu_only_pack_writer**: when true (with `kubuntu_mirror: true`), let the always-on Kubuntu worker be the sole
writer of `pack/` and `ack.json` in Syncthing so the PC and Kubuntu never race or create Syncthing conflict copies.
