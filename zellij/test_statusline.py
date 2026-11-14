#!/usr/bin/env python3
"""Offline checks for the deliberately minimal status bar configuration."""

from pathlib import Path
import json
import re
import unittest


class StatuslineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        config = Path(__file__).with_name("config.kdl").read_text()
        bar = re.search(r'compact-bar location="([^"]+)" \{(.*?)\n    \}', config, re.S)
        if bar is None:
            raise AssertionError("Missing compact-bar alias")
        cls.location = bar[1]
        cls.settings = {
            key: json.loads('"' + value + '"')
            for key, value in re.findall(r'^\s+(\w+) "((?:[^"\\]|\\.)*)"$', bar[2], re.M)
        }

    def test_plugin_is_pinned(self):
        self.assertEqual(self.location, "https://github.com/dj95/zjstatus/releases/download/v0.25.0/zjstatus.wasm")

    def test_session_name_is_plain_and_branding_free(self):
        self.assertIn("{session}", self.settings["format_left"])
        self.assertNotIn("({session})", self.settings["format_left"])
        self.assertNotIn("Zellij", self.settings["format_left"])

    def test_no_powerline_arrows(self):
        for value in self.settings.values():
            self.assertFalse(any("\ue0b0" <= char <= "\ue0bf" for char in value))

    def test_tabs_keep_one_based_indices_and_active_highlight(self):
        self.assertEqual(self.settings["tab_zero_based_index"], "false")
        self.assertIn("{index}", self.settings["tab_normal"])
        self.assertIn("{name}", self.settings["tab_normal"])
        self.assertIn("bg=$active_bg", self.settings["tab_active"])

    def test_normal_mode_is_hidden_but_prefix_is_visible(self):
        self.assertEqual(self.settings["mode_normal"], "")
        self.assertIn("PREFIX", self.settings["mode_tmux"])

    def test_running_session_callout_is_on_the_right_and_clickable(self):
        self.assertTrue(self.settings["format_right"].endswith("{command_sessions}"))
        self.assertEqual(
            self.settings["command_sessions_command"],
            'bash -c \'exec "$HOME/conf/zellij/zellij-session.sh" count\'',
        )
        self.assertEqual(self.settings["command_sessions_interval"], "2")
        self.assertEqual(self.settings["command_sessions_rendermode"], "static")
        self.assertEqual(
            self.settings["command_sessions_clickaction"],
            "zellij action launch-or-focus-plugin --floating --move-to-focused-tab zellij:session-manager",
        )

    def test_no_unrelated_command_widgets_or_automatic_frame_changes(self):
        self.assertEqual(
            {key for key in self.settings if key.startswith("command_")},
            {"command_sessions_command", "command_sessions_format", "command_sessions_interval",
             "command_sessions_rendermode", "command_sessions_clickaction"},
        )
        self.assertEqual(self.settings["hide_frame_for_single_pane"], "false")
        self.assertEqual(self.settings["pane_frame_style"], "full")


if __name__ == "__main__":
    unittest.main(verbosity=2)
