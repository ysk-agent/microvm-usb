#!/usr/bin/env python3
"""Extract embedded code blocks from MICROVM_USB.md into real files.

Mapping is by section heading + code-fence language + occurrence index.
Run: /home/hatch/.local/bin/uv run python extract.py
"""
import pathlib, re, sys

ROOT = pathlib.Path(__file__).parent
text = (ROOT / "MICROVM_USB.md").read_text(encoding="utf-8")

# Split into sections by markdown headings, keeping heading text.
parts = re.split(r"(?m)^(#{2,3} .*)$", text)
sections = {}  # heading -> body
for i in range(1, len(parts), 2):
    sections[parts[i].strip()] = parts[i + 1]

def blocks(heading_prefix, lang=None):
    for h, body in sections.items():
        if h.startswith(heading_prefix):
            found = re.findall(r"```(\w*)\n(.*?)```", body, re.S)
            return [(l, c) for (l, c) in found if lang is None or l == lang]
    raise KeyError(f"section not found: {heading_prefix}")

def pick(heading_prefix, lang, idx):
    b = blocks(heading_prefix, lang)
    if idx >= len(b):
        raise IndexError(f"{heading_prefix} lang={lang} idx={idx}: only {len(b)} blocks")
    return b[idx][1]

targets = {
    "build.sh": pick("### 5.2", "bash", 0),
    "guest-agent/go.mod": pick("### 6.1", "go", 0),
    "guest-agent/main.go": pick("### 6.1", "go", 1),
    "runner/main.swift": pick("### 6.2", "swift", 0),
    "runner/vm.entitlements": pick("### 6.3", "xml", 0),
    "guest/init": pick("### 6.4", "sh", 0),
    "runner/runner.sb": pick("### 8.1", "scheme", 0),
    "guest/nft.conf": pick("### 8.2", "nft", 0),
}

for rel, content in targets.items():
    p = ROOT / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    if not content.endswith("\n"):
        content += "\n"
    p.write_text(content, encoding="utf-8")
    print(f"wrote {rel} ({len(content)} bytes)")

# executable bits for scripts
for rel in ("build.sh", "guest/init"):
    (ROOT / rel).chmod(0o755)
print("done")
