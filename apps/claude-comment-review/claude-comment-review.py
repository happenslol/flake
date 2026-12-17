"""Claude Code hooks that review the comments an agent adds during a turn.

`snapshot` reads a PreToolUse payload for Edit, MultiEdit or Write and stores the
target file as it was before the turn's first edit to it.

`review` reads a Stop payload, finds the comments that are new relative to those
snapshots, and asks a headless omp session to keep, delete or rewrite each one
by the rules in ~/.claude/comment-rules.md. A decision is applied only when the
file's code tokens and syntax error count stay the same, so only comments
change.
Applied or not, every decision is appended to the log in the state directory.
The snapshots are cleared once a review succeeds, so each turn starts from a
fresh baseline.

Both commands exit 0 and print at most a `systemMessage` for the user.
"""

import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

STATE_DIR = (
    Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    / "claude-comment-review"
)
SESSIONS_DIR = STATE_DIR / "sessions"
LOG_PATH = STATE_DIR / "log.jsonl"
RULES_PATH = Path(
    os.environ.get("CLAUDE_COMMENT_REVIEW_RULES")
    or Path.home() / ".claude/comment-rules.md"
)
MODEL = os.environ.get("CLAUDE_COMMENT_REVIEW_MODEL") or "openrouter/z-ai/glm-5.3-flash"
THINKING = os.environ.get("CLAUDE_COMMENT_REVIEW_THINKING") or "low"
GUARD_VAR = "CLAUDE_COMMENT_REVIEW_ACTIVE"

REVIEWER_TIMEOUT = 240
MAX_COST_USD = 0.10
MAX_SNAPSHOT_BYTES = 2 * 1024 * 1024
STALE_SESSION_SECONDS = 7 * 24 * 3600
MAX_LOG_BYTES = 5 * 1024 * 1024
CONTEXT_BEFORE = 4
CONTEXT_AFTER = 8

PROSE_LANGUAGES = {
    "markdown",
    "markdown_inline",
    "rst",
    "asciidoc",
    "org",
    "latex",
    "bibtex",
    "gitcommit",
    "diff",
}

DIRECTIVE = re.compile(
    r"""
    ^\#!
    | ^---?\s*@
    | ^/\*\*?\s*@(type|typedef|satisfies|import|template|jsx)\b
    | ^//go:
    | ^//\s*\+build
    | eslint-(disable|enable)
    | @ts-(ignore|expect-error|nocheck|check)
    | prettier-ignore
    | biome-ignore
    | \bnoqa\b
    | \btype:\s*ignore
    | \b(pyright|mypy|pylint|ruff|isort|rubocop|swiftlint):
    | \bfmt:\s*(off|on|skip)
    | clang-format\s+(off|on)
    | \bshellcheck\s
    | \bNOLINT
    | \bnolint\b
    | (istanbul|c8|v8)\s+ignore
    | SPDX-License-Identifier
    | @license
    | @preserve
    | @generated
    | -\*-.*-\*-
    | \bvim?:\s*set\b
    | \bNOSONAR\b
    | <reference\s
    """,
    re.VERBOSE,
)

SYSTEM_PROMPT = """\
You review code comments that an AI coding agent added to source files. For \
each comment, decide whether to keep it unchanged, delete it, or rewrite it, by \
applying the rules you are given. You change comments only; the code around \
them stays as it is."""

INSTRUCTIONS = """\
The agent added the comments below during its last turn. Each one has an id, \
its exact text, and the surrounding code with line numbers; lines marked with \
">" hold the comment.

Return one decision per id. "keep" leaves the comment as it is. "delete" \
removes it. "rewrite" replaces it with "text": the complete new comment, \
including its markers (such as //, #, /** */ or docstring quotes) in the style \
of the original, with no indentation before its first line."""

SCHEMA = {
    "type": "object",
    "properties": {
        "decisions": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "id": {"type": "string"},
                    "action": {"type": "string", "enum": ["keep", "delete", "rewrite"]},
                    "text": {"type": "string"},
                },
                "required": ["id", "action"],
            },
        }
    },
    "required": ["decisions"],
}


class ReviewError(Exception):
    pass


@dataclass
class Comment:
    """A comment or docstring, as a byte range of the source it was parsed from."""

    start: int
    end: int
    text: str


@dataclass
class Item:
    """A new comment awaiting a decision, with the file state it was found in."""

    id: str
    path: str
    language: str
    parser: object
    source: bytes
    comment: Comment


