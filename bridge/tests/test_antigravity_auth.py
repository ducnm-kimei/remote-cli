import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

import isolate_env  # noqa: F401

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import rc_bridge


def _make_fake_agy(directory: Path, script_body: str) -> str:
    path = directory / "fake_agy.sh"
    path.write_text("#!/usr/bin/env bash\n" + script_body, encoding="utf-8")
    path.chmod(0o755)
    return str(path)


class AntigravityAuthAndAccountsTest(unittest.TestCase):
    def test_command_uses_no_browser_and_status(self):
        creds = rc_bridge.BackendCredentials()
        self.assertEqual(
            creds.command("antigravity", "/usr/bin/agy", login=True),
            ["/usr/bin/agy", "login", "--no-browser"],
        )
        self.assertEqual(
            creds.command("antigravity", "/usr/bin/agy", login=False),
            ["/usr/bin/agy", "login", "--status"],
        )

    def test_agy_login_status_detail_signed_in_with_email(self):
        with tempfile.TemporaryDirectory() as td:
            fake = _make_fake_agy(
                Path(td),
                'if [ "$1" = "login" ] && [ "$2" = "--status" ]; then\n'
                '  echo "Signed in as dev.user@example.com (Google OAuth)."\n'
                '  exit 0\n'
                'fi\n'
                'exit 1\n',
            )
            detail = rc_bridge.agy_login_status_detail(fake, {"HOME": td})
            self.assertEqual(detail, {"loggedIn": True, "email": "dev.user@example.com"})

    def test_agy_login_status_detail_logged_out(self):
        with tempfile.TemporaryDirectory() as td:
            fake = _make_fake_agy(
                Path(td),
                'if [ "$1" = "login" ] && [ "$2" = "--status" ]; then\n'
                '  echo "Not signed in." >&2\n'
                '  exit 1\n'
                'fi\n'
                'exit 1\n',
            )
            detail = rc_bridge.agy_login_status_detail(fake, {"HOME": td})
            self.assertEqual(detail, {"loggedIn": False})

    def test_account_store_lifecycle_and_overlay_isolation(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td) / "home"
            real_agy = home / ".gemini" / "antigravity-cli"
            (real_agy / "brain").mkdir(parents=True)
            (real_agy / "settings.json").write_text('{"modelProvider":""}', encoding="utf-8")
            (real_agy / "antigravity-oauth-token").write_text("REAL_TOKEN", encoding="utf-8")

            store = rc_bridge.AntigravityAccountStore(
                directory=Path(td) / "agy-accounts",
                home=home,
            )

            # Default entry exists and is active initially
            entries = store.entries()
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0]["id"], "default")
            self.assertTrue(entries[0]["isDefault"])
            self.assertTrue(entries[0]["active"])

            # Add secondary account
            added = store.add("Work Account")
            aid = added["id"]
            self.assertTrue(aid.startswith("agy-work-account-"))
            self.assertFalse(added["isDefault"])
            self.assertFalse(added["active"])

            # Registry permissions must be 0600
            mode = stat.S_IMODE(store.registry_path.stat().st_mode)
            self.assertEqual(mode, 0o600)

            # Overlay symlinks shared data but NEVER symlinks oauth token from real home
            overlay_agy = Path(added["homeDir"]) / ".gemini" / "antigravity-cli"
            self.assertTrue((overlay_agy / "brain").is_symlink())
            self.assertTrue((overlay_agy / "settings.json").is_symlink())
            self.assertFalse((overlay_agy / "antigravity-oauth-token").exists())

            # When agy writes antigravity-oauth-token-unified, ensure_overlay links legacy name to it
            (overlay_agy / "antigravity-oauth-token-unified").write_text("UNIFIED_TOK", encoding="utf-8")
            store.ensure_overlay(aid)
            self.assertTrue((overlay_agy / "antigravity-oauth-token").is_symlink())
            self.assertEqual(os.readlink(overlay_agy / "antigravity-oauth-token"), "antigravity-oauth-token-unified")

            # Logout removes both unified and legacy token files
            store.logout(aid, binary=None)
            self.assertFalse((overlay_agy / "antigravity-oauth-token-unified").exists())
            self.assertFalse((overlay_agy / "antigravity-oauth-token").is_symlink())

            # Env for secondary account isolates HOME and disables DBUS keyring
            env = store.env_for(aid, {"PATH": "/usr/bin", "GEMINI_API_KEY": "ignored"})
            self.assertEqual(env["HOME"], added["homeDir"])
            self.assertEqual(env["DBUS_SESSION_BUS_ADDRESS"], "unix:path=/nonexistent")
            self.assertNotIn("GEMINI_API_KEY", env)

            # Activate secondary account
            store.activate(aid)
            self.assertEqual(store.active_id(), aid)

            # Duplicate label rejected
            with self.assertRaises(ValueError):
                store.add("work account")

            # Cannot delete default
            with self.assertRaises(ValueError):
                store.delete("default")

            # Deleting active account reverts activeId to default without touching real brain/
            new_active = store.delete(aid)
            self.assertEqual(new_active, "default")
            self.assertEqual(store.active_id(), "default")
            self.assertFalse(Path(added["homeDir"]).exists())
            self.assertTrue((real_agy / "brain").is_dir())
            self.assertTrue((real_agy / "antigravity-oauth-token").is_file())

    def test_is_valid_home_dir_rejects_traversal(self):
        with tempfile.TemporaryDirectory() as td:
            store = rc_bridge.AntigravityAccountStore(
                directory=Path(td) / "agy-accounts",
                home=Path(td) / "home",
            )
            self.assertFalse(store.is_valid_home_dir("/etc/passwd"))
            self.assertFalse(store.is_valid_home_dir(str(Path(td) / "agy-accounts" / "..")))
            self.assertTrue(store.is_valid_home_dir(str(Path(td) / "agy-accounts" / "agy-work-1a2b3c")))

    def test_rcc_agy_active_env_tracks_active_account_and_overrides(self):
        import importlib.machinery
        import importlib.util

        rcc_path = Path(__file__).resolve().parents[1] / "rcc"
        loader = importlib.machinery.SourceFileLoader("rcc_mod", str(rcc_path))
        spec = importlib.util.spec_from_loader("rcc_mod", loader)
        rcc_mod = importlib.util.module_from_spec(spec)
        loader.exec_module(rcc_mod)

        with tempfile.TemporaryDirectory() as td:
            fake_home = Path(td) / "home"
            real_agy = fake_home / ".gemini" / "antigravity-cli"
            (real_agy / "brain").mkdir(parents=True)
            (fake_home / ".gemini" / "config" / "skills").mkdir(parents=True)
            (fake_home / ".gitconfig").write_text("[user]\nname = Test\n", encoding="utf-8")
            (fake_home / ".ssh").mkdir()

            store = rc_bridge.AntigravityAccountStore(home=fake_home)
            added = store.add("Work Two")
            aid = added["id"]
            overlay = Path(added["homeDir"])
            (overlay / ".gemini" / "antigravity-cli" / "antigravity-oauth-token-unified").write_text(
                "TOK", encoding="utf-8"
            )

            # While active is default, rcc leaves HOME untouched
            env_default, label_default = rcc_mod.agy_active_env(
                base={"PATH": "/usr/bin", "HOME": str(fake_home)}, home=str(fake_home)
            )
            self.assertIsNone(label_default)
            self.assertEqual(env_default["HOME"], str(fake_home))

            # Activate secondary account -> rcc switches child HOME, symlinks dotfiles & unified token
            store.activate(aid)
            env_work, label_work = rcc_mod.agy_active_env(
                base={"PATH": "/usr/bin", "HOME": str(fake_home), "GEMINI_API_KEY": "k"},
                home=str(fake_home),
            )
            self.assertEqual(label_work, "Work Two")
            self.assertEqual(env_work["HOME"], str(overlay.resolve()))
            self.assertEqual(env_work["DBUS_SESSION_BUS_ADDRESS"], "unix:path=/nonexistent")
            self.assertNotIn("GEMINI_API_KEY", env_work)
            self.assertTrue((overlay / ".gitconfig").is_symlink())
            self.assertTrue((overlay / ".ssh").is_symlink())
            self.assertTrue((overlay / ".gemini" / "config").is_symlink())
            self.assertTrue((overlay / ".gemini" / "antigravity-cli" / "antigravity-oauth-token").is_symlink())

            # RCC_AGY_ACCOUNT=default forces default even when Work Two is active
            env_override, label_override = rcc_mod.agy_active_env(
                base={"PATH": "/usr/bin", "HOME": str(fake_home), "RCC_AGY_ACCOUNT": "default"},
                home=str(fake_home),
            )
            self.assertIsNone(label_override)
            self.assertEqual(env_override["HOME"], str(fake_home))

            # Deleting account unlinks symlinks without deleting real dotfiles
            store.delete(aid)
            self.assertTrue((fake_home / ".gitconfig").is_file())
            self.assertTrue((fake_home / ".ssh").is_dir())
            self.assertTrue((fake_home / ".gemini" / "config" / "skills").is_dir())


if __name__ == "__main__":
    unittest.main()
