"""Write the Rust and Swift TinyASR pack constants from rust/crates/viky-tinyasr/catalog.json."""

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "rust/crates/viky-tinyasr/catalog.json"
RUST = ROOT / "rust/crates/viky-tinyasr/src/catalog/generated.rs"
SWIFT = ROOT / "Sources/VikyEngineAppleTinyASRPacks/TinyASRCatalog.generated.swift"
SWIFT_LINE_LENGTH = 120
SAFE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
REPOSITORY = re.compile(r"[A-Za-z0-9][\w.-]*/[A-Za-z0-9][\w.-]*", re.ASCII)
LANGUAGE = re.compile(r"[^\W_]+(?:[-_][^\W_]+)*")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(f"{CATALOG.relative_to(ROOT)}: {message}")


def check_artifact(artifact: dict, label: str) -> None:
    require(SAFE_NAME.fullmatch(artifact["file"]) is not None, f"{label} has an unsafe file name {artifact['file']!r}")
    require(type(artifact["bytes"]) is int and artifact["bytes"] > 0, f"{label} needs a positive byte count")
    require(re.fullmatch(r"[0-9a-f]{64}", artifact["sha256"]) is not None, f"{label} needs a lowercase SHA-256")


def model(pack: dict) -> dict:
    return {"file": f"{pack['id']}.tzf.gz", "bytes": pack["bytes"], "sha256": pack["sha256"]}


def check(catalog: dict) -> None:
    require(REPOSITORY.fullmatch(catalog["repository"]) is not None, "repository must be owner/name")
    require(re.fullmatch(r"[0-9a-f]{40}", catalog["revision"]) is not None, "revision must be a full commit")
    check_artifact(catalog["voice_activity"], "voice_activity")
    check_artifact(catalog["language_id"], "language_id")
    require(len(catalog["packs"]) > 0, "packs is empty")
    identifiers = [pack["id"].lower() for pack in catalog["packs"]]
    require(len(set(identifiers)) == len(identifiers), "pack ids must be unique")
    for pack in catalog["packs"]:
        check_artifact(model(pack), pack["id"])
        require(re.search(r'["\\\n]', pack["name"]) is None and pack["name"].strip(), f"{pack['id']} needs a plain name")
        codes = [code.replace("_", "-").lower() for code in pack["languages"]]
        require(len(codes) > 0 and len(set(codes)) == len(codes), f"{pack['id']} needs unique language codes")
        require(all(LANGUAGE.fullmatch(code) for code in pack["languages"]), f"{pack['id']} has a malformed code")


def quoted(values: list[str]) -> str:
    return ", ".join(f'"{value}"' for value in values)


def rust_artifact(artifact: dict) -> str:
    return f'Artifact {{ file: "{artifact["file"]}", bytes: {artifact["bytes"]:_}, sha256: "{artifact["sha256"]}" }}'


def rust(catalog: dict) -> str:
    lines = [
        "use super::{Artifact, Pack};",
        "",
        f'pub(super) const REPOSITORY: &str = "{catalog["repository"]}";',
        f'pub(super) const REVISION: &str = "{catalog["revision"]}";',
        "",
        f"pub(super) static VOICE_ACTIVITY: Artifact = {rust_artifact(catalog['voice_activity'])};",
        f"pub(super) static LANGUAGE_ID: Artifact = {rust_artifact(catalog['language_id'])};",
        "",
        "pub(super) static PACKS: &[Pack] = &[",
    ]
    for pack in catalog["packs"]:
        lines += [
            "    Pack {",
            f'        id: "{pack["id"]}",',
            f'        name: "{pack["name"]}",',
            f"        languages: &[{quoted(pack['languages'])}],",
            f"        model: {rust_artifact(model(pack))},",
            "    },",
        ]
    return "\n".join([*lines, "];", ""])


def swift_languages(codes: list[str]) -> list[str]:
    single = f"            [{quoted(codes)}],"
    if len(single) <= SWIFT_LINE_LENGTH:
        return [single]
    lines = ["            ["]
    line = " " * 15
    for code in codes:
        item = f' "{code}",'
        if len(line + item) > SWIFT_LINE_LENGTH:
            lines.append(line)
            line = " " * 15
        line += item
    return [*lines, line, "            ],"]


def swift(catalog: dict) -> str:
    def artifact(name: str, key: str) -> list[str]:
        value = catalog[key]
        return [
            f"    static let {name} = Artifact(",
            f'        "{value["file"]}", {value["bytes"]:_}, "{value["sha256"]}")',
        ]

    lines = [
        "import VikyEngineAppleSupport",
        "",
        "extension TinyASRPack {",
        f'    public static let repository = "{catalog["repository"]}"',
        f'    static let revision = "{catalog["revision"]}"',
        "",
        *artifact("vad", "voice_activity"),
        *artifact("languageID", "language_id"),
        "",
        "    public static let catalog: [Self] = [",
    ]
    for pack in catalog["packs"]:
        lines += [
            "        Self(",
            f'            "{pack["id"]}", "{pack["name"]}",',
            *swift_languages(pack["languages"]),
            f'            {pack["bytes"]:_}, "{pack["sha256"]}", common: [vad, languageID]),',
        ]
    return "\n".join([*lines, "    ]", "}", ""])


def main() -> int:
    arguments = sys.argv[1:]
    if arguments not in ([], ["--check"]):
        raise SystemExit("usage: generate-tinyasr-catalog.py [--check]")
    catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
    check(catalog)
    stale = False
    for path, text in ((RUST, rust(catalog)), (SWIFT, swift(catalog))):
        if arguments:
            if not path.is_file() or path.read_text(encoding="utf-8") != text:
                print(f"{path.relative_to(ROOT)}: does not match catalog.json; run python3 scripts/{Path(__file__).name}")
                stale = True
        else:
            path.write_text(text, encoding="utf-8")
    return int(stale)


if __name__ == "__main__":
    raise SystemExit(main())
