#!/usr/bin/env python3
"""Exercise the actual updater with real temporary Git repositories and fake Nix/systemd."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("nixos-config-sync.sh").resolve()
ORIGIN = "https://github.com/zinkins/nixos-configuration"


class UpdateTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.env = os.environ.copy()
        self.env.update(HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1",
                        GIT_CONFIG_GLOBAL=str(self.root / "gitconfig"),
                        GIT_AUTHOR_NAME="Test", GIT_AUTHOR_EMAIL="test@example.invalid",
                        GIT_COMMITTER_NAME="Test", GIT_COMMITTER_EMAIL="test@example.invalid",
                        TEST_ROOT=str(self.root), TEST_MODE="success")
        self.git("init", "--bare", "--initial-branch=master", str(self.root / "remote"))
        self.git("config", "--global", f"url.file://{self.root}/remote.insteadOf", ORIGIN)
        self.repo = self.root / "repo"
        self.git("clone", ORIGIN, str(self.repo))
        (self.repo / "release").write_text("26.11\n")
        (self.repo / "revision").write_text("old\n")
        self.git("add", ".", cwd=self.repo)
        self.git("commit", "-m", "baseline", cwd=self.repo)
        self.git("push", "origin", "master", cwd=self.repo)
        self.old = self.git("rev-parse", "HEAD", cwd=self.repo).strip()
        for name in ("old", "new", "state", "runtime", "bin"):
            (self.root / name).mkdir()
        for name in ("old", "new"):
            (self.root / name / "nixos-version").write_text("26.11.20261206.test\n")
        (self.root / "current").symlink_to(self.root / "old")
        self.write_bin("nix", """#!/bin/bash
case "$*" in
  *system.nixos.release) cat "$TEST_ROOT/repo/release";;
  *system.build.toplevel.outPath) printf '%s/%s' "$TEST_ROOT" "$(cat "$TEST_ROOT/repo/revision")";;
  *) exit 99;;
esac
""")
        self.write_bin("rebuild", """#!/bin/bash
echo "$1" >> "$TEST_ROOT/calls"
case "$1" in
  build)
    if [[ "$TEST_MODE" == build-fail ]]; then exit 1; fi
    if [[ "$TEST_MODE" == retry && ! -e "$TEST_ROOT/retried" ]]; then touch "$TEST_ROOT/retried"; exit 1; fi;;
  dry-activate) [[ "$TEST_MODE" != dry-fail ]] || exit 1;;
  switch)
    ln -sfn "$TEST_ROOT/new" "$TEST_ROOT/current"
    [[ "$TEST_MODE" != switch-fail ]] || exit 4;;
  *) exit 99;;
esac
""")
        self.write_bin("systemctl", '#!/bin/bash\n[[ "$TEST_MODE" != health-fail ]]\n')
        self.write_bin("dig", "#!/bin/bash\necho 192.0.2.1\n")
        self.write_bin("curl", '#!/bin/bash\necho \'{"res":"pong"}\'\n')
        self.write_bin("sleep", "#!/bin/bash\nexit 0\n")
        self.env["PATH"] = str(self.root / "bin") + ":" + self.env["PATH"]
        self.marker = self.root / "state" / "blocked"

    def git(self, *args, cwd=None):
        return subprocess.check_output(["git", *args], cwd=cwd or self.root,
                                       env=self.env, text=True, stderr=subprocess.PIPE)

    def write_bin(self, name, content):
        path = self.root / "bin" / name
        path.write_text(content)
        path.chmod(0o755)

    def candidate(self, release="26.11"):
        writer = self.root / "writer"
        self.git("clone", ORIGIN, str(writer))
        (writer / "revision").write_text("new\n")
        (writer / "release").write_text(release + "\n")
        self.git("add", ".", cwd=writer)
        self.git("commit", "-m", "candidate", cwd=writer)
        self.git("push", "origin", "master", cwd=writer)
        return self.git("rev-parse", "HEAD", cwd=writer).strip()

    def update(self, mode="success"):
        env = self.env | {"TEST_MODE": mode}
        result = subprocess.run(
            ["bash", str(SCRIPT), str(self.repo), "nixos", "master",
             str(self.root / "state"), str(self.root / "runtime"),
             str(self.root / "bin/rebuild"), str(self.root / "current")],
            env=env, cwd=self.root, text=True, capture_output=True, timeout=30)
        return result

    def calls(self):
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def assert_blocked(self, phase, head):
        self.assertIn(f"phase={phase}\n", self.marker.read_text())
        self.assertEqual(self.git("rev-parse", "HEAD", cwd=self.repo).strip(), head)
        before = self.calls()
        result = self.update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), before)

    def test_noop_adoption(self):
        result = self.update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), [])
        self.assertEqual((self.root / "state/last-successful-revision").read_text().strip(), self.old)

    def test_noop_wrong_running_generation(self):
        self.assertEqual(self.update().returncode, 0)
        (self.root / "current").unlink()
        (self.root / "current").symlink_to(self.root / "new")
        self.assertNotEqual(self.update().returncode, 0)
        self.assert_blocked("checkout-system-mismatch", self.old)

    def test_release_gate(self):
        self.candidate("27.05")
        self.assertNotEqual(self.update().returncode, 0)
        self.assertEqual(self.calls(), [])
        self.assert_blocked("release-change", self.old)

    def test_retry(self):
        new = self.candidate()
        result = self.update("retry")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), ["build", "build", "dry-activate", "switch"])
        self.assertFalse(self.marker.exists())
        self.assertEqual((self.root / "state/last-successful-revision").read_text().strip(), new)

    def test_build_failure(self):
        self.candidate()
        self.assertNotEqual(self.update("build-fail").returncode, 0)
        self.assertEqual(self.calls(), ["build", "build"])
        self.assert_blocked("build-failed", self.old)

    def test_dry_failure(self):
        self.candidate()
        self.assertNotEqual(self.update("dry-fail").returncode, 0)
        self.assertEqual(self.calls(), ["build", "dry-activate"])
        self.assert_blocked("dry-activate-failed", self.old)

    def test_switch_failure_never_rolls_back(self):
        new = self.candidate()
        self.assertNotEqual(self.update("switch-fail").returncode, 0)
        self.assertEqual(self.calls(), ["build", "dry-activate", "switch"])
        self.assertEqual((self.root / "current").resolve(), self.root / "new")
        self.assert_blocked("activation-failed", new)

    def test_health_failure_never_rolls_back(self):
        new = self.candidate()
        self.assertNotEqual(self.update("health-fail").returncode, 0)
        self.assertEqual(self.calls(), ["build", "dry-activate", "switch"])
        self.assert_blocked("health-check-failed", new)

    def test_interrupted_activation(self):
        self.candidate()
        self.marker.write_text("phase=activating\n")
        self.assert_blocked("activating", self.old)

    def test_wrong_running_generation(self):
        self.candidate()
        (self.root / "current").unlink()
        (self.root / "current").symlink_to(self.root / "new")
        self.assertNotEqual(self.update().returncode, 0)
        self.assertEqual(self.calls(), [])
        self.assert_blocked("checkout-system-mismatch", self.old)


if __name__ == "__main__":
    unittest.main()
