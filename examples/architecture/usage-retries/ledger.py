"""Local transactional model. All remote actions are injected. No provider SDK."""
import sqlite3
from uuid import uuid4


def open_store(path):
    db = sqlite3.connect(path)
    db.row_factory = sqlite3.Row
    db.executescript("""
      CREATE TABLE IF NOT EXISTS usage (
        source INTEGER, item TEXT, accepted INTEGER DEFAULT 0, confirmed INTEGER DEFAULT 0,
        pending INTEGER, token TEXT, sent_at INTEGER, PRIMARY KEY (source, item),
        CHECK (accepted >= confirmed AND confirmed >= 0)
      );
    """)
    return db


def count(db, source, item, quantity):
    if not item or type(quantity) is not int or quantity <= 0:
        raise ValueError("expected positive usage on a subscription item")
    with db:
        db.execute("""INSERT INTO usage(source,item,accepted) VALUES(?,?,?)
          ON CONFLICT(source,item) DO UPDATE SET accepted=accepted+excluded.accepted""",
                   (source, item, quantity))


def tick(db, source, item, now, send, retry_window):
    with db:
        db.execute("""UPDATE usage SET pending=accepted-confirmed, token=?, sent_at=?
            WHERE source=? AND item=? AND pending IS NULL AND accepted>confirmed""",
                   (str(uuid4()), now, source, item))
        row = db.execute("SELECT * FROM usage WHERE source=? AND item=?",
                         (source, item)).fetchone()
    if not row or not row["pending"]:
        return "idle"
    if now - row["sent_at"] >= retry_window:
        return "reconcile"
    # Keep provider I/O outside transactions. Concurrent workers use the same token.
    if send(item, row["pending"], row["sent_at"], row["token"]) != "confirmed":
        return "pending"
    with db:
        db.execute("""UPDATE usage SET confirmed=confirmed+pending, token=NULL,
            pending=NULL, sent_at=NULL WHERE source=? AND item=? AND token=?""",
                   (source, item, row["token"]))
    return "confirmed"
