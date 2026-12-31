#!/usr/bin/env python3
"""Fail-open change classifier for Jinstronda/cmux fork fast tests.

- Unknown paths or unresolvable diffs fail open (every fast lane runs).
- Pure docs/notes edits (`DECISIONS.md`, `docs/**`, root `*.md` except license) skip heavy lanes.
- Uses NUL-delimited `--no-renames` git diff so moved code files keep their deleted source lane.
- Self-test: `python3 .github/scripts/fork_ci_changes.py --test`.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
from pathlib import Path

INERT_PATTERNS = (
    re.compile(r"^(?!THIRD_PARTY_LICENSES\.md$)[^/]+\.md$"),
    re.compile(r"^(docs|plans|design)/"),
    re.compile(r"^(LICENSE|\.gitignore)$"),
)

PYTHON_GUARD_PATTERNS = (
    re.compile(r"^Resources/bin/agy$"),
    re.compile(r"^tests/test_agy_wrapper_hooks\.py$"),
    re.compile(r"^tests/test_ci_workflow_duplicate_keys\.py$"),
    re.compile(r"^\.github/(workflows|scripts)/"),
    re.compile(r"^scripts/(git-hooks/|install-fork-hooks\.sh)"),
)

AGENT_LAUNCH_PATTERNS = (
    re.compile(r"^Packages/macOS/CMUXAgentLaunch/"),
    re.compile(r"^CLI/cmux\.swift$"),
    re.compile(r"^\.github/(workflows/fork-fast-tests\.yml|scripts/fork_ci_changes\.py)$"),
)

TERMINAL_PASTEBOARD_PATTERNS = (
    re.compile(r"^Packages/macOS/CMUXAgentLaunch/"),
    re.compile(r"^Packages/macOS/CmuxTerminal/"),
    re.compile(r"^Packages/macOS/CmuxTerminalCore/"),
    re.compile(r"^Sources/Ghostty"),
    re.compile(r"^Sources/Terminal.*Paste"),
    re.compile(r"^workers/cmux-paste-text/"),
    re.compile(r"^scripts/build-plain-text-paste-worker\.sh$"),
    re.compile(r"^\.github/(workflows/fork-fast-tests\.yml|scripts/fork_ci_changes\.py)$"),
)


def _matches_any(path: str, patterns: tuple[re.Pattern[str], ...]) -> bool:
    return any(pat.search(path) for pat in patterns)


def classify_paths(
    paths: list[str] | None,
    *,
    event: str = "pull_request",
    ref: str = "",
) -> dict[str, bool]:
    full = {"python_guards": True, "agent_launch": True, "terminal_pasteboard": True}
    empty = {"python_guards": False, "agent_launch": False, "terminal_pasteboard": False}

    if paths is None or event == "workflow_dispatch":
        return full

    if not paths:
        return full if ref == "refs/heads/joao" else empty

    if all(_matches_any(p, INERT_PATTERNS) for p in paths):
        return empty

    out = dict(empty)
    for path in paths:
        if _matches_any(path, INERT_PATTERNS):
            continue
        matched = False
        if _matches_any(path, PYTHON_GUARD_PATTERNS):
            out["python_guards"] = True
            matched = True
        if _matches_any(path, AGENT_LAUNCH_PATTERNS):
            out["agent_launch"] = True
            matched = True
        if _matches_any(path, TERMINAL_PASTEBOARD_PATTERNS):
            out["terminal_pasteboard"] = True
            matched = True
        if not matched:
            # Known non-fork areas (web/ios/etc.) still fail open on python_guards only if
            # unrelated to macOS packages, or fail open fully for unknown root/Sources paths.
            if re.match(r"^(web|ios|services|cmux-tui|homebrew-cmux)/", path):
                out["python_guards"] = True
            else:
                return full
    return out


def _git_diff_z(args: list[str], cwd: Path) -> list[str] | None:
    try:
        proc = subprocess.run(
            ["git", "diff", "--no-renames", "--name-only", "-z", *args],
            cwd=cwd,
            capture_output=True,
            check=False,
            timeout=15,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    return [p for p in proc.stdout.decode("utf-8", errors="surrogateescape").split("\0") if p]


def _is_merge_commit(rev: str, cwd: Path) -> bool:
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "--verify", f"{rev}^2"],
            cwd=cwd,
            capture_output=True,
            check=False,
            timeout=5,
        )
        return proc.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def git_changed_files(
    base_sha: str,
    head_sha: str,
    cwd: Path,
    *,
    event: str = "pull_request",
) -> list[str] | None:
    if event == "pull_request" and _is_merge_commit(head_sha, cwd):
        files = _git_diff_z([f"{head_sha}^1", head_sha], cwd)
        if files is not None:
            return files

    if not base_sha or set(base_sha) == {"0"} or not head_sha:
        return None

    files = _git_diff_z([f"{base_sha}...{head_sha}"], cwd)
    if files is not None:
        return files
    return _git_diff_z([base_sha, head_sha], cwd)


def _selftest() -> None:
    assert classify_paths(None) == {"python_guards": True, "agent_launch": True, "terminal_pasteboard": True}
    assert classify_paths(["DECISIONS.md", "docs/agent-restore.md"]) == {
        "python_guards": False,
        "agent_launch": False,
        "terminal_pasteboard": False,
    }
    assert classify_paths(["Resources/bin/agy"]) == {
        "python_guards": True,
        "agent_launch": False,
        "terminal_pasteboard": False,
    }
    assert classify_paths(["Packages/macOS/CMUXAgentLaunch/Sources/CMUXAgentLaunch/AntigravitySessionResolver.swift"]) == {
        "python_guards": False,
        "agent_launch": True,
        "terminal_pasteboard": True,
    }
    assert classify_paths(["workers/cmux-paste-text/main.m"]) == {
        "python_guards": False,
        "agent_launch": False,
        "terminal_pasteboard": True,
    }
    assert classify_paths(["THIRD_PARTY_LICENSES.md"]) == {
        "python_guards": True,
        "agent_launch": True,
        "terminal_pasteboard": True,
    }
    assert classify_paths(["unknown_top_level/file.swift"]) == {
        "python_guards": True,
        "agent_launch": True,
        "terminal_pasteboard": True,
    }
    print("ok")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--test", action="store_true")
    parser.add_argument("--event", default=os.environ.get("GITHUB_EVENT_NAME", "pull_request"))
    parser.add_argument("--ref", default=os.environ.get("GITHUB_REF", ""))
    parser.add_argument("--base-sha", default="")
    parser.add_argument("--head-sha", default="HEAD")
    parser.add_argument("--paths", nargs="*", default=None)
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = parser.parse_args(argv)

    if args.test:
        _selftest()
        return 0

    if args.paths is not None:
        changed: list[str] | None = list(args.paths)
    else:
        root = Path(__file__).resolve().parents[2]
        changed = git_changed_files(args.base_sha, args.head_sha, root, event=args.event)

    result = classify_paths(changed, event=args.event, ref=args.ref)
    print(json.dumps({"changed_count": None if changed is None else len(changed), "lanes": result}))

    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as fh:
            fh.writelines(f"{key}={'true' if value else 'false'}\n" for key, value in result.items())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
