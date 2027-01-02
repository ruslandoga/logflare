"""Local transactional model. All remote actions are injected. No provider SDK."""
import sqlite3


def open_store(path):
    db = sqlite3.connect(path)
    db.row_factory = sqlite3.Row
    db.executescript("""
      CREATE TABLE IF NOT EXISTS accounts (
        id INTEGER PRIMARY KEY, customer TEXT, project TEXT, dataset TEXT
      );
      CREATE TABLE IF NOT EXISTS sources (
        token TEXT PRIMARY KEY, owner INTEGER, project TEXT, dataset TEXT, table_id TEXT
      );
      CREATE TABLE IF NOT EXISTS closures (
        owner INTEGER PRIMARY KEY, customer TEXT, stage TEXT
      );
      CREATE TABLE IF NOT EXISTS cleanup (
        id INTEGER PRIMARY KEY, owner INTEGER, project TEXT, dataset TEXT,
        table_id TEXT, token TEXT, stage TEXT
      );
    """)
    return db


def remove_source(db, owner, token):
    # Both controllers would call this after authorization. Snapshot and delete in one commit.
    with db:
        res = db.execute("""INSERT INTO cleanup(owner,project,dataset,table_id,token,stage)
          SELECT owner,project,dataset,table_id,token,'stop' FROM sources
          WHERE owner=? AND token=?""", (owner, token))
        if not res.rowcount:
            return "absent"
        db.execute("DELETE FROM sources WHERE owner=? AND token=?", (owner, token))
        return res.lastrowid


def close_account(db, owner, cancel):
    with db:
        db.execute("""INSERT OR IGNORE INTO closures
          SELECT id,customer,'pending' FROM accounts WHERE id=?""", (owner,))
        op = db.execute("SELECT * FROM closures WHERE owner=?", (owner,)).fetchone()
    if not op:
        return "absent"
    if op["stage"] in ("done", "refused"):
        return op["stage"]
    if op["stage"] == "pending":
        response = cancel(op["customer"]) if op["customer"] else "removed"
        if response not in ("removed", "refused"):
            return "pending"
        with db:
            db.execute("UPDATE closures SET stage=? WHERE owner=? AND stage='pending'",
                       (response, owner))
        if response == "refused":
            return response
    with db:
        db.execute("BEGIN IMMEDIATE")
        current = db.execute("""SELECT a.* FROM accounts a JOIN closures c ON c.owner=a.id
          WHERE a.id=? AND c.stage='removed' AND c.customer IS a.customer""", (owner,)).fetchone()
        if not current:
            return "review"
        db.execute("""INSERT INTO cleanup(owner,project,dataset,stage)
          SELECT id,project,dataset,'dataset' FROM accounts
          WHERE id=? AND project IS NOT NULL AND dataset IS NOT NULL""", (owner,))
        db.execute("""INSERT INTO cleanup(owner,token,stage)
          SELECT owner,token,'stop' FROM sources WHERE owner=?""", (owner,))
        db.execute("DELETE FROM sources WHERE owner=?", (owner,))
        db.execute("DELETE FROM accounts WHERE id=?", (owner,))
        db.execute("UPDATE closures SET stage='done' WHERE owner=?", (owner,))
    return "done"


def clean(db, job, stop, lookup, delete):
    """One worker per job. Callbacks must tolerate a retry after a lost response."""
    row = db.execute("SELECT * FROM cleanup WHERE id=?", (job,)).fetchone()
    stage = row["stage"]

    def save(value):
        with db:
            db.execute("UPDATE cleanup SET stage=? WHERE id=?", (value, job))
        return value

    if stage == "stop":
        if not stop(row["token"]):
            return "pending"
        if not row["table_id"]:
            return save("done")
        stage = save("table")
    if stage not in ("dataset", "table"):
        return stage
    if not row["project"] or not row["dataset"]:
        return save("review")
    target = (row["project"], row["dataset"], row["table_id"])
    status, label = lookup(*target)
    if status == "missing":
        return save("done")
    if status != "ok":
        return "pending"
    if str(row["owner"]) != label:
        return save("review")
    if delete(*target) in ("removed", "missing"):
        return save("done")
    return "pending"
