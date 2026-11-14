#!/usr/bin/env python3
"""Offline regression tests: every Zellij/fzf/fd invocation is mocked."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


HELPER = Path(__file__).with_name("zellij-session.sh")
SHELL_SETUP = Path(__file__).with_name("shell.zsh")
MOCK = r'''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

state_file = Path(os.environ["MOCK_STATE"])
state = json.loads(state_file.read_text())
tool = Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ["MOCK_LOG"], "a") as log:
    log.write(json.dumps([tool, *args]) + "\n")

if tool == "fd":
    print("\n".join(state.get("directories", [])))
elif tool == "fzf":
    Path(os.environ["MOCK_INPUT"]).write_text(sys.stdin.read())
    if state.get("cancel"):
        sys.exit(130)
    print(state.get("selection", ""))
elif tool == "sleep":
    pass
elif tool == "zellij":
    session = None
    if args[:1] == ["--session"]:
        session, args = args[1], args[2:]
    if args[:1] == ["list-sessions"]:
        for entry in state.get("sessions", []):
            suffix = " (EXITED - attach to resurrect)" if entry.get("exited") else ""
            if entry["name"] == os.environ.get("ZELLIJ_SESSION_NAME"):
                suffix = " (current)"
            print(entry["name"] + " [Created 1h 2m ago]" + suffix)
    elif args[:2] == ["action", "list-panes"]:
        print(json.dumps(state.get("panes", {}).get(session, [])))
    elif args[:2] == ["action", "list-clients"]:
        print("CLIENT_ID ZELLIJ_PANE_ID RUNNING_COMMAND")
        if state.get("switched") and not state.get("switch_never_attaches"):
            print("1 terminal_1 bash")
    elif args[:2] == ["action", "current-tab-info"]:
        print('{"tab_id": 17}')
    elif args[:2] == ["action", "switch-session"]:
        if state.get("switch_fail"):
            sys.exit(1)
        state["switched"] = True
        state_file.write_text(json.dumps(state))
    elif args[:2] == ["prompt", "input"]:
        if state.get("cancel"):
            sys.exit(1)
        print(state.get("answer", ""))
    elif "setup" in args:
        if state.get("check_fail"):
            print("Invalid config")
            sys.exit(1)
    elif args[:2] in (["prompt", "notify"], ["action", "rename-session"],
                      ["action", "close-pane"], ["action", "close-tab"]):
        pass
    elif args[:1] == ["kill-session"]:
        pass
    elif args[:1] == ["options"]:
        sys.exit(state.get("start_exit", 0))
    elif state.get("passthrough"):
        sys.exit(state.get("passthrough_exit", 0))
    else:
        raise SystemExit("Unexpected mocked invocation: " + repr(args))
else:
    raise SystemExit("Unexpected mocked tool: " + tool)
'''


class SessionTests(unittest.TestCase):
    def setUp(self):
        temp_root = "/tmp/opencode" if Path("/tmp/opencode").is_dir() else None
        self.temp = tempfile.TemporaryDirectory(prefix="zellij-test-", dir=temp_root)
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name)
        self.home = self.path / "home"
        self.home.mkdir()
        (self.home / "conf").mkdir()
        (self.home / "conf/zellij").symlink_to(HELPER.parent, target_is_directory=True)
        self.bin = self.path / "bin"
        self.bin.mkdir()
        for name in ("zellij", "fzf", "fd", "sleep"):
            executable = self.bin / name
            executable.write_text(MOCK)
            executable.chmod(0o755)
        self.state_file = self.path / "state.json"
        self.log = self.path / "log.jsonl"
        self.input = self.path / "input"
        self.config = self.path / "config.kdl"
        self.config.write_text("// synthetic config\n")
        self.env = {
            **os.environ,
            "HOME": str(self.home),
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "XDG_STATE_HOME": str(self.path / "state"),
            "ZELLIJ_CONFIG_FILE": str(self.config),
            "ZELLIJ_FZF_ROOTS": str(self.home),
            "ZELLIJ_SESSION_NAME": "first",
            "ZELLIJ_ORIGIN_PANE_ID": "terminal_42",
            "MOCK_STATE": str(self.state_file),
            "MOCK_LOG": str(self.log),
            "MOCK_INPUT": str(self.input),
        }
        self.env.pop("ZELLIJ", None)
        self.state = {"sessions": [{"name": "first"}, {"name": "second"}]}

    def run_command(self, command, expected=0, cwd=None):
        self.state_file.write_text(json.dumps(self.state))
        result = subprocess.run(
            command, env=self.env, cwd=cwd, capture_output=True,
            text=True, timeout=15,
            input=self.state.get("keypress", "y" if self.state.get("confirm") else "n"),
        )
        self.assertEqual(result.returncode, expected, result.stderr)
        self.stdout = result.stdout
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def run_helper(self, action, expected=0, cwd=None):
        return self.run_command(["bash", str(HELPER), action], expected=expected, cwd=cwd)

    def run_launcher(self, *args, expected=0, cwd=None):
        return self.run_command([
            "zsh", "-f", "-c", 'source "$1"; shift; zellij "$@"',
            "zellij-shell-test", str(SHELL_SETUP), *args,
        ], expected=expected, cwd=cwd)

    def root_file(self, name):
        return self.path / "state/zellij/fzf-session-roots" / ("root-" + name)

    def remember(self, name, root):
        path = self.root_file(name)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(str(root) + "\n")

    def project(self, name="a project.v1:test"):
        directory = self.home / name
        directory.mkdir(parents=True)
        self.state["selection"] = "~/" + name
        self.state["directories"] = [str(directory) + "/"]
        return directory

    @staticmethod
    def switches(calls):
        return [call for call in calls if call[:3] == ["zellij", "action", "switch-session"]]

    def test_new_session_with_spaces_and_sanitized_name(self):
        directory = self.project()
        calls = self.run_helper("new")
        self.assertEqual(self.switches(calls), [[
            "zellij", "action", "switch-session", "--cwd", str(directory),
            "--", "a project-v1-test",
        ]])
        self.assertEqual(self.root_file("a project-v1-test").read_text().strip(), str(directory))
        self.assertEqual(self.input.read_text().splitlines(), ["~", "~/a project.v1:test"])
        fd = next(call for call in calls if call[0] == "fd")
        self.assertEqual(fd[1:], ["--type", "d", "--max-depth", "4", "--exclude",
                                 "miniconda3", "--exclude", "node_modules", ".", str(self.home)])

    def test_plain_zellij_uses_working_directory_name(self):
        directory = self.project("path/to/something")
        calls = self.run_launcher(cwd=directory)
        self.assertEqual(calls[-1], [
            "zellij", "options", "--session-name=something", "--attach-to-session", "true",
        ])
        self.assertEqual(self.root_file("something").read_text().strip(), str(directory))
        self.assertFalse(any(call[0] in ("fd", "fzf") for call in calls))

    def test_plain_zellij_preserves_spaces_and_same_sanitization(self):
        directory = self.project()
        calls = self.run_launcher(cwd=directory)
        self.assertIn("--session-name=a project-v1-test", calls[-1])

    def test_plain_zellij_reuses_tracked_suffixed_session(self):
        directory = self.project("something")
        self.state["sessions"] += [{"name": "something"}, {"name": "something-2"}]
        self.remember("something", "/synthetic/different")
        self.remember("something-2", directory)
        calls = self.run_launcher(cwd=directory)
        self.assertIn("--session-name=something-2", calls[-1])

    def test_plain_zellij_avoids_basename_collision(self):
        directory = self.project("something")
        self.state["sessions"] += [{"name": "something"}, {"name": "something-2", "exited": True}]
        self.remember("something", "/synthetic/different")
        self.remember("something-2", "/synthetic/another")
        calls = self.run_launcher(cwd=directory)
        self.assertIn("--session-name=something-3", calls[-1])

    def test_plain_zellij_inside_session_switches_instead_of_nesting(self):
        directory = self.project("something")
        self.env["ZELLIJ"] = "0"
        calls = self.run_launcher(cwd=directory)
        self.assertEqual(self.switches(calls), [[
            "zellij", "action", "switch-session", "--cwd", str(directory), "--", "something",
        ]])
        self.assertFalse(any(call[:2] == ["zellij", "options"] for call in calls))

    def test_launcher_leaves_arguments_unchanged(self):
        self.state["passthrough"] = True
        for args in (
            ("--session", "custom name"), ("--session=custom",), ("-s", "custom"),
            ("attach", "something"), ("attach",), ("action", "new-pane"),
            ("--help",), ("--version",), ("--config", "custom.kdl", "setup", "--check"),
        ):
            with self.subTest(args=args):
                self.log.unlink(missing_ok=True)
                calls = self.run_launcher(*args)
                self.assertEqual(calls, [["zellij", *args]])
                self.assertFalse(self.root_file("first").parent.exists())

    def test_launcher_preserves_exit_status(self):
        self.state.update(passthrough=True, passthrough_exit=23)
        self.run_launcher("--help", expected=23)

    def test_basename_collision_including_exited_session(self):
        self.project("project")
        self.state["sessions"] += [{"name": "project"}, {"name": "project-2", "exited": True}]
        self.remember("project", "/synthetic/different")
        self.remember("project-2", "/synthetic/another")
        calls = self.run_helper("new")
        self.assertEqual(self.switches(calls)[0][-1], "project-3")

    def test_reuses_suffixed_session(self):
        directory = self.project("project")
        self.state["sessions"] += [{"name": "project"}, {"name": "project-2"}]
        self.remember("project", "/synthetic/different")
        self.remember("project-2", directory)
        self.assertEqual(self.switches(self.run_helper("new")), [[
            "zellij", "action", "switch-session", "--", "project-2",
        ]])

    def test_adopts_existing_untracked_session(self):
        directory = self.project("project")
        self.state["panes"] = {"second": [
            {"is_plugin": True}, {"is_plugin": False, "pane_cwd": str(directory)},
        ]}
        calls = self.run_helper("new")
        self.assertEqual(self.switches(calls)[0][-1], "second")
        self.assertEqual(self.root_file("second").read_text().strip(), str(directory))

    def test_canonicalizes_symlink_and_trailing_slash(self):
        directory = self.project("project")
        alias = self.home / "alias"
        alias.symlink_to(directory, target_is_directory=True)
        self.state["selection"] = str(alias) + "/"
        calls = self.run_helper("new")
        self.assertEqual(self.switches(calls)[0][4], str(directory))
        self.assertEqual(self.switches(calls)[0][-1], "project")

    def test_directory_picker_cancel_does_not_mutate(self):
        self.state["cancel"] = True
        self.assertEqual(self.switches(self.run_helper("new")), [])
        self.assertFalse(self.root_file("first").parent.exists())

    def test_failed_switch_does_not_record_root(self):
        self.project("project")
        self.state["switch_fail"] = True
        self.run_helper("new", expected=1)
        self.assertFalse(self.root_file("project").exists())

    def test_switch_keeps_spaces_and_excludes_exited(self):
        self.state["sessions"] += [{"name": "with spaces"}, {"name": "dead", "exited": True}]
        self.state["selection"] = "with spaces"
        calls = self.run_helper("switch")
        self.assertEqual(self.switches(calls)[0][-2:], ["--", "with spaces"])
        self.assertEqual(self.input.read_text().splitlines(), ["first", "second", "with spaces"])

    def test_session_picker_cancel(self):
        self.state["cancel"] = True
        self.assertEqual(self.switches(self.run_helper("switch")), [])

    def test_current_selection_does_not_switch(self):
        self.state["selection"] = "first"
        self.assertEqual(self.switches(self.run_helper("switch")), [])

    def test_cycle_wraps_and_skips_exited(self):
        self.state["sessions"] += [{"name": "dead", "exited": True}, {"name": "last"}]
        self.assertEqual(self.switches(self.run_helper("previous"))[0][-1], "last")

    def test_cycle_forward_wraps(self):
        self.env["ZELLIJ_SESSION_NAME"] = "second"
        self.assertEqual(self.switches(self.run_helper("next"))[0][-1], "first")

    def test_single_session_cycle_is_noop(self):
        self.state["sessions"] = [{"name": "first"}]
        self.assertEqual(self.switches(self.run_helper("next")), [])

    def test_no_sessions_does_not_open_switcher(self):
        self.state["sessions"] = []
        calls = self.run_helper("switch")
        self.assertFalse(any(call[0] == "fzf" for call in calls))

    def test_count_includes_running_sessions_and_excludes_exited(self):
        self.state["sessions"] += [{"name": "with spaces"}, {"name": "old", "exited": True}]
        calls = self.run_helper("count")
        self.assertEqual(self.stdout, "3 running\n")
        self.assertEqual(calls, [["zellij", "list-sessions", "--no-formatting"]])

    def test_count_one_session(self):
        self.state["sessions"] = [{"name": "first"}]
        self.run_helper("count")
        self.assertEqual(self.stdout, "1 running\n")

    def test_count_no_running_sessions(self):
        self.state["sessions"] = [{"name": "old", "exited": True}]
        self.run_helper("count")
        self.assertEqual(self.stdout, "0 running\n")

    def test_count_empty_session_list(self):
        self.state["sessions"] = []
        self.run_helper("count")
        self.assertEqual(self.stdout, "0 running\n")

    def test_rename_preserves_root(self):
        self.remember("first", "/synthetic/root")
        self.state["answer"] = "renamed with spaces"
        calls = self.run_helper("rename")
        self.assertIn(["zellij", "action", "rename-session", "--", "renamed with spaces"], calls)
        self.assertEqual(self.root_file("renamed with spaces").read_text(), "/synthetic/root\n")
        self.assertFalse(self.root_file("first").exists())

    def test_rename_collision_is_refused(self):
        self.state["answer"] = "second"
        calls = self.run_helper("rename", expected=1)
        self.assertFalse(any(call[:3] == ["zellij", "action", "rename-session"] for call in calls))

    def test_kill_cancel_is_safe(self):
        calls = self.run_helper("kill")
        self.assertEqual(self.switches(calls), [])
        self.assertFalse(any(call[:2] == ["zellij", "kill-session"] for call in calls))

    def test_kill_switches_then_waits_before_killing_old_session(self):
        self.state["confirm"] = True
        calls = self.run_helper("kill")
        switch = ["zellij", "action", "switch-session", "--", "second"]
        kill = ["zellij", "kill-session", "--", "first"]
        self.assertLess(calls.index(switch), calls.index(kill))
        self.assertEqual(sum(call[-2:] == ["action", "list-clients"] for call in calls), 2)

    def test_unverified_switch_does_not_kill(self):
        self.state.update(confirm=True, switch_never_attaches=True)
        calls = self.run_helper("kill", expected=1)
        self.assertFalse(any(call[:2] == ["zellij", "kill-session"] for call in calls))

    def test_last_session_kill(self):
        self.state.update(confirm=True, sessions=[{"name": "first"}])
        calls = self.run_helper("kill")
        self.assertEqual(self.switches(calls), [])
        self.assertIn(["zellij", "kill-session", "--", "first"], calls)

    def test_close_targets_original_pane(self):
        self.state["confirm"] = True
        calls = self.run_helper("close-pane")
        self.assertIn(["zellij", "action", "close-pane", "--pane-id", "terminal_42"], calls)

    def test_close_pane_escape_cancels(self):
        self.state["keypress"] = "\x1b"
        self.assertEqual(self.run_helper("close-pane"), [])

    def test_close_pane_enter_cancels(self):
        self.state["keypress"] = "\n"
        self.assertEqual(self.run_helper("close-pane"), [])

    def test_close_tab_targets_stable_id(self):
        self.state["confirm"] = True
        calls = self.run_helper("close-tab")
        self.assertIn(["zellij", "action", "close-tab", "--tab-id", "17"], calls)

    def test_reload_validates_and_touches_config(self):
        old_time = 1_000_000_000
        os.utime(self.config, (old_time, old_time))
        calls = self.run_helper("reload")
        self.assertIn(["zellij", "--config", str(self.config), "setup", "--check"], calls)
        self.assertGreater(self.config.stat().st_mtime, old_time)

    def test_invalid_config_is_not_touched(self):
        self.state["check_fail"] = True
        old_time = self.config.stat().st_mtime_ns
        self.run_helper("reload", expected=1)
        self.assertEqual(self.config.stat().st_mtime_ns, old_time)


if __name__ == "__main__":
    unittest.main(verbosity=2)
