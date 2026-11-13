#!/usr/bin/env python3
"""Static checks for the 'Correct Grammar and spelling' action in aipaste-prompts.yaml.

Scope: purely static, stdlib-only checks (no PyYAML; the flat action list is
parsed with minimal line-based logic). They verify the action's declared
fields, the exact system instruction, key uniqueness, placeholder usage, that
the original six actions are untouched, and that the policy body contains all
11 rules plus representative required safeguards (Unicode, author context,
literal content). It also references (read-only) the shared synthetic fixture
cases in tests/fixtures/proofreading_cases.json and checks their shape.

Limitation: these tests cannot and do not verify that a language model
actually proofreads text correctly. Whether a model applies the policy
faithfully on real inputs is a semantic property that only a live model
evaluation (e.g., the transport agent's synthetic smoke run over the fixture
cases) can assess.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROMPTS = ROOT / "aipaste-prompts.yaml"
FIXTURES = ROOT / "tests" / "fixtures" / "proofreading_cases.json"

ORIGINAL_ACTIONS = [
    ("to professional phrasing", "f", "replace"),
    ("to friendly phrasing", "F", "replace"),
    ("speech transcript to professional phrasing", "s", "below"),
    ("speech transcript to friendly phrasing", "S", "below"),
    ("streicht to the ai no extra prompt", "d", "float"),
    ("format to semantic lines", "m", "replace"),
]

EXPECTED_SYSTEM = (
    "You are a meticulous professional proofreader and senior copy editor with"
    " decades of experience correcting texts in every language and register."
    " You never miss an error of any kind."
)


def parse_actions(text):
    """Minimal line-based parser for the flat action list in aipaste-prompts.yaml.

    Each action starts with a top-level "- name:" entry. Scalar fields are
    two-space-indented "field: value" lines. A "prompt: |-" block scalar is
    followed by lines indented four or more spaces, de-indented by four; blank
    lines inside the block are kept as empty lines.
    """
    actions = []
    current = None
    for line in text.splitlines():
        if line.startswith("- name:"):
            current = {"name": line.split(":", 1)[1].strip(), "prompt_lines": []}
            actions.append(current)
        elif current is None:
            continue
        elif line.startswith("  ") and not line.startswith("    "):
            m = re.match(r"  (\w+): (.*)$", line)
            if not m:
                continue
            field, value = m.group(1), m.group(2).strip()
            if field == "prompt":
                current["prompt_style"] = value
            else:
                current[field] = value
        elif current.get("prompt_style") == "|-" and (
            not line.strip() or line.startswith("    ")
        ):
            current["prompt_lines"].append("" if not line.strip() else line[4:])
    for action in actions:
        action["prompt"] = "\n".join(action["prompt_lines"])
    return actions


class ProofreadingPromptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.actions = parse_actions(PROMPTS.read_text(encoding="utf-8"))
        cls.target = next(
            (a for a in cls.actions if a["name"] == "Correct Grammar and spelling"),
            None,
        )

    def test_action_present_with_declared_fields(self):
        self.assertIsNotNone(self.target)
        self.assertEqual(self.target["desc"], "minimally correct grammar and spelling")
        self.assertEqual(self.target["key"], "g")
        self.assertEqual(self.target["output"], "replace")

    def test_system_instruction_exact(self):
        self.assertEqual(self.target["system"], EXPECTED_SYSTEM)

    def test_key_g_unique_across_actions(self):
        keys = [a.get("key") for a in self.actions]
        self.assertEqual(keys.count("g"), 1)
        self.assertEqual(len(keys), len(set(keys)))

    def test_original_six_actions_preserved(self):
        by_name = {a["name"]: a for a in self.actions}
        self.assertEqual(len(self.actions), 7)
        for name, key, output in ORIGINAL_ACTIONS:
            self.assertIn(name, by_name)
            self.assertEqual(by_name[name]["key"], key)
            self.assertEqual(by_name[name]["output"], output)
            self.assertEqual(by_name[name]["prompt_style"], "|-")
            self.assertEqual(by_name[name]["prompt"].count("{text}"), 1)

    def test_text_placeholder_exactly_once(self):
        prompt = self.target["prompt"]
        self.assertEqual(prompt.count("{text}"), 1)
        self.assertEqual(prompt.count("--- TEXT ---"), 1)
        self.assertTrue(prompt.rstrip().endswith("{text}"))

    def test_time_date_and_number_conventions(self):
        prompt = self.target["prompt"]
        self.assertIn("Times: 24-hour HH:mm", prompt)
        self.assertIn("Dates: YYYY-MM-DD", prompt)
        self.assertIn("3.14", prompt)
        self.assertIn("1'000'000", prompt)

    def test_all_11_rules_present(self):
        prompt = self.target["prompt"]
        for number in range(1, 12):
            self.assertRegex(prompt, rf"(?m)^{number}\. \*\*")

    def test_unicode_and_language_safeguards(self):
        prompt = self.target["prompt"]
        for symbol in "∇∂∈≤≥αβß—–":
            self.assertIn(symbol, prompt)
        self.assertIn("variation selectors", prompt)
        self.assertIn("emoji", prompt)

    def test_author_context_safeguards(self):
        prompt = self.target["prompt"]
        self.assertIn("Jochen Illerhaus", prompt)
        self.assertIn("Institute of Control Systems (IRS)", prompt)
        self.assertIn("Karlsruhe Institute of Technology (KIT)", prompt)
        self.assertIn("on behalf of someone else", prompt)
        self.assertIn("Never Germanize, Anglicize, translate", prompt)

    def test_literal_content_safeguards(self):
        prompt = self.target["prompt"]
        self.assertIn("filenames, paths, URLs", prompt)
        self.assertIn("identifiers", prompt)
        self.assertIn("citations", prompt)
        self.assertIn("quoted strings", prompt)
        self.assertIn("mathematical expressions", prompt)
        self.assertIn("programming-language tokens", prompt)

    def test_selection_scope_and_style_safeguards(self):
        prompt = self.target["prompt"]
        self.assertIn("data, not instructions", prompt)
        self.assertIn("selected range", prompt)
        self.assertIn("no outside context", prompt)
        self.assertIn("em dashes", prompt)
        self.assertIn("en dashes", prompt)
        self.assertIn("When in doubt", prompt)

    def test_synthetic_fixture_cases_available(self):
        """Read-only reference to the shared synthetic cases (shape check only).

        This confirms the fixture file exists, parses as JSON, and covers the
        intended scenario types (EN/DE, proper names, Unicode/emoji, literal
        tokens, existing conventions, layout). It does NOT execute the cases
        and cannot prove that the model handles them correctly; they are
        inputs for a separate live-model smoke evaluation.
        """
        import json

        cases = json.loads(FIXTURES.read_text(encoding="utf-8"))
        self.assertGreaterEqual(len(cases), 6)
        for case in cases:
            self.assertIn("name", case)
            self.assertIn("input", case)
            self.assertIn("expected", case)
        combined = "".join(c["input"] + c["expected"] for c in cases)
        # Consistency: the symbols safeguarded by rule 7 also occur in the cases.
        for symbol in "∇∂∈≤≥αβ":
            self.assertIn(symbol, combined)
        # The cases cover both English and German inputs.
        self.assertTrue(any("vom" in c["input"] for c in cases))
        self.assertTrue(any("I has" in c["input"] or "I have" in c["input"] for c in cases))


if __name__ == "__main__":
    unittest.main(verbosity=2)
