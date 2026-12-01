"""Pack format 3 reader/writer: compact zlib state, per-deck sticky .zbin bundles, and chunked math .zpak bundles.

Stdlib-only so it can be unit-tested in plain Python without Anki/Qt.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import struct
import zlib

from . import common

ZBIN_MAGIC = b"AKC1"
ZPAK_MAGIC = b"AKM1"
ZBIN_HEADER_FMT = "<4sI"
ZBIN_BLOCK_FMT = "<III"
ZPAK_HEADER_FMT = "<4sIII"

BLOCK_MAX_CARDS = 64
BLOCK_MAX_RAW = 65536
DECK_REUSE_RATIO = 0.65

SHARD_MAX = 400
SHARD_REUSE_RATIO = 0.40

_ZBIN_RE = re.compile(r"^cards-(\d+)-([0-9a-f]{8})\.zbin$")
_ZPAK_RE = re.compile(r"^math-(\d+)-([0-9a-f]{8})\.zpak$")


def _hash8(data: bytes) -> str:
    return hashlib.sha1(data).hexdigest()[:8]


def load_bundle_cache(path: str | None) -> dict:
    if not path:
        return {"decks": {}}
    data = common.read_json(path, None)
    if isinstance(data, dict) and isinstance(data.get("decks"), dict):
        return data
    return {"decks": {}}


def save_bundle_cache(path: str | None, cache: dict) -> None:
    if not path:
        return
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    common.atomic_write_json(path, cache)


def read_zbin_blocks(path: str) -> list[tuple[int, int, int]]:
    """Read (file_offset, comp_len, raw_len) block table from a .zbin file."""
    with open(path, "rb") as f:
        hdr = f.read(8)
        if len(hdr) < 8:
            raise ValueError("truncated zbin header")
        magic, n = struct.unpack(ZBIN_HEADER_FMT, hdr)
        if magic != ZBIN_MAGIC:
            raise ValueError("bad zbin magic")
        tbl = f.read(n * 12)
        if len(tbl) < n * 12:
            raise ValueError("truncated zbin block table")
        return [struct.unpack_from(ZBIN_BLOCK_FMT, tbl, i * 12) for i in range(n)]


def read_zbin_card(path: str, blk: int, qo: int, ql: int, ao: int, al: int) -> tuple[str, str]:
    """Slice a single card's (q, a) HTML from a .zbin file."""
    blocks = read_zbin_blocks(path)
    off, clen, rlen = blocks[blk]
    with open(path, "rb") as f:
        f.seek(off)
        raw = zlib.decompress(f.read(clen))
    if len(raw) != rlen:
        raise ValueError("zbin block length mismatch")
    return raw[qo:qo + ql].decode("utf-8"), raw[ao:ao + al].decode("utf-8")


def _build_zbin_bytes_exact(cards_qa: list[tuple[int, bytes, bytes]]) -> tuple[bytes, dict[int, tuple[int, int, int, int, int]]]:
    comp_blocks: list[tuple[bytes, int]] = []
    locs: dict[int, tuple[int, int, int, int, int]] = {}
    cur = bytearray()
    cur_count = 0

    def flush_block() -> None:
        nonlocal cur, cur_count
        if cur_count > 0:
            raw = bytes(cur)
            comp_blocks.append((zlib.compress(raw, 6), len(raw)))
            cur = bytearray()
            cur_count = 0

    for cid, q_bytes, a_bytes in cards_qa:
        need = len(q_bytes) + len(a_bytes)
        if cur_count > 0 and (cur_count >= BLOCK_MAX_CARDS or len(cur) + need > BLOCK_MAX_RAW):
            flush_block()
        blk_idx = len(comp_blocks)
        qo = len(cur)
        ql = len(q_bytes)
        cur += q_bytes
        ao = len(cur)
        al = len(a_bytes)
        cur += a_bytes
        cur_count += 1
        locs[cid] = (blk_idx, qo, ql, ao, al)
    flush_block()

    n = len(comp_blocks)
    header_size = 8 + 12 * n
    out = bytearray(header_size)
    struct.pack_into(ZBIN_HEADER_FMT, out, 0, ZBIN_MAGIC, n)
    offset = header_size
    for i, (comp, rlen) in enumerate(comp_blocks):
        clen = len(comp)
        struct.pack_into(ZBIN_BLOCK_FMT, out, 8 + i * 12, offset, clen, rlen)
        out += comp
        offset += clen
    return bytes(out), locs


