"""Focused reads against isolated, synthetic archives."""
import sqlite3
import unittest

import test_inbox as fixtures


class ExcerptTests(unittest.TestCase):
    def setUp(self):
        self.archive = fixtures.ArchiveTests()
        self.archive.setUp()
        self.addCleanup(self.archive.doCleanups)

    def test_unicode_and_whitespace_match_with_original_offsets(self):
        prefix = "ß📦" * 1300
        hit = "Straße\n \tPlan"
        gap = " (filler) " * 200
        body = prefix + hit + gap + "STRASSE plan" + "!" * 300
        with sqlite3.connect(self.archive.sms) as db:
            db.execute("UPDATE message SET text=? WHERE rowid=1", (body,))
        db.close()
        query = dict(id=1, q="  STRASSE    PLAN ")
        first = self.archive.query("text", **query)
        self.assertIn(f"[match={len(prefix)} next offset={len(prefix + hit)}]", first)
        self.assertIn("Straße Plan", first)
        self.assertLess(len(first), 240)
        second = self.archive.query("text", offset=len(prefix + hit), **query)
        self.assertIn(f"[match={len(prefix + hit + gap)}]", second)
        self.assertNotIn("next offset", second)
        self.assertIn("STRASSE plan", second)
        self.assertTrue(self.archive.query("text", id=1, offset=len(prefix)).startswith(hit))
        self.assertEqual(self.archive.query("text", offset=len(body), **query), "No match.")

    def test_typedstream_and_literal_search(self):
        self.assertEqual(self.archive.query("text", id=2, q="Eco"), "[match=1] Second")
        self.assertEqual(self.archive.query("text", id=2, q=".*"), "No match.")
        self.assertRaises(fixtures.inbox.Unavailable, self.archive.query, "text", id=2, q="  \t")
        self.assertEqual(fixtures.inbox.page("ß", 0, "s"), "[match=0] ß")

    def test_mail_search_skips_hidden_text_and_trailing_metadata(self):
        raw = (b"Content-Type: text/html; charset=utf-8\r\n\r\n"
               b"<style>hidden</style><p>" + b"word " * 1200
               + b"shipment&nbsp;dispatched Friday</p>")
        self.archive.body.write_bytes(str(len(raw)).encode() + b"\n" + raw + b"plist_metadata")
        excerpt = self.archive.query("read", id=1, q="Shipment dispatched")
        self.assertIn("[match=6000]", excerpt)
        self.assertIn("shipment dispatched Friday", excerpt)
        self.assertLess(len(excerpt), 145)
        self.assertEqual(self.archive.query("read", id=1, q="hidden"), "No match.")
        self.assertEqual(self.archive.query("read", id=1, q="plist_metadata"), "No match.")
        self.assertEqual(self.archive.query("read", id=1, offset=6000), "shipment dispatched Friday")
