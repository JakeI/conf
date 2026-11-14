"""Run with: python3 -B -m unittest discover -s bin/tests -p test_opencode_profile.py.

All usage data is synthetic; the real OpenCode database is never accessed.
"""

from datetime import datetime, timedelta, timezone
import errno
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import sqlite3
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "opencode-profile"
HAS_RICH = importlib.util.find_spec("rich") is not None
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")


class OpenCodeProfileTests(unittest.TestCase):
    def setUp(self):
        scratch = "/tmp/opencode" if Path("/tmp/opencode").is_dir() else None
        self.temp = tempfile.TemporaryDirectory(prefix="opencode-profile-", dir=scratch)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.db = self.root / ".local/share/opencode/opencode.db"
        self.db.parent.mkdir(parents=True)
        self.con = sqlite3.connect(self.db)
        self.addCleanup(self.con.close)
        self.con.execute("""
            CREATE TABLE session_message (
                session_id TEXT, type TEXT, data TEXT, time_created INTEGER
            )
        """)

    def message(self, created, *, session="one", kind="assistant", model="alpha",
                tokens=None, cost=0, content=None):
        timestamp = int(created.timestamp() * 1000)
        data = {
            "time": {"created": timestamp, "streamed": timestamp + 100,
                     "completed": timestamp + 1100},
            "model": {"providerID": "test", "id": model},
            "cost": cost,
            "content": content or [],
        }
        if tokens is not None:
            data["tokens"] = tokens
        self.con.execute(
            "INSERT INTO session_message VALUES (?, ?, ?, ?)",
            (session, kind, json.dumps(data), timestamp),
        )

    def run_profile(self, *args, terminal=False, width=120, env=None):
        self.con.commit()
        command = [sys.executable, "-B", str(SCRIPT), *map(str, args)]
        environment = {**os.environ, "HOME": str(self.root), "TMPDIR": str(self.root), "TZ": "UTC"}
        if terminal:
            environment.pop("NO_COLOR", None)
            environment.update(TERM="xterm-256color", COLUMNS=str(width), LINES="50")
        environment.update(env or {})
        if not terminal:
            result = subprocess.run(command, env=environment, text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout

        # An isolated pseudo-terminal exercises isatty() without touching the user's terminal.
        master, slave = os.openpty()
        process = None
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, width, 0, 0))
            process = subprocess.Popen(command, env=environment, stdout=slave, stderr=subprocess.PIPE)
            os.close(slave)
            slave = None
            chunks = []
            deadline = time.monotonic() + 10
            while True:
                remaining = max(0, deadline - time.monotonic())
                ready, _, _ = select.select([master], [], [], remaining)
                if not ready:
                    self.fail("profiler timed out writing to the test terminal")
                try:
                    chunk = os.read(master, 65536)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                chunks.append(chunk)
            _, stderr = process.communicate(timeout=10)
            self.assertEqual(process.returncode, 0, stderr.decode())
            return b"".join(chunks).decode().replace("\r\n", "\n")
        finally:
            if process is not None:
                if process.poll() is None:
                    process.kill()
                process.communicate()
            os.close(master)
            if slave is not None:
                os.close(slave)

    def table(self, output, title):
        section = output.split(f"\n{title}:\n", 1)[1].split("\n\n", 1)[0]
        lines = [re.split(r" {2,}", line.strip()) for line in section.splitlines()]
        headers = lines[0]
        return {row[0]: dict(zip(headers, row)) for row in lines[1:]}

    def assert_tokens(self, row, *, total, input=0, output=0, reasoning=0,
                      cache_read=0, cache_write=0):
        expected = {
            "tokens": total, "input": input, "output": output, "reasoning": reasoning,
            "cache read": cache_read, "cache write": cache_write,
        }
        for key, count in expected.items():
            self.assertEqual(row[key], str(count), key)

    def test_compact_totals_and_breakdowns_by_model_and_local_day(self):
        day = datetime(2026, 11, 10, 23, 59, tzinfo=timezone.utc)
        self.message(day - timedelta(minutes=1), kind="user", tokens={"input": 999999})
        self.message(day, tokens={
            "input": 1200, "output": 34, "reasoning": 5,
            "cache": {"read": 600, "write": 70},
        }, cost=0.12)
        self.message(day + timedelta(minutes=2), tokens={"input": 2, "output": 3}, cost=0.03)
        self.message(day + timedelta(minutes=3), session="two", model="beta", tokens={
            "input": 10, "output": 20, "cache": {"read": 40},
        }, cost=0.25)

        output = self.run_profile()
        self.assertIn("sessions 2   prompts 1   steps 3   tokens 1.98k   cost $0.40", output)
        self.assertIn("input 1.21k   output 57   reasoning 5   cache read 640   cache write 70", output)

        models = self.table(output, "PER MODEL")
        self.assertEqual(list(models), ["test/alpha", "test/beta"])
        self.assert_tokens(models["test/alpha"], total="1.91k", input="1.2k", output=37,
                           reasoning=5, cache_read=600, cache_write=70)
        self.assert_tokens(models["test/beta"], total=70, input=10, output=20, cache_read=40)
        self.assertEqual(models["test/alpha"]["steps"], "2")
        self.assertEqual(models["test/alpha"]["cost"], "$0.15")

        daily = self.table(output, "DAILY")
        self.assertEqual(list(daily), ["2026-11-10", "2026-11-11"])
        self.assert_tokens(daily["2026-11-10"], total="1.91k", input="1.2k", output=34,
                           reasoning=5, cache_read=600, cache_write=70)
        self.assert_tokens(daily["2026-11-11"], total=75, input=12, output=23, cache_read=40)
        self.assertEqual(daily["2026-11-11"]["steps"], "2")
        self.assertEqual(daily["2026-11-11"]["LLM"], "2.0s")
        self.assertEqual(daily["2026-11-11"]["wait"], "0.2s")

    def test_date_filter_applies_to_all_token_totals(self):
        now = datetime.now(timezone.utc)
        self.message(now - timedelta(days=3), model="old", tokens={"input": 1000})
        self.message(now - timedelta(hours=1), model="recent", tokens={"output": 27})

        output = self.run_profile(1)
        self.assertIn("OpenCode usage profile  (last 1 days)", output)
        self.assertIn("steps 1   tokens 27", output)
        self.assertNotIn("test/old", output)
        models = self.table(output, "PER MODEL")
        self.assert_tokens(models["test/recent"], total=27, output=27)
        daily = self.table(output, "DAILY")
        self.assertEqual(len(daily), 1)
        self.assert_tokens(next(iter(daily.values())), total=27, output=27)

    def test_missing_and_null_token_fields_are_zero(self):
        now = datetime.now(timezone.utc)
        self.message(now)
        self.message(now + timedelta(seconds=2), tokens={"input": None, "cache": None})
        self.message(now + timedelta(seconds=4), tokens={
            "output": None, "reasoning": None, "cache": {"read": None, "write": None},
        })

        output = self.run_profile()
        self.assertIn("steps 3   tokens 0", output)
        self.assert_tokens(self.table(output, "PER MODEL")["test/alpha"], total=0)
        self.assert_tokens(next(iter(self.table(output, "DAILY").values())), total=0)

    def test_large_counts_use_billions(self):
        self.message(datetime.now(timezone.utc), model="a-long-model-name-for-alignment", tokens={
            "input": 12345678901, "output": 2,
        })

        output = self.run_profile()
        self.assertIn("tokens 12.3G", output)
        self.assert_tokens(
            self.table(output, "PER MODEL")["test/a-long-model-name-for-alignment"],
            total="12.3G", input="12.3G", output=2,
        )
        self.assert_tokens(next(iter(self.table(output, "DAILY").values())),
                           total="12.3G", input="12.3G", output=2)

    def test_token_suffixes_and_rounding_never_exceed_three_digits(self):
        cases = [
            (0, "0"), (1, "1"), (12, "12"), (999, "999"),
            (1000, "1k"), (1001, "1k"), (1234, "1.23k"), (9995, "10k"),
            (12345, "12.3k"), (99950, "100k"), (123456, "123k"),
            (999499, "999k"), (999500, "1M"), (1000000, "1M"),
            (1234567, "1.23M"), (999499999, "999M"), (999500000, "1G"),
            (10**9, "1G"), (10**12, "1T"), (10**15, "1P"), (10**18, "1E"),
            (10**21, "1Z"), (10**24, "1Y"), (10**27, "1R"), (10**30, "1Q"),
            (10**32, "100Q"),
        ]
        now = datetime.now(timezone.utc)
        for i, (count, _) in enumerate(cases):
            self.message(now, model=f"case-{i}", session=f"case-{i}", tokens={"input": count})

        models = self.table(self.run_profile(), "PER MODEL")
        for i, (count, expected) in enumerate(cases):
            with self.subTest(count=count):
                row = models[f"test/case-{i}"]
                self.assert_tokens(row, total=expected, input=expected)
                self.assertLessEqual(len(re.findall(r"\d", row["tokens"])), 3)

    def test_piped_output_is_plain_and_does_not_import_rich(self):
        self.message(datetime.now(timezone.utc), tokens={"input": 1234567})
        (self.root / "rich.py").write_text("raise AssertionError('Rich imported for a pipe')\n")
        output = self.run_profile(env={
            "PYTHONPATH": str(self.root), "FORCE_COLOR": "1", "CLICOLOR_FORCE": "1",
            "RICH_FORCE_TERMINAL": "1", "TERM": "xterm-256color",
        })
        self.assertIn("tokens 1.23M", output)
        self.assertNotRegex(output, r"\x1b|[\u2500-\u257f]")
        self.assert_tokens(self.table(output, "PER MODEL")["test/alpha"],
                           total="1.23M", input="1.23M")

    @unittest.skipUnless(HAS_RICH, "Rich is not installed")
    def test_terminal_uses_rich_and_treats_names_as_literal_text(self):
        self.message(datetime.now(timezone.utc), model="[red]literal[/red]", tokens={"input": 1234567},
                     content=[{"type": "tool", "tool": "[blue]read[/blue]", "state": {"status": "completed"}}])
        output = self.run_profile(terminal=True, width=180)
        self.assertIn("\x1b[", output)
        plain = ANSI.sub("", output)
        self.assertIn("╭", plain)
        self.assertIn("TOKEN USAGE", plain)
        self.assertIn("test/[red]literal[/red]", plain)
        self.assertIn("[blue]read[/blue]", plain)
        self.assertIn("1.23M", plain)

    @unittest.skipUnless(HAS_RICH, "Rich is not installed")
    def test_terminal_layout_preserves_values_at_multiple_widths(self):
        self.message(datetime.now(timezone.utc), tokens={
            "input": 1234567, "output": 23456, "reasoning": 3456,
            "cache": {"read": 4567890, "write": 12345},
        })
        for width in (40, 80, 120):
            with self.subTest(width=width):
                output = ANSI.sub("", self.run_profile(terminal=True, width=width))
                for value in ("5.84M", "1.23M", "23.5k", "3.46k", "4.57M", "12.3k"):
                    self.assertIn(value, output)
                self.assertNotIn("…", output)
                self.assertTrue(all(len(line) <= width for line in output.splitlines()))
                if width == 80:
                    self.assertIn("PER MODEL · tokens", output)
                    self.assertIn("PER MODEL · activity", output)

    def test_terminal_without_rich_falls_back_to_plain_text(self):
        self.message(datetime.now(timezone.utc), tokens={"input": 1234567})
        (self.root / "rich.py").write_text("raise ImportError('Rich unavailable in this test')\n")
        output = self.run_profile(terminal=True, env={"PYTHONPATH": str(self.root)})
        self.assertNotRegex(output, r"\x1b|[\u2500-\u257f]")
        self.assert_tokens(self.table(output, "PER MODEL")["test/alpha"],
                           total="1.23M", input="1.23M")

    @unittest.skipUnless(HAS_RICH, "Rich is not installed")
    def test_terminal_empty_database(self):
        output = ANSI.sub("", self.run_profile(terminal=True, width=80))
        self.assertIn("No activity.", output)
        self.assertIn("TOKEN USAGE", output)

    def test_empty_database(self):
        output = self.run_profile()
        self.assertIn("sessions 0   prompts 0   steps 0   tokens 0   cost $0.00", output)
        self.assertEqual(self.table(output, "PER MODEL"), {})
        self.assertEqual(self.table(output, "DAILY"), {})

    def test_tool_counts_and_timing_are_preserved(self):
        now = datetime.now(timezone.utc)
        self.message(now, tokens={"input": 10}, content=[{
            "type": "tool", "tool": "read", "state": {"status": "completed"},
        }])
        self.message(now + timedelta(seconds=3), tokens={"output": 5})

        output = self.run_profile()
        self.assertIn("tool/command execution & overhead", output)
        self.assertRegex(output, r"read\s+1\s+1\s+0\s+1\.9s")
        self.assert_tokens(self.table(output, "PER MODEL")["test/alpha"],
                           total=15, input=10, output=5)


if __name__ == "__main__":
    unittest.main()