def session_dir(payload: dict) -> Path:
    session = re.sub(r"[^A-Za-z0-9_-]", "_", str(payload.get("session_id") or "unknown"))
    return SESSIONS_DIR / session


def snapshot(payload: dict) -> None:
    """Stores the edit target's current content unless this turn already has a snapshot of it."""
    tool_input = payload.get("tool_input") or {}
    path = tool_input.get("file_path")
    if not path:
        return
    path = os.path.abspath(os.path.join(payload.get("cwd") or os.getcwd(), path))
    directory = session_dir(payload)
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / (hashlib.sha256(path.encode()).hexdigest()[:32] + ".json")
    try:
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        return
    try:
        content = Path(path).read_bytes()
    except FileNotFoundError:
        content = b""
    if len(content) > MAX_SNAPSHOT_BYTES:
        os.close(fd)
        target.unlink()
        return
    with os.fdopen(fd, "w") as f:
        json.dump({"path": path, "content": base64.b64encode(content).decode()}, f)


def is_docstring(node) -> bool:
    """Whether a Python node is the docstring of its module, class or function."""
    strings = ("string", "concatenated_string")
    if node.type == "expression_statement":
        if node.named_child_count != 1 or node.named_children[0].type not in strings:
            return False
    elif node.type not in strings:
        return False
    parent = node.parent
    if parent is None:
        return False
    first = next((c for c in parent.named_children if c.type != "comment"), None)
    if first != node:
        return False
    if parent.type == "module":
        return True
    owner = parent.parent
    return (
        parent.type == "block"
        and owner is not None
        and owner.type in ("function_definition", "class_definition")
    )


def collect_comments(root, source: bytes, language: str) -> list[Comment]:
    """Returns the comments under `root` in document order, trailing newlines excluded."""
    found = []
    stack = [root]
    while stack:
        node = stack.pop()
        if "comment" in node.type or (language == "python" and is_docstring(node)):
            end = node.end_byte
            while end > node.start_byte and source[end - 1] in b"\r\n":
                end -= 1
            text = source[node.start_byte : end].decode("utf-8", "replace")
            found.append(Comment(node.start_byte, end, text))
        else:
            stack.extend(reversed(node.children))
    return found


def count_errors(root, language: str) -> int:
    """Counts error and missing nodes, plus empty blocks in Python, where the grammar accepts them."""
    total, stack = 0, [root]
    while stack:
        node = stack.pop()
        if node.is_error or node.is_missing:
            total += 1
        if language == "python" and node.type == "block":
            total += not any(c.type != "comment" for c in node.named_children)
        stack.extend(node.children)
    return total


def fingerprint(parser, source: bytes, language: str) -> tuple[list[bytes], int]:
    """Returns the source's code tokens with comments removed, and its syntax error count."""
    tree = parser.parse(source)
    parts, pos = [], 0
    for comment in collect_comments(tree.root_node, source, language):
        parts += [source[pos : comment.start], b" "]
        pos = comment.end
    parts.append(source[pos:])
    return b"".join(parts).split(), count_errors(tree.root_node, language)


def new_comments(base: list[Comment], current: list[Comment]) -> list[Comment]:
    """Returns the comments in `current` whose text, whitespace aside, has no counterpart left in `base`."""
    remaining = Counter(" ".join(c.text.split()) for c in base)
    found = []
    for comment in current:
        key = " ".join(comment.text.split())
        if remaining[key]:
            remaining[key] -= 1
        else:
            found.append(comment)
    return found


def line_bounds(source: bytes, start: int, end: int) -> tuple[int, int]:
    line_start = source.rfind(b"\n", 0, start) + 1
    line_end = source.find(b"\n", end)
    return line_start, len(source) if line_end == -1 else line_end


def drop_extra_blank_line(source: bytes, pos: int) -> bytes:
    """Removes the blank line at `pos` when the line before it is blank, opens a bracket, or `pos` is 0."""
    line_end = source.find(b"\n", pos)
    if line_end == -1 or source[pos:line_end].strip():
        return source
    previous = source[source.rfind(b"\n", 0, max(pos - 1, 0)) + 1 : pos].strip()
    if pos == 0 or not previous or previous.endswith((b"{", b"(", b"[")):
        return source[:pos] + source[line_end + 1 :]
    return source


