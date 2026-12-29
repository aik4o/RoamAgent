"""Build a candidate checklist, collect device identities, and check a release."""

import argparse
import hashlib
import json
import os
import re
import subprocess
import urllib.request
import zipfile
from pathlib import Path

APK = "AgentBridge-android.apk"
ZIP = "AgentBridge-windows-hub.zip"
HUB = "dist/agent-bridge-hub.exe"
PACKAGE = "com.agentbridge.agent_bridge_android"
WORKFLOW = ".github/workflows/android-auto-release.yml"
AGENTS = {"codex", "dot", "deepseek-harness", "antigravity", "antigravity-cli",
          "claude-code", "opencode", "cursor", "pi"}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def checks_for(paths):
    checks = {"conversation": 1, "voice_switch": 10, "voice_repeat": 10}
    for path in paths:
        if path == WORKFLOW or ("/" not in path and path.endswith((".ps1", ".vbs", ".bat"))):
            checks["upgrade"] = 1
        if path.endswith(".md") or "/test/" in path or "/tests/" in path:
            continue
        if not path.startswith(("apps/android/", "crates/", "packages/", "scripts/")):
            continue
        name = path.lower()
        if name.endswith(("/direct_rpc.dart", "/rtcrpc.kt", "/server/rtc.rs", "/webrtc-rules.pro")):
            checks.update(rtc_rpc=1, rtc_fallback=1, reconnect=1, reconnect_usb=1)
        shared = any(x in name for x in (
            "workspace_home_screen", "bridge_controller", "bridge_client", "bridge-protocol",
            "adapter_bus", "server.rs", "connections.rs", "network.rs", "e2ee", "mainactivity",
            "bridge_models", "app_settings", "agent_connection", "androidmanifest",
            "settings_screen", "chat_screen", "side_chats.dart", "sessions_screen",
        ))
        network = any(x in name for x in ("network", "tunnel", "rendezvous", "connect", "pairing", "auth.rs"))
        if shared or network:
            checks.update(multi_agent=1, reconnect=1, reconnect_usb=1)
        if shared or "codex" in name or "session_options" in name or "model_groups" in name:
            checks.update(codex_queue=10, codex_settings_side=1)
        if shared or network or any(x in name for x in ("voice", "asr", "conversation_controls")):
            checks.update(voice_errors=1)
        if shared or network or "alert" in name or "main.dart" in name:
            checks.update(notifications=1)
        for label, keywords in {
            "projects": ("project", "workspace", "history"),
            "attachments": ("files", "chat_file", "chatdocuments", "attachment"),
            "interactions": ("question", "approval", "dsh-bridge-plugin"),
            "upgrade": ("updat", "install", "package_windows"),
        }.items():
            if (shared and label != "upgrade") or any(k in name for k in keywords):
                checks[label] = 1
        for key, targets in {
            "codex_adapter": ["codex"], "antigravity_adapter": ["antigravity"],
            "codex_adapter/dot": ["dot"],
            "dsh-bridge-plugin": ["deepseek-harness"],
            "agy.rs": ["antigravity-cli", "opencode", "cursor"],
            "local_cli": ["claude-code", "pi"],
            "/cli.rs": ["claude-code", "pi", "opencode", "cursor", "antigravity-cli"],
        }.items():
            if key in name:
                checks.update({"agent/" + agent: 1 for agent in targets})
    return checks


def sha(stream):
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
    return digest.hexdigest()


def hashes(folder):
    values = {}
    for name in (APK, ZIP):
        with (folder / name).open("rb") as stream:
            values[name] = sha(stream)
    with zipfile.ZipFile(folder / ZIP) as archive, archive.open(HUB) as stream:
        values[HUB] = sha(stream)
    return values


def candidate(folder, commit, version, run, paths):
    return {
        "commit": commit, "version": version, "run": run, "sha256": hashes(folder),
        "required": checks_for(paths),
    }


def template(identity):
    return {
        "candidate": identity,
        "checks": {name: {
            "agent": name.removeprefix("agent/") if name.startswith("agent/") else "",
            "agent_version": "", "mode": "", "network": "", "runs": 0,
            "passed": 0, "slowest_ms": 0, "observation": "",
        } for name in identity["required"]},
    }


