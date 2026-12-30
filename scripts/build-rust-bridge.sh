#!/usr/bin/env bash
set -euo pipefail

readonly target_triple="aarch64-apple-darwin"
readonly deployment_target="15.0"
readonly profile="release"
readonly library_name="libviky_ffi.a"
readonly framework_name="VikyBridge.xcframework"
readonly fingerprint_name="VikyBridge.fingerprint"
readonly required_symbols=(
  ve_abi ve_create ve_step ve_release ve_close
  ve_arbiter_create ve_arbiter_close
  ve_audio_acquire ve_audio_rebind ve_audio_pause ve_audio_admit ve_audio_revoke ve_audio_release ve_audio_reply_release
  ve_audio_budget_create ve_audio_budget_used ve_audio_budget_close ve_audio_reserve ve_audio_unreserve
  ve_audio_activator_create ve_audio_activator_arm ve_audio_activator_end ve_audio_activator_drained
  ve_audio_activator_clear_pre_roll ve_audio_activator_close
  ve_stt_create ve_stt_step ve_stt_release ve_stt_close ve_stt_encode_audio ve_stt_form_body ve_stt_release_bytes
  ve_tinyasr_open ve_tinyasr_decode ve_tinyasr_close
  ve_speech_create ve_speech_step ve_speech_release ve_speech_close
  ve_speech_plan ve_speech_release_call ve_speech_read_audio ve_speech_release_audio
  ve_meeting_grid_seconds ve_meeting_create ve_meeting_step ve_meeting_close ve_meeting_release
  ve_meeting_transcript_create ve_meeting_transcript_apply ve_meeting_transcript_close
  ve_meeting_pass_create ve_meeting_pass_step ve_meeting_pass_close
  ve_models_create ve_models_begin ve_models_leave ve_models_finish ve_models_release ve_models_close
)
readonly prerequisite="bash scripts/build-rust-bridge.sh"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script_path="$script_dir/$(basename "${BASH_SOURCE[0]}")"
repo_root="$(cd "$script_dir/.." && pwd)"
rust_rel="rust"
headers_rel="Bindings/Swift/Headers"
package_rel="Bindings/Swift"
framework_rel="$package_rel/Artifacts/$framework_name"
fingerprint_rel="$package_rel/Artifacts/$fingerprint_name"
lock_rel="$package_rel/.bridge-build.lock"

rust_dir="$repo_root/$rust_rel"
package_dir="$repo_root/$package_rel"
headers_dir="$repo_root/$headers_rel"
artifacts_dir="$package_dir/Artifacts"
framework_path="$repo_root/$framework_rel"
fingerprint_path="$repo_root/$fingerprint_rel"
lock_path="$repo_root/$lock_rel"
target_dir="$rust_dir/target"

stage_dir=""
fingerprint=""
stale_reason=""
rustc_info=""
cargo_info=""
xcode_info=""
built_library=""

usage() {
  cat <<'EOF'
Usage: bash scripts/build-rust-bridge.sh [--check | --force]

Builds Bindings/Swift/Artifacts/VikyBridge.xcframework from the viky-ffi crate in rust/
for aarch64-apple-darwin. With no option, builds only when the artifact is missing or stale.

  --check  Build nothing. Exit 0 when the artifact is current, 1 when it is missing or stale.
  --force  Rebuild even when the artifact is current.
EOF
}

log() {
  printf 'bridge: %s\n' "$*"
}

die() {
  printf 'bridge: error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "$stage_dir" ]]; then
    rm -rf "$stage_dir"
  fi
}

require_environment() {
  local tool required
  if [[ "$(uname -s)" != "Darwin" ]]; then
    die "the XCFramework builds only on macOS; this host is $(uname -s)"
  fi
  for tool in git cargo rustc xcodebuild shasum nm python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      die "missing tool '$tool'; install Xcode, Python 3 and Rust (https://rustup.rs), then rerun: $prerequisite"
    fi
  done
  if ! git -C "$repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    die "$repo_root is not a Git work tree; the build fingerprint reads its sources through Git"
  fi
  for required in \
    "$rust_rel/Cargo.toml" "$rust_rel/Cargo.lock" \
    "$headers_rel/VikyBridge.h" "$headers_rel/module.modulemap" \
    "$headers_rel/VikyAudio.h" "$headers_rel/VikyRecognition.h" "$headers_rel/VikySpeech.h" \
    "$headers_rel/VikyMeeting.h" "$headers_rel/VikyModels.h"; do
    if [[ ! -f "$repo_root/$required" ]]; then
      die "missing $required; run from an Engine checkout that carries the Rust workspace and Swift bridge headers"
    fi
  done
  if ! grep -Eq 'module[[:space:]]+VikyBridge' "$headers_dir/module.modulemap"; then
    die "$headers_rel/module.modulemap must declare module VikyBridge"
  fi
  if [[ ! -d "$package_dir" || ! -w "$package_dir" ]]; then
    die "$package_rel is not a writable directory"
  fi
}

