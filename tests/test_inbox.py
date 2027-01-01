"""Synthetic archives only. No macOS permissions or personal data required."""
import importlib.util
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("inbox", Path(__file__).resolve().parents[1] / "packaging/inbox.py")
inbox = importlib.util.module_from_spec(spec)
spec.loader.exec_module(inbox)


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.library = Path(root.name).resolve()
        self.sms = self.library / "Messages/chat.db"
        self.version = self.library / "Mail/V10"
        self.mail = self.version / "MailData/Envelope Index"
        self.sms.parent.mkdir()
        self.mail.parent.mkdir(parents=True)
        with sqlite3.connect(self.sms) as db:
            db.executescript("""
                CREATE TABLE chat(display_name,chat_identifier);
                CREATE TABLE chat_message_join(chat_id,message_id,message_date);
                CREATE TABLE handle(id);
                CREATE TABLE message(date,is_from_me,handle_id,text,attributedBody);
                INSERT INTO chat VALUES ('Group','abc'),(NULL,'other');
                INSERT INTO chat_message_join VALUES (1,1,1000000000),(2,2,2000000000);
                INSERT INTO handle VALUES ('Pat');
                INSERT INTO message VALUES (1000000000,0,1,'First',NULL);
            """)
            db.execute("INSERT INTO message VALUES (2000000000,1,NULL,NULL,?)",
                       (b"NSString\x01\x94\x84\x01+\x06Second\x86",))
        db.close()
        with sqlite3.connect(self.mail) as db:
            db.executescript("""
                CREATE TABLE mailboxes(url,unread_count);
                CREATE TABLE messages(mailbox,date_received,sender,subject,read,deleted,conversation_id);
                CREATE TABLE addresses(address,comment);
                CREATE TABLE subjects(subject);
                INSERT INTO mailboxes VALUES ('imap://ABC/INBOX',1),('imap://ABC/Other',0);
                INSERT INTO addresses VALUES ('pat@example.org','Pat');
                INSERT INTO subjects VALUES ('Invoice'),('Receipt'),('Deleted'),('Separate');
                INSERT INTO messages VALUES (1,100,1,1,0,0,33),(2,200,1,2,1,0,33),
                    (1,300,1,3,0,1,33),(2,400,1,4,1,0,0);
            """)
        db.close()
        self.body = self.version / "ABC/INBOX.mbox/UUID/Data/0/Messages/1.emlx"
        self.body.parent.mkdir(parents=True)

    def query(self, op, **kwargs):
        return inbox.run(dict(op=op, **kwargs), self.library)

    def test_access_checks_distinguish_permission_from_missing_data(self):
        with patch.object(Path, "iterdir", side_effect=PermissionError):
            self.assertEqual(self.query("checkMail"), "Denied")
        with patch.object(Path, "open", side_effect=PermissionError):
            self.assertEqual(self.query("checkMessages"), "Denied")
        self.sms.unlink()
        self.assertEqual(self.query("checkMessages"), "Missing")
        self.assertFalse(self.sms.exists())
        self.mail.unlink()
        self.assertEqual(self.query("checkMail"), "Missing")
        self.mail.write_bytes(b"invalid database")
        self.assertEqual(self.query("checkMail"), "Unavailable")
        self.sms.symlink_to(self.mail)
        self.assertEqual(self.query("checkMessages"), "Unsupported")

    def test_mutable_string_archives(self):
        # Messages archives some bodies as NSMutableAttributedString, whose NSString class
        # reference byte differs. Prefix captured from NSArchiver on macOS.
        prefix = (b"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x19NSMutableAttributedString\x00"
                  b"\x84\x84\x12NSAttributedString\x00\x84\x84\x08NSObject\x00\x85\x92\x84\x84\x84\x0f"
                  b"NSMutableString\x01\x84\x84\x08NSString\x01\x95\x84\x01+")
        self.assertEqual(inbox.message_text(None, prefix + b"\x07Gate 12\x86"), "Gate 12")
        long = "é" * 100
        self.assertEqual(inbox.message_text(None, prefix + b"\x81\xc8\x00" + long.encode() + b"\x86"), long)
        for broken in (prefix, prefix + b"\x07Gate", b"NSString\x01", b"NSString\x01\x95\x84\x02+\x01a",
                       b"NSString\x01\x93\x84\x01+\x01a", prefix + b"\x83" + b"a" * 200):
            self.assertEqual(inbox.message_text(None, broken), "")

    def test_chats_texts(self):
        self.assertEqual(self.query("checkMessages"), "Readable")
        self.assertEqual(self.query("text", id=2, offset=2), "cond")
        self.assertRaises(inbox.Unavailable, self.query, "send")
        self.assertIn("Group", self.query("chats", q="group"))
        self.assertIn("Second", self.query("texts", q="SECOND"))
        self.assertIn("First", self.query("texts", id=1, q="pat"))
        self.assertNotIn("Second", self.query("texts", id=1))
        self.assertIn("next offset=1", self.query("texts", limit=1))
        self.assertIn("First", self.query("texts", offset=1))
        self.assertEqual(self.query("texts", q="' OR 1=1 --"), "No local matches.")

    def test_mail_metadata(self):
        self.assertEqual(self.query("checkMail"), "Readable")
        self.assertIn("INBOX", self.query("boxes", q="inbox"))
        self.assertIn("Invoice", self.query("mail", id=1, q="pat"))
        self.assertNotIn("Receipt", self.query("mail", id=1))
        self.assertNotIn("Deleted", self.query("mail"))
        self.assertIn("Receipt", self.query("thread", id=1))
        self.assertNotIn("Separate", self.query("thread", id=1))
        self.assertNotIn("Invoice", self.query("thread", id=4))

    def test_read_downloaded_html_only(self):
        original = self.mail.read_bytes()
        raw = b"Content-Type: text/html\r\n\r\n<style>secret</style><p>Hello</p>" + b"x" * 2600
        self.body.write_bytes(str(len(raw)).encode() + b"\n" + raw + b"plist_metadata")
        page = self.query("read", id=1)
        self.assertIn("Hello", page)
        self.assertNotIn("secret", page)
        self.assertIn("next offset=2400", page)
        self.assertNotIn("plist_metadata", self.query("read", id=1, offset=2400))
        self.assertEqual(self.mail.read_bytes(), original)

    def test_missing_or_symlinked_files_fail_closed(self):
        self.assertRaises(inbox.Unavailable, self.query, "read", id=1)
        self.body.symlink_to(self.sms)
        self.assertRaises(inbox.Unavailable, self.query, "read", id=1)
        self.sms.unlink()
        self.assertRaises(sqlite3.OperationalError, self.query, "texts")
        self.assertFalse(self.sms.exists())
        self.assertEqual(self.query("checkMail"), "Readable")


if __name__ == "__main__":
    unittest.main()
