"""Exact inbox result budgets. All content is synthetic, with no archive access."""
import runpy
import unittest
from pathlib import Path

from tokenizer import encoder

worker = runpy.run_path(str(Path(__file__).resolve().parents[2] / "packaging/inbox.py"))


class InboxTokenTests(unittest.TestCase):
    def test_thread_budget(self):
        rows = [(245362 - i, 40, f"2026-12-19 16:25:{50-i}", "orders@example.org",
                 "Re: Shipping update", "*" if i % 2 == 0 else "") for i in range(5)]
        text = worker["render_list"]("id,box,UTC,from,subject,*unread", rows, dict(q="", limit=5, offset=0))
        for row in rows:
            self.assertIn(str(row[0]), text)
        self.assertIn("Re: Shipping update", text)
        self.assertLessEqual(len(encoder("o200k_base").encode_ordinary(text)), 86)

    def test_late_match_fits_one_small_reply(self):
        body = "Earlier update. " * 460 + "Delivery expected Friday." + " Later update." * 70
        reply = worker["page"](body, 0, "delivery expected")
        self.assertIn("Delivery expected Friday.", reply)
        self.assertLessEqual(len(encoder("o200k_base").encode_ordinary(reply)), 55)
