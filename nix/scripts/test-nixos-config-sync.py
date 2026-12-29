"""Isolated subprocess tests: no system changes, network or real Git/Nix."""
import importlib.util
import os
from unittest.mock import patch
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("nixos-config-sync.sh")
spec = importlib.util.spec_from_file_location("alert", SCRIPT.with_name("nixos-config-alert.py"))
alert = importlib.util.module_from_spec(spec)
spec.loader.exec_module(alert)

MOCK = r"""#!/usr/bin/env python3
import os, sys
from pathlib import Path
n = Path(sys.argv[0]).name
a = sys.argv[1:]
p = Path(os.environ["fixture"])
rev = p / "revision"
mode = os.environ["mode"]
old = p / "old"
new = p / "new"
with (p / "calls").open("a") as f:
    f.write(n + " " + " ".join(a) + "\n")
def link(path, dest):
    path = Path(path)
    path.unlink(missing_ok=True)
    path.symlink_to(dest)
if n == "git":
    a = a[4:]
    if a[0] == "rev-parse":
        if a[1] == "--is-inside-work-tree": print("true")
        elif a[1] == "HEAD": print(rev.read_text())
        else: print("new")
    elif a[0] == "symbolic-ref": print("master")
    elif a[0] == "status": pass
    elif a[0] == "remote": print("https://github.com/zinkins/nixos-configuration")
    elif a[0] == "merge": rev.write_text(a[-1])
    elif a[0] == "reset": rev.write_text(a[-1])
    elif a[0] in ("fetch", "merge-base"): pass
    else: sys.exit(99)
elif n == "nix":
    if a[0] == "eval":
        if a[-1].endswith(".nixos.release"):
            print("27.05" if mode == "release" else "26.11", end="")
        else:
            print(old if rev.read_text() == "old" else new, end="")
    elif a[0] == "build":
        counter = p / "builds"
        count = int(counter.read_text()) + 1 if counter.exists() else 1
        counter.write_text(str(count))
        if mode == "build-fail" or (mode == "retry" and count == 1): sys.exit(1)
        link(a[a.index("--out-link") + 1], new)
    else: sys.exit(99)
elif n == "nixos-rebuild":
    if a[0] == "dry-activate":
        sys.exit(mode == "dry-fail")
    elif a[0] == "switch":
        if not (p / "runtime/hold-optional").exists(): sys.exit(98)
        if mode == "switch-fail": sys.exit(4)
        link(os.environ["current_system"], new)
        link(os.environ["system_profile"], new)
    else: sys.exit(99)
elif n == "systemctl":
    optional = {"immich-family-archive.service", "restic-backups-immich-mailru.service",
                "media-vpn-proxy.service", "podman-byparr.service", "homepage-redsocks.service",
                "prowlarr-configure.service"}
    if a[0] == "show":
        print("activating" if mode == "backup-active" and a[-1] == "restic-backups-immich-mailru.service" else "inactive")
    elif a[0] == "stop":
        if not (p / "runtime/hold-optional").exists(): sys.exit(98)
    elif a[0] == "start":
        if (p / "runtime/hold-optional").exists(): sys.exit(98)
    elif a[0] == "is-active":
        if set(a) & optional:
            print("failed")
            sys.exit(3)
        if mode == "health-fail" and "redis-immich.service" in a: sys.exit(3)
elif n == "dig": print("192.0.2.1")
elif n == "curl": print('{"res":"pong"}')
elif n in ("mountpoint", "sleep"): pass
else: sys.exit(99)
"""

class UpdateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.p = Path(self.temp.name)
        for directory in ("bin", "state", "runtime", "repo", "old/sw/bin", "new/bin"):
            (self.p / directory).mkdir(parents=True)
        for name in ("git", "nix", "nixos-rebuild", "systemctl", "dig", "curl", "mountpoint", "sleep"):
            path = self.p / "bin" / name
            path.write_text(MOCK)
            path.chmod(0o755)
        for path, content in (
            (self.p / "old/sw/bin/nixos-version", "#!/bin/sh\necho '26.11.20261202.example (Test)'\n"),
            (self.p / "new/bin/switch-to-configuration", "#!/bin/sh\nexit 0\n"),
        ):
            path.write_text(content)
            path.chmod(0o755)
        (self.p / "revision").write_text("old")
        for name in ("current", "profile"):
            (self.p / name).symlink_to(self.p / "old")
        self.env = dict(os.environ, PATH=str(self.p / "bin") + ":" + os.environ["PATH"],
                        fixture=str(self.p), repo=str(self.p / "repo"), branch="master",
                        flake_host="nixos", state_dir=str(self.p / "state"),
                        runtime_dir=str(self.p / "runtime"),
                        nixos_rebuild=str(self.p / "bin/nixos-rebuild"),
                        current_system=str(self.p / "current"),
                        system_profile=str(self.p / "profile"),
                        previous_root=str(self.p / "previous"),
                        build_retry_delay="0", health_attempts="2", health_delay="0")

    def run_update(self, mode="ok"):
        return subprocess.run(["bash", str(SCRIPT)], env=dict(self.env, mode=mode),
                              capture_output=True, text=True, timeout=30)

    def state(self, name):
        return self.p / "state" / name

    def calls(self):
        return (self.p / "calls").read_text()

    def test_success_with_cloud_down(self):
        r = self.run_update()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.state("blocked").exists())
        self.assertEqual(self.state("last-successful-revision").read_text().strip(), "new")
        self.assertEqual((self.p / "previous").resolve(), self.p / "old")
        self.assertIn("Optional immich-family-archive.service: failed", r.stdout)

    def test_media_proxy_failure_is_optional(self):
        r = self.run_update()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("Optional media-vpn-proxy.service: failed", r.stdout)
        self.assertIn("Optional podman-byparr.service: failed", r.stdout)
        self.assertIn("Optional prowlarr-configure.service: failed", r.stdout)
        calls = [line.split() for line in self.calls().splitlines()]
        switch = next(i for i, args in enumerate(calls)
                      if args[:2] == ["nixos-rebuild", "switch"])
        for unit in ("media-vpn-proxy.service", "podman-byparr.service",
                     "prowlarr-configure.service"):
            with self.subTest(unit=unit):
                stops = [i for i, args in enumerate(calls)
                         if args[:2] == ["systemctl", "stop"] and unit in args[2:]]
                starts = [i for i, args in enumerate(calls)
                          if args[:3] == ["systemctl", "start", "--no-block"] and unit in args[3:]]
                self.assertEqual(len(stops), 1, f"Expected one stop for {unit}")
                self.assertEqual(len(starts), 1, f"Expected one asynchronous start for {unit}")
                self.assertLess(stops[0], switch)
                self.assertLess(switch, starts[0])
                self.assertFalse(any(args[:3] == ["systemctl", "is-active", "--quiet"]
                                     and unit in args[3:] for args in calls),
                                 f"Optional service {unit} gates deployment")
        self.assertFalse((self.p / "runtime/hold-optional").exists())

    def test_running_backup_defers_without_interrupting_it(self):
        r = self.run_update("backup-active")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.p / "revision").read_text(), "old")
        self.assertNotIn("systemctl stop ", self.calls())
        self.assertNotIn("nixos-rebuild switch ", self.calls())
        self.assertFalse(self.state("blocked").exists())
        self.assertFalse(self.state("failed-revision").exists())
        self.assertFalse((self.p / "runtime/hold-optional").exists())

    def test_retry_once(self):
        r = self.run_update("retry")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.p / "builds").read_text(), "2")

    def test_preflight_failures_restore_git_and_suppress_same_candidate(self):
        for mode in ("build-fail", "dry-fail", "release"):
            with self.subTest(mode=mode):
                r = self.run_update(mode)
                self.assertNotEqual(r.returncode, 0)
                self.assertFalse(self.state("blocked").exists(), r.stderr)
                self.assertEqual((self.p / "revision").read_text(), "old")
                self.assertEqual(self.state("failed-revision").read_text().strip(), "new")
                self.assertNotIn("nixos-rebuild switch ", self.calls())
                stage = {"build-fail": "build", "dry-fail": "dry-activate", "release": "release"}[mode]
                self.assertIn(alert.PHASES[stage], alert.incident(self.p / "state", "failed"))
                before = self.calls().count("nix build ")
                self.assertEqual(self.run_update().returncode, 0)
                self.assertEqual(self.calls().count("nix build "), before)
                self.state("failed-revision").unlink()
                (self.p / "builds").unlink(missing_ok=True)

    def test_switch_failure_latches_without_rollback(self):
        r = self.run_update("switch-fail")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("phase=activation-failed", self.state("blocked").read_text())
        self.assertEqual((self.p / "revision").read_text(), "new")
        self.assertNotIn(" reset ", self.calls())
        before = self.calls()
        self.assertNotEqual(self.run_update().returncode, 0)
        self.assertEqual(self.calls(), before)

    def test_health_failure_latches_without_rollback(self):
        self.assertNotEqual(self.run_update("health-fail").returncode, 0)
        self.assertIn("phase=health-failed", self.state("blocked").read_text())
        self.assertEqual((self.p / "revision").read_text(), "new")
        self.assertNotIn(" reset ", self.calls())
        self.assertFalse(self.state("last-successful-revision").exists())

    def test_alert_retry_deduplication_and_recovery(self):
        state = self.p / "state"
        queue = self.p / "queue.json"
        self.state("blocked").write_text("phase=health-failed\ncandidate_revision=" + "a"*40 + "\nprivate=hidden")
        self.assertIsNone(alert.incident(state, "activating"))
        message = alert.incident(state, "failed")
        self.assertIn(alert.PHASES["health-failed"], message)
        self.assertIn("a"*12, message)
        self.assertNotIn("hidden", message)
        with patch.object(alert, "send", side_effect=[OSError(), None, None]) as send:
            # Recording never needs the network, even if the namespace is absent.
            alert.record(message, queue)
            alert.record(message, queue)
            send.assert_not_called()
            with self.assertRaises(OSError):
                alert.deliver(queue)
            self.assertEqual(alert.load_queue(queue)["pending"], [message])
            self.state("blocked").unlink()
            # Recovery while VPN is still down must not lose the event.
            alert.record(alert.incident(state, "inactive"), queue)
            self.assertEqual(alert.load_queue(queue)["pending"], [message])
            alert.deliver(queue)
            alert.deliver(queue)
            self.assertEqual(send.call_count, 2)
            self.assertEqual(alert.load_queue(queue)["pending"], [])
            # Another occurrence after recovery is a new incident.
            alert.record(message, queue)
            alert.deliver(queue)
            alert.record(message, queue)
            alert.deliver(queue)
            self.assertEqual(send.call_count, 3)
        self.state("blocked").write_text("phase=manual-release-maintenance")
        self.assertFalse(alert.incident(state, "inactive"))

    def test_alert_batches_distinct_pending_incidents(self):
        queue = self.p / "queue.json"
        with patch.object(alert, "send") as send:
            for message in ("first", "", "first", "second", None):
                alert.record(message, queue)
            self.assertEqual(alert.load_queue(queue)["pending"], ["first", "second"])
            alert.deliver(queue)
            send.assert_called_once_with("first\n\nsecond")
            alert.record("second", queue)
            alert.deliver(queue)
            self.assertEqual(send.call_count, 1)
            self.assertEqual(alert.load_queue(queue)["pending"], [])

    def test_alert_records_during_delivery_without_losing_new_incident(self):
        queue = self.p / "queue.json"
        alert.record("first", queue)
        with patch.object(alert, "send", side_effect=lambda _: alert.record("second", queue)):
            alert.deliver(queue)
        self.assertEqual(alert.load_queue(queue)["pending"], ["second"])
        self.assertEqual(alert.load_queue(queue)["current"], "second")

    def test_email_fallback_deduplicates_but_keeps_telegram_pending(self):
        queue = self.p / "queue.json"
        alert.record("first", queue)
        with patch.object(alert, "send", side_effect=OSError()), \
                patch.object(alert, "send_email") as send_email:
            with self.assertRaises(OSError):
                alert.deliver(queue)
            alert.deliver_email(queue)
            alert.deliver_email(queue)
            self.assertEqual(send_email.call_count, 1)
            self.assertIn("first", send_email.call_args.args[0])
            self.assertEqual(alert.load_queue(queue)["pending"], ["first"])
            self.assertEqual(alert.load_queue(queue)["emailed"], ["first"])
            alert.record("", queue)
            alert.record("second", queue)
            alert.deliver_email(queue)
            self.assertEqual(send_email.call_count, 2)
            self.assertIn("second", send_email.call_args.args[0])
            self.assertNotIn("first", send_email.call_args.args[0])
        with patch.object(alert, "send") as send:
            alert.deliver(queue)
            send.assert_called_once_with("first\n\nsecond")
        self.assertEqual(alert.load_queue(queue)["pending"], [])
        self.assertEqual(alert.load_queue(queue)["emailed"], [])
        with patch.object(alert, "send_email") as send_email:
            alert.deliver_email(queue)
            send_email.assert_not_called()

    def test_email_retries_after_failure_and_handles_missing_telegram_namespace(self):
        queue = self.p / "queue.json"
        # No Telegram attempt is necessary to record or deliver email.
        alert.record("offline", queue)
        alert.record("", queue)
        with patch.object(alert, "send_email", side_effect=[OSError(), None]) as send_email:
            with self.assertRaises(OSError):
                alert.deliver_email(queue)
            self.assertEqual(alert.load_queue(queue)["emailed"], [])
            alert.deliver_email(queue)
            alert.deliver_email(queue)
            self.assertEqual(send_email.call_count, 2)
            self.assertEqual(alert.load_queue(queue)["pending"], ["offline"])

    def test_email_no_copy_when_telegram_already_delivered(self):
        queue = self.p / "queue.json"
        alert.record("healthy path", queue)
        with patch.object(alert, "send"), patch.object(alert, "send_email") as send_email:
            alert.deliver(queue)
            alert.deliver_email(queue)
            send_email.assert_not_called()

    def test_email_tls_and_smtp_acknowledgment(self):
        import json
        config = {"host": "smtp.example.net", "port": 465, "security": "ssl",
                  "username": "test@example.net", "password": "dummy",
                  "from": "test@example.net", "to": "recipient@example.net"}
        (self.p / "email").write_text(json.dumps(config))
        with patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(self.p)), \
                patch.object(alert.smtplib, "SMTP_SSL") as smtp, \
                patch.object(alert.smtplib, "SMTP") as plain:
            connection = smtp.return_value
            connection.send_message.side_effect = [{"recipient@example.net": (550, b"refused")}, {}]
            with self.assertRaises(ValueError):
                alert.send_email("test")
            alert.send_email("test")
            plain.assert_not_called()
            connection.login.assert_called_with("test@example.net", "dummy")
            message = connection.send_message.call_args.args[0]
            self.assertEqual(message["To"], "recipient@example.net")
            self.assertEqual(connection.close.call_count, 2)
            config.update(port=587, security="starttls")
            (self.p / "email").write_text(json.dumps(config))
            plain.return_value.send_message.return_value = {}
            alert.send_email("test")
            calls = [call[0] for call in plain.return_value.mock_calls]
            self.assertEqual(calls, ["ehlo", "starttls", "ehlo", "login", "send_message", "close"])

    def test_alert_refuses_host_network_before_dns(self):
        with patch.object(alert.os.path, "samefile", return_value=False) as same, \
                patch.object(alert.http.client, "HTTPSConnection") as https:
            with self.assertRaises(RuntimeError):
                alert.send("test")
            same.assert_called_once_with("/proc/self/ns/net", "/run/netns/ai-vpn")
            https.assert_not_called()

    @patch("os.path.samefile", return_value=True)
    def test_telegram_delivery_requires_api_confirmation(self, _samefile):
        (self.p / "telegram").write_text("123:dummy\n-123\n")
        with patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(self.p)), \
                patch.object(alert.http.client, "HTTPSConnection") as https:
            response = https.return_value.getresponse.return_value
            response.status = 200
            response.read.side_effect = [b'{"ok":false}', b'{"ok":true}']
            with self.assertRaises(ValueError):
                alert.send("test")
            alert.send("test")
            https.assert_called_with("api.telegram.org", timeout=15)
            self.assertEqual(https.return_value.close.call_count, 2)

    def test_interrupted_activation_blocks_even_before_fetch(self):
        self.state("blocked").write_text("phase=activating\n")
        self.assertNotEqual(self.run_update().returncode, 0)
        self.assertFalse((self.p / "calls").exists())

    def test_release_change_never_builds_or_switches(self):
        r = self.run_update("release")
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("nix build ", self.calls())
        self.assertNotIn("nixos-rebuild switch ", self.calls())
        self.assertIn("requires manual boot-based maintenance", r.stderr)

    def test_mismatched_running_profile_refuses(self):
        (self.p / "profile").unlink()
        (self.p / "profile").symlink_to(self.p / "new")
        self.assertNotEqual(self.run_update().returncode, 0)
        self.assertNotIn(" merge --ff-only ", self.calls())

if __name__ == "__main__":
    unittest.main()
