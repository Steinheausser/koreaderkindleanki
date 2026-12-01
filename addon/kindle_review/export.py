"""Build the card pack the Kindle reviews offline.

collect() and write_pack() only touch the collection/database, so they can run in a background operation.
Math rendering (mathrender.MathRenderer) needs the Qt main thread and runs between the two.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import time
from dataclasses import dataclass, field

from . import common, mathrender, packfmt

_STRIP_RES = [
    re.compile(r"<script\b.*?</script>", re.S | re.I),
    re.compile(r"\[sound:[^\]]*\]"),
    re.compile(r"\[anki:[^\]]*\]"),
    re.compile(r"\[\[type:[^\]]*\]\]"),
    re.compile(r"<input\b[^>]*>", re.I),
    re.compile(r"\son\w+=(\"[^\"]*\"|'[^']*')", re.I),
]
_BIDI = re.compile("[⁦-⁩]")


def clean_html(html: str) -> str:
    for rx in _STRIP_RES:
        html = rx.sub("", html)
    return html


_IMG_RE = re.compile(r"<img\b[^>]*>", re.I)
_SRC_RE = re.compile(r"""\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))""", re.I)
_PX_PER_EM = 16  # desktop Anki: images are shown at 1 CSS px per pixel with a 16px font


def _image_width(path: str) -> int:
    try:
        from aqt.qt import QImageReader
        size = QImageReader(path).size()
        if size.isValid() and size.width() > 0:
            return int(size.width())
    except Exception:
        pass
    try:
        from PIL import Image
        with Image.open(path) as im:
            return int(im.width)
    except Exception:
        return 0


def size_images(html: str, media_dir: str) -> str:
    """Give images without explicit size an em-based width, so they scale with KOReader's font size
    (MuPDF would otherwise draw them at device pixels: tiny on a 300 dpi screen)."""
    def sub(m: re.Match) -> str:
        tag = m.group(0)
        if re.search(r"\b(width|height|style)\s*=", tag, re.I):
            return tag
        src = _SRC_RE.search(tag)
        name = src and next(g for g in src.groups() if g is not None)
        if not name:
            return tag
        w = _image_width(os.path.join(media_dir, name))
        if w <= 0:
            return tag
        style = ' style="width:%.2fem;max-width:100%%"' % (w / _PX_PER_EM)
        return tag[:-2] + style + " />" if tag.endswith("/>") else tag[:-1] + style + ">"

    return _IMG_RE.sub(sub, html)


class RenderCache:
    """Persistent cache of rendered & sized card HTML keyed by (cid, note.mod, model.mod)."""

    def __init__(self, path: str | None = None) -> None:
        self.path = path
        self.dirty = False
        data = common.read_json(path, None) if path else None
        self.entries: dict[str, list] = data if isinstance(data, dict) else {}

    def get(self, cid: int, note_mod: int, model_mod: int) -> tuple[str, str, list[str]] | None:
        rec = self.entries.get(str(cid))
        if rec and len(rec) == 5 and rec[0] == note_mod and rec[1] == model_mod:
            return rec[2], rec[3], rec[4]
        return None

    def put(self, cid: int, note_mod: int, model_mod: int, q: str, a: str, media: list[str]) -> None:
        self.entries[str(cid)] = [note_mod, model_mod, q, a, media]
        self.dirty = True

    def save(self) -> None:
        if not self.path or not self.dirty:
            return
        os.makedirs(os.path.dirname(os.path.abspath(self.path)), exist_ok=True)
        common.atomic_write_json(self.path, self.entries)
        self.dirty = False


@dataclass
class PackData:
    today: int
    day_cutoff: int
    decks: dict = field(default_factory=dict)
    cards: list = field(default_factory=list)
    css: dict = field(default_factory=dict)
    media: set = field(default_factory=set)  # media file names referenced by exported cards


def _steps(delays) -> list[int]:
    """Deck-config steps (minutes) -> seconds."""
    return [int(round(float(d) * 60)) for d in delays or []]


def _deck_info(col, node, out: dict) -> None:
    for child in node.children:
        did = child.deck_id
        deck = col.decks.get(did, default=False)
        if deck and not deck.get("dyn"):
            conf = col.decks.config_dict_for_deck_id(did)
            out[str(did)] = {
                "name": col.decks.name(did),
                "new_today": child.new_count,
                "rev_today": child.review_count,
                "new_per_day": conf["new"]["perDay"],
                "rev_per_day": conf["rev"]["perDay"],
                "learn_steps": _steps(conf["new"]["delays"]),
                "relearn_steps": _steps(conf["lapse"]["delays"]),
                "bury_new": bool(conf["new"].get("bury")),
                "bury_rev": bool(conf["rev"].get("bury")),
                "bury_interday": bool(conf.get("buryInterdayLearning")),
            }
        _deck_info(col, child, out)


def _select_card_ids(col, days_ahead: int, decks: dict) -> list[int]:
    today = col.sched.today
    db = col.db
    ids = db.list(
        "select id from cards where odid=0 and ("
        " (queue=2 and due<=?) or queue=1 or (queue=3 and due<=?))"
        " order by due, id", today + days_ahead, today + days_ahead)
    taken: dict[int, int] = {}
    for cid, did in db.all("select id, did from cards where odid=0 and queue=0 order by due, ord, id"):
        info = decks.get(str(did))
        if info is None:
            continue
        cap = info["new_today"] + info["new_per_day"] * days_ahead
        if taken.get(did, 0) < cap:
            taken[did] = taken.get(did, 0) + 1
            ids.append(cid)
    return ids


def collect(col, days_ahead: int, render_cache: RenderCache | None = None) -> PackData:
    data = PackData(today=col.sched.today, day_cutoff=col.sched.day_cutoff)
    _deck_info(col, col.sched.deck_due_tree(), data.decks)
    media_dir = col.media.dir()
    new_labels_by_did: dict[int, list[str]] = {}
    model_mods: dict[int, int] = {}
    active_cids: set[str] = set()

    for cid in _select_card_ids(col, days_ahead, data.decks):
        card = col.get_card(cid)
        if str(card.did) not in data.decks:
            continue
        active_cids.add(str(cid))
        note = card.note()
        mid = str(note.mid)
        mmod = model_mods.get(note.mid)
        if mmod is None:
            nt = note.note_type()
            mmod = int(nt.get("mod", 0)) if nt else 0
            model_mods[note.mid] = mmod

        cached = render_cache.get(card.id, note.mod, mmod) if render_cache else None
        if cached is not None and mid in data.css:
            q, a, media_list = cached
        else:
            out = card.render_output()
            if mid not in data.css:
                data.css[mid] = out.css
            if cached is not None:
                q, a, media_list = cached
            else:
                q = size_images(clean_html(out.question_text), media_dir)
                a = size_images(clean_html(out.answer_text), media_dir)
                media_set = set()
                for html in (q, a):
                    media_set.update(col.media.files_in_str(note.mid, html))
                media_list = sorted(media_set)
                if render_cache is not None:
                    render_cache.put(card.id, note.mod, mmod, q, a, media_list)

        data.media.update(media_list)

        # Identical queue=0 new cards in the same deck share the exact initial rating labels.
        if card.queue == 0 and card.did in new_labels_by_did:
            labels = new_labels_by_did[card.did]
        else:
            states = col._backend.get_scheduling_states(card.id)
            labels = [_BIDI.sub("", s) for s in col.sched.describe_next_states(states)]
            if card.queue == 0:
                new_labels_by_did[card.did] = labels

        rec = {
            "cid": card.id, "nid": card.nid, "did": card.did, "mid": mid,
            "queue": card.queue, "type": card.type, "mod": card.mod,
            "left": card.left % 1000, "labels": labels, "q": q, "a": a,
        }
        if card.queue == 1:
            rec["due_at"] = card.due
        elif card.queue in (2, 3):
            rec["due_day"] = card.due - data.today
        else:
            rec["new_pos"] = card.due
        data.cards.append(rec)

    if render_cache is not None:
        stale = [k for k in render_cache.entries if k not in active_cids]
        for k in stale:
            render_cache.entries.pop(k, None)
            render_cache.dirty = True
        render_cache.save()
    return data


def all_math(data: PackData) -> list[tuple[bool, str]]:
    out = []
    for c in data.cards:
        out += mathrender.find_math(c["q"]) + mathrender.find_math(c["a"])
    return out


def _file_hash(path: str) -> str:
    h = hashlib.sha1()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def _sync_media(src_files: dict[str, str], media_dir: str, bundle_cache: dict | None = None) -> int:
    """Make media_dir contain exactly src_files {name: source path}; returns files copied."""
    copied = 0
    mcache = bundle_cache.setdefault("media", {}) if bundle_cache is not None else None
    for name, src in src_files.items():
        dst = os.path.join(media_dir, name)
        st_src = os.stat(src)
        if os.path.exists(dst) and os.path.getsize(dst) == st_src.st_size:
            if mcache is not None:
                c = mcache.get(name)
                if c and c[0] == st_src.st_size and c[1] == st_src.st_mtime_ns:
                    continue
            if _file_hash(dst) == _file_hash(src):
                if mcache is not None:
                    mcache[name] = [st_src.st_size, st_src.st_mtime_ns]
                continue
        tmp = dst + ".tmp"
        shutil.copyfile(src, tmp)
        os.replace(tmp, dst)
        copied += 1
        if mcache is not None:
            mcache[name] = [st_src.st_size, st_src.st_mtime_ns]
    if mcache is not None:
        for name in list(mcache):
            if name not in src_files:
                mcache.pop(name, None)
    for name in os.listdir(media_dir):
        if name not in src_files and not name.endswith(".tmp"):
            os.remove(os.path.join(media_dir, name))
    return copied


def _all_bundles_present(pack_dir: str, old: dict) -> bool:
    if old.get("format") != common.FORMAT:
        return False
    sf = old.get("state_file")
    if not isinstance(sf, str) or not os.path.isfile(os.path.join(pack_dir, sf)):
        return False
    cb = old.get("card_bundles")
    mb = old.get("media_bundles")
    if not isinstance(cb, dict) or not isinstance(mb, list):
        return False
    for meta in cb.values():
        if not isinstance(meta, dict):
            return False
        p = os.path.join(pack_dir, str(meta.get("file") or ""))
        if not os.path.isfile(p) or os.path.getsize(p) != meta.get("size"):
            return False
    for meta in mb:
        if not isinstance(meta, dict):
            return False
        p = os.path.join(pack_dir, str(meta.get("file") or ""))
        if not os.path.isfile(p) or os.path.getsize(p) != meta.get("size"):
            return False
    return True


def write_pack(col, data: PackData, folder: str, math_cache: mathrender.MathCache | None,
               applied_ids: list[str], bundle_cache_path: str | None = None) -> dict:
    """Write Format 3 pack into the exchange folder:
      - pack/media/* (non-math images only)
      - pack/math-<NN>-<hash8>.zpak (append-only chunked math SVGs)
      - pack/cards-<did>-<hash8>.zbin (per-deck sticky compressed HTML bundles)
      - pack/state.zlib (compressed card/deck state table)
      - pack/pack.json (compact atomic manifest, written last)
    """
    common.ensure_layout(folder)
    used_math: set[str] = set()
    if math_cache is not None:
        for c in data.cards:
            c["q"] = mathrender.replace_math(c["q"], math_cache, used_math)
            c["a"] = mathrender.replace_math(c["a"], math_cache, used_math)

    col_media = col.media.dir()
    other_media = {
        n: os.path.join(col_media, n)
        for n in data.media
        if not (n.startswith("math-") and n.endswith(".svg")) and os.path.isfile(os.path.join(col_media, n))
    }
    math_files: dict[str, str] = {}
    if math_cache is not None:
        for n in used_math:
            p = math_cache.svg_path(n[len("math-"):-len(".svg")])
            if os.path.isfile(p):
                math_files[n] = p

    bundle_cache = packfmt.load_bundle_cache(bundle_cache_path)
    media_dir = os.path.join(folder, common.PACK_DIR, common.MEDIA_DIR)
    copied = _sync_media(other_media, media_dir, bundle_cache)

    pack_dir = os.path.join(folder, common.PACK_DIR)
    content_hash = _content_hash(data, applied_ids)
    old = common.read_json(os.path.join(pack_dir, common.PACK_FILE), None)
    if (isinstance(old, dict) and old.get("content_hash") == content_hash
            and _all_bundles_present(pack_dir, old)):
        packfmt.save_bundle_cache(bundle_cache_path, bundle_cache)
        return {"cards": len(data.cards), "media_copied": copied,
                "media_total": len(other_media) + len(math_files),
                "unchanged": True, "pack_id": old.get("pack_id")}

    media_bundles = packfmt.build_media_bundles(pack_dir, math_files)
    card_bundles, card_locs = packfmt.build_card_bundles(pack_dir, data.cards, bundle_cache)
    state_file, state_raw_len, state_hash = packfmt.write_state_zlib(pack_dir, data, card_locs)
    packfmt.save_bundle_cache(bundle_cache_path, bundle_cache)

    now_ms = int(time.time() * 1000)
    if isinstance(old, dict) and str(old.get("pack_id") or "") == str(now_ms):
        now_ms += 1
    pack_id = str(now_ms)

    pack = {
        "format": common.FORMAT,
        "pack_id": pack_id,
        "generated_at": now_ms,
        "content_hash": content_hash,
        "today": data.today,
        "day_cutoff": data.day_cutoff,
        "applied": applied_ids,
        "decks": data.decks,
        "css": data.css,
        "state_file": state_file,
        "state_raw_len": state_raw_len,
        "state_hash": state_hash,
        "card_bundles": card_bundles,
        "media_bundles": media_bundles,
    }
    common.atomic_write_json(os.path.join(pack_dir, common.PACK_FILE), pack)
    return {"cards": len(data.cards), "media_copied": copied,
            "media_total": len(other_media) + len(math_files),
            "unchanged": False, "pack_id": pack_id}


def _content_hash(data: PackData, applied_ids: list[str]) -> str:
    """Streaming SHA-1 over everything that defines the pack except pack_id/generated_at."""
    h = hashlib.sha1()
    hdr = json.dumps({
        "format": common.FORMAT, "today": data.today, "day_cutoff": data.day_cutoff,
        "applied": applied_ids, "decks": data.decks, "css": data.css,
    }, sort_keys=True, ensure_ascii=False, separators=(",", ":"), default=str)
    h.update(hdr.encode("utf-8"))
    for c in data.cards:
        meta = json.dumps([
            c["cid"], c["nid"], c["did"], c["mid"], c["queue"], c["type"],
            c.get("mod", 0), c.get("left", 0), c.get("due_at"), c.get("due_day"),
            c.get("new_pos"), c.get("labels"),
        ], ensure_ascii=False, separators=(",", ":"))
        h.update(meta.encode("utf-8"))
        h.update(b"\0")
        h.update(c["q"].encode("utf-8"))
        h.update(b"\0")
        h.update(c["a"].encode("utf-8"))
        h.update(b"\n")
    return h.hexdigest()
