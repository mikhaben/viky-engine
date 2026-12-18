import io
import plistlib
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from swift_package_imports import check_direct_imports, package_json


def write(directory: Path, name: str, text: str) -> None:
    path = directory / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


class PackageImportsTest(unittest.TestCase):
    def test_binary_product_grants_its_exported_module_name(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch) / "engine"
            vendor = root.parent / "vendor"
            write(vendor, "Package.swift", """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Vendor",
    products: [
        .library(name: "WrapperKit", targets: ["Wrapper"]),
        .library(name: "BinaryKit", targets: ["NativeArchive"])
    ],
    targets: [
        .target(name: "Wrapper", dependencies: ["NativeArchive"]),
        .binaryTarget(name: "NativeArchive", path: "NativeArchive.xcframework")
    ]
)
""")
            write(vendor, "Sources/Wrapper/Empty.swift", "")
            artifact = vendor / "NativeArchive.xcframework"
            slice_path = artifact / "macos-arm64"
            write(slice_path, "include/CNemoTextProcessing/module.modulemap", """
/* module Foundation { } */
module CNemoTextProcessing {
    header "fixture.h"
    module AudioToolbox {}
    export *
}
""")
            write(slice_path, "include/CNemoTextProcessing/fixture.h", "")
            (slice_path / "libNativeArchive.a").write_bytes(b"!<arch>\n")
            (artifact / "Info.plist").write_bytes(plistlib.dumps({
                "XCFrameworkFormatVersion": "1.0",
                "AvailableLibraries": [{
                    "LibraryIdentifier": "macos-arm64",
                    "LibraryPath": "libNativeArchive.a",
                    "HeadersPath": "include",
                    "SupportedArchitectures": ["arm64"],
                    "SupportedPlatform": "macos",
                }],
            }))
            write(root, "Package.swift", """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Engine",
    dependencies: [.package(path: "../vendor")],
    targets: [
        .target(name: "Direct", dependencies: [.product(name: "BinaryKit", package: "vendor")]),
        .target(name: "Adapter", dependencies: [.product(name: "WrapperKit", package: "vendor")]),
        .target(name: "App", dependencies: ["Adapter"])
    ]
)
""")
            write(root, "Sources/Direct/Imports.swift", "import CNemoTextProcessing\n")
            write(root, "Sources/Adapter/Imports.swift", "import Wrapper\n")
            write(root, "Sources/App/Imports.swift", "import Adapter\nimport Foundation\nimport AudioToolbox\n")
            manifest = package_json(root, "dump-package")
            check_direct_imports(root, manifest)

            write(root, "Sources/Adapter/Imports.swift", "import CNemoTextProcessing\n")
            write(
                root,
                "Sources/App/Imports.swift",
                "import CNemoTextProcessing\nimport Foundation\nimport AudioToolbox\n",
            )
            output = io.StringIO()
            with redirect_stdout(output), self.assertRaises(SystemExit) as failure:
                check_direct_imports(root, manifest)
            self.assertEqual(failure.exception.code, 1)
            self.assertCountEqual(
                output.getvalue().splitlines(),
                [
                    "Sources/Adapter/Imports.swift:1: Adapter imports CNemoTextProcessing without a direct dependency",
                    "Sources/App/Imports.swift:1: App imports CNemoTextProcessing without a direct dependency",
                ],
            )

    def test_only_direct_product_members_can_be_imported(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch) / "engine"
            vendor = root.parent / "vendor"
            leaf = root.parent / "leaf"
            write(leaf, "Package.swift", """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Leaf",
    products: [.library(name: "LeafKit", targets: ["LeafModule"])],
    targets: [.target(name: "LeafModule")]
)
""")
            write(leaf, "Sources/LeafModule/Empty.swift", "")
            write(vendor, "Package.swift", """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Vendor",
    products: [.library(name: "VendorKit", targets: ["Vendor-API", "VendorExtras"])],
    dependencies: [.package(path: "../leaf")],
    targets: [
        .target(name: "Vendor-API", dependencies: [
            "VendorInternal", .product(name: "LeafKit", package: "leaf")
        ]),
        .target(name: "VendorExtras"),
        .target(name: "VendorInternal")
    ]
)
""")
            for name in ("Vendor-API", "VendorExtras", "VendorInternal"):
                write(vendor, f"Sources/{name}/Empty.swift", "")
            write(root, "Package.swift", """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Engine",
    dependencies: [.package(path: "../vendor")],
    targets: [
        .target(name: "Adapter", dependencies: [
            .product(name: "VendorKit", package: "vendor", moduleAliases: ["VendorExtras": "AliasedExtras"])
        ]),
        .target(name: "App", dependencies: ["Adapter"]),
        .testTarget(name: "AppTests", dependencies: ["App"])
    ]
)
""")
            write(root, "Sources/Adapter/Imports.swift", "import Vendor_API\nimport AliasedExtras\nimport Foundation\n")
            write(root, "Sources/App/Imports.swift", "import Adapter\nimport AudioToolbox\n")
            write(root, "Tests/AppTests/Imports.swift", "@testable import App\n")
            manifest = package_json(root, "dump-package")
            check_direct_imports(root, manifest)

            write(root, "Sources/Adapter/Imports.swift", "import VendorInternal\nimport LeafModule\n")
            write(root, "Sources/App/Imports.swift", "@_exported import Vendor_API\nimport AliasedExtras\n")
            write(
                root,
                "Tests/AppTests/Imports.swift",
                "#if canImport(Vendor_API)\n@testable import Vendor_API\n#endif\nimport Adapter\n",
            )
            output = io.StringIO()
            with redirect_stdout(output), self.assertRaises(SystemExit) as failure:
                check_direct_imports(root, manifest)
            self.assertEqual(failure.exception.code, 1)
            self.assertCountEqual(
                output.getvalue().splitlines(),
                [
                    "Sources/Adapter/Imports.swift:1: Adapter imports VendorInternal without a direct dependency",
                    "Sources/Adapter/Imports.swift:2: Adapter imports LeafModule without a direct dependency",
                    "Sources/App/Imports.swift:1: App imports Vendor_API without a direct dependency",
                    "Sources/App/Imports.swift:2: App imports AliasedExtras without a direct dependency",
                    "Tests/AppTests/Imports.swift:2: AppTests imports Vendor_API without a direct dependency",
                    "Tests/AppTests/Imports.swift:4: AppTests imports Adapter without a direct dependency",
                ],
            )


if __name__ == "__main__":
    unittest.main()
