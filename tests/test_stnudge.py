"""Pure-logic tests (no anki/aqt needed): Syncthing config parsing and the review-log snapshot compare.

    python -m unittest discover tests
"""

import importlib.util
import os
import shutil
import tempfile
import unittest

PKG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "addon", "kindle_review")


def load(name):
    """Import a stdlib-only add-on module by path, without running the package's __init__ (which needs aqt)."""
    spec = importlib.util.spec_from_file_location("kr_" + name, os.path.join(PKG, name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


stnudge = load("stnudge")
common = load("common")

CONFIG = """<configuration version="37">
  <folder id="abcd-1234" label="Anki" path="{path}" type="sendreceive"></folder>
  <folder id="other-1" label="Other" path="{other}" type="sendreceive"></folder>
  <gui enabled="true" tls="{tls}" debugging="false">
    <address>{address}</address>
    <apikey>SECRETKEY</apikey>
  </gui>
</configuration>"""


class ParseConfigTest(unittest.TestCase):
    def setUp(self):
        self.base = tempfile.mkdtemp()
        self.folder = os.path.join(self.base, "anki-kindle")
        self.other = os.path.join(self.base, "other")

    def tearDown(self):
        shutil.rmtree(self.base, ignore_errors=True)

    def xml(self, tls="false", address="127.0.0.1:8384", path=None):
        return CONFIG.format(path=path or self.folder, other=self.other, tls=tls, address=address)

    def test_match(self):
        self.assertEqual(stnudge.parse_config(self.xml(), self.folder),
                         ("http://127.0.0.1:8384", "SECRETKEY", "abcd-1234"))

    def test_other_folder_matches_its_own_id(self):
        self.assertEqual(stnudge.parse_config(self.xml(), self.other)[2], "other-1")

    def test_no_match(self):
        self.assertIsNone(stnudge.parse_config(self.xml(), os.path.join(self.base, "nope")))

    def test_tls_uses_https(self):
        self.assertEqual(stnudge.parse_config(self.xml(tls="true", address="localhost:8443"), self.folder)[0],
                         "https://localhost:8443")

    def test_wildcard_address_becomes_loopback(self):
        self.assertEqual(stnudge.parse_config(self.xml(address="0.0.0.0:8384"), self.folder)[0],
                         "http://127.0.0.1:8384")

    def test_trailing_separator_and_case_tolerated(self):
        sep = os.sep
        self.assertIsNotNone(stnudge.parse_config(self.xml(path=self.folder + sep), self.folder))
        self.assertIsNotNone(stnudge.parse_config(self.xml(), self.folder + sep))
        self.assertIsNotNone(stnudge.parse_config(self.xml(), self.folder.upper() if os.name == "nt" else self.folder))

    def test_tilde_expanded(self):
        home_folder = os.path.join(os.path.expanduser("~"), "anki-kindle-test")
        self.assertIsNotNone(stnudge.parse_config(self.xml(path="~/anki-kindle-test"), home_folder))

    def test_garbage(self):
        self.assertIsNone(stnudge.parse_config("not xml", self.folder))
        self.assertIsNone(stnudge.parse_config("<configuration/>", self.folder))

    def test_explicit_config_candidate_first(self):
        c = stnudge.config_candidates(os.path.join(self.base, "st"))
        self.assertEqual(c[0], os.path.join(self.base, "st", "config.xml"))
        c = stnudge.config_candidates(os.path.join(self.base, "my.xml"))
        self.assertEqual(c[0], os.path.join(self.base, "my.xml"))
        self.assertGreater(len(stnudge.config_candidates("")), 0)


class SnapshotTest(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.rdir = os.path.join(self.folder, "reviews")
        os.makedirs(self.rdir)

    def tearDown(self):
        shutil.rmtree(self.folder, ignore_errors=True)

    def write(self, name, text, mtime_ns=None):
        path = os.path.join(self.rdir, name)
        with open(path, "w") as f:
            f.write(text)
        if mtime_ns is not None:
            os.utime(path, ns=(mtime_ns, mtime_ns))

    def test_new_file_triggers(self):
        self.write("a.jsonl", "x\n")
        prev = common.snapshot_reviews(self.folder)
        self.assertFalse(common.reviews_changed(prev, common.snapshot_reviews(self.folder)))
        self.write("b.jsonl", "y\n")
        self.assertTrue(common.reviews_changed(prev, common.snapshot_reviews(self.folder)))

    def test_modified_triggers(self):
        self.write("a.jsonl", "x\n", 1_000_000_000_000)
        prev = common.snapshot_reviews(self.folder)
        self.write("a.jsonl", "x\n", 2_000_000_000_000)  # same size, newer mtime
        self.assertTrue(common.reviews_changed(prev, common.snapshot_reviews(self.folder)))
        prev = common.snapshot_reviews(self.folder)
        self.write("a.jsonl", "x\nmore\n", 2_000_000_000_000)  # same mtime, bigger
        self.assertTrue(common.reviews_changed(prev, common.snapshot_reviews(self.folder)))

    def test_deletion_alone_does_not_trigger(self):
        self.write("a.jsonl", "x\n")
        self.write("b.jsonl", "y\n")
        prev = common.snapshot_reviews(self.folder)
        os.remove(os.path.join(self.rdir, "a.jsonl"))
        self.assertFalse(common.reviews_changed(prev, common.snapshot_reviews(self.folder)))

    def test_ignores_non_jsonl_and_missing_dir(self):
        self.write("a.jsonl.tmp", "x\n")
        self.write("notes.txt", "x\n")
        self.assertEqual(common.snapshot_reviews(self.folder), {})
        self.assertEqual(common.snapshot_reviews(os.path.join(self.folder, "missing")), {})


if __name__ == "__main__":
    unittest.main()
