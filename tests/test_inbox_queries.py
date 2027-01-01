"""Exercise the indexed query paths independently of compact rendering."""
import sqlite3
import unittest
from unittest.mock import patch

import test_inbox as fixtures


class IndexedQueries(unittest.TestCase):
    def setUp(self):
        self.archive = fixtures.ArchiveTests()
        self.archive.setUp()
        self.addCleanup(self.archive.doCleanups)
        with sqlite3.connect(self.archive.sms) as db:
            db.executescript("""
                CREATE INDEX by_date ON message(date);
                CREATE INDEX by_chat ON chat_message_join(chat_id,message_date,message_id);
                CREATE INDEX by_message ON chat_message_join(message_id);
                INSERT INTO chat VALUES ('empty',NULL), ('undated',NULL);
                INSERT INTO message VALUES (2000000000,0,1,'Straße',zeroblob(300)),
                    (3000000000,0,1,'orphan',NULL);
                INSERT INTO chat_message_join VALUES (1,3,2000000000),(4,3,NULL);
            """)
        db.close()
        with sqlite3.connect(self.archive.mail) as db:
            db.executescript("""
                CREATE INDEX by_box ON messages(mailbox,deleted,date_received);
                CREATE INDEX by_date ON messages(deleted,date_received);
                CREATE INDEX by_thread ON messages(conversation_id);
                INSERT INTO messages VALUES (1,100,1,1,0,0,0),(1,100,1,2,0,0,NULL);
                UPDATE addresses SET comment='Straße';
            """)
        db.close()

    def ids(self, op, **kwargs):
        with patch.object(fixtures.inbox, "render_list", lambda _, rows, args: [r[0] for r in rows]):
            return self.archive.query(op, **kwargs)

    def test_indexed_chats_and_texts(self):
        self.assertEqual(self.ids("chats"), [2, 1, 4])
        self.assertEqual(self.ids("chats", q="ABC"), [1])
        self.assertEqual(self.ids("texts"), [3, 3, 2, 1])
        self.assertEqual(self.ids("texts", id=1, offset=1), [1])
        self.assertEqual(self.ids("texts", id=2, q="Second"), [2])
        with patch.object(fixtures.inbox, "message_text", side_effect=AssertionError):
            self.assertEqual(self.ids("texts", id=1, q="STRASSE"), [3])

    def test_indexed_mail_filters_and_threads(self):
        self.assertEqual(self.ids("boxes", q="OTHER"), [2])
        self.assertEqual(self.ids("mail", id=1, q="STRASSE"), [6, 5, 1])
        self.assertEqual(self.ids("thread", id=1), [2, 1])
        for anchor in (4, 5, 6):
            self.assertEqual(self.ids("thread", id=anchor), [anchor])
        for anchor in (3, 999):
            self.assertEqual(self.ids("thread", id=anchor), [])

    def test_fast_mail_page_and_fallback_keep_order_and_offset(self):
        with sqlite3.connect(self.archive.mail) as db:
            db.executemany("INSERT INTO messages VALUES (1,?,1,1,0,0,1)",
                           ((1000 + i,) for i in range(150)))
        db.close()
        # Recent hits by display name and subject, then an older hit outside
        # the probe window. The deleted row never becomes a candidate.
        self.assertEqual(self.ids("mail", q="strasse", offset=2, limit=2), [154, 153, 152])
        self.assertEqual(self.ids("mail", q="INVOICE", offset=127, limit=2), [29, 28, 27])
        self.assertEqual(self.ids("mail", q="receipt"), [2, 6])
        self.assertEqual(self.ids("mail", q="Deleted"), [])
        self.assertEqual(self.ids("mail", q="STRASSE", offset=150), [4, 2, 6, 5, 1])

    def test_broad_search_by_handle_and_typedstream(self):
        self.assertEqual(self.ids("texts", q="pat"), [3, 3, 1])
        self.assertEqual(self.ids("texts", q="Second"), [2])
        self.assertEqual(self.ids("texts", q="STRASSE"), [3, 3])
        self.assertEqual(self.ids("texts", q="orphan"), [])