collect_toolchain() {
  rustc_info="$(rustc -vV)" || die "rustc cannot run in $rust_rel; check rust-toolchain.toml and rustup"
  cargo_info="$(cargo -V)" || die "cargo cannot run in $rust_rel; check rust-toolchain.toml and rustup"
  xcode_info="$(xcodebuild -version | tr '\n' ' ')" ||
    die "xcodebuild is unavailable; install Xcode and select it with xcode-select"
}

hash_stdin() {
  shasum -a 256 | cut -d ' ' -f 1
}

hash_sources() {
  local path digest
  git -C "$repo_root" ls-files -z --cached --others --exclude-standard -- "$rust_rel" "$headers_rel" |
    LC_ALL=C sort -zu |
    while IFS= read -r -d '' path; do
      if [[ -f "$repo_root/$path" ]]; then
        digest="$(hash_stdin < "$repo_root/$path")" || exit 1
        printf '%s  %s\n' "$digest" "$path"
      fi
    done
}

build_environment() {
  env | LC_ALL=C sort | grep -E '^(RUSTFLAGS|CARGO_ENCODED_RUSTFLAGS|CARGO_BUILD_RUSTFLAGS|CARGO_PROFILE_[A-Z0-9_]+|SDKROOT|DEVELOPER_DIR)=' || true
}

compute_fingerprint() {
  local script_hash source_hashes environment
  script_hash="$(hash_stdin < "$script_path")" || die "cannot hash $script_path"
  source_hashes="$(hash_sources)" || die "cannot list or hash the sources under $rust_rel and $headers_rel"
  environment="$(build_environment)"
  fingerprint="$(
    {
      printf 'script %s\n' "$script_hash"
      printf 'target %s\nprofile %s\ndeployment %s\n' "$target_triple" "$profile" "$deployment_target"
      printf 'rustc\n%s\n' "$rustc_info"
      printf 'cargo %s\n' "$cargo_info"
      printf 'xcode %s\n' "$xcode_info"
      printf 'environment\n%s\n' "$environment"
      printf 'sources\n%s\n' "$source_hashes"
    } | hash_stdin
  )" || die "cannot compute the build fingerprint"
  if [[ ! "$fingerprint" =~ ^[0-9a-f]{64}$ ]]; then
    die "the build fingerprint is malformed: '$fingerprint'"
  fi
}

evaluate_artifact() {
  local recorded
  stale_reason=""
  if [[ ! -d "$framework_path" ]]; then
    stale_reason="$framework_rel does not exist"
  elif [[ ! -f "$fingerprint_path" ]]; then
    stale_reason="$fingerprint_rel does not exist, so $framework_rel cannot be trusted"
  else
    recorded="$(<"$fingerprint_path")"
    if [[ "$recorded" != "$fingerprint" ]]; then
      stale_reason="Rust sources, headers, lock, toolchain or build settings changed since $framework_rel was built"
    fi
  fi
}

hold_build_lock() {
  if [[ -n "${VIKY_BRIDGE_LOCK_HELD:-}" ]]; then
    return 0
  fi
  export VIKY_BRIDGE_LOCK_HELD=1
  exec python3 -I - "$lock_path" "$BASH" "$script_path" "$@" <<'PY'
import fcntl
import os
import sys

lock_path, *command = sys.argv[1:]
descriptor = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o644)
try:
    fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(f"bridge: error: another bridge build holds {lock_path}; wait for it to finish, then rerun")
os.set_inheritable(descriptor, True)
os.execv(command[0], ["bash", *command[1:]])
PY
}

