"""Nothing may take over the owner's screen unless they asked for that run."""
import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ScreenPermissionTests(unittest.TestCase):
    def check_app(self, *arguments, **variables):
        # Without xcodegen on PATH the script stops right after the permission check.
        environment = {"PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"], **variables}
        return subprocess.run([str(ROOT / "Scripts/check-app.sh"), *arguments], env=environment,
                              text=True, capture_output=True, timeout=15)

    def test_a_local_run_is_refused_and_names_the_alternatives(self):
        result = self.check_app()
        self.assertEqual(result.returncode, 1)
        self.assertIn("take over the screen", result.stderr)
        self.assertIn("verify-downright.sh", result.stderr)
        self.assertIn("--build-only", result.stderr)

    def test_hosted_requested_and_build_only_runs_proceed(self):
        for arguments, variables in (((), {"CI": "true"}), ((), {"DOWNRIGHT_SHOW_ON_SCREEN": "1"}),
                                     (("--build-only",), {})):
            with self.subTest(arguments=arguments, variables=variables):
                result = self.check_app(*arguments, **variables)
                self.assertNotIn("take over the screen", result.stderr)
                self.assertIn("xcodegen is required", result.stderr)


if __name__ == "__main__":
    unittest.main()
