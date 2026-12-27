"""Package a Windows Hub and the resolved production dependencies of its DSH plugin."""
import json
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path


def pack(exe: Path, version: str, output: Path):
    if not re.fullmatch(r'0\.1\.\d+', version):
        raise ValueError("Unexpected release version")
    output.parent.mkdir(parents=True, exist_ok=True)
    base = Path("packages/dsh-bridge-plugin")
    seen = {}
    with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED, compresslevel=7) as z:
        z.write(exe, "dist/agent-bridge-hub.exe")
        z.write(exe.with_name("roam-codex-link.exe"), "dist/roam-codex-link.exe")
        z.writestr("release.json", json.dumps({"version": version, "protocolVersion": 2}))
        for file in ["LICENSE", "THIRD_PARTY_NOTICES.md", "start-hub-silent.vbs",
                     "一键安装并打开配对码.bat", "scripts/voice_asr_worker.py",
                     "install-agent-bridge.ps1", "uninstall-agent-bridge.ps1",
                     "scripts/update-windows.ps1", "scripts/start-codex-linked.ps1", "Codex 联动启动.bat"]:
            data = Path(file).read_bytes()
            if file.endswith(".ps1"):
                data = data.decode("utf-8-sig").encode("utf-8-sig")
            if file.endswith((".bat", ".vbs")):
                data = data.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
            z.writestr(file, data)

        def add(folder, dest):
            folder = folder.resolve()
            meta = json.loads((folder / "package.json").read_text("utf-8"))
            name = meta["name"]
            if name in seen:
                if seen[name] != meta["version"]:
                    raise ValueError(f"Conflicting runtime versions of {name}")
                return
            seen[name] = meta["version"]
            for f in folder.rglob("*"):
                rel = f.relative_to(folder)
                if "node_modules" in rel.parts or not f.is_file() or f.is_symlink():
                    continue
                if name.startswith("@agent-bridge/"):
                    if rel.as_posix() != "package.json" and not (
                        rel.parts[0] == "dist" and rel.suffix == ".js" and "__tests__" not in rel.parts
                    ):
                        continue
                elif f.name.startswith(".") or f.suffix in {".pem", ".key", ".env"}:
                    continue
                z.write(f, (dest / rel).as_posix())
            for dep in meta.get("dependencies", {}):
                source = next(d / "node_modules" / dep for d in [folder, *folder.parents]
                              if (d / "node_modules" / dep / "package.json").is_file())
                add(source, base / "node_modules" / dep)

        add(base, base)
    with tempfile.TemporaryDirectory() as tmp, zipfile.ZipFile(output) as z:
        if z.testzip() is not None:
            raise ValueError("Damaged ZIP")
        z.extractall(tmp)
        subprocess.run(["node", "--input-type=module", "-e",
                        "import {name} from './packages/dsh-bridge-plugin/dist/index.js';"
                        "if(name!=='agent-bridge-dsh')process.exit(1)"], cwd=tmp, check=True)
        print(f"Checked plugin and {len(z.namelist())} files, {len(seen)} packages")


if __name__ == "__main__":
    pack(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
