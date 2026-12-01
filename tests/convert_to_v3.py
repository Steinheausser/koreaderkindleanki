"""Convert a Format 2 exchange folder (e.g. a copy of /mnt/c/Users/tanak/anki-kindle) to Format 3.

Pure stdlib Python — does not need Anki. Used for testing and benchmarking on the Kindle.
Usage:
    python3 tests/convert_to_v3.py <src_f2_dir> <dst_f3_dir>
"""

import json
import os
import shutil
import sys
import types
import importlib.util
from dataclasses import dataclass, field

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.join(HERE, "..", "addon", "kindle_review")

pkg = types.ModuleType("kindle_review")
pkg.__path__ = [PKG]
sys.modules["kindle_review"] = pkg
for modname in ("common", "packfmt"):
    spec = importlib.util.spec_from_file_location("kindle_review." + modname, os.path.join(PKG, modname + ".py"))
    mod = importlib.util.module_from_spec(spec)
    sys.modules["kindle_review." + modname] = mod
    spec.loader.exec_module(mod)

common = sys.modules["kindle_review.common"]
packfmt = sys.modules["kindle_review.packfmt"]


@dataclass
class PackData:
    today: int
    day_cutoff: int
    decks: dict = field(default_factory=dict)
    cards: list = field(default_factory=list)
    css: dict = field(default_factory=dict)


def convert(src: str, dst: str) -> dict:
    with open(os.path.join(src, "pack", "pack.json"), encoding="utf-8") as f:
        old = json.load(f)
    assert old.get("format") == 2, f"Expected format 2, got {old.get('format')}"

    if os.path.exists(dst):
        shutil.rmtree(dst)
    common.ensure_layout(dst)
    if os.path.isfile(os.path.join(src, "ack.json")):
        shutil.copy2(os.path.join(src, "ack.json"), os.path.join(dst, "ack.json"))
    src_rev = os.path.join(src, "reviews")
    if os.path.isdir(src_rev):
        for n in os.listdir(src_rev):
            if n.endswith(".jsonl"):
                shutil.copy2(os.path.join(src_rev, n), os.path.join(dst, "reviews", n))

    data = PackData(
        today=old["today"],
        day_cutoff=old["day_cutoff"],
        decks=old["decks"],
        css=old["css"],
    )
    bin_path = os.path.join(src, "pack", old["cards_file"])
    with open(bin_path, "rb") as bf:
        for c in old["cards"]:
            bf.seek(c["qo"])
            q = bf.read(c["ql"]).decode("utf-8")
            bf.seek(c["ao"])
            a = bf.read(c["al"]).decode("utf-8")
            rec = dict(c)
            rec["q"], rec["a"] = q, a
            data.cards.append(rec)

    src_media = os.path.join(src, "pack", "media")
    dst_media = os.path.join(dst, "pack", "media")
    math_files = {}
    if os.path.isdir(src_media):
        for n in os.listdir(src_media):
            p = os.path.join(src_media, n)
            if not os.path.isfile(p):
                continue
            if n.startswith("math-") and n.endswith(".svg"):
                math_files[n] = p
            else:
                shutil.copy2(p, os.path.join(dst_media, n))

    pack_dir = os.path.join(dst, "pack")
    cache_path = os.path.join(dst, ".test_bundle_cache.json")
    cache = packfmt.load_bundle_cache(cache_path)
    media_bundles = packfmt.build_media_bundles(pack_dir, math_files)
    card_bundles, card_locs = packfmt.build_card_bundles(pack_dir, data.cards, cache)
    state_file, state_raw_len, state_hash = packfmt.write_state_zlib(pack_dir, data, card_locs)

    pack = {
        "format": 3,
        "pack_id": old["pack_id"],
        "generated_at": old["generated_at"],
        "content_hash": old.get("content_hash", ""),
        "today": data.today,
        "day_cutoff": data.day_cutoff,
        "applied": old.get("applied", []),
        "decks": data.decks,
        "css": data.css,
        "state_file": state_file,
        "state_raw_len": state_raw_len,
        "state_hash": state_hash,
        "card_bundles": card_bundles,
        "media_bundles": media_bundles,
    }
    common.atomic_write_json(os.path.join(pack_dir, "pack.json"), pack)
    packfmt.save_bundle_cache(cache_path, cache)
    return pack


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("Usage: convert_to_v3.py <src_f2_dir> <dst_f3_dir>")
        sys.exit(2)
    convert(sys.argv[1], sys.argv[2])
