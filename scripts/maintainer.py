#!/usr/bin/env python3
"""Development-only, bounded verification receipts and change-based test selection."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
RECEIPT = ROOT / ".local" / "verification.json"
MAX_AGE = 90 * 86400
MAX_RECEIPT_BYTES = 32768

CHECKS = {
    "public-tree": ["bash", "scripts/check-public-tree.sh"],
    "diff": ["git", "diff", "HEAD", "--check"],
    "maintainer": ["python3", "scripts/test-maintainer.py"],
    "build": ["swift", "build"],
    "selftest": ["swift", "run", "photoarchive-selftest"],
    "cli": ["bash", "scripts/test-cli.sh"],
    "retention": ["swift", "run", "photoarchive-retention-selftest"],
    "review-scroll": ["bash", "scripts/test-review-scroll.sh"],
    "review-generation": ["bash", "scripts/test-review-generation.sh"],
    "review-keyboard": ["bash", "scripts/test-review-keyboard-focus.sh"],
    "review-roots": ["bash", "scripts/test-review-roots.sh"],
    "bisync-service": ["bash", "scripts/test-bisync-service.sh"],
    "bisync-engine": ["bash", "scripts/test-bisync.sh"],
}
BASELINE = ("public-tree", "diff", "maintainer", "build", "selftest", "cli")
REVIEW = {
    "review-scroll": ("ReviewComparisonScrollView.swift", "ReviewWindowLayout.swift",
                      "ComparisonScrollTests.swift", "test-review-scroll.sh"),
    "review-generation": ("ReviewGenerationGate.swift", "GenerationGateTests.swift",
                          "test-review-generation.sh"),
    "review-keyboard": ("ReviewKeyboardFocusState.swift", "KeyboardFocusTests.swift",
                        "test-review-keyboard-focus.sh"),
    "review-roots": ("ReviewRootList.swift", "RootListTests.swift", "test-review-roots.sh"),
}


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def names(raw):
    return [os.fsdecode(part) for part in raw.split(b"\0") if part]


def known_public(path):
    return path.startswith(("Sources/", "Tests/", "scripts/", ".github/")) or path in {
        "Package.swift", "Package.resolved", "README.md", "LICENSE", ".gitignore",
        "CHANGELOG.md", "CONTRIBUTING.md", "SECURITY.md",
    }


def changes(base):
    commit = git("rev-parse", "--verify", "--end-of-options", base + "^{commit}").decode().strip()
    tracked = set(names(git("diff", "--name-only", "--no-renames", "-z", commit, "--")))
    untracked = set(names(git("ls-files", "--others", "--exclude-standard", "-z")))
    safe = sorted(tracked | {path for path in untracked if known_public(path)})
    return commit, safe, len(untracked - set(safe))


def selected_checks(paths, full=False, unknown=False):
    if full or unknown or not paths or any(not path.lower().endswith(".md") for path in paths):
        result = set(BASELINE)
    else:
        result = {"public-tree", "diff"}
    for path in paths:
        basename = Path(path).name
        if basename in ("ReviewStore.swift", "ReviewRootView.swift", "PhotoArchiveReviewApp.swift"):
            result.update(REVIEW)
        for check, files in REVIEW.items():
            if basename in files:
                result.add(check)
        if (path.startswith("Sources/photoarchive-bisync-selftest/") or
            basename.startswith(("FolderSync", "RcloneBisync", "GoogleDriveRevisionAPI", "DriveRevisionRecovery"))
            or basename == "test-bisync-service.sh"):
            result.add("bisync-service")
        if basename == "test-bisync.sh":
            result.add("bisync-engine")
        if basename == "OperationArtifactRetention.swift" or path.startswith("Sources/photoarchive-retention-selftest/"):
            result.add("retention")
    return [key for key in CHECKS if key in result]


def source_fingerprint():
    tracked = set(names(git("ls-files", "--cached", "-z")))
    untracked = set(names(git("ls-files", "--others", "--exclude-standard", "-z")))
    if any(not known_public(path) for path in untracked):
        # Do not read arbitrary untracked content or claim a reusable receipt.
        return None
    digest = hashlib.sha256()
    for path in sorted(tracked | untracked):
        entry = ROOT / path
        digest.update(os.fsencode(path) + b"\0")
        if entry.is_symlink():
            digest.update(b"link:" + os.fsencode(os.readlink(entry)))
        elif entry.is_file():
            digest.update(b"file:" + str(entry.stat().st_mode & 0o111).encode() + b":")
            with entry.open("rb") as handle:
                for block in iter(lambda: handle.read(128 * 1024), b""):
                    digest.update(block)
        else:
            digest.update(b"missing")
        digest.update(b"\0")
    return digest.hexdigest()


def environment_fingerprint():
    def capture(command):
        try:
            return subprocess.check_output(command, cwd=ROOT, stderr=subprocess.DEVNULL, timeout=15).decode()
        except (OSError, subprocess.SubprocessError):
            return None
    swift = capture(["swift", "--version"])
    sdk = capture(["xcrun", "--sdk", "macosx", "--show-sdk-version"])
    if not swift or not sdk:
        return None
    environment = [swift, sdk, platform.machine(), platform.mac_ver()[0],
                   os.environ.get("DEVELOPER_DIR"), os.environ.get("TOOLCHAINS"),
                   capture(["sw_vers", "-buildVersion"]),
                   capture(["rclone", "version"]) if shutil.which("rclone") else None]
    return hashlib.sha256(json.dumps(environment).encode()).hexdigest()


def load_receipt():
    try:
        if RECEIPT.stat().st_size > MAX_RECEIPT_BYTES:
            return {}
        value = json.loads(RECEIPT.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def matching_results(receipt, source, environment, now=None):
    now = time.time() if now is None else now
    stamp = receipt.get("updatedAt")
    if (not source or not environment or receipt.get("schemaVersion") != 1
        or receipt.get("sourceFingerprint") != source
        or receipt.get("environmentFingerprint") != environment
        or not isinstance(stamp, (int, float)) or not 0 <= now - stamp <= MAX_AGE):
        return {}
    results = receipt.get("results")
    if not isinstance(results, dict):
        return {}
    return {key: result for key, result in results.items()
            if key in CHECKS and isinstance(result, dict)
            and result.get("status") in ("passed", "failed", "skipped")
            and isinstance(result.get("verifiedAt"), (int, float))
            and 0 <= now - result["verifiedAt"] <= MAX_AGE}


def reusable_checks(receipt, source, environment, now=None):
    return {key: value for key, value in matching_results(receipt, source, environment, now).items()
            if value["status"] == "passed"}


def save_receipt(source, environment, results):
    receipt = {"schemaVersion": 1, "sourceFingerprint": source,
               "environmentFingerprint": environment, "updatedAt": time.time(),
               "results": results}
    data = (json.dumps(receipt, sort_keys=True, indent=2) + "\n").encode()
    if len(data) > MAX_RECEIPT_BYTES:
        raise ValueError("verification receipt exceeds its size bound")
    RECEIPT.parent.mkdir(exist_ok=True)
    temp = None
    try:
        with tempfile.NamedTemporaryFile(dir=RECEIPT.parent, delete=False) as handle:
            temp = Path(handle.name)
            handle.write(data)
        os.replace(temp, RECEIPT)
    finally:
        if temp is not None and temp.exists():
            temp.unlink()  # Only our regenerable temporary receipt.


def run_check(key):
    print(f"== {key} ==", flush=True)
    started = time.monotonic()
    process = subprocess.Popen(CHECKS[key], cwd=ROOT, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, text=True, errors="replace")
    skipped = False
    assert process.stdout is not None
    with process.stdout:
        for line in process.stdout:
            print(line, end="", flush=True)
            skipped |= line.startswith("SKIP:")
    code = process.wait()
    return {"status": "failed" if code else "skipped" if skipped else "passed",
            "exitCode": code, "durationSeconds": round(time.monotonic() - started, 2),
            "verifiedAt": time.time()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["status", "verify"])
    parser.add_argument("--base", default="HEAD", help="Git reference for change selection")
    parser.add_argument("--full", action="store_true", help="Always include the required baseline")
    parser.add_argument("--resume", action="store_true", help="Reuse only matching passed check receipts")
    parser.add_argument("--check", action="append", choices=CHECKS,
                        help="Select an individual check during iteration; repeatable")
    args = parser.parse_args()
    if args.resume and args.command != "verify":
        parser.error("--resume is only for verify")
    if args.full and args.check:
        parser.error("--full and --check are mutually exclusive")
    base, paths, unknown = changes(args.base)
    checks = list(dict.fromkeys(args.check)) if args.check else selected_checks(paths, args.full, bool(unknown))
    source, environment = source_fingerprint(), environment_fingerprint()
    receipt = load_receipt()
    matched = matching_results(receipt, source, environment)
    previous = reusable_checks(receipt, source, environment)
    if args.command == "status":
        print(json.dumps({
            "head": git("rev-parse", "HEAD").decode().strip(),
            "branch": git("branch", "--show-current").decode().strip(),
            "worktreeCount": sum(line.startswith(b"worktree ") for line in git("worktree", "list", "--porcelain").splitlines()),
            "base": base, "changedPaths": paths, "unknownUntrackedCount": unknown,
            "handoff": ".local/STATE.md", "milestones": ".local/MILESTONES.md",
            "selectedChecks": checks, "reusablePassedChecks": sorted(previous),
            "remainingChecks": [key for key in checks if key not in previous],
            "lastMatchingResults": matched,
            "improvementCandidates": [key for key, result in matched.items() if result["status"] == "failed"],
            "receipt": ".local/verification.json",
        }, indent=2))
        return 0

    results = dict(matched)
    for key in checks:
        if args.resume and key in previous:
            print(f"== {key}: reused matching pass ==", flush=True)
            continue
        results[key] = run_check(key)
        # Write a small durable receipt after each check. A changed source invalidates all
        # evidence instead of silently blessing the new checkout.
        if source_fingerprint() != source:
            print("Source changed during verification; receipts invalidated.", file=sys.stderr)
            save_receipt(None, environment, {})
            return 1
        save_receipt(source, environment, results)
        if results[key]["status"] == "failed":
            return 1
    print(json.dumps({"checks": {key: results[key] for key in checks}}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
