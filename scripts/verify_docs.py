#!/usr/bin/env python3
"""RoamAgent 文档与 AI 治理门禁脚本（参考 DeepSeek Harness doc-sync 体系）。

校验项：
1. 字数预算门禁（scripts/doc-budgets.manifest.json）及所有 AGENTS.md 必须纳入预算；
2. Markdown 相对路径链接有效性，禁止带易失效行号锚点（#L123）；
3. Agent Notes 目录双轴、文件命名、头部 Status 与正文骨架强校验；
4. Postmortem 事故复盘必备结构校验。
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUDGET_MANIFEST = ROOT / "scripts" / "doc-budgets.manifest.json"
NOTES_ROOT = ROOT / ".agents" / "notes"
POSTMORTEM_ROOT = ROOT / "docs" / "postmortem"

VALID_LIFECYCLES = {"proposed", "implemented", "rejected", "archived"}
VALID_CLASSES = {"architecture", "feature", "bug-fix", "simplification", "process", "testing"}
NOTE_FILENAME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}-[a-z0-9][a-z0-9-]*\.md$")
POSTMORTEM_FILENAME_RE = re.compile(r"^\d{4}-[a-z0-9][a-z0-9-]*\.md$")
MD_LINK_RE = re.compile(r"(?<!!)\[[^\]]+\]\(([^)\s]+)\)")
LINE_ANCHOR_RE = re.compile(r"#L\d+(?:-L?\d+)?$", re.IGNORECASE)
EXPLICIT_ANCHOR_RE = re.compile(r'<a\s+id="([^"]+)"\s*></a>')
FENCE_RE = re.compile(r"^```")


def strip_code_fences(text: str) -> str:
    out: list[str] = []
    in_fence = False
    for line in text.splitlines():
        if FENCE_RE.match(line.strip()):
            in_fence = not in_fence
            continue
        if not in_fence:
            out.append(line)
    return "\n".join(out)


def check_budgets(errors: list[str], warnings: list[str]) -> None:
    if not BUDGET_MANIFEST.exists():
        errors.append(f"缺少字数预算清单: {BUDGET_MANIFEST.relative_to(ROOT)}")
        return
    manifest: dict[str, dict[str, int]] = json.loads(BUDGET_MANIFEST.read_text(encoding="utf-8"))

    # 仓库中所有 AGENTS.md 都必须在预算清单中登记
    for agents_file in ROOT.rglob("AGENTS.md"):
        rel = agents_file.relative_to(ROOT).as_posix()
        if any(part in {"node_modules", "target", ".git", "build", ".dart_tool"} for part in agents_file.parts):
            continue
        if rel not in manifest:
            errors.append(f"未纳入字数预算的 AGENTS.md: {rel}（请登记到 scripts/doc-budgets.manifest.json）")

    for rel_path, spec in manifest.items():
        path = ROOT / rel_path
        if not path.exists():
            errors.append(f"预算清单中文件不存在: {rel_path}")
            continue
        target = int(spec.get("target", 0))
        ceiling = int(spec.get("ceiling", 0))
        if target <= 0 or ceiling < target:
            errors.append(f"预算数值非法: {rel_path} (target={target}, ceiling={ceiling})")
            continue
        chars = len(path.read_text(encoding="utf-8"))
        if chars > ceiling:
            errors.append(f"文档超出字数上限: {rel_path} ({chars} > ceiling {ceiling}，请迁移或压缩内容)")
        elif chars > target:
            warnings.append(f"文档超过目标字数: {rel_path} ({chars} > target {target}, ceiling {ceiling})")


def collect_managed_markdown_files() -> list[Path]:
    files: list[Path] = []
    for top in ("AGENTS.md", "CHANGELOG.md", "README.md"):
        p = ROOT / top
        if p.exists():
            files.append(p)
    docs_dir = ROOT / "docs"
    if docs_dir.exists():
        files.extend(sorted(docs_dir.rglob("*.md")))
    if NOTES_ROOT.exists():
        for md in sorted(NOTES_ROOT.rglob("*.md")):
            rel = md.relative_to(NOTES_ROOT)
            if rel.parts and rel.parts[0] == "archived":
                continue
            files.append(md)
    return files


def check_links(errors: list[str]) -> None:
    anchor_cache: dict[Path, set[str]] = {}

    def get_explicit_anchors(md_path: Path) -> set[str]:
        if md_path not in anchor_cache:
            content = md_path.read_text(encoding="utf-8")
            anchor_cache[md_path] = set(EXPLICIT_ANCHOR_RE.findall(content))
        return anchor_cache[md_path]

    for md in collect_managed_markdown_files():
        rel_src = md.relative_to(ROOT).as_posix()
        body = strip_code_fences(md.read_text(encoding="utf-8"))
        for match in MD_LINK_RE.finditer(body):
            raw_target = match.group(1).strip()
            if raw_target.startswith(("http://", "https://", "mailto:", "file://")):
                continue
            if LINE_ANCHOR_RE.search(raw_target):
                errors.append(f"禁止行号锚点链接: {rel_src} -> {raw_target}")
                continue
            if raw_target.startswith("#"):
                continue
            file_part, _, frag = raw_target.partition("#")
            resolved = (md.parent / file_part).resolve()
            if not resolved.exists():
                errors.append(f"相对链接断链: {rel_src} -> {raw_target}")
                continue
            if frag and resolved.is_file() and resolved.suffix.lower() == ".md":
                explicit = get_explicit_anchors(resolved)
                if explicit and frag not in explicit:
                    # 仅对使用显式 <a id="..."> 的词汇表等文件校验锚点名，避免误报中文自动标题锚点
                    if resolved.name == "glossary.md":
                        errors.append(f"术语表锚点不存在: {rel_src} -> {raw_target}")


def extract_h2_headings(text: str) -> list[str]:
    clean = strip_code_fences(text)
    return [line[3:].strip() for line in clean.splitlines() if line.startswith("## ")]


def check_agent_notes(errors: list[str]) -> None:
    if not NOTES_ROOT.exists():
        return
    for md in sorted(NOTES_ROOT.rglob("*.md")):
        rel = md.relative_to(NOTES_ROOT)
        if rel.as_posix() in {"README.md", "AGENTS.md"}:
            continue
        if len(rel.parts) != 3:
            errors.append(f"Agent Note 路径必须为 {{lifecycle}}/{{class}}/YYYY-MM-DD-topic.md: .agents/notes/{rel.as_posix()}")
            continue
        lifecycle, cls, filename = rel.parts
        rel_full = md.relative_to(ROOT).as_posix()
        if lifecycle not in VALID_LIFECYCLES:
            errors.append(f"非法生命周期目录 '{lifecycle}': {rel_full}")
            continue
        if cls not in VALID_CLASSES:
            errors.append(f"非法分类目录 '{cls}': {rel_full}（允许: {sorted(VALID_CLASSES)}）")
        if not NOTE_FILENAME_RE.match(filename):
            errors.append(f"Agent Note 文件名不符合 YYYY-MM-DD-kebab-case.md: {rel_full}")

        lines = md.read_text(encoding="utf-8").splitlines()
        if len(lines) < 4:
            errors.append(f"Agent Note 内容过短: {rel_full}")
            continue
        if not re.match(r"^# Agent Note: \S", lines[0]):
            errors.append(f"第 1 行必须以 '# Agent Note: ' 开头: {rel_full}")
        if lines[1].strip() != "":
            errors.append(f"第 2 行必须为空行: {rel_full}")
        status_line = lines[2].strip()

        if lifecycle == "proposed" and status_line != "Status: proposed":
            errors.append(f"proposed/ 下必须为 'Status: proposed': {rel_full} (当前: {status_line!r})")
        elif lifecycle == "implemented" and status_line != "Status: implemented":
            errors.append(f"implemented/ 下必须为 'Status: implemented': {rel_full} (当前: {status_line!r})")
        elif lifecycle == "rejected" and not re.match(r"^Status: rejected — .+", status_line):
            errors.append(f"rejected/ 下必须为 'Status: rejected — <原因>': {rel_full} (当前: {status_line!r})")
        elif lifecycle == "archived":
            if status_line != "Status: implemented":
                errors.append(f"archived/ 下第 3 行必须保留 'Status: implemented': {rel_full}")
            if len(lines) < 5 or not re.match(r"^Archived: \d{4}-\d{2}-\d{2}$", lines[3].strip()):
                errors.append(f"archived/ 下第 4 行必须为 'Archived: YYYY-MM-DD': {rel_full}")
            continue

        body = strip_code_fences("\n".join(lines))
        body = re.sub(r"<!--.*?-->", "", body, flags=re.DOTALL)
        if lines[3] or sum(line.startswith("Status:") for line in body.splitlines()) != 1:
            errors.append(f"Status 必须唯一且第 4 行须为空行: {rel_full}")
        sections = re.split(r"^## ([^\n]*)$", body, flags=re.MULTILINE)
        headings = [name.strip() for name in sections[1::2]]
        if headings[:1] != ["Problem"]:
            errors.append(f"Agent Note 首节必须为 Problem: {rel_full}")
        required = {"Problem", "Alternatives considered"}
        if lifecycle == "proposed":
            required.update({"Proposal", "Acceptance criteria", "Risks"})
        elif lifecycle == "implemented":
            required.update({"Decision", "Consequences"})
            for title in headings:
                if re.match(r"^(Proposal|Plan|Migration plan|Acceptance criteria)\b", title, re.I):
                    errors.append(f"implemented Agent Note 禁止残留提案期章节 {title}: {rel_full}")
        else:
            required.add("Proposal")
        missing = required.difference(headings)
        if missing:
            errors.append(f"{lifecycle} Agent Note 缺少必备章节 {sorted(missing)}: {rel_full}")
        for title, content in zip(headings, sections[2::2]):
            if title in required and not content.strip():
                errors.append(f"Agent Note 必备章节 {title} 缺少正文: {rel_full}")


def check_postmortems(errors: list[str]) -> None:
    if not POSTMORTEM_ROOT.exists():
        return
    for md in sorted(POSTMORTEM_ROOT.glob("*.md")):
        if md.name in {"README.md", "AGENTS.md"}:
            continue
        rel_full = md.relative_to(ROOT).as_posix()
        if not POSTMORTEM_FILENAME_RE.match(md.name):
            errors.append(f"Postmortem 文件名必须为 NNNN-kebab-case.md: {rel_full}")
        text = md.read_text(encoding="utf-8")
        h2 = extract_h2_headings(text)
        if not any(("摘要" in h or "Executive summary" in h) for h in h2):
            errors.append(f"Postmortem 缺少 '30 秒摘要 / Executive summary' 章节: {rel_full}")


def main() -> int:
    errors: list[str] = []
    warnings: list[str] = []

    check_budgets(errors, warnings)
    check_links(errors)
    check_agent_notes(errors)
    check_postmortems(errors)

    for w in warnings:
        print(f"[WARN] {w}")
    if errors:
        for e in errors:
            print(f"[ERROR] {e}")
        print(f"\n文档门禁未通过：共 {len(errors)} 项错误，{len(warnings)} 项警告。")
        return 1

    managed_count = len(collect_managed_markdown_files())
    print(f"文档门禁全部通过（已检查 {managed_count} 篇受管文档，{len(warnings)} 项警告）。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
