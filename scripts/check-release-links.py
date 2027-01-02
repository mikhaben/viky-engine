"""Fail when an optimized program that does not use TinyASR ships its native code or catalogue."""

import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONSUMERS = ROOT / "Tests/PackageFixtures/RustConsumers"
CATALOG = ROOT / "rust/crates/viky-tinyasr/catalog.json"
NATIVE_CODE = {
    "C bridge": re.compile(r"ve_tinyasr_"),
    "Rust runtime": re.compile(r"viky_tinyasr"),
    "Rust model": re.compile(r"7tinyasr"),
    "Swift engine": re.compile(r"VikyRustTinyASR"),
}
USES_TINYASR = {
    "TinyASRConsumer": True,
    "FullConsumer": True,
    "RecognitionConsumer": False,
    "SpeechConsumer": False,
    "MeetingConsumer": False,
}


def catalogue_strings() -> dict[str, bytes]:
    catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
    strings = {"repository": catalog["repository"], "revision": catalog["revision"]}
    for key in ("voice_activity", "language_id"):
        strings[f"{key} digest"] = catalog[key]["sha256"]
    for pack in catalog["packs"]:
        strings[f"{pack['id']} digest"] = pack["sha256"]
    return {name: value.encode() for name, value in strings.items()}


def found(executable: Path, strings: dict[str, bytes]) -> set[str]:
    symbols = subprocess.check_output(["nm", str(executable)], text=True)
    contents = executable.read_bytes()
    native = {name for name, pattern in NATIVE_CODE.items() if pattern.search(symbols)}
    return native | {name for name, value in strings.items() if value in contents}


def main() -> int:
    command = ["swift", "build", "-c", "release", "--package-path", str(CONSUMERS), "--show-bin-path"]
    products = Path(subprocess.check_output(command, text=True).strip())
    strings = catalogue_strings()
    traces = set(NATIVE_CODE) | set(strings)
    failed = False
    for name, uses in USES_TINYASR.items():
        executable = products / name
        present = found(executable, strings)
        wrong = traces - present if uses else present
        if wrong:
            problem = "is missing" if uses else "ships"
            print(f"{name}: {problem} {len(wrong)} of {len(traces)} TinyASR traces: {', '.join(sorted(wrong)[:6])}")
            failed = True
        print(f"{name}: {executable.stat().st_size} bytes, {len(present)} of {len(traces)} TinyASR traces")
    if failed:
        return 1
    print("release links: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