def _prune_old_zbins(pack_dir: str, active_by_did: dict[str, str]) -> None:
    """Keep current + 1 previous .zbin per deck; remove Format-2 cards-*.bin files."""
    by_did: dict[str, list[tuple[float, str]]] = {}
    for name in os.listdir(pack_dir):
        if name.startswith(common.CARDS_PREFIX) and name.endswith(common.CARDS_SUFFIX):
            try:
                os.remove(os.path.join(pack_dir, name))
            except OSError:
                pass
            continue
        m = _ZBIN_RE.match(name)
        if not m:
            continue
        did = m.group(1)
        if active_by_did.get(did) == name:
            continue
        p = os.path.join(pack_dir, name)
        try:
            mt = os.path.getmtime(p)
        except OSError:
            mt = 0.0
        by_did.setdefault(did, []).append((mt, name))

    for did, old_list in by_did.items():
        old_list.sort()
        keep = 1 if did in active_by_did else 0
        to_del = old_list[:-keep] if keep else old_list
        for _mt, name in to_del:
            try:
                os.remove(os.path.join(pack_dir, name))
            except OSError:
                pass


def build_card_bundles(pack_dir: str, cards: list[dict], bundle_cache: dict) -> tuple[dict[str, dict], dict[int, tuple[int, int, int, int, int]]]:
    """Write or reuse per-deck sticky .zbin files. Returns (card_bundles_manifest, {cid: (blk, qo, ql, ao, al)})."""
    by_did: dict[str, list[dict]] = {}
    for c in cards:
        by_did.setdefault(str(c["did"]), []).append(c)

    decks_cache = bundle_cache.setdefault("decks", {})
    manifest: dict[str, dict] = {}
    all_locs: dict[int, tuple[int, int, int, int, int]] = {}
    active_files: dict[str, str] = {}

    for did, deck_cards in sorted(by_did.items()):
        prepared: list[tuple[int, bytes, bytes, str, str]] = []
        for c in deck_cards:
            qb = c["q"].encode("utf-8")
            ab = c["a"].encode("utf-8")
            prepared.append((int(c["cid"]), qb, ab, _hash8(qb), _hash8(ab)))

        cached = decks_cache.get(did)
        reused = False
        if isinstance(cached, dict) and isinstance(cached.get("cards"), dict):
            fname = cached.get("file", "")
            fpath = os.path.join(pack_dir, fname) if fname else ""
            total_cards = int(cached.get("total_cards") or 0)
            if (fname and os.path.isfile(fpath) and total_cards > 0
                    and len(prepared) >= DECK_REUSE_RATIO * total_cards):
                ccards = cached["cards"]
                temp_locs: dict[int, tuple[int, int, int, int, int]] = {}
                ok = True
                for cid, _qb, _ab, qh, ah in prepared:
                    rec = ccards.get(str(cid))
                    if not rec or rec[0] != qh or rec[1] != ah:
                        ok = False
                        break
                    temp_locs[cid] = (int(rec[2]), int(rec[3]), int(rec[4]), int(rec[5]), int(rec[6]))
                if ok:
                    all_locs.update(temp_locs)
                    manifest[did] = {"file": fname, "size": os.path.getsize(fpath)}
                    active_files[did] = fname
                    reused = True

        if not reused:
            zbytes, locs = _build_zbin_bytes_exact([(cid, qb, ab) for cid, qb, ab, _qh, _ah in prepared])
            h8 = _hash8(zbytes)
            fname = f"cards-{did}-{h8}.zbin"
            fpath = os.path.join(pack_dir, fname)
            if not os.path.isfile(fpath) or os.path.getsize(fpath) != len(zbytes):
                common.atomic_write_bytes(fpath, zbytes)
            all_locs.update(locs)
            manifest[did] = {"file": fname, "size": len(zbytes)}
            active_files[did] = fname
            decks_cache[did] = {
                "file": fname,
                "hash8": h8,
                "total_cards": len(prepared),
                "cards": {
                    str(cid): [qh, ah, *locs[cid]]
                    for cid, _qb, _ab, qh, ah in prepared
                },
            }

    # Drop cache entries for decks that no longer have any exported cards
    for did in list(decks_cache):
        if did not in active_files:
            decks_cache.pop(did, None)

    _prune_old_zbins(pack_dir, active_files)
    return manifest, all_locs


