"""A failed release install must leave the previous app where it was."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ReleaseInstallTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.work = self.root / "tmp"
        self.work.mkdir()
        self.image = self.root / "image"
        self.write_app(self.image / "Downright.app", "new")
        self.applications = self.root / "Applications"
        self.destination = self.applications / "Downright.app"
        self.write_app(self.destination, "old")
        dmg = self.root / "Downright.dmg"
        dmg.write_bytes(b"fixture")
        checksum = self.root / "Downright.dmg.sha256"
        checksum.write_text(hashlib.sha256(b"fixture").hexdigest() + "  Downright.dmg\n")

        self.fake_bin = self.root / "fake-bin"
        self.fake_bin.mkdir()
        self.write_executable("pgrep", "exit 1\n")
        self.write_executable("hdiutil", "exit 0\n")
        self.write_executable("sudo", "exit 1\n")
        self.write_executable("codesign", "exit 0\n")
        self.write_executable("curl", 'exec /usr/bin/curl -fsS "${@: -3:1}" -o "${@: -1}"\n')
        self.write_executable(
            "diskutil",
            'while [ $# -gt 1 ]; do [ "$1" = --mountPoint ] && mount="$2"; shift; done\n'
            f'/bin/cp -R "{self.image}/" "$mount"\n'
            'echo "/dev/disk999"\n')

    @staticmethod
    def write_app(path, generation):
        (path / "Contents").mkdir(parents=True)
        (path / "generation").write_text(generation)

    def write_executable(self, name, body):
        path = self.fake_bin / name
        path.write_text("#!/bin/bash\n" + body)
        path.chmod(0o755)

    def install(self):
        environment = dict(
            os.environ,
            DOWNRIGHT_RELEASE_BASE_URL=self.root.as_uri(),
            DOWNRIGHT_APP_DEST=str(self.destination),
            DOWNRIGHT_BIN_DIR=str(self.root / "bin"),
            DOWNRIGHT_SKIP_SYSTEM_INTEGRATION="1",
            TMPDIR=str(self.work),
            PATH=f"{self.fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin",
        )
        return subprocess.run(
            ["/bin/bash", str(ROOT / "Scripts/install-release.sh")],
            env=environment, capture_output=True, text=True, timeout=30)

    def assert_previous_app_is_intact(self):
        self.assertEqual((self.destination / "generation").read_text(), "old")
        self.assertEqual([item.name for item in self.applications.iterdir()], ["Downright.app"])
        self.assertEqual(list(self.destination.rglob("*.app")), [])

    def test_replaces_the_previous_app(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.destination / "generation").read_text(), "new")
        self.assertEqual(list(self.work.iterdir()), [])

    def test_failed_installed_signature_restores_the_previous_app(self):
        self.write_executable("codesign", f'[ "${{@: -1}}" != "{self.destination}" ]\n')
        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assert_previous_app_is_intact()
        self.assertIn("was restored", result.stderr)
        self.assertEqual(list(self.work.iterdir()), [])

    def test_failed_swap_restores_the_previous_app(self):
        self.write_executable(
            "mv", 'case "$1" in */downright-release-install.*/Downright.app) exit 1;; esac\n'
                  'exec /bin/mv "$@"\n')
        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assert_previous_app_is_intact()

    def test_interrupted_backup_copy_never_replaces_the_installed_app(self):
        self.write_executable(
            "mv", 'case "$2" in */previous.app) mkdir "$2"; echo partial > "$2/generation"; exit 1;; esac\n'
                  'exec /bin/mv "$@"\n')
        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assert_previous_app_is_intact()
        self.assertIn("preserved at", result.stderr)


if __name__ == "__main__":
    unittest.main()
