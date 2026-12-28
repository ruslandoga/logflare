from pathlib import Path
from unittest import TestCase, main
from unittest.mock import Mock
from tempfile import TemporaryDirectory
import ledger as l


class Ledger(TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "example.db"
        self.db = l.open_store(self.path)

    def tearDown(self):
        self.db.close()

    def restart(self):
        self.db.close()
        self.db = l.open_store(self.path)

    def test_lost_reply(self):
        accepted = {}
        attempts = []

        def provider(item, qty, ts, token):
            attempts.append((item, qty, ts, token))
            accepted.setdefault(token, qty)
            return "unknown" if len(attempts) == 1 else "confirmed"

        l.count(self.db, 1, "item", 10)
        self.assertEqual(l.tick(self.db, 1, "item", 0, provider, 100), "pending")
        self.restart()
        l.count(self.db, 1, "item", 5)
        self.assertEqual(l.tick(self.db, 1, "item", 12, provider, 100), "confirmed")
        self.assertEqual(attempts[0], attempts[1])
        self.assertEqual(l.tick(self.db, 1, "item", 15, provider, 100), "confirmed")
        self.assertEqual(list(accepted.values()), [10, 5])

    def test_restart_and_expiry(self):
        send = Mock(return_value="confirmed")
        l.count(self.db, 1, "one", 10)
        l.tick(self.db, 1, "one", 0, send, 60)
        self.restart()
        self.assertEqual(l.tick(self.db, 1, "one", 1, send, 60), "idle")
        l.count(self.db, 1, "one", 5)
        self.restart()
        send.return_value = "timeout"
        self.assertEqual(l.tick(self.db, 1, "one", 2, send, 60), "pending")
        self.assertEqual(l.tick(self.db, 1, "one", 99, send, 60), "reconcile")
        self.assertEqual([c.args[1] for c in send.call_args_list], [10, 5])


if __name__ == "__main__":
    main()