def check_results(report, identity):
    require(report["candidate"] == identity, "Candidate commit, run, version, files or scope changed")
    results = report["checks"]
    require(results.keys() == identity["required"].keys(), "Incorrect checklist")
    schema = template(identity)["checks"]
    for name, minimum in identity["required"].items():
        row = results[name]
        require(row.keys() == schema[name].keys(), f"{name}: incorrect fields")
        for field in ("runs", "passed", "slowest_ms"):
            require(type(row[field]) is int and row[field] > 0, f"{name}: invalid {field}")
        require(row["runs"] == row["passed"] >= minimum, f"{name}: failed or insufficient runs")
        require(row["agent"] in AGENTS, f"{name}: missing Agent")
        if name.startswith("agent/"):
            require(name == "agent/" + row["agent"], f"{name}: wrong Agent")
        if name.startswith("codex_"):
            require(row["agent"] == "codex" and row["mode"] == "desktop", f"{name}: use desktop")
        if name == "multi_agent":
            require(row["agent"] != results["conversation"]["agent"], "Test a second Agent")
        modes = {"codex": ("desktop", "cli"), "deepseek-harness": ("desktop", "cli"),
                 "antigravity": ("desktop",), "dot": ("desktop",)}
        require(row["mode"] in modes.get(row["agent"], ("cli",)), f"{name}: invalid mode")
        require(row["network"] in ("lan", "public", "vpn", "usb", "tailscale"), f"{name}: invalid network")
        if name == "reconnect_usb":
            require(row["network"] == "usb", "Record USB separately")
        if name == "reconnect":
            require(row["network"] in ("lan", "public"), "Check a direct connection")
        if name in ("rtc_rpc", "rtc_fallback"):
            require(row["network"] in ("public", "vpn"), "Check the paired public endpoint")
        require(re.fullmatch(r"[a-zA-Z0-9._+-]*\d[a-zA-Z0-9._+-]*", row["agent_version"]),
                f"{name}: missing Agent version")
        require(isinstance(row["observation"], str) and 6 <= len(row["observation"].strip()) <= 200,
                f"{name}: record the observed result without private data")


def check_device(device, identity):
    require(device.keys() == {"apk", "hub", "hub_version", "android_sdk", "emulator"},
            "Unexpected device data")
    require(device["apk"] == identity["sha256"][APK] and device["hub"] == identity["sha256"][HUB]
            and device["hub_version"] == identity["version"], "Installed builds do not match")
    require(device["emulator"] is False and type(device["android_sdk"]) is int
            and device["android_sdk"] > 0, "Physical Android device required")


def verify(report, identity, source):
    require(source["id"] == identity["run"] and source["head_sha"] == identity["commit"]
            and source["head_branch"] == "main" and source["path"] == WORKFLOW
            and source["event"] in ("push", "schedule", "workflow_dispatch")
            and source["conclusion"] == "success", "Unexpected candidate workflow run")
    require(report.keys() == {"candidate", "checks", "device"}, "Incorrect report fields")
    check_results(report, identity)
    check_device(report["device"], identity)


def installed():
    def adb(*args):
        return subprocess.check_output(["adb", "shell", *args], encoding="utf-8", timeout=30).strip()

    device = subprocess.check_output(["adb", "get-serialno"], timeout=10).strip()
    require(device and device != b"unknown" and not device.startswith(b"emulator-"), "Select a physical phone")
    require(adb("getprop", "ro.kernel.qemu") != "1" and adb("getprop", "ro.boot.qemu") != "1",
            "Emulators cannot sign off a release")
    sdk = int(adb("getprop", "ro.build.version.sdk"))
    path = adb("pm", "path", PACKAGE).removeprefix("package:")
    require(re.fullmatch(r"/[A-Za-z0-9_.=~+/-]+/base\.apk", path), "Expected one installed APK")
    apk = adb("sha256sum", path).split()[0]
    local = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with local.open("http://127.0.0.1:19527/api/v1/local/update-status", timeout=5) as response:
        status = json.load(response)
    pid = int(status["pid"])
    command = (f"$p=Get-Process -Id {pid} -ErrorAction Stop; "
               "if ($p.ProcessName -ne 'agent-bridge-hub') {exit 1}; "
               "(Get-FileHash -LiteralPath $p.Path -Algorithm SHA256).Hash")
    hub = subprocess.check_output(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command],
                                  encoding="ascii", timeout=20).strip().lower()
    return {"android_sdk": sdk, "emulator": False, "apk": apk, "hub": hub, "hub_version": status["version"]}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["prepare", "collect", "verify"])
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    folder = args.folder
    checklist = folder / "acceptance.json"
    if args.action == "collect":
        report = json.loads(checklist.read_text("utf-8-sig"))
        require(report.keys() == {"candidate", "checks"}, "Incorrect checklist fields")
        identity = report["candidate"]
        require(identity["sha256"] == hashes(folder), "Candidate files changed")
        check_results(report, identity)
        report["device"] = installed()
        check_device(report["device"], identity)
        output = folder / "evidence.json"
        output.write_text(json.dumps(report, ensure_ascii=False), encoding="utf-8")
        print(f"Checked installed APK and Hub for run {identity['run']}. Evidence: {output}")
        return

    env = os.environ
    if args.action == "verify":
        require(env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
                and env.get("GITHUB_REF") == "refs/heads/main",
                "Release verification requires a manual main dispatch")
    paths = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "-z",
                                     env["PREVIOUS"], env["GITHUB_SHA"], "--"]).decode().split("\0")
    run = int(env["GITHUB_RUN_ID"] if args.action == "prepare" else env["CANDIDATE_RUN"])
    identity = candidate(folder, env["GITHUB_SHA"], env["VERSION"], run, paths)
    if args.action == "prepare":
        checklist.write_text(json.dumps(template(identity), indent=2), encoding="utf-8")
    else:
        source = json.loads(Path("source-run.json").read_text("utf-8"))
        verify(json.loads(env["ACCEPTANCE"]), identity, source)
        print(f"Verified {len(identity['required'])} checks for run {run}")


if __name__ == "__main__":
    main()
