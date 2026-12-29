"""Force-closing blocking sessions and removing shell aliases, with a synthetic HOME."""
import os
from pathlib import Path
import unittest
import uuid
from unittest import mock

import test_accounts_registry
from test_bridge import rc


class AccountForceTest(test_accounts_registry.AccountsRegistryTest):
    def open_alias_account(self, rc_text, name=".zshrc", config_name=".claude-work"):
        config = self.home / config_name
        (config / "projects").mkdir(parents=True, exist_ok=True)
        path = self.home / name
        path.write_bytes(rc_text)
        self.stop_bridge()
        self.open_bridge("work='CLAUDE_CONFIG_DIR=$HOME/.claude-work claude'")
        aid = rc.account_id(config.resolve())
        return aid, config, path

    def test_force_closes_runtime_blocked_job_and_permission_evidence_only_for_that_account(self):
        aid = self.add("Busy")["id"]
        other = self.add("Other")["id"]
        running, blocked, kept = (aid + ":" + str(uuid.uuid4()), str(uuid.uuid4()),
                                  other + ":" + str(uuid.uuid4()))
        runtime = mock.Mock(status="busy", stopping=False, process=None)
        keep = mock.Mock(status="busy", stopping=False, process=None)
        self.bridge.runtimes.update({running: runtime, kept: keep})
        closed = []

        def close(sid, **_kwargs):
            closed.append(sid)
            self.bridge.runtimes.pop(sid, None)
            return {}

        with mock.patch.object(self.bridge, "refresh_snapshot"), \
                mock.patch.object(self.bridge, "force_archive", side_effect=close):
            self.bridge.signal_snapshots[aid] = (True, {}, {blocked: {"state": "blocked"}})
            code, body = self.request("POST", "/accounts/" + aid + "/logout")
            self.assertEqual((code, body["error"]["code"]), (409, "account_busy"))
            code, body = self.request("POST", "/accounts/" + aid + "/close-sessions")
            self.assertEqual((code, body["closed"], body["errors"]), (200, 2, []))
            self.assertEqual(sorted(closed), sorted([running, aid + ":" + blocked]))
            # Stale evidence remains, yet an explicit force still succeeds.
            self.assertEqual(self.request("DELETE", "/accounts/" + aid)[0], 409)
            self.assertEqual(self.request("DELETE", "/accounts/" + aid + "?force=1")[0], 200)
        self.assertIn(kept, self.bridge.runtimes)
        self.assertNotIn(kept, closed)
        self.bridge.runtimes.clear()

    def test_one_failed_close_does_not_stop_the_rest(self):
        aid = self.add("Busy")["id"]
        sids = [aid + ":" + str(uuid.uuid4()) for _ in range(2)]
        for sid in sids:
            self.bridge.process_live[sid] = {"backend": "claude"}
        with mock.patch.object(self.bridge, "refresh_snapshot"), \
                mock.patch.object(self.bridge, "force_archive",
                                  side_effect=[rc.ApiError(500, "boom", "Lỗi"), {}]):
            body = self.request("POST", "/accounts/" + aid + "/close-sessions")[1]
        self.assertEqual((body["closed"], len(body["errors"])), (1, 1))
        self.bridge.process_live.clear()

    def test_remove_disables_only_the_alias_line_keeps_data_and_stays_removed(self):
        text = (b"# \xff keep\nif true; then\n  alias work='CLAUDE_CONFIG_DIR=$HOME/.claude-work claude' # mine\nfi\n"
                b"alias other='ls'\n")
        aid, config, path = self.open_alias_account(text)
        path.chmod(0o640)
        code, body = self.request("DELETE", "/accounts/" + aid + "?mode=remove")
        self.assertEqual(code, 200, body)
        self.assertEqual((body["removedAliases"], body["filesChanged"], body["aliasRemaining"]),
                         (["work"], [".zshrc"], False))
        self.assertEqual(path.read_bytes(), text.replace(
            b"alias work='CLAUDE_CONFIG_DIR=$HOME/.claude-work claude' # mine",
            b": # removed by remote-cli: alias work"))
        self.assertEqual(path.stat().st_mode & 0o777, 0o640)
        backup = next(self.home.glob(".zshrc.rc-bak-*"))
        self.assertEqual((backup.read_bytes(), backup.stat().st_mode & 0o777), (text, 0o600))
        self.assertTrue((config / "projects").is_dir())
        self.stop_bridge()
        self.open_bridge()
        rows = self.request("GET", "/accounts?includeHidden=1")[1]
        self.assertNotIn(aid, [row["id"] for row in rows])
        self.assertEqual(self.request("POST", "/accounts/" + aid + "/restore")[0], 404)
        self.stop_bridge()
        self.open_bridge("work='CLAUDE_CONFIG_DIR=$HOME/.claude-work claude'")
        self.assertIn(aid, [row["id"] for row in self.request("GET", "/accounts")[1]])

    def test_remove_follows_symlink_and_reports_compound_line_left_behind(self):
        real = self.work / "dotfiles"
        text = b"alias work='CLAUDE_CONFIG_DIR=$HOME/.claude-work claude'; echo hi\n"
        real.write_bytes(text)
        (self.home / ".bashrc").symlink_to(real)
        aid, _config, _path = self.open_alias_account(
            b"alias work='CLAUDE_CONFIG_DIR=$HOME/.claude-work claude'\n", ".zsh_aliases")
        body = self.request("DELETE", "/accounts/" + aid + "?mode=remove")[1]
        self.assertEqual((body["filesChanged"], body["aliasRemaining"]), ([".zsh_aliases"], False))
        self.assertEqual(real.read_bytes(), text)
        real.write_bytes(b"alias w2='CLAUDE_CONFIG_DIR=$HOME/.claude-w2 claude'\n")
        (self.home / ".claude-w2" / "projects").mkdir(parents=True)
        self.stop_bridge()
        self.open_bridge("w2='CLAUDE_CONFIG_DIR=$HOME/.claude-w2 claude'\n"
                         "w3='CLAUDE_CONFIG_DIR=$HOME/.claude-w2 claude'")
        aid = rc.account_id((self.home / ".claude-w2").resolve())
        body = self.request("DELETE", "/accounts/" + aid + "?mode=remove")[1]
        self.assertEqual((body["filesChanged"], body["aliasRemaining"]), ([".bashrc"], True))
        self.assertTrue((self.home / ".bashrc").is_symlink())
        self.assertIn(b"removed by remote-cli: alias w2", real.read_bytes())

    def test_default_account_cannot_be_removed(self):
        self.add("Other")
        code, body = self.request("DELETE", "/accounts/" + self.bridge.default_account + "?mode=remove&force=1")
        self.assertEqual((code, body["error"]["code"]), (409, "default_account"))


# Only the cases above: do not run the inherited registry tests twice.
for _name in dir(test_accounts_registry.AccountsRegistryTest):
    if _name.startswith("test_"):
        setattr(AccountForceTest, _name, None)


if __name__ == "__main__":
    unittest.main()
