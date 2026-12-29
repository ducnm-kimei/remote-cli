"""158: one card pass stays under two seconds on a real-size ledger and batches SQLite."""
from contextlib import contextmanager
import json
from pathlib import Path
import threading
import time
import unittest
import uuid

import test_bridge as helpers


class WorkerScaleTest(unittest.TestCase):
    setUpBase = helpers.BridgeTest.setUp
    tearDown = helpers.BridgeTest.tearDown
    request = helpers.BridgeTest.request

    def setUp(self):
        self.setUpBase()
        self.parent = str(uuid.uuid4())
        folder = self.bridge.files.projects / "p-project"
        folder.mkdir(parents=True, exist_ok=True)
        parent = folder / (self.parent + ".jsonl")
        parent.write_text("\n".join([
            json.dumps({"type": "user", "cwd": str(self.work), "message": {"content": "hi"}}),
            json.dumps({"type": "result"}),
        ]) + "\n")
        agent = folder / self.parent / "subagents" / "agent-scale.jsonl"
        agent.parent.mkdir(parents=True, exist_ok=True)
        agent.write_text("\n".join([
            json.dumps({"type": "user", "message": {"content": "work"}}),
            json.dumps({"type": "result"}),
        ]) + "\n")
        root = "claude:" + self.parent
        with self.bridge.session_links.connect() as db:
            nodes = {root: None}
            edges, native = [], []
            for index in range(500):
                child = "claude:%s:agent-%04d" % (self.parent, index)
                nodes[child] = None
                edges.append((child, root))
                native.append((child, str(agent)))
            for index in range(10000):
                nodes["claude:noise-%d-%d" % (index, uuid.uuid4().int % 100000)] = None
            db.executemany("INSERT OR IGNORE INTO nodes(id) VALUES (?)", [(key,) for key in nodes])
            db.executemany("INSERT OR REPLACE INTO edges VALUES (?,?)", edges)
            db.executemany("INSERT OR REPLACE INTO native_children VALUES (?,?)", native)
        self.bridge._watch_worker_parent(root)

    def test_one_pass_is_bounded_and_uses_batched_connections(self):
        original = self.bridge.session_links.connect
        connections = [0]
        foreground = threading.get_ident()

        @contextmanager
        def tracked():
            # Native permission discovery and the card publisher also read this
            # ledger. Measure the real pass on this thread, not unrelated work.
            if threading.get_ident() == foreground:
                connections[0] += 1
            with original() as db:
                yield db

        self.bridge.session_links.connect = tracked
        self.addCleanup(setattr, self.bridge.session_links, "connect", original)
        started = time.monotonic()
        self.bridge.publish_workers(budget=5)
        elapsed = time.monotonic() - started
        self.assertLess(elapsed, 2.0, elapsed)
        cards = self.bridge.worker_cards_cache[self.parent]
        self.assertEqual(51, len(cards))
        (more,) = [card for card in cards if card["id"].startswith("workers-more:")]
        self.assertEqual("+450 tiến trình khác", more["title"])
        self.assertLessEqual(connections[0], 4, connections[0])


if __name__ == "__main__":
    unittest.main()
