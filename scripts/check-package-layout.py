"""Fail when Viky Engine's public product or target-isolation graph drifts."""

from __future__ import annotations

from pathlib import Path
from typing import NoReturn

from swift_package_imports import check_direct_imports, package_json

ROOT = Path(__file__).resolve().parent.parent
CONSUMERS = ROOT / "Tests/PackageFixtures/IndependentProducts"


def fail(name: str, expected: object, actual: object) -> NoReturn:
    raise SystemExit(f"{name}: expected {expected!r}, got {actual!r}")


def require_equal(name: str, actual: object, expected: object) -> None:
    if actual != expected:
        fail(name, expected, actual)


def target_dependencies(target: dict[str, object]) -> set[str]:
    result: set[str] = set()
    for dependency in target["dependencies"]:
        kind, value = next(iter(dependency.items()))
        if kind in {"byName", "product", "target"}:
            result.add(value[0])
    return result


def source_control_dependencies(package: dict[str, object]) -> dict[str, tuple[str, object]]:
    result: dict[str, tuple[str, object]] = {}
    for dependency in package["dependencies"]:
        source = dependency["sourceControl"][0]
        url = source["location"]["remote"][0]["urlString"]
        result[source["identity"]] = (url, source["requirement"])
    return result


def main() -> None:
    package = package_json(ROOT, "dump-package")
    products = {product["name"]: product for product in package["products"]}
    targets = {target["name"]: target for target in package["targets"]}

    expected_products = {
        "VikyEngineCore": ["VikyEngineCore"],
        "VikyEngineAppleAudio": ["VikyEngineAppleAudio"],
        "VikyEngineAppleDesktop": ["VikyEngineAppleDesktop"],
        "VikyEngineAppleSupport": ["VikyEngineAppleSupport"],
        "VikyEngineAppleSTT": ["VikyEngineAppleSTT"],
        "VikyEngineAppleTTS": ["VikyEngineAppleTTS"],
        "VikyEngineAppleSTTSupport": ["VikyEngineAppleSTTSupport"],
        "VikyEngineAppleCloudSTT": ["VikyEngineAppleCloudSTT"],
        "VikyEngineAppleFluidSTT": ["VikyEngineAppleFluidSTT"],
        "VikyEngineAppleCohereMetalSTT": ["VikyEngineAppleCohereMetalSTT"],
        "VikyEngineAppleWhisperSTT": ["VikyEngineAppleWhisperSTT"],
        "VikyEngineAppleTinyASRPacks": ["VikyEngineAppleTinyASRPacks"],
        "VikyEngineAppleDiarization": ["VikyEngineAppleDiarization"],
        "VikyEngineAppleTTSSupport": ["VikyEngineAppleTTSSupport"],
        "VikyEngineAppleSystemTTS": ["VikyEngineAppleSystemTTS"],
        "VikyEngineAppleCloudTTS": ["VikyEngineAppleCloudTTS"],
        "VikyEngineAppleFluidTTS": ["VikyEngineAppleFluidTTS"],
        "VikyEngineAppleMeeting": ["VikyEngineAppleMeeting"],
        "VikyEngineApple": ["VikyEngineApple"],
        "VikyEngineServer": ["VikyEngineServer"],
    }
    require_equal("library products", set(products), set(expected_products))
    for name, product_targets in expected_products.items():
        require_equal(f"{name}.targets", products[name]["targets"], product_targets)
        require_equal(f"{name}.type", products[name]["type"], {"library": ["automatic"]})

    expected_dependencies = {
        "argmax-oss-swift": (
            "https://github.com/argmaxinc/argmax-oss-swift",
            {"exact": ["1.1.0"]},
        ),
        "fluidaudio": (
            "https://github.com/FluidInference/FluidAudio",
            {"exact": ["0.17.2"]},
        ),
        "cohere-metal": (
            "https://github.com/BradleyFarquharson/cohere-metal",
            {"revision": ["f48edd5f476d1e65d2cb652f2f1a6458dce51aec"]},
        ),
        "swift-nio": (
            "https://github.com/apple/swift-nio",
            {"range": [{"lowerBound": "2.75.0", "upperBound": "3.0.0"}]},
        ),
    }
    require_equal(
        "package dependencies", source_control_dependencies(package), expected_dependencies)

    expected_target_dependencies = {
        "VikyEngineCore": set(),
        "VikyEngineAppleAudio": {"VikyEngineCore", "VikyEngineAppleSupport"},
        "VikyEngineAppleDesktop": set(),
        "VikyEngineAppleDesktopTests": {"VikyEngineAppleDesktop"},
        "VikyEngineAppleSupport": {"VikyEngineCore"},
        "VikyEngineAppleFluidSupport": {"FluidAudio"},
        "VikyEngineAppleSTTSupport": {"VikyEngineCore", "VikyEngineAppleSupport"},
        "VikyEngineAppleTinyASRPacks": {"VikyEngineAppleSupport"},
        "VikyEngineAppleCloudSTT": {"VikyEngineCore", "VikyEngineAppleSupport", "VikyEngineAppleSTTSupport"},
        "VikyEngineAppleFluidSTT": {"VikyEngineCore", "VikyEngineAppleSupport", "VikyEngineAppleFluidSupport", "VikyEngineAppleSTTSupport", "FluidAudio"},
        "VikyEngineAppleCohereMetalSTT": {"VikyEngineCore", "VikyEngineAppleSupport", "VikyEngineAppleSTTSupport", "CohereMetal"},
        "VikyEngineAppleCohereMetalSTTTests": {"VikyEngineAppleCohereMetalSTT", "VikyEngineAppleSTTSupport", "VikyEngineCore", "VikyEngineAppleSupport"},
        "VikyEngineAppleWhisperSTT": {"VikyEngineCore", "VikyEngineAppleSupport", "VikyEngineAppleSTTSupport", "WhisperKit"},
        "VikyEngineAppleDiarization": {"VikyEngineCore", "VikyEngineAppleSupport", "VikyEngineAppleFluidSupport", "FluidAudio"},
        "VikyEngineAppleSTT": {
            "VikyEngineCore",
            "VikyEngineAppleSTTSupport",
            "VikyEngineAppleCloudSTT",
            "VikyEngineAppleFluidSTT",
            "VikyEngineAppleCohereMetalSTT",
            "VikyEngineAppleWhisperSTT",
            "VikyEngineAppleDiarization",
            "VikyEngineAppleTinyASRPacks",
        },
        "VikyEngineAppleTTSSupport": {"VikyEngineCore"},
        "VikyEngineAppleSystemTTS": {"VikyEngineCore", "VikyEngineAppleTTSSupport"},
        "VikyEngineAppleCloudTTS": {"VikyEngineCore", "VikyEngineAppleSupport", "VikyEngineAppleTTSSupport"},
        "VikyEngineAppleFluidTTS": {"VikyEngineCore", "VikyEngineAppleSupport", "VikyEngineAppleFluidSupport", "VikyEngineAppleTTSSupport", "FluidAudio"},
        "VikyEngineAppleTTS": {"VikyEngineAppleSystemTTS", "VikyEngineAppleCloudTTS", "VikyEngineAppleFluidTTS"},
        "VikyEngineAppleMeeting": {
            "VikyEngineCore",
            "VikyEngineAppleAudio",
            "VikyEngineAppleSupport",
            "VikyEngineAppleFluidSupport",
            "VikyEngineAppleDiarization",
            "FluidAudio",
        },
        "VikyEngineApple": {
            "VikyEngineAppleMeeting",
            "VikyEngineAppleAudio",
            "VikyEngineAppleSupport",
            "VikyEngineAppleSTT",
            "VikyEngineAppleTTS",
        },
        "VikyEngineServer": {
            "VikyEngineCore",
            "NIOCore",
            "NIOPosix",
            "NIOHTTP1",
            "NIOWebSocket",
        },
        "VikyEngineCoreTests": {"VikyEngineCore"},
        "VikyEngineServerTests": {
            "VikyEngineCore",
            "VikyEngineServer",
            "NIOCore",
            "NIOPosix",
            "NIOHTTP1",
            "NIOWebSocket",
        },
        "VikyEngineAppleTests": {
            "VikyEngineCore",
            "VikyEngineApple",
            "VikyEngineAppleAudio",
            "VikyEngineAppleSupport",
            "VikyEngineAppleSTT",
            "VikyEngineAppleSTTSupport",
            "VikyEngineAppleCloudSTT",
            "VikyEngineAppleFluidSTT",
            "VikyEngineAppleWhisperSTT",
            "VikyEngineAppleDiarization",
            "VikyEngineAppleTTSSupport",
            "VikyEngineAppleSystemTTS",
            "VikyEngineAppleCloudTTS",
            "VikyEngineAppleFluidTTS",
            "VikyEngineAppleTTS",
            "VikyEngineAppleMeeting",
            "WhisperKit",
            "FluidAudio",
            "VikyEngineAppleFluidSupport",
        },
    }
    for name, expected in expected_target_dependencies.items():
        require_equal(f"{name}.dependencies", target_dependencies(targets[name]), expected)
    require_equal("targets", set(targets), set(expected_target_dependencies))
    isolated = sorted(
        name
        for name, target in targets.items()
        for setting in target["settings"]
        if "defaultIsolation" in setting["kind"]
    )
    require_equal("targets with default actor isolation", isolated, [])

    check_direct_imports(ROOT, package, CONSUMERS)
    print("package layout: ok")


if __name__ == "__main__":
    main()