def edited(source: bytes, comment: Comment, replacement: str | None) -> bytes | None:
    """Returns `source` with the comment removed, or replaced by `replacement` re-indented to its column."""
    line_start, line_end = line_bounds(source, comment.start, comment.end)
    before = source[line_start : comment.start]
    after = source[comment.end : line_end]
    alone = not before.strip() and not after.strip()

    if replacement is None:
        if alone:
            cut = source[:line_start] + source[min(line_end + 1, len(source)) :]
            return drop_extra_blank_line(cut, line_start)
        if not after.strip():
            return source[:line_start] + before.rstrip(b" \t") + source[comment.end :]
        rest = source[comment.end :]
        return source[: comment.start] + rest[len(rest) - len(rest.lstrip(b" \t")) :]

    lines = [line.rstrip() for line in replacement.strip("\n").split("\n")]
    if len(lines) > 1 and not alone:
        return None
    indent = before.decode("utf-8", "replace")
    rest = lines[1:]
    if indent and all(line.startswith(indent) for line in rest if line):
        rest = [line[len(indent) :] for line in rest]
    text = "\n".join([lines[0].lstrip()] + [indent + line if line else "" for line in rest])
    return source[: comment.start] + text.encode() + source[comment.end :]


def describe(item: Item, cwd: str) -> str:
    source, comment = item.source, item.comment
    lines = source.decode("utf-8", "replace").split("\n")
    first = source.count(b"\n", 0, comment.start)
    last = source.count(b"\n", 0, comment.end)
    low = max(0, first - CONTEXT_BEFORE)
    high = min(len(lines) - 1, last + CONTEXT_AFTER)
    width = len(str(high + 1))
    context = "\n".join(
        f"{'>' if first <= i <= last else ' '} {i + 1:>{width}} | {lines[i]}"
        for i in range(low, high + 1)
    )
    path = os.path.relpath(item.path, cwd) if item.path.startswith(cwd + os.sep) else item.path
    return (
        f'<comment id="{item.id}" path="{path}" lines="{first + 1}-{last + 1}">\n'
        f"<text>\n{comment.text}\n</text>\n"
        f"<context>\n{context}\n</context>\n"
        "</comment>"
    )


def ask_reviewer(prompt: str) -> dict[str, dict]:
    """Runs a headless omp session without tools, extensions or context files, and returns its decisions by id."""
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    command = [
        "omp",
        "--print",
        "--model", MODEL,
        "--thinking", THINKING,
        "--system-prompt", SYSTEM_PROMPT,
        "--output-schema", json.dumps(SCHEMA),
        "--max-time", str(REVIEWER_TIMEOUT),
        "--max-cost", str(MAX_COST_USD),
        "--cwd", str(STATE_DIR),
        "--no-tools",
        "--no-session",
        "--no-extensions",
        "--no-skills",
        "--no-rules",
        "--no-context-files",
        "--no-lsp",
        "--no-title",
    ]
    try:
        proc = subprocess.run(
            command,
            input=prompt,
            capture_output=True,
            text=True,
            timeout=REVIEWER_TIMEOUT + 30,
            cwd=STATE_DIR,
            env={**os.environ, GUARD_VAR: "1"},
        )
    except subprocess.TimeoutExpired:
        raise ReviewError(f"reviewer timed out after {REVIEWER_TIMEOUT}s")
    if proc.returncode != 0:
        detail = "\n".join(
            line for line in proc.stderr.splitlines() if line.strip() and line.strip() != "Working..."
        )
        raise ReviewError(detail[-300:] or f"omp exited with status {proc.returncode}")
    try:
        output = json.loads(proc.stdout)
    except json.JSONDecodeError:
        raise ReviewError(f"reviewer returned no structured output: {proc.stdout.strip()[-200:]}")
    decisions = output.get("decisions", []) if isinstance(output, dict) else []
    return {d["id"]: d for d in decisions if isinstance(d, dict) and "id" in d}


def find_items(snapshots: list[Path]) -> list[Item]:
    import tree_sitter_language_pack as tslp

    parsers = {}
    items = []
    for snapshot_path in snapshots:
        try:
            entry = json.loads(snapshot_path.read_text())
            path = entry["path"]
            base = base64.b64decode(entry["content"])
            current = Path(path).read_bytes()
        except (OSError, ValueError, KeyError):
            continue
        if current == base:
            continue
        language = tslp.detect_language_from_path(path)
        if not language or language in PROSE_LANGUAGES:
            continue
        if language not in parsers:
            try:
                parsers[language] = tslp.get_parser(language)
            except Exception:
                parsers[language] = None
        parser = parsers[language]
        if parser is None:
            continue
        base_comments = collect_comments(parser.parse(base).root_node, base, language)
        current_comments = collect_comments(parser.parse(current).root_node, current, language)
        for comment in new_comments(base_comments, current_comments):
            if not DIRECTIVE.search(comment.text.strip()):
                items.append(
                    Item(f"c{len(items) + 1}", path, language, parser, current, comment)
                )
    return items


