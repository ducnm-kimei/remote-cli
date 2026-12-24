"""One final fake-CLI handoff smoke; emits a sanitized example and honest metrics.

Run after verify: python3 bridge/tests/handoff_packet_smoke.py
All scratch data stays in this worktree. No live account/model/token measurement.
"""
import json

from test_bridge import ROOT, rc
from test_handoff_packet import HandoffPacketTest


def main():
    case = HandoffPacketTest("test_tool_without_result_is_unknown_and_must_check_before_replay")
    case.setUp()
    try:
        source = case.source(["Sửa phát hiện limit của bridge; không sửa app/.",
                              "Chỉ hoàn tất parser và kiểm thử. API_KEY=fixture-example."])
        case.message(source, "assistant-example", "assistant", "Parser đã sửa; kiểm thử đang dở (dữ liệu fake).", 2, [
            {"id": "edit-example", "type": "tool", "tool": "Edit", "input": {"file_path": "bridge/rc_bridge.py"},
             "status": "completed", "output": "edited (fake)"},
            {"id": "test-example", "type": "tool", "tool": "Bash", "input": {"command": "python3 -m unittest test_usage_limit"},
             "status": "running"}])
        lite = case.packet(source, "lite")
        standard = case.packet(source, "standard")
        created = case.bridge.create({"backend": "claude", "handoffPacketId": standard["packetId"]})
        case.send(created["id"], standard["continuationPrompt"], "smoke-handoff")
        assert case.bridge.create({"backend": "claude", "handoffPacketId": standard["packetId"]})["id"] == created["id"]
        assert len(case.launches()) == 1
        assert not case.bridge.session(source)["archived"]
        metrics = {depth: {"summaryInputChars": packet["budget"]["summaryInputChars"],
                           "summaryOutputChars": len(packet["summary"]),
                           "continuationChars": len(packet["continuationPrompt"]),
                           "summaryTokens": None, "packetTokens": None, "phase0Tokens": None}
                   for depth, packet in (("lite", lite), ("standard", standard))}
        def normalize(value):
            if isinstance(value, dict):
                return {key: normalize(item) for key, item in value.items()}
            if isinstance(value, list):
                return [normalize(item) for item in value]
            return value.replace(str(case.work), "/sanitized-fixture") if isinstance(value, str) else value
        example = {"provenance": "Fake Claude smoke; not a live model or limit capture. Paths sanitized; original character counts retained.",
                   "metrics": metrics, "lite": normalize(lite), "standard": normalize(standard)}
        path = ROOT / "bridge/tests/fixtures/handoff_example.json"
        rc.private_file(path, json.dumps(example, ensure_ascii=False, indent=2) + "\n")
        print("Fake handoff smoke OK: one summary, one destination, continuation accepted, source unarchived.")
        print(json.dumps(metrics, ensure_ascii=False))
        print("Example: bridge/tests/fixtures/handoff_example.json; token counters unavailable, Phase 0 not executed by a real model.")
    finally:
        case.tearDown()


if __name__ == "__main__":
    main()
