.PHONY: check package-layout check-consumers check-release-links format-check swift-lint support-lint rust-check rust-fixtures bridge bridge-check bridge-test

RUST_SCENARIOS := turn audio cloud meeting
BRIDGE_SCENARIOS := turn socket overlap activation pressure transcript speech meeting models
BRIDGE_PACKAGE := Bindings/Swift
RUST_FIXTURES := Tests/PackageFixtures/RustNative

check: package-layout format-check swift-lint support-lint
	$(MAKE) rust-check
	$(MAKE) rust-fixtures
	$(MAKE) bridge
	VIKY_DIARIZATION_PROBE=0 swift test --disable-automatic-resolution --explicit-target-dependency-import-check error --no-parallel
	$(MAKE) check-consumers
	$(MAKE) bridge-test

package-layout:
	python3 scripts/check-package-layout.py
	python3 scripts/test-package-layout.py

check-consumers:
	cp Package.resolved Tests/PackageFixtures/IndependentProducts/Package.resolved
	swift build --package-path Tests/PackageFixtures/IndependentProducts --disable-automatic-resolution --explicit-target-dependency-import-check error
	cp Package.resolved Tests/PackageFixtures/RustConsumers/Package.resolved
	swift build --package-path Tests/PackageFixtures/RustConsumers --disable-automatic-resolution --explicit-target-dependency-import-check error
	python3 scripts/check-consumer-links.py

check-release-links: bridge
	cp Package.resolved Tests/PackageFixtures/RustConsumers/Package.resolved
	swift build -c release --package-path Tests/PackageFixtures/RustConsumers --disable-automatic-resolution --explicit-target-dependency-import-check error
	python3 scripts/check-release-links.py

rust-check:
	python3 scripts/check-rust-source.py
	python3 scripts/generate-tinyasr-catalog.py --check
	cd rust && cargo fmt --check
	cd rust && cargo clippy --workspace --all-targets --locked --features viky-cli/local,viky-tinyasr/install -- -D warnings
	cd rust && cargo test --locked -p viky-stt -p viky-tts -p viky-meeting -p viky-tinyasr
	cd rust && cargo test --workspace --locked --features viky-cli/local,viky-tinyasr/install
	cd rust && for scenario in $(RUST_SCENARIOS); do cargo run --locked -p viky-cli -- $$scenario || exit 1; done

rust-fixtures:
	cd $(RUST_FIXTURES)/daemon && cargo fmt --check
	cd $(RUST_FIXTURES)/daemon && cargo clippy --locked -- -D warnings
	cargo run --locked --manifest-path $(RUST_FIXTURES)/daemon/Cargo.toml

bridge:
	bash scripts/build-rust-bridge.sh

bridge-check:
	bash scripts/build-rust-bridge.sh --check

bridge-test: bridge-check
	swift test --package-path $(BRIDGE_PACKAGE) --explicit-target-dependency-import-check error
	for scenario in $(BRIDGE_SCENARIOS); do swift run --package-path $(BRIDGE_PACKAGE) --explicit-target-dependency-import-check error VikyProbe $$scenario || exit 1; done

format-check:
	git ls-files -z --cached --others --exclude-standard '*.swift' | xargs -0 swift format lint --strict

swift-lint:
	python3 scripts/check-swift-source.py

support-lint:
	ruff check --no-cache scripts
	shellcheck scripts/*.sh
	actionlint -shellcheck shellcheck
