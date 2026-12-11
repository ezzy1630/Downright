"""The source lint must catch the mistakes that have already shipped twice."""
from pathlib import Path
import runpy
import unittest

ROOT = Path(__file__).resolve().parents[2]
LINT = runpy.run_path(str(ROOT / "Scripts/lint-sources.py"))


def rules(text):
    return [(line, rule["name"]) for line, rule in LINT["findings"](text)]


class SourceLintTests(unittest.TestCase):
    def test_reading_a_saved_file_with_try_question_mark_is_rejected(self):
        # The shape behind b95441c (preferences) and 220aa88 (history index).
        for line in ("let data = try? Data(contentsOf: url)",
                     "let text = try? String(contentsOf: url, encoding: .utf8)",
                     "let value = try? decoder.decode(T.self, from: Data(contentsOf: url))",
                     "let file = try? DocumentIO.readSnapshot(contentsOf: url)",
                     "let data = FileManager.default.contents(atPath: url.path)"):
            with self.subTest(line):
                self.assertEqual(rules(line), [(1, "read-failure-as-missing")])

    def test_the_error_names_the_replacement(self):
        (_, rule), = LINT["findings"]("let data = try? Data(contentsOf: url)")
        self.assertIn("SavedFile.read", rule["message"])
        self.assertTrue((ROOT / "Sources/DownrightApp/Support/SavedFile.swift").exists())

    def test_a_waiver_needs_a_reason_and_must_be_close(self):
        read = "let data = try? Data(contentsOf: url)"
        self.assertEqual(rules(f"// unreadable-ok: never written back.\n{read}"), [])
        self.assertEqual(len(rules(f"// unreadable-ok:\n{read}")), 1)
        far = "// unreadable-ok: never written back.\n" + "\n" * 5 + read
        self.assertEqual(len(rules(far)), 1)

    def test_handled_reads_and_comments_pass(self):
        self.assertEqual(rules("let data = try Data(contentsOf: url)"), [])
        self.assertEqual(rules("// never use try? Data(contentsOf: url)"), [])


if __name__ == "__main__":
    unittest.main()
