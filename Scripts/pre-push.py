#!/usr/bin/env python3
"""Check the exact commits proposed to Git, even when the checkout is dirty."""
import fcntl
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


COMPILED = ("Sources/", "Tests/", "Vendor/", "Package.")


def git(*arguments, **options):
    return subprocess.check_output(["git", *arguments], text=True, **options).strip()


def branch_base(commit, remote):
    """Where this commit left the remote's main, or None if unknown."""
    base = subprocess.run(["git", "merge-base", commit, f"refs/remotes/{remote}/main"],
                          capture_output=True, text=True)
    return base.stdout.strip() if base.returncode == 0 else None


def missing_changelog(base, commit, changed):
    """Whether app code changes here without release notes or a stated reason."""
    if "CHANGELOG.md" in changed or not any(path.startswith("Sources/") for path in changed):
        return False
    messages = git("log", "--format=%B", f"{base}..{commit}")
    return not re.search(r"^changelog:\s*none\b", messages, re.IGNORECASE | re.MULTILINE)


def compile_commit(commit, environment):
    """Build the app and its tests as pushed. Returns whether they compiled.

    One checkout shared by every worktree keeps this incremental: Git rewrites
    only the files that differ from the last push, so Swift rebuilds only those.
    """
    tree = git("rev-parse", commit + "^{tree}")
    common = git("rev-parse", "--path-format=absolute", "--git-common-dir")
    cache = Path(common) / "push-build"
    source = cache / "source"
    source.mkdir(parents=True, exist_ok=True)
    with open(cache / "lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("Waiting for another push to finish compiling...", flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        compiled = cache / "compiled"
        if compiled.exists() and compiled.read_text() == tree:
            return True
        print("Compiling the app and its tests as pushed (a few minutes the first time)...", flush=True)
        # We hold the lock, so a leftover index lock is from a killed push.
        (cache / "index.lock").unlink(missing_ok=True)
        subprocess.run(["git", f"--git-dir={common}", f"--work-tree={source}", "read-tree", "--reset", "-u", commit],
                       check=True, cwd=source, env=dict(environment, GIT_INDEX_FILE=str(cache / "index")))
        log = cache / "build.log"
        with open(log, "w") as output:
            result = subprocess.run(
                ["swift", "build", "--build-tests", "--scratch-path", str(cache / "build")],
                cwd=source, env=environment, stdout=output, stderr=subprocess.STDOUT)
        if result.returncode == 0:
            compiled.write_text(tree)
            return True
    lines = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace")).splitlines()
    errors = list(dict.fromkeys(line.replace(f"{source}/", "") for line in lines
                                if re.match(r"\S+:\d+:\d+: (fatal )?error: ", line)))
    print("\n".join(errors[:20] or lines[-20:]), file=sys.stderr)
    print(f"pre-push: {commit[:9]} does not compile. Fix it and push again. Full log: {log}",
          file=sys.stderr)
    return False


def main():
    remote = sys.argv[1] if len(sys.argv) > 1 else "origin"
    # Hooks export repository-local Git variables. Clear them before creating
    # or inspecting a foreign snapshot, or git init can modify the real repo.
    local_git_variables = subprocess.check_output(
        ["git", "rev-parse", "--local-env-vars"], text=True,
    ).splitlines()
    snapshot_environment = {key: value for key, value in os.environ.items()
                            if key not in local_git_variables}
    seen = set()
    for line in sys.stdin:
        fields = line.split()
        if len(fields) != 4:
            raise ValueError("malformed Git pre-push ref input")
        local_ref, revision, _, _ = fields
        if set(revision) == {"0"} or revision in seen:
            continue  # A deletion has no proposed tree to validate.
        seen.add(revision)
        commit = subprocess.check_output(["git", "rev-parse", "--verify", revision + "^{commit}"], text=True).strip()
        print(f"Checking proposed {local_ref} at {commit}", flush=True)
        with tempfile.TemporaryDirectory(prefix="downright-pre-push-") as directory:
            archive = subprocess.Popen(["git", "archive", commit], stdout=subprocess.PIPE)
            try:
                extracted = subprocess.run(["tar", "-x", "-C", directory], stdin=archive.stdout)
            finally:
                archive.stdout.close()
            if archive.wait() != 0 or extracted.returncode != 0:
                return 1
            # Actionlint resolves local actions/reusable workflows from a Git
            # project root. Metadata is disposable; proposed files stay exact.
            subprocess.run(["git", "init", "--quiet", directory], check=True,
                           stdout=subprocess.DEVNULL, env=snapshot_environment)
            environment = dict(snapshot_environment, CHECK_ROOT=directory)
            environment["ACTIONLINT"] = environment.get("ACTIONLINT") or str(Path(__file__).resolve().parents[1] / ".build-tools/actionlint")
            result = subprocess.run([str(Path(directory) / "Scripts/check-fast.sh")],
                                    env=environment)
            if result.returncode:
                return result.returncode
        base = branch_base(commit, remote)
        changed = git("diff", "--name-only", base, commit).splitlines() if base else None
        if base and missing_changelog(base, commit, changed):
            print("pre-push: this changes the app but not CHANGELOG.md, which becomes the in-app update "
                  "notes. Add a plain-language line under [Unreleased], or write 'changelog: none' in a "
                  "commit message if nobody using the app would notice.", file=sys.stderr)
            return 1
        is_package = subprocess.run(["git", "cat-file", "-e", commit + ":Package.swift"],
                                    stderr=subprocess.DEVNULL).returncode == 0
        if is_package and (changed is None or any(path.startswith(COMPILED) for path in changed)):
            if not compile_commit(commit, snapshot_environment):
                return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"pre-push failed: {error}")
