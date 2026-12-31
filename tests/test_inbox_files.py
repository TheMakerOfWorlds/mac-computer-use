"""Downloaded Mail attachments, using isolated fixtures only."""
import base64
import io
import sqlite3
import unittest
import zipfile
from email.message import EmailMessage

import test_inbox as fixtures


class AttachmentTests(unittest.TestCase):
    def setUp(self):
        self.archive = fixtures.ArchiveTests()
        self.archive.setUp()
        self.addCleanup(self.archive.doCleanups)
        self.folder = self.archive.body.parent.parent / "Attachments/1/2"
        self.folder.mkdir(parents=True)

    def files(self, **options):
        return self.archive.query("files", id=1, **options)

    def message(self, attachments):
        msg = EmailMessage()
        msg.set_content("Message body")
        for name, data, kind in attachments:
            msg.add_attachment(data, maintype=kind.split("/")[0], subtype=kind.split("/")[1], filename=name)
        raw = msg.as_bytes()
        self.archive.body.write_bytes(str(len(raw)).encode() + b"\n" + raw)

    def test_embedded(self):
        self.message([("note.txt", "résumé\nline two".encode(), "text/plain"),
                      ("pic.png", b"\x89PNG\r\n\x1a\nabc", "image/png")])
        self.assertIn("note.txt", self.files())
        self.assertNotIn("résumé", self.files())
        self.assertIn("next offset=1", self.files(limit=1))
        self.assertIn("pic.png", self.files(offset=1))
        self.assertIn("résumé", self.files(part=1, q="RÉSUMÉ"))
        image = self.files(part=2)
        self.assertEqual(image["format"], "image")
        self.assertTrue(base64.b64decode(image["data"]).endswith(b"abc"))
        self.assertEqual(self.archive.query("read", id=1), "Message body")

    def test_detached(self):
        file = self.folder / "budget.csv"
        file.write_text("item,cost\ncity,10")
        (self.folder / "outside.txt").symlink_to(self.archive.sms)
        self.message([("budget.csv", b"", "text/csv")])
        self.assertEqual(self.files().count("budget.csv"), 1)
        self.assertNotIn("outside.txt", self.files())
        self.assertEqual(self.files(part=1), file.read_text())
        self.assertRaises(fixtures.inbox.Unavailable, self.files, part=2)
        self.assertRaises(fixtures.inbox.Unavailable, self.archive.query, "files", id=3)

    def test_missing_and_large(self):
        with sqlite3.connect(self.archive.mail) as db:
            db.executescript("CREATE TABLE attachments(message,name); INSERT INTO attachments VALUES(1,'missing.pdf');")
        db.close()
        self.assertIn("not downloaded", self.files())
        self.assertRaises(fixtures.inbox.Unavailable, self.files, part=1)
        with (self.folder / "large.pdf").open("wb") as file:
            file.truncate(9 * 1024 * 1024)
        self.assertRaises(fixtures.inbox.Unavailable, self.files, part=1)

    def test_docx_and_unsupported(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as doc:
            doc.writestr("word/document.xml", '<d xmlns="urn:word"><p><t>Example</t></p></d>')
        self.message([("doc.docx", buf.getvalue(), "application/octet-stream"),
                      ("unknown.bin", b"data", "application/octet-stream")])
        self.assertEqual(self.files(part=1), "Example")
        self.assertRaises(fixtures.inbox.Unavailable, self.files, part=2)
