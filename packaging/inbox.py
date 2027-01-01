"""Read-only worker for the native broker. Bounded requests over a private pipe."""
import contextlib
import json
import signal
import sqlite3
import sys
from pathlib import Path
from urllib.parse import unquote, urlsplit


class Unavailable(Exception):
    """Only fixed, non-sensitive diagnostics may leave the worker."""


def compact(value, size, needle):
    text = " ".join(value.split())
    if len(text) <= size:
        return text
    # A prefix alone can hide the only match in a long message.
    start = 0
    if needle:
        folded = text.casefold()
        pos = folded.find(needle)
        if pos >= 0:
            if len(folded) != len(text):
                # Case folding can expand one character (e.g. ß -> ss).
                remaining = pos
                for pos, char in enumerate(text):
                    remaining -= len(char.casefold())
                    if remaining < 0:
                        break
            size = max(size, len(needle))
            start = max(0, min(pos - (size - len(needle)) // 2, len(text) - size))
    return ("…" if start else "") + text[start:start + size] + ("…" if start + size < len(text) else "")


def mailbox_fields(names, rows, i, values, shared):
    accounts = []
    for value in values:
        scheme, _, rest = (value or "").partition("://")
        host, slash, _ = rest.partition("/")
        if not scheme or not host or not slash:
            return
        accounts.append(scheme + "://" + host)
    unique = list(dict.fromkeys(accounts))
    if len(unique) == 1:
        shared["account"] = unique[0]
        names[i] = "path"
        for row in rows:
            row[i] = row[i][len(unique[0]):]
    elif len(unique) <= min(4, len(rows) // 2) and all(24 < len(a) <= 80 and a.isascii() and a.isprintable() for a in unique):
        # Preserve mailbox IDs and order when accounts are interleaved.
        numbers = {account: n for n, account in enumerate(unique, 1)}
        shared["accounts"] = {n: account for account, n in numbers.items()}
        names[i:i + 1] = ["account", "path"]
        for row, account in zip(rows, accounts):
            row[i:i + 1] = [numbers[account], row[i][len(account):]]


def shared_fields(names, rows):
    """Factor page-wide metadata out of the JSON rows, keeping all IDs recoverable."""
    shared = {}
    if len(rows) < 2:
        return shared
    for i in reversed(range(len(names))):
        name = names[i]
        values = [row[i] for row in rows]
        first = values[0]
        same = all(v == first for v in values)
        if name in ("UTC", "lastUTC") and not same:
            if first and all(v and v[:11] == first[:11] for v in values):
                shared["date"] = first[:10]
                names[i] += "(HHMMSS)"
                for row in rows:
                    row[i] = row[i][11:].replace(":", "")
            else:
                # ISO 8601 basic format retains dates and full UTC precision.
                for row in rows:
                    if row[i]:
                        row[i] = row[i].replace("-", "").replace(" ", "T").replace(":", "") + "Z"
        elif name == "account/path":
            mailbox_fields(names, rows, i, values, shared)
        elif name == "from" and not same and "me" in values:
            peer = next((v for v in values if v != "me"), None)
            if (peer and len(peer) >= 10 and values.count(peer) >= 3 and "…" not in peer
                    and all(v in ("me", peer) for v in values)):
                shared["peer"] = peer
                for row in rows:
                    if row[i] == peer:
                        row[i] = "peer"
        elif same and i and (len(rows) > 2 or len(str(first)) > 12):
            if name == "*unread":
                shared["unread"] = first == "*"
            elif name == "text" and first:
                shared["preview" if "…" in first else "text"] = first
            elif name in ("from", "subject", "UTC", "lastUTC", "chat", "box") and first and "…" not in str(first):
                shared[name] = first
            else:
                continue
            names.pop(i)
            for row in rows:
                row.pop(i)
    return shared


def render_list(columns, cursor, args):
    def encode(value):
        return json.dumps(value, ensure_ascii=False, separators=(",", ":"))

    names = columns.split(",")
    needle = " ".join(args["q"].casefold().split())
    rows = []
    more = False
    for row in cursor:
        if len(rows) == args["limit"]:
            more = True
            break
        rows.append([compact(v, 96 if name in ("text", "subject") else 180, needle)
                     if isinstance(v, str) else v for name, v in zip(names, row)])
    if not rows:
        return "No local matches."
    shared = shared_fields(names, rows)
    lines = [",".join(names) + (" | " + encode(shared) if shared else "")]
    length = len(lines[0])
    for row in rows:
        line = encode(row)
        length += len(line) + 1
        if length > 3170 and len(lines) > 1:
            more = True
            break
        lines.append(line)
    if more:
        lines.append(f"[next offset={args['offset'] + len(lines) - 1}]")
    return "\n".join(lines)


def message_text(text, blob):
    # Modern Messages often stores the NSString only in an NSArchiver typedstream.
    # Read the length-prefixed UTF-8 span without instantiating archived objects.
    if (text and text != "\ufffc") or not blob:
        return text or ""
    # The class reference byte is 0x94 for NSString and 0x95 for NSMutableString.
    _, _, data = blob.partition(b"NSString\x01")
    if data[:4] not in (b"\x94\x84\x01+", b"\x95\x84\x01+") or len(data) < 5:
        return ""
    data = data[4:]
    width = {0x81: 2, 0x82: 4}.get(data[0], 0)
    if not width and data[0] > 0x7f:
        return ""
    size = int.from_bytes(data[1:1 + width], "little") if width else data[0]
    start = 1 + width
    if size > len(data) - start:
        return ""
    return data[start:start + size].decode("utf-8", "replace")


def messages(db, op, args):
    if op == "chats":
        # The chat/date index can seek to each chat's newest row. Avoid grouping
        # the entire join table, while retaining chats whose dates are all NULL.
        scope = "AND matches(c.display_name,c.chat_identifier)" if args["q"] else ""
        return f"""SELECT c.rowid, coalesce(nullif(c.display_name,''),c.chat_identifier),
                   datetime((SELECT max(message_date) FROM chat_message_join WHERE chat_id=c.rowid)
                            /1000000000+978307200,'unixepoch')
                   FROM chat c WHERE EXISTS (SELECT 1 FROM chat_message_join WHERE chat_id=c.rowid)
                   {scope}
                   ORDER BY (SELECT max(message_date) FROM chat_message_join WHERE chat_id=c.rowid)
                   DESC,c.rowid DESC""", "chat,name,lastUTC"
    db.create_function("body", 2, message_text)
    # Drive a scoped lookup from the chat index, and a global list from
    # message.date so SQLite can stop as soon as the requested page is full.
    if args["id"] is not None:
        source = """chat_message_join j CROSS JOIN message m ON m.rowid=j.message_id
                    LEFT JOIN handle h ON h.rowid=m.handle_id"""
        scope = "AND j.chat_id=:id"
    else:
        # Test sender/text before looking up chat membership on broad searches.
        source = """message m LEFT JOIN handle h ON h.rowid=m.handle_id
                    CROSS JOIN chat_message_join j ON j.message_id=m.rowid"""
        scope = ""
    # Don't copy attributedBody into Python for plain-text messages.
    body = "CASE WHEN m.text IS NULL OR m.text IN ('','\ufffc') THEN body(m.text,m.attributedBody) ELSE m.text END"
    search = ""
    if args["q"]:
        # Broad searches can test each handle once, before joining matches.
        # Within one chat the direct sender lookup is cheaper.
        sender = ("m.handle_id IN (SELECT rowid FROM handle WHERE matches(id))"
                  if args["id"] is None else "matches(h.id)")
        needle = args["q"].casefold()
        db.create_function("blob_matches", 2, lambda txt, blob: needle in message_text(txt, blob).casefold())
        search = f"""AND ({sender} OR CASE WHEN m.text IS NULL OR m.text IN ('','\ufffc')
                           THEN blob_matches(m.text,m.attributedBody) ELSE matches(m.text) END)"""
    return f"""SELECT m.rowid,j.chat_id,datetime(m.date/1000000000+978307200,'unixepoch'),
               CASE WHEN m.is_from_me THEN 'me' ELSE h.id END,
               coalesce(nullif({body},''),'[no text]')
               FROM {source}
               WHERE 1 {scope} {search}
               ORDER BY m.date DESC,m.rowid DESC,j.chat_id""", "id,chat,UTC,from,text"


def mail_query(db, op, args, recent=False):
    if op == "boxes":
        search = "WHERE matches(unquote(url))" if args["q"] else ""
        return f"""SELECT rowid,unquote(url),unread_count FROM mailboxes
                   {search} ORDER BY unread_count DESC,rowid""", "box,account/path,unread"
    scope = "AND m.mailbox=:id" if args["id"] is not None else ""
    if op == "thread":
        # Keep the anchor and results in one snapshot. A missing, deleted or
        # unthreaded anchor must never select unrelated unthreaded messages.
        db.execute("BEGIN")
        anchor = db.execute("SELECT conversation_id FROM messages WHERE rowid=:id AND deleted=0", args).fetchone()
        if anchor and anchor[0]:
            args["thread"] = anchor[0]
            scope = "AND m.conversation_id=:thread"
        else:
            scope = "AND m.rowid=:id"
    # A sort on the small thread is cheaper than walking the entire deletion/date index.
    date = "+m.date_received" if op == "thread" else "m.date_received"
    search = ""
    if args["q"] and not recent:
        if args["id"] is None:
            # Repeated senders and subjects need folding once per distinct record.
            search = """AND (m.sender IN (SELECT rowid FROM addresses WHERE matches(address,comment))
                         OR m.subject IN (SELECT rowid FROM subjects WHERE matches(subject)))"""
        else:
            search = "AND matches(a.address,a.comment,s.subject)"
    return f"""SELECT m.rowid,m.mailbox,datetime(m.date_received,'unixepoch'),a.address,s.subject,
               CASE WHEN m.read=0 THEN '*' ELSE '' END{',a.comment' if recent else ''}
               FROM messages m LEFT JOIN addresses a ON m.sender=a.rowid
               LEFT JOIN subjects s ON m.subject=s.rowid
               WHERE m.deleted=0 {scope} {search}
               ORDER BY {date} DESC,m.rowid DESC""", "id,box,UTC,from,subject,*unread"


def mail_roots(version, mailbox, rowid):
    from itertools import chain

    url = urlsplit(mailbox)
    parts = [unquote(p) for p in url.path.split("/") if p]
    account = url.hostname
    if (url.scheme not in ("imap", "pop", "local") or not account or url.netloc.lower() != account
            or any(p in (".", "..") or "/" in p or "\0" in p for p in [account] + parts)):
        raise Unavailable("Unsupported mailbox location.")
    folder = version / url.netloc
    for part in parts:
        folder /= part + ".mbox"
    if folder.resolve() != folder:
        raise Unavailable("Unsupported mailbox location.")
    # Versions of Mail use either a mailbox Data directory or a UUID/Data child.
    bucket = list(str(rowid // 1000)[::-1])
    for base in chain((folder,), folder.glob("*")):
        root = base.joinpath("Data", *bucket)
        if root.resolve() == root:
            yield root


def emlx(version, mailbox, rowid):
    for root in mail_roots(version, mailbox, rowid):
        path = root / "Messages" / f"{rowid}.emlx"
        if not path.is_file():
            path = root / "Messages" / f"{rowid}.partial.emlx"
        if path.resolve() != path or not path.is_file():
            continue
        with path.open("rb") as stream:
            size = int(stream.readline(32))
            if not 0 < size <= 8 * 1024 * 1024:
                raise Unavailable("Downloaded message exceeds 8 MiB or is incomplete.")
            raw = stream.read(size)
            if len(raw) == size:
                return raw
    raise Unavailable("No downloaded body for this message.")


def mailbox_for(db, args):
    row = db.execute("""SELECT b.url FROM messages m JOIN mailboxes b ON m.mailbox=b.rowid
                      WHERE m.rowid=:id AND m.deleted=0""", args).fetchone()
    if not row:
        raise Unavailable("No such local email.")
    return row[0]


def parse_message(raw):
    from email import policy
    from email.parser import BytesParser

    return BytesParser(policy=policy.default).parsebytes(raw)


def read_mail(db, version, args):
    message = parse_message(emlx(version, mailbox_for(db, args), args["id"]))
    part = message.get_body(preferencelist=("plain", "html"))
    if not part:
        raise Unavailable("No readable text body.")
    body = part.get_content()
    return page(" ".join(visible_text(body, part.get_content_subtype() == "html").split()), args["offset"], args["q"])


def visible_text(body, html):
    if html:
        from html.parser import HTMLParser

        class VisibleText(HTMLParser):
            hidden = False

            def handle_starttag(self, tag, attrs):
                if tag in ("script", "style", "head"):
                    self.hidden = True

            def handle_endtag(self, tag):
                if tag in ("script", "style", "head"):
                    self.hidden = False

            def handle_data(self, data):
                if not self.hidden:
                    chunks.append(data)
        chunks = []
        parser = VisibleText()
        parser.feed(body)
        parser.close()
        body = " ".join(chunks)
    return body


def attachment_entries(db, version, args):
    # Never form a file path from a MIME name, message header or caller input.
    mailbox = mailbox_for(db, args)
    rowid = args["id"]
    entries = []
    for root in mail_roots(version, mailbox, rowid):
        folder = root / "Attachments" / str(rowid)
        if folder.resolve() != folder or not folder.is_dir():
            continue
        for path in folder.glob("**/*"):
            if path.resolve() != path or not path.is_file() or path.name.startswith("."):
                continue
            if len(entries) >= 1000:
                raise Unavailable("Too many attachments.")
            entries.append((path.name, path.stat().st_size, path))
    entries.sort(key=lambda item: str(item[2]))
    from collections import Counter
    downloaded = Counter(name for name, _, _ in entries)
    try:
        message = parse_message(emlx(version, mailbox, rowid))
    except Unavailable:
        message = None
    if message:
        for part in message.walk():
            if part.is_multipart() or not (part.get_filename() or part.is_attachment()):
                continue
            name = part.get_filename() or "unnamed"
            if downloaded[name]:
                downloaded[name] -= 1
                continue
            data = part.get_payload(decode=True)
            if len(entries) >= 1000:
                raise Unavailable("Too many attachments.")
            entries.append((name, len(data) if data else None, part if data else None))
    # The index can describe files Mail hasn't downloaded or detached yet.
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='attachments'").fetchone():
        known = Counter(name for name, _, _ in entries)
        for name, in db.execute("SELECT name FROM attachments WHERE message=? ORDER BY rowid LIMIT 1001", (rowid,)):
            name = name or "unnamed"
            if known[name]:
                known[name] -= 1
            elif len(entries) < 1000:
                entries.append((name, None, None))
    return entries


def read_files(db, version, args):
    entries = attachment_entries(db, version, args)
    if "part" not in args:
        rows = ((i, name, size if size is not None else "not downloaded")
                for i, (name, size, _) in enumerate(entries, 1) if i > args["offset"])
        return render_list("part,name,bytes", rows, args) if entries else "No local attachments."
    n = args["part"]
    if not 1 <= n <= len(entries):
        raise Unavailable("Unknown attachment. List files again.")
    name, size, entry = entries[n - 1]
    if entry is None:
        raise Unavailable("Download this attachment in Mail first.")
    if size > 8 * 1024 * 1024:
        raise Unavailable("Attachment exceeds 8 MiB.")
    if isinstance(entry, Path):
        import os
        import stat
        with os.fdopen(os.open(entry, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise Unavailable("Unsupported file.")
            data = stream.read(size + 1)
        if len(data) != size:
            raise Unavailable("Attachment changed. List files again.")
        charset, mime = None, ""
    else:
        data, charset, mime = entry.get_payload(decode=True), entry.get_content_charset(), entry.get_content_type()
    ext = Path(name).suffix.lower()
    if data.startswith(b"%PDF-") or data.startswith((b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF8")):
        import base64
        # Typed private IPC only. Binary payloads never enter the MCP text stream.
        return {"format": "pdf" if data.startswith(b"%PDF-") else "image",
                "data": base64.b64encode(data).decode("ascii")}
    if ext == ".docx":
        import io
        import zipfile
        from xml.etree import ElementTree
        with zipfile.ZipFile(io.BytesIO(data)) as doc:
            xml = doc.getinfo("word/document.xml")
            if xml.file_size > 8 * 1024 * 1024:
                raise Unavailable("Document text exceeds 8 MiB.")
            root = ElementTree.fromstring(doc.read(xml))
            text = "\n".join("".join(p.itertext()) for p in root.findall(".//{*}p"))
            if not text:
                text = " ".join(root.itertext())
    elif mime.startswith("text/") or ext in (".txt", ".md", ".csv", ".tsv", ".json", ".xml", ".html", ".htm", ".log", ".ics"):
        text = data.decode(charset or "utf-8-sig", "replace")
        text = visible_text(text, mime == "text/html" or ext in (".htm", ".html"))
    else:
        raise Unavailable("Supported attachments: text, CSV, HTML, DOCX, PDF, PNG, JPEG and GIF.")
    return page(text, args["offset"], args["q"])


def page(body, start, query=""):
    if query:
        import re

        words = query.casefold().split()
        if not words:
            raise Unavailable("Use a nonblank search term.")
        # Match runs of whitespace without normalizing away Messages offsets.
        source = body[start:]
        folded = source.casefold()
        pattern = re.compile(r"\s+".join(map(re.escape, words)))
        match = pattern.search(folded)
        if not match:
            return "No match."

        def original_index(position):
            if len(folded) == len(source):
                return position
            # Some scalars expand when folded (ß -> ss). Map only the hit back
            # to source characters, without a per-character table for long mail.
            base = 0
            for i in range(0, len(source), 2048):
                chunk = source[i:i + 2048]
                width = len(chunk.casefold())
                if position < base + width:
                    for j, char in enumerate(chunk):
                        base += len(char.casefold())
                        if position < base:
                            return i + j
                base += width
            return len(source)

        first = start + original_index(match.start())
        last = start + original_index(match.end() - 1) + 1
        left, right = max(start, first - 64), min(len(body), last + 96)
        excerpt = " ".join(body[left:right].split())
        if left > 0:
            excerpt = "…" + excerpt
        if right < len(body):
            excerpt += "…"
        next_pos = match.end() if len(source) == len(folded) else len(source[:last - start].casefold())
        more = f" next offset={last}" if pattern.search(folded, next_pos) else ""
        return f"[match={first}{more}] {excerpt}"

    end = start + 2400
    return (body[start:end] or "[no more text]") + (f"\n[next offset={end}]" if end < len(body) else "")


def archive_path(library, sms):
    if sms:
        return library / "Messages/chat.db"
    # glob silently swallows permission errors. Keep denial distinct from no mail.
    versions = [p for p in (library / "Mail").iterdir()
                if p.name.startswith("V") and p.name[1:].isdigit()]
    if not versions:
        raise FileNotFoundError()
    return max(versions, key=lambda p: int(p.name[1:])) / "MailData/Envelope Index"


def check_archive(library, sms):
    try:
        path = archive_path(library, sms)
        if path.resolve() != path:
            return "Unsupported"
        # SQLite reports both missing and protected files as SQLITE_CANTOPEN.
        with path.open("rb"):
            pass
        with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=1)) as db:
            db.execute("PRAGMA query_only=ON")
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("SELECT rowid FROM " + ("message" if sms else "messages") + " LIMIT 0")
        return "Readable"
    except PermissionError:
        return "Denied"
    except FileNotFoundError:
        return "Missing"
    except (OSError, sqlite3.Error):
        return "Unavailable"


def run(request, library):
    op = request["op"]
    sms = op in ("chats", "texts", "text", "checkMessages")
    if not sms and op not in ("boxes", "mail", "thread", "read", "files", "checkMail"):
        raise Unavailable("Unknown inbox operation.")
    if op in ("checkMessages", "checkMail"):
        return check_archive(library, sms)
    path = archive_path(library, sms)
    if not sms:
        version = path.parent.parent
    if path.resolve() != path:
        raise Unavailable("Unsupported database location.")
    with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=1)) as db:
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        args = dict(id=None, q="", limit=5, offset=0)
        args.update(request)
        if op == "text":
            row = db.execute("""SELECT text,attributedBody FROM message WHERE rowid=:id
                              AND EXISTS (SELECT 1 FROM chat_message_join WHERE message_id=:id)""", args).fetchone()
            if not row:
                raise Unavailable("No such local text.")
            body = message_text(*row)
            if not body and args["q"]:
                return "No match."
            return page(body or "[no text]", args["offset"], args["q"])
        if op == "files":
            return read_files(db, version, args)
        if op == "read":
            return read_mail(db, version, args)
        needle = args["q"].casefold()

        def matches(a, b="", c=""):
            return (needle in (a or "").casefold() or needle in (b or "").casefold()
                    or needle in (c or "").casefold())

        if needle:
            db.create_function("matches", 3, matches)
            db.create_function("matches", 2, lambda a, b: needle in (a or "").casefold() or needle in (b or "").casefold())
            db.create_function("matches", 1, lambda a: needle in (a or "").casefold())
        # A common query can fill the whole page from the newest records alone.
        # Only build archive-wide match sets if this bounded probe falls short.
        if op == "mail" and needle and args["id"] is None and args["offset"] < 128:
            sql, columns = mail_query(db, op, args, recent=True)
            hits = []
            for row in db.execute(sql + " LIMIT 128", args):
                if matches(row[3], row[-1], row[4]):
                    hits.append(row[:-1])
                    if len(hits) > args["offset"] + args["limit"]:
                        return render_list(columns, hits[args["offset"]:], args)
        db.create_function("unquote", 1, unquote)
        sql, columns = messages(db, op, args) if sms else mail_query(db, op, args)
        rows = db.execute(sql + " LIMIT :limit+1 OFFSET :offset", args)
        return render_list(columns, rows, args)


def answer(line):
    signal.alarm(8)
    try:
        return True, run(json.loads(line), Path.home().resolve() / "Library")
    except Unavailable as exc:
        return False, str(exc)
    except (OSError, sqlite3.OperationalError):
        return False, "Local archive unavailable. Check Full Disk Access, restart the app and verify local sync."
    except Exception:
        return False, "Cannot decode this local archive or message."
    finally:
        signal.alarm(0)


if __name__ == "__main__":
    if sys.argv[1:] == ["--serve"]:
        # The broker serializes calls and closes stdin on idle. One JSON frame per
        # response keeps arbitrary newlines and other message data inside the frame.
        while True:
            line = sys.stdin.buffer.readline(4097)
            if not line or len(line) > 4096 or not line.endswith(b"\n"):
                break
            print(json.dumps(answer(line), ensure_ascii=False), flush=True)
            del line
    else:
        ok, result = answer(sys.stdin.buffer.read(4097))
        print(result)
        sys.exit(0 if ok else 1)
