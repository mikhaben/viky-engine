import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def swift_source_facts(paths: list[str]) -> dict:
    toolchain = subprocess.check_output(["swift", "-print-target-info"], text=True)
    host = Path(json.loads(toolchain)["paths"]["runtimeResourcePath"]) / "host"
    completed = subprocess.run(
        [
            "swift",
            "-I", str(host),
            "-L", str(host),
            "-lSwiftParser",
            "-lSwiftSyntax",
            "-Xlinker", "-rpath", "-Xlinker", str(host),
            "scripts/swift-source-facts.swift",
        ],
        cwd=ROOT,
        input=json.dumps(paths),
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    return json.loads(completed.stdout)
