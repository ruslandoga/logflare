from pathlib import Path
from unittest import TestCase, main
from unittest.mock import Mock
import sqlite3
from tempfile import TemporaryDirectory
import ledger as l


class Ledger(TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "example.db"
        self.db = l.open_store(self.path)
        self.db.execute("INSERT INTO accounts VALUES (1,'customer','project','dataset')")
        self.db.execute("INSERT INTO sources VALUES ('src',1,'project','dataset','table')")
        self.db.commit()

    def tearDown(self):
        self.db.close()

    def restart(self):
        self.db.close()
        self.db = l.open_store(self.path)

    def test_local_rollback_after_provider_success(self):
        self.db.execute("CREATE TRIGGER block BEFORE DELETE ON accounts BEGIN SELECT RAISE(ABORT,'test'); END")
        cancel = Mock(return_value="removed")
        with self.assertRaises(sqlite3.IntegrityError):
            l.close_account(self.db, 1, cancel)
        self.restart()
        self.assertFalse(self.db.execute("SELECT * FROM cleanup").fetchall())
        self.db.execute("DROP TRIGGER block")
        self.assertEqual(l.close_account(self.db, 1, cancel), "done")
        self.assertEqual(l.close_account(self.db, 1, cancel), "done")
        cancel.assert_called_once_with("customer")
        self.assertFalse(self.db.execute("SELECT * FROM accounts").fetchall())

    def test_refusal(self):
        self.assertEqual(l.close_account(self.db, 1, lambda _: "refused"), "refused")
        self.assertTrue(self.db.execute("SELECT * FROM accounts").fetchall())
        self.assertFalse(self.db.execute("SELECT * FROM cleanup").fetchall())

    def test_source_transaction(self):
        self.db.execute("CREATE TRIGGER block BEFORE DELETE ON sources BEGIN SELECT RAISE(ABORT,'test'); END")
        with self.assertRaises(sqlite3.IntegrityError):
            l.remove_source(self.db, 1, "src")
        self.assertFalse(self.db.execute("SELECT * FROM cleanup").fetchall())
        self.db.execute("DROP TRIGGER block")
        self.assertEqual(l.remove_source(self.db, 2, "src"), "absent")
        job = l.remove_source(self.db, 1, "src")
        stop, lookup = Mock(return_value=True), Mock(return_value=("ok", "1"))
        delete = Mock(side_effect=["timeout", "removed"])
        self.assertEqual(l.clean(self.db, job, stop, lookup, delete), "pending")
        self.restart()
        self.assertEqual(l.clean(self.db, job, stop, lookup, delete), "done")
        stop.assert_called_once_with("src")
        self.assertEqual(lookup.call_count, 2)
        delete.assert_called_with("project", "dataset", "table")

    def test_dataset_lookup_timeout(self):
        l.close_account(self.db, 1, lambda _: "removed")
        job = self.db.execute("SELECT id FROM cleanup WHERE stage='dataset'").fetchone()[0]
        lookup = Mock(side_effect=[("timeout", None), ("ok", "1")])
        delete = Mock(return_value="removed")
        for result in ("pending", "done", "done"):
            self.assertEqual(l.clean(self.db, job, None, lookup, delete), result)
        delete.assert_called_once_with("project", "dataset", None)

    def test_ownership_changes_between_retries(self):
        l.close_account(self.db, 1, lambda _: "removed")
        job = self.db.execute("SELECT id FROM cleanup WHERE stage='dataset'").fetchone()[0]
        lookup = Mock(side_effect=[("ok", "1"), ("ok", "other")])
        delete = Mock(return_value="timeout")
        for result in ("pending", "review", "review"):
            self.assertEqual(l.clean(self.db, job, None, lookup, delete), result)
        self.assertEqual(delete.call_count, 1)

if __name__ == "__main__":
    main()
