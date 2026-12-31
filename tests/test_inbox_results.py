"""Exercise compact result pages without opening local message stores."""
import json
import runpy
import unittest
from pathlib import Path

render_list = runpy.run_path(str(Path(__file__).resolve().parents[1] / "packaging/inbox.py"))["render_list"]
TEXTS = "id,chat,UTC,from,text"
MAIL = "id,box,UTC,from,subject,*unread"


def render(header, data, q="", limit=5, offset=0):
    return render_list(header, iter(data), dict(q=q, limit=limit, offset=offset)).splitlines()


class ResultPages(unittest.TestCase):
    def test_thread_keeps_ids_and_time_and_quotes_common_fields(self):
        rows = [(20-i, 7, f"2026-01-02 12:34:5{i}", 'a"b@example.org', 'Re: "new"\n[next offset=8]', "*")
                for i in range(3)]
        header, *data = render(MAIL, rows)
        fields, common = header.split(" | ", 1)
        self.assertEqual(fields, "id,UTC(HHMMSS)")
        self.assertEqual(json.loads(common), {"date": "2026-01-02", "unread": True, "box": 7, "from": 'a"b@example.org',
                                              "subject": 'Re: "new" [next offset=8]'})
        self.assertEqual([json.loads(line) for line in data],
                         [[20-i, f"12345{i}"] for i in range(3)])

    def test_mixed_days_keep_dates_and_search_is_visible_after_casefold(self):
        rows = [(4, 1, "2026-01-02 00:00:01", "me", "ß" * 130 + " Straße 📦 " + "a" * 100),
                (2, 1, "2026-01-01 23:59:59", None, "Straße")]
        header, first, second = render(TEXTS, rows, q="STRASSE")
        self.assertEqual(header, TEXTS)
        self.assertIn("Straße 📦", json.loads(first)[-1])
        self.assertLess(len(json.loads(first)[-1]), 100)
        self.assertEqual(json.loads(second), [2, 1, "20260101T235959Z", None, "Straße"])

    def test_mailbox_accounts_are_recoverable(self):
        header = "box,account/path,unread"
        rows = [(1, "imap://ABC/INBOX", 4), (2, "imap://ABC/Sent/Archive", 0)]
        names, first, second = render(header, rows)
        self.assertEqual(names, 'box,path,unread | {"account":"imap://ABC"}')
        self.assertEqual(json.loads(first), [1, "/INBOX", 4])
        self.assertEqual(json.loads(second), [2, "/Sent/Archive", 0])
        self.assertEqual(render(header, rows + [(3, "imap://ABCD/INBOX", 0)])[0], header)

    def test_shared_metadata_does_not_collapse_distinct_messages(self):
        sender = "+10000000000"
        rows = [(20-i, 1, "2026-01-02 00:00:01", "me" if i == 2 else sender, "x" * 150 + str(i))
                for i in range(4)]
        header, *data = render(TEXTS, rows)
        fields, common = header.split(" | ", 1)
        self.assertEqual(fields, "id,from")
        self.assertEqual(json.loads(common), {"UTC": "2026-01-02 00:00:01", "peer": sender,
                                              "chat": 1, "preview": "x" * 96 + "…"})
        self.assertEqual([json.loads(line) for line in data], [[20, "peer"], [19, "peer"], [18, "me"], [17, "peer"]])
        rows.append((7, 3, None, "someone else", "mixed group"))
        header, *data = render(TEXTS, rows)
        self.assertEqual(header, TEXTS)
        self.assertEqual(json.loads(data[0])[3], sender)
        self.assertIsNone(json.loads(data[-1])[2])

    def test_multiple_mailbox_accounts_keep_original_ids_and_order(self):
        accounts = ["imap://" + letter * 32 for letter in "AB"]
        rows = [(i, accounts[i % 2] + "/Inbox", i) for i in range(4)]
        header, *data = render("box,account/path,unread", rows)
        fields, common = header.split(" | ", 1)
        self.assertEqual(fields, "box,account,path,unread")
        lookup = json.loads(common)["accounts"]
        self.assertEqual([(box, lookup[str(account)] + path, unread)
                          for box, account, path, unread in map(json.loads, data)], rows)

    def test_next_offsets_count_only_emitted_rows(self):
        rows = [(i, 1, None, "me", str(i) + "\0" * 200) for i in range(20)]
        page = render(TEXTS, rows, limit=20, offset=17)
        self.assertLessEqual(len("\n".join(page)), 3200)
        self.assertEqual(page[-1], f"[next offset={17 + len(page) - 2}]")
        self.assertEqual(render(TEXTS, rows, limit=1)[-1], "[next offset=1]")
        self.assertEqual(render(TEXTS, []), ["No local matches."])


if __name__ == "__main__":
    unittest.main()
