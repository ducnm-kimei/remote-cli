"""180 A: POST /session-links/tree with an etag — deltas, unchanged, batches, legacy."""
import unittest

import test_auto_archive as archives
from test_bridge import rc
import test_session_links as trees

EDGE = {"child": {"backend": "opencode", "id": "ses_active"},
        "parent": {"backend": "opencode", "id": "ses_leader"}}


def row(sid, directory, title):
    return {"backend": "opencode", "id": sid, "directory": directory, "title": title}


class SessionTreeSyncTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    request = trees.BridgeTreeTest.request

    def rows(self):
        root = str(self.work) + "/spamkt-cook2-s15"
        return [row("ses_active", root + "-22", "S15-22"), row("ses_leader", root, "S15"),
                row("ses_scratch", root, "Scratch")]

    def test_legacy_full_request_still_resolves_and_advertises_the_capability(self):
        result = self.bridge.display_session_parents({"sessions": self.rows()})
        self.assertEqual(result["parents"], [EDGE])
        self.assertEqual(len(result["etag"]), 32)
        status, body = self.request("POST", "/session-links/tree", {"sessions": self.rows()})
        self.assertEqual((status, body["parents"]), (200, [EDGE]))
        self.assertTrue(self.request("GET", "/info?auth=false", {})[1]["sessionTreeSync"])

    def test_etag_sync_sends_deltas_and_skips_unchanged_work(self):
        rows = self.rows()
        # A first sync may be split: every part but the last only stores rows.
        first = self.bridge.display_session_parents({"sessions": rows[:1], "final": False})
        self.assertEqual(set(first), {"etag", "partial"})
        second = self.bridge.display_session_parents(
            {"etag": first["etag"], "sessions": rows[1:], "final": False})
        self.assertEqual(second["partial"], 3)
        final = self.bridge.display_session_parents({"etag": second["etag"], "sessions": []})
        self.assertEqual((final["parents"], final.get("unchanged")), ([EDGE], None))
        etag, version = final["etag"], final["version"]
        # Nothing changed: no rows to upload, no edges to download.
        self.assertEqual(self.bridge.display_session_parents({"etag": etag, "version": version}),
                         {"parents": [], "etag": etag, "version": version, "unchanged": True})
        # An app holding other edges gets them again, even for an unchanged row set.
        self.assertEqual(self.bridge.display_session_parents({"etag": etag, "version": "old"})["parents"],
                         [EDGE])
        # Only the changed row travels; the bridge recomputes from its stored rows.
        changed = self.bridge.display_session_parents(
            {"etag": etag, "sessions": [dict(rows[2], title="S15")]})
        self.assertEqual((changed["parents"], changed.get("unchanged")), ([], None))
        self.assertNotEqual(changed["etag"], etag)
        removed = self.bridge.display_session_parents(
            {"etag": changed["etag"], "remove": ["opencode:ses_scratch"]})
        self.assertEqual(removed["parents"], [EDGE])
        self.assertNotIn(removed["etag"], (etag, changed["etag"]))
        # Back to the first row set: the same content has the same etag.
        again = self.bridge.display_session_parents(
            {"etag": removed["etag"], "sessions": [rows[2]]})
        self.assertEqual(again, {"parents": [EDGE], "etag": etag, "version": version})
        # A bridge restart loses the cache: the app is told to resend instead of
        # silently keeping edges computed from rows the bridge no longer has.
        self.assertEqual(self.bridge.display_session_parents({"etag": "f" * 32, "sessions": []}),
                         {"reset": True})

    def test_malformed_uploads_are_rejected_before_any_cache_is_touched(self):
        rows = self.rows()
        for body in ({"sessions": rows * 342}, {"sessions": rows, "remove": "opencode:ses_leader"},
                     {"etag": 5, "sessions": []}):
            with self.subTest(body=str(body)[:40]):
                with self.assertRaises(rc.ApiError) as raised:
                    self.bridge.display_session_parents(body)
                self.assertEqual((raised.exception.status, raised.exception.code), (400, "invalid_relationship"))
        self.assertEqual(self.bridge.__dict__.get("tree_syncs"), None)
        self.assertEqual(self.bridge.display_session_parents({"sessions": rows})["parents"], [EDGE])

    def test_large_first_sync_travels_in_small_requests(self):
        rows = [row("ses_%04d" % index, str(self.work) + "/spamkt-cook2-s15-%02d" % (index % 90 + 1),
                    "S15-%02d title that is reasonably long" % index) for index in range(900)]
        rows.append(row("ses_leader", str(self.work) + "/spamkt-cook2-s15", "S15"))
        etag, sizes = None, []
        for offset in range(0, len(rows), 150):
            batch = rows[offset:offset + 150]
            body = {"sessions": batch, **({"etag": etag} if etag else {}),
                    **({} if offset + 150 >= len(rows) else {"final": False})}
            status, result = self.request("POST", "/session-links/tree", body)
            self.assertEqual(status, 200)
            etag = result["etag"]
            sizes.append(len(rc.encode(body)))
        self.assertTrue(all(size < 32 * 1024 for size in sizes), sizes)
        self.assertEqual(len(result["parents"]), 900)
        self.assertNotIn("partial", result)

    def test_invalid_rows_are_skipped_not_fatal(self):
        """187: one bad row used to turn the whole upload into 400 invalid_relationship."""
        rows = self.rows() + [
            {"backend": "opencode", "id": "ses/bad id", "directory": "/x", "title": "x"},
            {"backend": "nope", "id": "ses_x", "directory": "/x"},
            {"backend": "opencode", "id": "ses_nodir"},
            {"backend": "opencode", "id": "ses_badtitle", "directory": "/x", "title": 5},
            {"backend": "opencode", "id": "ses_long", "directory": "/" + "a" * 5000},
            "garbage", 7, None]
        with self.assertLogs(self.bridge.log, level="INFO") as logs:
            status, body = self.request("POST", "/session-links/tree",
                                        {"sessions": rows, "remove": ["bad", 3]})
        self.assertEqual((status, body["parents"]), (200, [EDGE]))
        skipped = [line for line in logs.output if "sessions.tree_row_skipped" in line]
        self.assertEqual(len(skipped), 10)
        self.assertTrue(all("reason=" in line for line in skipped))
        # A non-list body is still refused.
        self.assertEqual(self.request("POST", "/session-links/tree", {"sessions": "x"})[0], 400)


if __name__ == "__main__":
    unittest.main()
