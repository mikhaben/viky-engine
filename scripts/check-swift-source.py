import json
import os
import re
import subprocess
from collections import Counter
from pathlib import Path

from swift_source_facts import swift_source_facts

ROOT = Path(__file__).resolve().parent.parent
MAX_LINES = 1000
LEGACY_MAX_LINES = {
    "Sources/VikyEngineAppleMeeting/MeetingSession.swift": 1210,
    "Sources/VikyEngineCore/Session/EngineSession.swift": 1094,
    "Tests/VikyEngineAppleTests/MeetingSessionTests.swift": 1185,
    "Tests/VikyEngineAppleTests/ProvisionerTests.swift": 1093,
    "Tests/VikyEngineAppleTests/TTSWireTests.swift": 1449,
}
TOOLS_VERSION = re.compile(r"//[ \t]*swift-tools-version:[ \t]*\d+\.\d+(?:\.\d+)?[ \t]*")


def check_lint(paths: list[str], sources: dict[str, list[str]]) -> bool:
    baseline = json.loads((ROOT / ".swiftlint-baseline.json").read_text(encoding="utf-8"))
    allowed = Counter(
        (entry["violation"]["location"]["file"], entry["violation"]["ruleIdentifier"], entry["text"])
        for entry in baseline
    )
    completed = subprocess.run(
        ["swiftlint", "lint", "--strict", "--quiet", "--no-cache", "--reporter", "json", *paths],
        cwd=ROOT,
        text=True,
        stdout=subprocess.PIPE,
        check=False,
    )
    if completed.returncode not in {0, 2}:
        raise SystemExit(completed.returncode)
    failed = False
    for violation in json.loads(completed.stdout):
        path = Path(violation["file"])
        name = str((ROOT / path).resolve().relative_to(ROOT))
        line = violation["line"]
        rule = violation["rule_id"]
        text = sources[name][line - 1]
        if rule == "no_comments" and path.name == "Package.swift" and line == 1 and TOOLS_VERSION.fullmatch(text):
            continue
        if rule == "file_length":
            continue
        key = (name, rule, text)
        if allowed[key]:
            allowed[key] -= 1
            continue
        print(f"{name}:{line}: {violation['reason']} ({rule})")
        failed = True
    for (name, rule, text), count in sorted(allowed.items()):
        if count:
            print(
                f"{name}: remove {count} unused {rule} record(s) for `{text.strip()}` from .swiftlint-baseline.json, "
                "so the frozen violations can only shrink"
            )
            failed = True
    return failed


def main() -> int:
    paths = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.swift"],
        cwd=ROOT,
    )
    names = sorted({os.fsdecode(path) for path in paths.split(b"\0") if path and (ROOT / os.fsdecode(path)).is_file()})
    sources = {}
    failed = False
    for name in names:
        with (ROOT / name).open(encoding="utf-8") as source:
            sources[name] = [line.rstrip("\n") for line in source]
        line_count = len(sources[name])
        limit = LEGACY_MAX_LINES.get(name, MAX_LINES)
        if line_count > limit:
            print(f"{name}: {line_count} lines exceeds the limit of {limit}. Split by responsibility.")
            failed = True
        elif name in LEGACY_MAX_LINES and line_count < limit:
            action = "remove its frozen limit" if line_count <= MAX_LINES else f"lower its frozen limit to {line_count}"
            print(f"{name}: {line_count} lines is below its frozen limit of {limit}; {action}.")
            failed = True
    for name in sorted(set(LEGACY_MAX_LINES) - set(names)):
        print(f"{name}: remove its frozen line limit; the file no longer exists.")
        failed = True
    for name, facts in swift_source_facts(names).items():
        for line in facts["suppressions"]:
            print(f"{name}:{line}: remove the inline SwiftLint suppression")
            failed = True
    lint_failed = check_lint(names, sources)
    return int(failed or lint_failed)


if __name__ == "__main__":
    raise SystemExit(main())
