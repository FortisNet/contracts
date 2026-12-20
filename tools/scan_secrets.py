#!/usr/bin/env python3
"""Scan the exact Git index, including staged changes in an unborn repository."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

SENSITIVE = re.compile(r"(?:^|_)(?:PRIVATE_KEY|API_KEY|PASSWORD|TOKEN_SECRET|SECRET|SEED_PHRASE|MNEMONIC|ACCESS_TOKEN|AUTH_TOKEN)$", re.I)
ASSIGNMENT = re.compile(r"""^\s*#?\s*(?:export\s+)?["']?([\w.-]+)["']?\s*[:=]\s*(.*)""")
ENV_FILE = re.compile(r"(?:^|\.)env(?:\.|$)", re.I)


def check_file(path):
    name = path.name.lower()
    example = name in {".env.example", "env.example"}
    if not example and (ENV_FILE.search(name) or name in {
        "google-services.json", "googleservice-info.plist", "key.properties",
    } or name.endswith((".jks", ".p12", ".pfx", ".key"))):
        yield 0, "private configuration"
        return
    if path.is_symlink() or not path.is_file():
        if example:
            yield 0, "invalid template"
        return
    with path.open("rb") as stream:
        if b"\x00" in stream.read(8192) and not example:
            return
        stream.seek(0)
        for number, raw in enumerate(stream, 1):
            line = raw.decode("utf-8", "replace")
            match = ASSIGNMENT.match(line)
            if not match:
                continue
            key, value = match.groups()
            value = re.split(r"\s+#", value)[0].strip().strip(",").strip("\"'")
            if example and value and SENSITIVE.search(key):
                yield number, "nonempty credential field"
            elif SENSITIVE.search(key) and re.fullmatch(r"(?:0x)?[0-9a-fA-F]{64}|[A-Za-z0-9]{34}", value):
                yield number, "possible signing or API key"
            if example and value.startswith(("https://", "http://")):
                url = urlsplit(value)
                if url.username is not None or url.query or url.fragment or re.search(r"[\w-]{20,}", url.path):
                    yield number, "possible endpoint credential"


def fingerprint(root, finding):
    file = Path(finding["File"])
    lines = file.read_bytes().splitlines(keepends=True)
    data = b"".join(lines[finding["StartLine"] - 1:finding["EndLine"]])
    identity = finding["RuleID"] + "\0" + file.relative_to(root).as_posix() + "\0"
    return hashlib.sha256(identity.encode() + data).hexdigest()


def main():
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve() / "index"
        root.mkdir()
        subprocess.run(["git", "checkout-index", "--all", "--prefix=" + str(root) + "/"], check=True)
        problems = []
        for path in root.rglob("*"):
            if path.is_file() or path.is_symlink():
                problems.extend((path.relative_to(root), n, reason) for n, reason in check_file(path))
        report = root.parent / "redacted.json"
        result = subprocess.run([
            "gitleaks", "dir", str(root), "--redact=100", "--ignore-gitleaks-allow",
            "--no-banner", "--exit-code=42", "--report-path", str(report),
        ], cwd=root.parent, capture_output=True)
        if result.returncode not in (0, 42) or not report.exists():
            raise SystemExit("Gitleaks failed. Install Gitleaks 8.30.1 and retry.")
        findings = json.loads(report.read_text())
        if result.returncode and not findings:
            raise SystemExit("Missing Gitleaks findings.")
        # Exact reviewed lines only. A changed value or path needs fresh review.
        reviewed = set((root / "tools/secret-review.sha256").read_text().splitlines())
        for finding in findings:
            if fingerprint(root, finding) not in reviewed:
                problems.append((Path(finding["File"]).relative_to(root), finding["StartLine"], finding["RuleID"]))
        for path, line, reason in problems:
            print(f"{path}:{line} {reason}", file=sys.stderr)
        if problems:
            return 1
        print("Secret scan passed for the staged tree.")
        return 0


if __name__ == "__main__":
    sys.exit(main())