def read_zpak_index(path: str) -> list[list]:
    """Read [[name, abs_file_offset, comp_len, raw_len], ...] from a .zpak file."""
    with open(path, "rb") as f:
        hdr = f.read(16)
        if len(hdr) < 16:
            raise ValueError("truncated zpak header")
        magic, _n, idx_clen, idx_rlen = struct.unpack(ZPAK_HEADER_FMT, hdr)
        if magic != ZPAK_MAGIC:
            raise ValueError("bad zpak magic")
        idx_raw = zlib.decompress(f.read(idx_clen))
        if len(idx_raw) != idx_rlen:
            raise ValueError("zpak index length mismatch")
        data_start = 16 + idx_clen
        rows = json.loads(idx_raw.decode("utf-8"))
        return [[row[0], data_start + row[1], row[2], row[3]] for row in rows]


def read_zpak_entry(path: str, file_offset: int, comp_len: int, raw_len: int) -> bytes:
    """Decompress one entry from a .zpak file."""
    with open(path, "rb") as f:
        f.seek(file_offset)
        raw = zlib.decompress(f.read(comp_len))
    if len(raw) != raw_len:
        raise ValueError("zpak entry length mismatch")
    return raw


def _write_zpak(pack_dir: str, shard_num: int, items: list[tuple[str, bytes]]) -> dict:
    """Write a math-<NN>-<hash8>.zpak file from [(name, raw_bytes), ...]."""
    comp_entries = [(name, zlib.compress(raw, 6), len(raw)) for name, raw in items]
    offset = 0
    index = []
    for name, comp, rlen in comp_entries:
        index.append([name, offset, len(comp), rlen])
        offset += len(comp)
    idx_raw = json.dumps(index, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    idx_comp = zlib.compress(idx_raw, 6)

    out = bytearray(16)
    struct.pack_into(ZPAK_HEADER_FMT, out, 0, ZPAK_MAGIC, len(items), len(idx_comp), len(idx_raw))
    out += idx_comp
    for _name, comp, _rlen in comp_entries:
        out += comp
    zbytes = bytes(out)
    h8 = _hash8(zbytes)
    fname = f"math-{shard_num:02d}-{h8}.zpak"
    fpath = os.path.join(pack_dir, fname)
    if not os.path.isfile(fpath) or os.path.getsize(fpath) != len(zbytes):
        common.atomic_write_bytes(fpath, zbytes)
    return {"file": fname, "size": len(zbytes)}


def build_media_bundles(pack_dir: str, math_files: dict[str, str]) -> list[dict]:
    """Maintain append-only chunked math-<NN>-<hash8>.zpak shards for `math_files` {name: src_path}."""
    if not math_files:
        for name in os.listdir(pack_dir):
            if _ZPAK_RE.match(name):
                try:
                    os.remove(os.path.join(pack_dir, name))
                except OSError:
                    pass
        return []

    existing: list[tuple[int, str, str, list[list]]] = []
    for name in os.listdir(pack_dir):
        m = _ZPAK_RE.match(name)
        if not m:
            continue
        fpath = os.path.join(pack_dir, name)
        try:
            idx = read_zpak_index(fpath)
            existing.append((int(m.group(1)), name, fpath, idx))
        except Exception:
            pass
    existing.sort(key=lambda x: x[0])

    needed = set(math_files)
    covered: set[str] = set()
    kept_shards: list[tuple[int, str, dict, list[list]]] = []

    for shard_num, fname, fpath, idx in existing:
        names = [row[0] for row in idx]
        # Skip if any entry is duplicated from an earlier kept shard or file no longer exists
        live = sum(1 for n in names if n in needed and n not in covered)
        if names and live >= SHARD_REUSE_RATIO * len(names):
            is_sealed = len(names) >= SHARD_MAX
            # Keep sealed shards unconditionally when live >= 40%.
            # Also keep an open shard if it has >= 40% live AND either covers all remaining needed items
            # or we can append new items to it cleanly below.
            kept_shards.append((shard_num, fname, {"file": fname, "size": os.path.getsize(fpath)}, idx))
            covered.update(n for n in names if n in needed)

    missing = sorted(needed - covered)
    manifest: list[dict] = []
    active_files: set[str] = set()

    if missing and kept_shards and len(kept_shards[-1][3]) < SHARD_MAX:
        # Append to the last open shard (creating a new hash8 file for that shard)
        last_num, _old_fname, _old_meta, last_idx = kept_shards.pop()
        # Keep only currently needed entries from that open shard when rewriting it
        repack_items: list[tuple[str, bytes]] = []
        for row in last_idx:
            n = row[0]
            if n in math_files:
                with open(math_files[n], "rb") as f:
                    repack_items.append((n, f.read()))
        take = SHARD_MAX - len(repack_items)
        for n in missing[:take]:
            with open(math_files[n], "rb") as f:
                repack_items.append((n, f.read()))
        missing = missing[take:]
        meta = _write_zpak(pack_dir, last_num, repack_items)
        manifest.extend(m for _n, _f, m, _i in kept_shards)
        active_files.update(f for _n, f, _m, _i in kept_shards)
        manifest.append(meta)
        active_files.add(meta["file"])
        next_num = (kept_shards[-1][0] + 1) if kept_shards else (last_num + 1)
        next_num = max(next_num, last_num + 1)
    else:
        for _n, fname, meta, _idx in kept_shards:
            manifest.append(meta)
            active_files.add(fname)
        next_num = (kept_shards[-1][0] + 1) if kept_shards else 0

    for i in range(0, len(missing), SHARD_MAX):
        chunk = missing[i:i + SHARD_MAX]
        items = []
        for n in chunk:
            with open(math_files[n], "rb") as f:
                items.append((n, f.read()))
        meta = _write_zpak(pack_dir, next_num, items)
        manifest.append(meta)
        active_files.add(meta["file"])
        next_num += 1

    # Remove superseded/unreferenced .zpak shards
    for name in os.listdir(pack_dir):
        if _ZPAK_RE.match(name) and name not in active_files:
            try:
                os.remove(os.path.join(pack_dir, name))
            except OSError:
                pass

    return manifest


def write_state_zlib(pack_dir: str, data, card_locs: dict[int, tuple[int, int, int, int, int]]) -> tuple[str, int, str]:
    """Write pack/state.zlib and return (filename, raw_len, state_hash8)."""
    did_to_i: dict[int, int] = {}
    dids: list[int] = []
    mid_to_i: dict[str, int] = {}
    mids: list[str] = []
    lbl_to_i: dict[tuple[str, ...], int] = {}
    labels_pool: list[list[str]] = []

    rows: list[list] = []
    for c in data.cards:
        did = int(c["did"])
        if did not in did_to_i:
            did_to_i[did] = len(dids)
            dids.append(did)
        mid = str(c["mid"])
        if mid not in mid_to_i:
            mid_to_i[mid] = len(mids)
            mids.append(mid)
        lbls = tuple(c.get("labels") or ())
        if lbls:
            if lbls not in lbl_to_i:
                lbl_to_i[lbls] = len(labels_pool)
                labels_pool.append(list(lbls))
            lbl_i = lbl_to_i[lbls]
        else:
            lbl_i = -1

        q = int(c["queue"])
        if q == 1:
            due = int(c.get("due_at", 0))
        elif q in (2, 3):
            due = int(c.get("due_day", 0))
        else:
            due = int(c.get("new_pos", 0))

        cid = int(c["cid"])
        blk, qo, ql, ao, al = card_locs[cid]
        rows.append([
            cid, int(c["nid"]), did_to_i[did], mid_to_i[mid],
            q, int(c["type"]), int(c.get("left", 0)), due,
            lbl_i, blk, qo, ql, ao, al,
        ])

    state_obj = {
        "dids": dids,
        "mids": mids,
        "labels": labels_pool,
        "cards": rows,
    }
    raw = json.dumps(state_obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    comp = zlib.compress(raw, 6)
    state_file = "state.zlib"
    common.atomic_write_bytes(os.path.join(pack_dir, state_file), comp)
    return state_file, len(raw), _hash8(raw)
