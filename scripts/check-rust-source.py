import json
import os
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKSPACE = ROOT / "rust"
INHERITED_LINTS = ["[lints]", "workspace = true"]
NO_UNSAFE_CODE = {
    "viky-stt", "viky-tts", "viky-meeting", "viky-tinyasr", "viky-pcm", "viky-mic",
}
ALLOWED_DEPENDENCIES = {
    "viky-core": set(),
    "viky-audio": set(),
    "viky-models": set(),
    "viky-local": set(),
    "viky-pcm": {"rubato"},
    "viky-mic": {"cpal", "rtrb", "viky-audio", "viky-pcm"},
    "viky-stt": {"viky-core"},
    "viky-tts": {"viky-core"},
    "viky-meeting": {"viky-core"},
    "viky-tinyasr": {"flate2", "sha2", "tinyasr", "viky-models", "viky-stt"},
    "viky-cli": {"viky-audio", "viky-core", "viky-local", "viky-meeting", "viky-stt"},
    "viky-ffi": {
        "viky-audio", "viky-core", "viky-meeting", "viky-models", "viky-stt", "viky-tinyasr", "viky-tts",
    },
}
RECOGNITION_ONLY = {"viky-stt", "viky-tinyasr", "tinyasr"}
CLOSURES = [
    ("viky-tinyasr without install", "rust/crates/viky-tinyasr", RECOGNITION_ONLY),
    ("daemon fixture", "Tests/PackageFixtures/RustNative/daemon", RECOGNITION_ONLY | {"viky-models"}),
    ("desktop fixture", "Tests/PackageFixtures/RustNative/desktop", {"viky-audio", "viky-mic", "viky-pcm"}),
]
OPTIONAL_LIBRARIES = {
    "sha2": {"daemon fixture"},
    "flate2": {"viky-tinyasr without install", "daemon fixture"},
    "cpal": {"desktop fixture"},
    "alsa": {"desktop fixture"},
}
NEVER_LINKED = re.compile(r"(sherpa|onnx|ort|reqwest|hyper|ureq|curl|rustls|native-tls|tokio|async-std|smol)([-_].*)?")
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
        if package["name"] in NO_UNSAFE_CODE:
            for target in package["targets"]:
                source = Path(target["src_path"]).resolve()
                with source.open(encoding="utf-8") as file:
                    if file.readline().strip() != "#![forbid(unsafe_code)]":
                        print(f"{source.relative_to(ROOT)}: start this target with `#![forbid(unsafe_code)]`.")
                        failed = True
    return failed


def check_dependencies(packages: list[dict]) -> bool:
    failed = False
    names = {package["name"] for package in packages}
    for name in sorted(names ^ set(ALLOWED_DEPENDENCIES)):
        print(f"{name}: keep its row in ALLOWED_DEPENDENCIES in step with the workspace members.")
        failed = True
    for package in packages:
        allowed = ALLOWED_DEPENDENCIES.get(package["name"], set())
        for dependency in package["dependencies"]:
            if dependency["kind"] == "dev":
                continue
            if dependency["name"] not in allowed:
                print(f"{package['name']}: must not depend on {dependency['name']}.")
                failed = True
            if dependency["req"].startswith("="):
                print(f"{package['name']}: give {dependency['name']} a compatible range, not {dependency['req']}.")
                failed = True
    return failed


def linked_packages(directory: str) -> set[str]:
    tree = subprocess.check_output(
        ["cargo", "tree", "--locked", "--edges", "normal,build", "--prefix", "none", "--format", "{p}",
         "--target", "aarch64-apple-darwin", "--target", "x86_64-unknown-linux-gnu"],
        cwd=ROOT / directory,
        text=True,
    )
    return {line.split()[0] for line in tree.splitlines() if line}


def check_closures() -> bool:
    failed = False
    for label, directory, engine in CLOSURES:
        linked = linked_packages(directory)
        own = {name for name in linked if name == "tinyasr" or name.startswith("viky-")}
        own = {name for name in own if not name.endswith("-fixture")}
        extra = {name for name in linked if NEVER_LINKED.fullmatch(name)}
        extra |= {name for name, users in OPTIONAL_LIBRARIES.items() if name in linked and label not in users}
        if own != engine or extra:
            print(
                f"{label}: unexpected {sorted((own - engine) | extra)}, missing {sorted(engine - own)}. "
                "A program must link only the modules it asks for."
            )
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
    packages = workspace_packages()
    checks = [
        check_lint_inheritance(packages),
        check_dependencies(packages),
        check_closures(),
        check_file_length(rust_sources()),
    ]
    return int(any(checks))


if __name__ == "__main__":
    raise SystemExit(main())
