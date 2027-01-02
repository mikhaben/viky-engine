"""Fail when a Rust consumer links a module outside its declared capability, or its executable fails."""

import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONSUMERS = ROOT / "Tests/PackageFixtures/RustConsumers"
MANGLED_MODULE = re.compile(r"^_\$s(\d+)", re.MULTILINE)

KERNEL = {
    "VikyEngineCore",
    "VikyEngineAppleSupport",
    "VikyEngineAppleAudio",
    "VikyEngineAppleTTSSupport",
    "VikyRustCore",
}
RECOGNITION = KERNEL | {"VikyEngineAppleSTTSupport", "VikyRustRecognition"}
TINYASR = {"VikyEngineAppleSTTSupport", "VikyRustTinyASR"}
FLUID = {"FluidAudio", "VikyEngineAppleFluidSupport"}
EXPECTED = {
    "RecognitionConsumer": RECOGNITION | FLUID | {"VikyEngineAppleFluidSTT"},
    "TinyASRConsumer": KERNEL | TINYASR,
    "SpeechConsumer": KERNEL | {"VikyEngineAppleSystemTTS"},
    "MeetingConsumer": KERNEL
    | FLUID
    | {"VikyEngineAppleDiarization", "VikyEngineAppleMeeting", "VikyRustAppleMeeting"},
    "FullConsumer": RECOGNITION
    | TINYASR
    | FLUID
    | {
        "ArgmaxCore",
        "CohereMetal",
        "WhisperKit",
        "VikyEngineAppleCloudSTT",
        "VikyEngineAppleCloudTTS",
        "VikyEngineAppleCohereMetalSTT",
        "VikyEngineAppleDiarization",
        "VikyEngineAppleFluidSTT",
        "VikyEngineAppleFluidTTS",
        "VikyEngineAppleSTT",
        "VikyEngineAppleSystemTTS",
        "VikyEngineAppleWhisperSTT",
    },
}


def linked_modules(executable: Path, built: set[str]) -> set[str]:
    symbols = subprocess.check_output(["nm", "-jU", str(executable)], text=True)
    names = {symbols[match.end() : match.end() + int(match[1])] for match in MANGLED_MODULE.finditer(symbols)}
    return names & built


def main() -> None:
    command = ["swift", "build", "--package-path", str(CONSUMERS), "--show-bin-path"]
    products = Path(subprocess.check_output(command, text=True).strip())
    built = {module.stem for module in products.rglob("*.swiftmodule")}
    failed = False
    for name, expected in EXPECTED.items():
        executable = products / name
        linked = linked_modules(executable, built) - {name}
        if linked != expected:
            print(f"{name}: unexpected modules {sorted(linked - expected)}, missing modules {sorted(expected - linked)}")
            failed = True
        print(f"{name}: {subprocess.check_output([str(executable)], text=True, timeout=60).strip()}")
    if failed:
        raise SystemExit(1)
    print("consumer links: ok")


if __name__ == "__main__":
    main()
