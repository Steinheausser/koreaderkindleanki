"""Stdlib-only unit tests for Format 3 packfmt.py (no anki/aqt required).

    python3 -m unittest discover -s tests -p "test_packfmt.py"
"""

import importlib.util
import json
import os
import shutil
import sys
import tempfile
import types
import unittest
import zlib
from dataclasses import dataclass, field

PKG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "addon", "kindle_review")


def _load_pkg():
    pkg = types.ModuleType("kindle_review")
    pkg.__path__ = [PKG]
    sys.modules["kindle_review"] = pkg
    for name in ("common", "packfmt"):
        spec = importlib.util.spec_from_file_location("kindle_review." + name, os.path.join(PKG, name + ".py"))
        mod = importlib.util.module_from_spec(spec)
        sys.modules["kindle_review." + name] = mod
        spec.loader.exec_module(mod)
    return sys.modules["kindle_review.common"], sys.modules["kindle_review.packfmt"]


common, packfmt = _load_pkg()


@dataclass
class FakePackData:
    today: int = 100
    day_cutoff: int = 1800000000
    decks: dict = field(default_factory=dict)
    cards: list = field(default_factory=list)
    css: dict = field(default_factory=dict)


class PackFmtTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.pack_dir = os.path.join(self.tmp, "pack")
        self.src_media = os.path.join(self.tmp, "src_media")
        os.makedirs(self.pack_dir)
        os.makedirs(self.src_media)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_zbin_roundtrip_and_sticky_reuse(self):
        cards = []
        for i in range(150):
            did = 10 if i < 100 else 20
            cards.append({
                "cid": 1000 + i, "nid": 2000 + i, "did": did, "mid": "m1",
                "queue": 0 if i % 3 == 0 else 2, "type": 0 if i % 3 == 0 else 2,
                "left": 2, "due_day": i % 5, "new_pos": i,
                "labels": ["<1m", "<6m", "<10m", "4d"],
                "q": f"Question {i} üñîçødé",
                "a": f"Question {i} üñîçødé<hr id=answer>Answer {i}",
            })
        cache = packfmt.load_bundle_cache(None)
        manifest1, locs1 = packfmt.build_card_bundles(self.pack_dir, cards, cache)
        self.assertEqual(set(manifest1), {"10", "20"})
        f10 = os.path.join(self.pack_dir, manifest1["10"]["file"])
        f20 = os.path.join(self.pack_dir, manifest1["20"]["file"])
        self.assertTrue(os.path.isfile(f10))
        self.assertTrue(os.path.isfile(f20))

        # Verify slicing a few cards
        for idx in (0, 63, 64, 99, 100, 149):
            c = cards[idx]
            did = str(c["did"])
            fpath = os.path.join(self.pack_dir, manifest1[did]["file"])
            q, a = packfmt.read_zbin_card(fpath, *locs1[c["cid"]])
            self.assertEqual(q, c["q"])
            self.assertEqual(a, c["a"])

        # Drop 10 cards from deck 10 (still >= 65% of 100): deck 10 & 20 zbin files must be reused untouched!
        mt10 = os.path.getmtime(f10)
        cards_sub = [c for i, c in enumerate(cards) if not (c["did"] == 10 and i < 10)]
        manifest2, locs2 = packfmt.build_card_bundles(self.pack_dir, cards_sub, cache)
        self.assertEqual(manifest2["10"]["file"], manifest1["10"]["file"])
        self.assertEqual(os.path.getmtime(f10), mt10)
        self.assertEqual(locs2[cards[15]["cid"]], locs1[cards[15]["cid"]])

        # Modify 1 card in deck 20: deck 10 still reused, deck 20 rebuilt
        cards_mod = list(cards_sub)
        cards_mod[-1] = dict(cards_mod[-1], a="Changed Answer!")
        manifest3, locs3 = packfmt.build_card_bundles(self.pack_dir, cards_mod, cache)
        self.assertEqual(manifest3["10"]["file"], manifest1["10"]["file"])
        self.assertNotEqual(manifest3["20"]["file"], manifest1["20"]["file"])
        q, a = packfmt.read_zbin_card(os.path.join(self.pack_dir, manifest3["20"]["file"]), *locs3[cards_mod[-1]["cid"]])
        self.assertEqual(a, "Changed Answer!")

        # state.zlib roundtrip
        data = FakePackData(cards=cards_mod)
        sfile, slen, _sh = packfmt.write_state_zlib(self.pack_dir, data, locs3)
        with open(os.path.join(self.pack_dir, sfile), "rb") as sf:
            raw = zlib.decompress(sf.read())
        self.assertEqual(len(raw), slen)
        st = json.loads(raw.decode("utf-8"))
        self.assertEqual(len(st["cards"]), len(cards_mod))
        self.assertEqual(st["dids"], [10, 20])
        self.assertEqual(st["labels"], [["<1m", "<6m", "<10m", "4d"]])

    def test_zpak_sharding_and_append(self):
        math_files = {}
        for i in range(405):
            name = f"math-{i:04d}.svg"
            p = os.path.join(self.src_media, name)
            with open(p, "wb") as f:
                f.write(f"<svg>{i}</svg>".encode())
            math_files[name] = p

        mb1 = packfmt.build_media_bundles(self.pack_dir, math_files)
        self.assertEqual(len(mb1), 2)
        self.assertEqual(mb1[0]["file"][:8], "math-00-")
        self.assertEqual(mb1[1]["file"][:8], "math-01-")

        idx0 = packfmt.read_zpak_index(os.path.join(self.pack_dir, mb1[0]["file"]))
        idx1 = packfmt.read_zpak_index(os.path.join(self.pack_dir, mb1[1]["file"]))
        self.assertEqual(len(idx0), 400)
        self.assertEqual(len(idx1), 5)

        # Verify decompression of an entry
        name0, off0, clen0, rlen0 = idx0[42]
        raw0 = packfmt.read_zpak_entry(os.path.join(self.pack_dir, mb1[0]["file"]), off0, clen0, rlen0)
        with open(math_files[name0], "rb") as mf:
            self.assertEqual(raw0, mf.read())

        # Add 3 more SVGs: sealed shard 00 is untouched, open shard 01 grows to 8 entries
        for i in range(405, 408):
            name = f"math-{i:04d}.svg"
            p = os.path.join(self.src_media, name)
            with open(p, "wb") as f:
                f.write(f"<svg>{i}</svg>".encode())
            math_files[name] = p

        mb2 = packfmt.build_media_bundles(self.pack_dir, math_files)
        self.assertEqual(len(mb2), 2)
        self.assertEqual(mb2[0]["file"], mb1[0]["file"])
        self.assertNotEqual(mb2[1]["file"], mb1[1]["file"])
        idx1_new = packfmt.read_zpak_index(os.path.join(self.pack_dir, mb2[1]["file"]))
        self.assertEqual(len(idx1_new), 8)
        self.assertFalse(os.path.exists(os.path.join(self.pack_dir, mb1[1]["file"])))


if __name__ == "__main__":
    unittest.main()
