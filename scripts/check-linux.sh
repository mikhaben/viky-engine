#!/usr/bin/env bash
set -euo pipefail

readonly image="rust:1.89-bookworm"
readonly deadline_seconds=2400

usage() {
  cat <<'EOF'
Usage: bash scripts/check-linux.sh [arm64] [amd64]

Runs the Rust modules in Debian containers, by default on both architectures. The daemon fixture
runs before any ALSA package is installed. The source tree is mounted read-only.
Set VIKY_TINYASR_MODEL_DIR and VIKY_TINYASR_AUDIO to also recognize speech with a real pack.
EOF
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
container=""

cleanup() {
  if [ -n "$container" ]; then
    docker rm --force "$container" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

check() {
  local arch="$1"
  container="viky-linux-$arch-$$"
  local options=(
    --rm --name "$container" --platform "linux/$arch"
    --volume "$repo_root:/source:ro"
    --env CARGO_TARGET_DIR=/build --env CARGO_PROFILE_DEV_DEBUG=0
  )
  if [ -n "${CARGO_BUILD_JOBS:-}" ]; then
    options+=(--env CARGO_BUILD_JOBS)
  fi
  if [ -n "${VIKY_TINYASR_MODEL_DIR:-}" ] && [ -n "${VIKY_TINYASR_AUDIO:-}" ]; then
    options+=(
      --volume "$VIKY_TINYASR_MODEL_DIR:/model:ro" --volume "$VIKY_TINYASR_AUDIO:/audio.wav:ro"
      --env VIKY_TINYASR_MODEL_DIR=/model --env VIKY_TINYASR_AUDIO=/audio.wav
    )
  fi
  echo "linux $arch: starting"
  docker run "${options[@]}" "$image" timeout "$deadline_seconds" bash -euo pipefail -c '
    if [ -n "$(find /usr -name asoundlib.h -o -name "libasound.so*")" ]; then
      echo "ALSA is already installed, so this image cannot prove that the daemon works without it" >&2
      exit 1
    fi
    rustc -vV
    cd /source/Tests/PackageFixtures/RustNative/daemon
    cargo run --locked
    if readelf -d /build/debug/viky-daemon-fixture | grep asound; then
      echo "the daemon fixture links ALSA" >&2
      exit 1
    fi
    apt-get -qq update
    apt-get -qq install --yes --no-install-recommends libasound2-dev pkg-config >/dev/null
    cd /source/Tests/PackageFixtures/RustNative/desktop
    cargo run --locked
    cd /source/rust
    cargo test --workspace --locked --features viky-cli/local,viky-tinyasr/install
  '
  container=""
  echo "linux $arch: ok"
}

architectures=("$@")
if [ ${#architectures[@]} -eq 0 ]; then
  architectures=(arm64 amd64)
fi
for arch in "${architectures[@]}"; do
  case "$arch" in
    arm64 | amd64) ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
done
for arch in "${architectures[@]}"; do
  check "$arch"
done