def apply_decisions(items: list[Item], decisions: dict[str, dict]) -> list[dict]:
    """Applies the decisions for one file's items bottom-up and returns a log record per item."""
    first = items[0]
    path, language, parser, original = first.path, first.language, first.parser, first.source
    expected = fingerprint(parser, original, language)
    source = original
    records = []
    for item in sorted(items, key=lambda i: i.comment.start, reverse=True):
        decision = decisions.get(item.id) or {}
        action = decision.get("action")
        replacement = decision.get("text") if action == "rewrite" else None
        record = {
            "path": path,
            "line": original.count(b"\n", 0, item.comment.start) + 1,
            "action": action or "missing",
            "before": item.comment.text,
        }
        if action == "rewrite" and replacement is not None:
            record["after"] = replacement
        records.append(record)
        unchanged = action == "rewrite" and (
            not replacement or replacement.strip() == item.comment.text.strip()
        )
        if action not in ("delete", "rewrite") or unchanged:
            record["outcome"] = "kept"
            continue
        candidate = edited(source, item.comment, replacement)
        if candidate is None or fingerprint(parser, candidate, language) != expected:
            record["outcome"] = "rejected"
            continue
        source = candidate
        record["outcome"] = "deleted" if action == "delete" else "rewritten"

    if source != original:
        if Path(path).read_bytes() != original:
            for record in records:
                if record["outcome"] in ("deleted", "rewritten"):
                    record["outcome"] = "stale"
        else:
            Path(path).write_bytes(source)
    return records


def write_log(records: list[dict], payload: dict) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    if LOG_PATH.exists() and LOG_PATH.stat().st_size > MAX_LOG_BYTES:
        LOG_PATH.replace(LOG_PATH.with_suffix(".jsonl.1"))
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    with LOG_PATH.open("a") as f:
        for record in records:
            entry = {"time": stamp, "session": payload.get("session_id"), **record}
            f.write(json.dumps(entry) + "\n")


def prune_stale_sessions() -> None:
    if not SESSIONS_DIR.exists():
        return
    cutoff = time.time() - STALE_SESSION_SECONDS
    for directory in SESSIONS_DIR.iterdir():
        try:
            if directory.stat().st_mtime < cutoff:
                shutil.rmtree(directory)
        except OSError:
            pass


def review(payload: dict) -> str | None:
    """Reviews this turn's new comments and returns a summary for the user, if there were any."""
    prune_stale_sessions()
    directory = session_dir(payload)
    snapshots = sorted(directory.glob("*.json")) if directory.exists() else []
    items = find_items(snapshots)

    if items:
        if not RULES_PATH.exists():
            raise ReviewError(f"rules file {RULES_PATH} is missing")
        cwd = payload.get("cwd") or os.getcwd()
        prompt = "\n\n".join(
            [f"<rules>\n{RULES_PATH.read_text().strip()}\n</rules>", INSTRUCTIONS]
            + [describe(item, cwd) for item in items]
        )
        decisions = ask_reviewer(prompt)
        by_path: dict[str, list[Item]] = {}
        for item in items:
            by_path.setdefault(item.path, []).append(item)
        records = [r for group in by_path.values() for r in apply_decisions(group, decisions)]
        write_log(records, payload)

    for snapshot_path in snapshots:
        snapshot_path.unlink(missing_ok=True)

    if not items:
        return None
    counts = Counter(r["outcome"] for r in records)
    labels = [
        ("deleted", "deleted"),
        ("rewritten", "rewrote"),
        ("kept", "kept"),
        ("rejected", "rejected (would change code)"),
        ("stale", "skipped (file changed during review)"),
    ]
    parts = [f"{label} {counts[key]}" for key, label in labels if counts[key]]
    return f"comment review: {', '.join(parts)} · log: {LOG_PATH}"


def main() -> int:
    if os.environ.get(GUARD_VAR):
        return 0
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    try:
        if command == "snapshot":
            snapshot(payload)
        elif command == "review":
            message = review(payload)
            if message:
                print(json.dumps({"systemMessage": message}))
    except Exception as error:
        if command == "review":
            print(json.dumps({"systemMessage": f"comment review failed: {error}"}))
        else:
            print(f"claude-comment-review {command}: {error}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
