import importlib.util
from pathlib import Path
import tempfile
import unittest

import isolate_env  # noqa: F401

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("rc_bridge", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rc)


class SlashCommandsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="slash-cmds-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.work / "projects"
        self.proj = self.projects / "demo"
        self.proj.mkdir(parents=True)
        self.bridge = rc.Bridge(
            "pw",
            state=self.work / "state",
            projects=self.projects,
            binary=False,
            agy_binary=False,
            home=self.home,
            heartbeat_seconds=0.05,
        )

    def tearDown(self):
        self.bridge.close()
        self.temp.cleanup()

    def test_list_commands_returns_builtins_and_discovers_project_and_global_skills(self):
        # Project skill (.agents/skills/my-skill/SKILL.md)
        pskill = self.proj / ".agents/skills/my-skill"
        pskill.mkdir(parents=True)
        (pskill / "SKILL.md").write_text(
            "---\nname: my-skill\ndescription: Project local skill\n---\nBody\n",
            encoding="utf-8",
        )
        # Global skill with same name should be deduplicated (project wins)
        gdup = self.home / ".gemini/config/skills/my-skill"
        gdup.mkdir(parents=True)
        (gdup / "SKILL.md").write_text(
            "---\nname: my-skill\ndescription: Global duplicate\n---\n",
            encoding="utf-8",
        )
        # Global command (.claude/commands/deploy.md)
        gcmd = self.home / ".claude/commands"
        gcmd.mkdir(parents=True)
        (gcmd / "deploy.md").write_text("# Deploy release safely\nSteps...\n", encoding="utf-8")

        rows = self.bridge.list_commands(backend="antigravity", directory=str(self.proj))
        by_cmd = {row["command"]: row for row in rows}
        self.assertIn("/compact", by_cmd)
        self.assertIn("/plan", by_cmd)
        self.assertIn("/my-skill", by_cmd)
        self.assertEqual(by_cmd["/my-skill"]["description"], "Project local skill")
        self.assertEqual(by_cmd["/my-skill"]["kind"], "skill")
        self.assertEqual(by_cmd["/my-skill"]["source"], "project")
        self.assertIn("/deploy", by_cmd)
        self.assertEqual(by_cmd["/deploy"]["description"], "Deploy release safely")
        self.assertEqual(by_cmd["/deploy"]["kind"], "command")


if __name__ == "__main__":
    unittest.main()
