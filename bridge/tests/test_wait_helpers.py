"""Polling must tolerate partial child writes without accepting stale results."""
import queue
import unittest
from unittest import mock

import test_bridge as helpers


class WaitHelpersTest(unittest.TestCase):
    def path(self, name, *contents):
        path = mock.Mock()
        path.name = name
        path.read_text.side_effect = contents
        return path

    def test_rows_wait_for_creation_complete_records_and_expected_count(self):
        path = self.path("capture.jsonl", FileNotFoundError(), '{"turn":1}\n',
                         '{"turn":1}\n{"turn":', '{"turn":1}\n{"turn":2}',
                         '{"turn":1}\n{"turn":2}\n')
        with mock.patch.object(helpers.time, "sleep"):
            self.assertEqual(helpers.wait_rows(path, count=2), [{"turn": 1}, {"turn": 2}])
        self.assertEqual(path.read_text.call_count, 5)

    def test_rows_wait_for_expected_value_even_when_count_already_matches(self):
        path = self.path("capture.jsonl", '{"method":"session/prompt"}\n',
                         '{"method":"session/cancel"}\n')
        with mock.patch.object(helpers.time, "sleep"):
            rows = helpers.wait_rows(path, lambda rows: rows[-1]["method"] == "session/cancel", count=1)
        self.assertEqual(rows, [{"method": "session/cancel"}])
        self.assertEqual(path.read_text.call_count, 2)

    def test_json_waits_for_new_value_after_truncation(self):
        path = self.path("decision.json", '{"behavior":"allow"}', '', '{"behavior":', '{"behavior":"deny"}')
        with mock.patch.object(helpers.time, "sleep"):
            self.assertEqual(helpers.wait_json(path, lambda row: row["behavior"] == "deny"), {"behavior": "deny"})
        self.assertEqual(path.read_text.call_count, 4)

    def test_file_can_return_an_expected_empty_value(self):
        path = self.path("empty.txt", '')
        self.assertEqual(helpers.wait_file(path, lambda text: text == ""), "")

    def test_default_deadline_and_named_condition_are_reported(self):
        with mock.patch.object(helpers.time, "monotonic", side_effect=[100, 120]):
            with self.assertRaisesRegex(AssertionError, "after 20s waiting for permission reply"):
                helpers.wait_for(lambda: False, description="permission reply")

    def test_partial_file_timeout_names_the_file_and_expected_rows(self):
        path = self.path("decisions.jsonl", '{"result":')
        with mock.patch.object(helpers.time, "monotonic", side_effect=[0, 20]):
            with self.assertRaisesRegex(AssertionError, "decisions.jsonl: 2 complete rows"):
                helpers.wait_rows(path, count=2)

    def test_frames_retain_earlier_events_until_the_terminal_event_arrives(self):
        channel = queue.Queue()
        channel.put({"type": "part.delta", "data": {"delta": "pong"}})
        terminal = {"type": "session.error", "data": {"code": "fixture"}}
        with mock.patch.object(helpers.time, "sleep", side_effect=lambda _: channel.put(terminal)):
            frames = helpers.wait_frames(channel, lambda rows: any(row["type"] == "session.error" for row in rows))
        self.assertEqual([row["type"] for row in frames], ["part.delta", "session.error"])

    def test_unexpected_io_errors_are_not_hidden_as_timeouts(self):
        path = self.path("capture.json", PermissionError("fixture"))
        with self.assertRaises(PermissionError):
            helpers.wait_json(path, lambda row: True)