swap_directories() {
  python3 -I - "$1" "$2" <<'PY'
import ctypes
import errno
import os
import sys

RENAME_SWAP = 0x2
RENAME_EXCL = 0x4

source, destination = (os.fsencode(path) for path in sys.argv[1:3])
renamex_np = ctypes.CDLL(None, use_errno=True).renamex_np
renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
renamex_np.restype = ctypes.c_int


def attempt(flags):
    if renamex_np(source, destination, flags) == 0:
        return 0
    return ctypes.get_errno()


code = attempt(RENAME_SWAP)
if code == errno.ENOENT:
    code = attempt(RENAME_EXCL)
    if code == errno.EEXIST:
        code = attempt(RENAME_SWAP)
if code:
    sys.exit(f"renamex_np could not publish the artifacts: {os.strerror(code)}")
PY
}

require_target_installed() {
  local sysroot
  sysroot="$(rustc --print sysroot)" || die "rustc cannot report its sysroot"
  if [[ ! -d "$sysroot/lib/rustlib/$target_triple" ]]; then
    die "the Rust target $target_triple is not installed; run: rustup target add $target_triple"
  fi
}

compile_library() {
  local library symbols symbol
  log "compiling viky-ffi for $target_triple ($profile, macOS $deployment_target)"
  cargo build \
    --manifest-path "$rust_dir/Cargo.toml" \
    -p viky-ffi \
    --locked \
    --profile "$profile" \
    --target "$target_triple" \
    --target-dir "$target_dir" ||
    die "cargo could not build viky-ffi; see the output above"
  library="$target_dir/$target_triple/$profile/$library_name"
  if [[ ! -f "$library" ]]; then
    die "cargo did not produce $library_name; viky-ffi must declare crate-type = [\"staticlib\"]"
  fi
  symbols="$(nm --no-llvm-bc -gU "$library")" || die "nm cannot read $library_name"
  for symbol in "${required_symbols[@]}"; do
    if ! grep -Eq " T _${symbol}\$" <<<"$symbols"; then
      die "$library_name does not export $symbol; compare viky-ffi with the declarations in $headers_rel"
    fi
  done
  built_library="$library"
}

package_framework() {
  log "packaging $framework_name"
  mkdir "$stage_dir/Artifacts"
  xcodebuild -create-xcframework \
    -library "$built_library" \
    -headers "$headers_dir" \
    -output "$stage_dir/Artifacts/$framework_name" ||
    die "xcodebuild could not create the XCFramework"
  if [[ ! -f "$stage_dir/Artifacts/$framework_name/Info.plist" ]]; then
    die "xcodebuild reported success but $framework_name has no Info.plist"
  fi
  printf '%s\n' "$fingerprint" > "$stage_dir/Artifacts/$fingerprint_name"
}

publish_artifacts() {
  swap_directories "$stage_dir/Artifacts" "$artifacts_dir" || die "cannot publish $package_rel/Artifacts"
  if [[ ! -f "$framework_path/Info.plist" || ! -f "$fingerprint_path" ]]; then
    die "$package_rel/Artifacts is incomplete after publishing"
  fi
}

main() {
  local mode="build"
  if [[ $# -gt 1 ]]; then
    usage >&2
    exit 2
  fi
  case "${1:-}" in
    "") ;;
    --check) mode="check" ;;
    --force) mode="force" ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac

  trap 'exit 1' HUP INT TERM
  trap cleanup EXIT

  require_environment
  if [[ "$mode" != "check" ]]; then
    hold_build_lock "$@"
  fi
  cd "$rust_dir"
  collect_toolchain
  compute_fingerprint
  evaluate_artifact

  if [[ "$mode" == "check" ]]; then
    if [[ -n "$stale_reason" ]]; then
      printf 'bridge: stale: %s\n' "$stale_reason" >&2
      printf 'bridge: from the Engine checkout root, run: %s\n' "$prerequisite" >&2
      exit 1
    fi
    log "$framework_rel is current (${fingerprint:0:12})"
    return 0
  fi

  if [[ "$mode" == "build" && -z "$stale_reason" ]]; then
    log "$framework_rel is current (${fingerprint:0:12}); pass --force to rebuild"
    return 0
  fi
  if [[ -n "$stale_reason" ]]; then
    log "rebuilding: $stale_reason"
  else
    log "rebuilding: --force"
  fi

  require_target_installed
  export MACOSX_DEPLOYMENT_TARGET="$deployment_target"
  stage_dir="$(mktemp -d "$package_dir/.bridge-stage.XXXXXX")" || die "cannot create a staging directory in $package_rel"
  compile_library
  package_framework
  publish_artifacts
  log "built $framework_rel (${fingerprint:0:12})"
}

main "$@"
