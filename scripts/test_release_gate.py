"""Offline fixtures only. No device, running Agent, signing key or GitHub access."""

import copy
import io
import json
import os
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import release_gate as gate


class ReleaseGateTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        (self.folder / gate.APK).write_bytes(b"test apk")
        with zipfile.ZipFile(self.folder / gate.ZIP, "w") as archive:
            archive.writestr(gate.HUB, b"test hub")
        self.paths = ["apps/android/lib/services/bridge_controller.dart",
                      "crates/bridge-hub/src/codex_adapter/queue.rs"]
        self.sha = "a" * 40
        self.identity = gate.candidate(self.folder, self.sha, "0.1.124", 42, self.paths)
        self.source = dict(id=42, head_sha=self.sha, head_branch="main", path=gate.WORKFLOW,
                           event="push", conclusion="success")
        self.report = gate.template(copy.deepcopy(self.identity))
        self.device = dict(apk=self.identity["sha256"][gate.APK], hub=self.identity["sha256"][gate.HUB],
                           android_sdk=33, emulator=False, hub_version="0.1.124")
        self.report["device"] = self.device
        for name, row in self.report["checks"].items():
            row.update(agent="antigravity" if name == "multi_agent" else "codex",
                       agent_version="1.2.3", mode="desktop", observation="test fixture",
                       network="usb" if name == "reconnect_usb" else "lan",
                       runs=10, passed=10, slowest_ms=750)

    def test_core_and_affected_checks(self):
        core = dict(conversation=1, voice_switch=10, voice_repeat=10)
        self.assertEqual(gate.checks_for(["docs/info.md", "apps/android/test/codex_test.dart"]), core)
        self.assertIn("voice_errors", gate.checks_for(["scripts/voice_asr_worker.py"]))
        self.assertIn("rtc_rpc", gate.checks_for(["apps/android/android/app/webrtc-rules.pro"]))
        self.assertIn("agent/deepseek-harness", gate.checks_for(["packages/dsh-bridge-plugin/src/a.ts"]))
        self.assertIn("agent/pi", gate.checks_for(["crates/bridge-hub/src/local_cli/history.rs"]))
        self.assertIn("upgrade", gate.checks_for(["install-agent-bridge.ps1"]))
        self.assertEqual(self.identity["required"]["codex_queue"], 10)
        gate.verify(self.report, self.identity, self.source)

    def test_personal_dot_requires_its_own_desktop_check(self):
        checks = gate.checks_for(["crates/bridge-hub/src/codex_adapter/dot.rs"])
        self.assertIn("agent/dot", checks)
        self.identity["required"]["agent/dot"] = 1
        self.report["candidate"] = copy.deepcopy(self.identity)
        row = dict(self.report["checks"]["conversation"], agent="dot", mode="desktop")
        self.report["checks"]["agent/dot"] = row
        gate.check_results(self.report, self.identity)
        row["mode"] = "cli"
        with self.assertRaises(ValueError):
            gate.check_results(self.report, self.identity)

    def test_wrong_source(self):
        for key, value in dict(id=43, head_sha="b" * 40, head_branch="dev", path="other.yml",
                               event="pull_request", conclusion="failure").items():
            with self.subTest(key=key), self.assertRaises(ValueError):
                gate.verify(self.report, self.identity, {**self.source, key: value})

    def test_direct_rpc_checks_both_routes(self):
        for path in ("apps/android/lib/services/direct_rpc.dart",
                     "apps/android/android/app/src/main/kotlin/RtcRpc.kt",
                     "crates/bridge-hub/src/server/rtc.rs"):
            required = gate.checks_for([path])
            self.assertTrue({"rtc_rpc", "rtc_fallback", "reconnect", "reconnect_usb"} <= required.keys())

    def test_wrong_run_build_scope_or_commit(self):
        for key, value in dict(run=40, version="0.1.123", required={}, commit="old").items():
            with self.subTest(key=key), self.assertRaises(ValueError):
                gate.verify(self.report, {**self.identity, key: value}, self.source)

    def test_replaced_artifacts(self):
        for filename in (gate.APK, gate.ZIP):
            path = self.folder / filename
            original = path.read_bytes()
            path.write_bytes(original + b"other")
            identity = gate.candidate(self.folder, self.sha, "0.1.124", 42, self.paths)
            with self.subTest(filename=filename), self.assertRaises(ValueError):
                gate.verify(self.report, identity, self.source)
            path.write_bytes(original)

    def test_wrong_device_or_unexpected_data(self):
        for key, value in dict(apk="wrong", hub="wrong", hub_version="0.1.123",
                               android_sdk=0, emulator=True, serial="private").items():
            with self.subTest(key=key), self.assertRaises(ValueError):
                gate.check_device({**self.device, key: value}, self.identity)

    def test_incomplete_failed_or_inapplicable(self):
        changes = [("voice_switch", dict(runs=9, passed=9)),
                   ("voice_repeat", dict(runs=11, passed=10)),
                   ("conversation", dict(runs=True, passed=True)),
                   ("codex_queue", dict(mode="cli")),
                   ("codex_settings_side", dict(agent="antigravity")),
                   ("multi_agent", dict(agent="codex")),
                   ("reconnect", dict(network="usb")),
                   ("reconnect_usb", dict(network="vpn")),
                   ("agent/codex", dict(agent="antigravity")),
                   ("conversation", dict(observation="")),
                   ("voice_switch", dict(slowest_ms=0))]
        for name, change in changes:
            report = copy.deepcopy(self.report)
            report["checks"][name].update(change)
            with self.subTest(name=name, change=change), self.assertRaises(ValueError):
                gate.verify(report, self.identity, self.source)
        del self.report["checks"]["voice_switch"]
        with self.assertRaises(ValueError):
            gate.verify(self.report, self.identity, self.source)

    def test_collect_reads_only_build_identities(self):
        status = io.BytesIO(b'{"pid":123,"version":"0.1.124","idle":true}')
        calls = [b"phone", "0", "", "33", "package:/data/app/~~a-b==/test/base.apk",
                 self.device["apk"] + "  base.apk", self.device["hub"].upper()]
        with patch.object(gate.subprocess, "check_output", side_effect=calls), \
                patch.object(gate.urllib.request, "build_opener") as opener:
            opener.return_value.open.return_value = status
            self.assertEqual(gate.installed(), self.device)
        for answers in ([b"emulator-5554"], [b"phone", "1"], [b"phone", "0", "1"]):
            with patch.object(gate.subprocess, "check_output", side_effect=answers), self.assertRaises(ValueError):
                gate.installed()

    def test_prepare_collect_verify(self):
        def run(action):
            with patch("sys.argv", ["release_gate.py", action, str(self.folder)]):
                gate.main()

        env = dict(PREVIOUS="v0.1.123", VERSION="0.1.124", GITHUB_SHA=self.sha,
                   GITHUB_RUN_ID="42", CANDIDATE_RUN="42")
        with patch.dict(os.environ, env), \
                patch.object(gate.subprocess, "check_output", return_value="\0".join(self.paths).encode()), \
                patch.object(gate, "installed", return_value=self.device) as installed:
            run("prepare")
            checklist = self.folder / "acceptance.json"
            report = json.loads(checklist.read_text("utf-8"))
            self.assertEqual(report["candidate"], self.identity)
            with self.assertRaises(ValueError):
                run("collect")
            installed.assert_not_called()
            report["checks"] = self.report["checks"]
            checklist.write_text(json.dumps(report), encoding="utf-8")
            run("collect")
            os.environ["ACCEPTANCE"] = (self.folder / "evidence.json").read_text("utf-8")
            with patch.object(Path, "read_text", return_value=json.dumps(self.source)):
                os.environ["GITHUB_REF"] = "refs/heads/main"
                for event in ("push", "schedule", "pull_request"):
                    os.environ["GITHUB_EVENT_NAME"] = event
                    with self.subTest(event=event), self.assertRaisesRegex(ValueError, "manual main"):
                        run("verify")
                os.environ["GITHUB_EVENT_NAME"] = "workflow_dispatch"
                with patch.dict(os.environ, GITHUB_REF="refs/heads/dev"), self.assertRaises(ValueError):
                    run("verify")
                run("verify")


if __name__ == "__main__":
    unittest.main()
