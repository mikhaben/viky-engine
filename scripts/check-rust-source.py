import json
import os
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKSPACE = ROOT / "rust"
INHERITED_LINTS = ["[lints]", "workspace = true"]
MAX_LINES = 1000
LEGACY_MAX_LINES = {
    "rust/crates/viky-stt/tests/realtime.rs": 1018,
}


def workspace_packages() -> list[dict]:
    metadata = json.loads(
        subprocess.check_output(
            ["cargo", "metadata", "--no-deps", "--format-version", "1", "--locked"],
            cwd=WORKSPACE,
        )
    )
    members = set(metadata["workspace_members"])
    return [package for package in metadata["packages"] if package["id"] in members]


def lint_lines(manifest: str) -> list[str]:
    lines = [line.strip() for line in manifest.splitlines()]
    selected = []
    in_lints = False
    for line in lines:
        if line.startswith("["):
            in_lints = line == "[lints]" or line.startswith("[lints.")
        if line and (in_lints or line.startswith("lints")):
            selected.append(line)
    return selected


def check_lint_inheritance(packages: list[dict]) -> bool:
    failed = False
    for package in packages:
        manifest = Path(package["manifest_path"]).resolve().relative_to(ROOT)
        if lint_lines((ROOT / manifest).read_text(encoding="utf-8")) != INHERITED_LINTS:
            print(
                f"{manifest}: inherit the workspace lints with exactly `[lints]` and `workspace = true`. "
                "Put a crate-only lint in its lib.rs or main.rs, such as `#![forbid(unsafe_code)]`."
            )
            failed = True
        if package["name"] in {"viky-stt", "viky-tts", "viky-meeting"}:
            for target in package["targets"]:
                source = Path(target["src_path"]).resolve()
                with source.open(encoding="utf-8") as file:
                    if file.readline().strip() != "#![forbid(unsafe_code)]":
                        print(f"{source.relative_to(ROOT)}: start this target with `#![forbid(unsafe_code)]`.")
                        failed = True
    return failed


def rust_sources() -> list[str]:
    paths = subprocess.check_output(
        [
            "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
            "rust/*.rs", ":(exclude)rust/vendor/tinyasr/**",
        ],
        cwd=ROOT,
    )
    return sorted({os.fsdecode(path) for path in paths.split(b"\0") if path and (ROOT / os.fsdecode(path)).is_file()})


def check_file_length(names: list[str]) -> bool:
    failed = False
    for name in sorted(set(LEGACY_MAX_LINES) - set(names)):
        print(f"{name}: remove its frozen line limit; the file no longer exists.")
        failed = True
    for name in names:
        with (ROOT / name).open(encoding="utf-8") as source:
            line_count = sum(1 for _ in source)
        limit = LEGACY_MAX_LINES.get(name, MAX_LINES)
        if line_count > limit:
            print(f"{name}: {line_count} lines exceeds the limit of {limit}. Split by responsibility.")
            failed = True
        elif name in LEGACY_MAX_LINES and line_count < limit:
            action = "remove its frozen limit" if line_count <= MAX_LINES else f"lower its frozen limit to {line_count}"
            print(f"{name}: {line_count} lines is below its frozen limit of {limit}; {action}.")
            failed = True
    return failed


def main() -> int:
    inheritance_failed = check_lint_inheritance(workspace_packages())
    length_failed = check_file_length(rust_sources())
    return int(inheritance_failed or length_failed)


if __name__ == "__main__":
    raise SystemExit(main())
