import json
import re
import subprocess
from itertools import chain
from pathlib import Path

from swift_source_facts import swift_source_facts

MODULE_NAME = re.compile(r"[A-Za-z_]\w*")
MODULE_MAP_TOKEN = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|[A-Za-z_]\w*|[{}*]')


def package_json(directory: Path, *arguments: str) -> dict:
    output = subprocess.check_output(["swift", "package", *arguments], cwd=directory, text=True)
    return json.loads(output)


def resolved_packages(root: Path, scratch: Path) -> tuple[str, dict]:
    graph = package_json(
        root, "--scratch-path", str(scratch), "--disable-automatic-resolution", "show-dependencies", "--format", "json"
    )
    packages = {}
    pending = [graph]
    while pending:
        node = pending.pop()
        identity = node["identity"]
        if identity not in packages:
            packages[identity] = package_json(Path(node["path"]), "describe", "--type", "json")
            pending.extend(node["dependencies"])
    return graph["identity"], packages


def module_map_names(path: Path) -> set[str]:
    tokens = iter(MODULE_MAP_TOKEN.findall(path.read_text(encoding="utf-8")))
    names = set()
    depth = 0
    for token in tokens:
        if token == "{":
            depth += 1
        elif token == "}":
            depth -= 1
        elif depth == 0 and token == "module":
            name = next(tokens, "").strip('"')
            if MODULE_NAME.fullmatch(name):
                names.add(name)
    return names


def binary_modules(scratch: Path, packages: dict) -> dict[tuple[str, str], set[str]]:
    binary_targets = {
        (identity, target["name"])
        for identity, package in packages.items()
        for target in package["targets"]
        if target["type"] == "binary"
    }
    if not binary_targets:
        return {}
    workspace = json.loads((scratch / "workspace-state.json").read_text(encoding="utf-8"))
    modules = {}
    for artifact in workspace["object"]["artifacts"]:
        target = (artifact["packageRef"]["identity"], artifact["targetName"])
        if target not in binary_targets:
            continue
        path = Path(artifact["path"])
        if not path.is_dir():
            raise SystemExit(f"{target[0]}:{target[1]}: missing resolved binary artifact at {path}")
        names = {
            entry.stem
            for entry in chain(path.rglob("*.swiftmodule"), path.rglob("*.swiftinterface"))
            if entry.parent.suffix != ".swiftmodule" and MODULE_NAME.fullmatch(entry.stem)
        }
        for module_map in chain(path.rglob("*.modulemap"), path.rglob("module.map")):
            names.update(module_map_names(module_map))
        modules[target] = names
    return modules


def direct_modules(target: dict, local: dict, dependencies: dict) -> tuple[set[str], set[str]]:
    allowed = set(local[target["name"]])
    aliases = set()
    for edge in target["dependencies"]:
        kind, value = next(iter(edge.items()))
        name = value[0]
        if kind == "target" or (kind == "byName" and name in local):
            allowed.update(local[name])
            continue
        package = value[1].lower() if kind == "product" else name.lower()
        products = dependencies.get(package, {})
        if name not in products:
            raise SystemExit(f"{target['name']}: unknown SwiftPM product {name} in package {package}")
        module_aliases = (value[2] or {}) if kind == "product" else {}
        aliases.update(module_aliases.values())
        for member, modules in products[name].items():
            allowed.update(modules)
            if member in module_aliases:
                allowed.add(module_aliases[member])
    return allowed, aliases


def check_direct_imports(root: Path, manifest: dict, *consumers: Path) -> None:
    scratch = root / ".build"
    root_identity, packages = resolved_packages(root, scratch)
    exports = binary_modules(scratch, packages)
    module_names = {
        identity: {
            target["name"]: {target["c99name"]} | exports.get((identity, target["name"]), set())
            for target in package["targets"]
        }
        for identity, package in packages.items()
    }
    product_modules = {
        identity: {
            product["name"]: {name: module_names[identity][name] for name in product["targets"]}
            for product in package["products"]
        }
        for identity, package in packages.items()
    }
    known = {
        module
        for identity, package in packages.items()
        for target in package["targets"]
        if identity == root_identity or target["type"] not in {"test", "plugin"}
        for module in module_names[identity][target["name"]]
    }
    scopes = []
    for directory in (root, *consumers):
        if directory == root:
            package, description = manifest, packages[root_identity]
            local = module_names[root_identity]
        else:
            package = package_json(directory, "dump-package")
            description = package_json(directory, "describe", "--type", "json")
            local = {target["name"]: {target["c99name"]} for target in description["targets"]}
        targets = {target["name"]: target for target in package["targets"]}
        declared_packages = {}
        for dependency in package["dependencies"]:
            _, entries = next(iter(dependency.items()))
            entry = entries[0]
            identity = entry["identity"]
            declared_name = entry.get("nameForTargetDependencyResolutionOnly") or identity
            declared_packages[declared_name.lower()] = product_modules[identity]
        known.update(module for names in local.values() for module in names)
        for target in description["targets"]:
            name = target["name"]
            allowed, aliases = direct_modules(targets[name], local, declared_packages)
            known.update(aliases)
            files = [directory / target["path"] / path for path in target["sources"] if path.endswith(".swift")]
            scopes.append((name, allowed, files))

    facts = swift_source_facts(sorted({str(path) for _, _, files in scopes for path in files}))
    failed = False
    for target, allowed, files in scopes:
        for path in sorted(files):
            for record in facts[str(path)]["imports"]:
                module = record["module"]
                if module in known and module not in allowed:
                    print(f"{path.relative_to(root)}:{record['line']}: {target} imports {module} without a direct dependency")
                    failed = True
    if failed:
        raise SystemExit(1)
