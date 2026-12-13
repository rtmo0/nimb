#!/usr/bin/env bash
# Builds build/WBE.xcframework: libwbe.a for macOS on Apple Silicon (arm64),
# with crates/wbe/include as headers.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build"
WORK="$OUT/slices"
HEADERS="$ROOT/crates/wbe/include"
export MACOSX_DEPLOYMENT_TARGET=26.0

MAC_ARM=aarch64-apple-darwin
SLICES="macos-arm64"
TARGETS=("$MAC_ARM")

# Run cargo through rustup: a Homebrew cargo or rustc on PATH has no std for
# the targets added through rustup.
TOOLCHAIN="${WBE_TOOLCHAIN:-1.98}"
# An earlier local build is reused when nothing that goes into the library changed.
STAMP="$OUT/WBE.xcframework.inputs"
inputs="$(cd "$ROOT" && { echo "$TOOLCHAIN"; echo "$SLICES"; find Cargo.toml Cargo.lock crates scripts/build-xcframework.sh -type f -print0 | sort -z | xargs -0 shasum; } | shasum | cut -d' ' -f1)"
if [[ -d "$OUT/WBE.xcframework" && "$(cat "$STAMP" 2>/dev/null)" == "$inputs" ]]; then
    echo "WBE.xcframework is current ($SLICES)"
    exit 0
fi

export PATH="$HOME/.cargo/bin:$PATH"
command -v rustup >/dev/null || { echo "rustup is required: https://rustup.rs" >&2; exit 1; }
if ! rustup toolchain list | grep -q "^${TOOLCHAIN}"; then
    rustup toolchain install "$TOOLCHAIN" --profile minimal
fi
INSTALLED_TARGETS="$(rustup target list --toolchain "$TOOLCHAIN" --installed)"
MISSING_TARGETS=()
for target in "${TARGETS[@]}"; do
    if ! grep -qx "$target" <<< "$INSTALLED_TARGETS"; then
        MISSING_TARGETS+=("$target")
    fi
done
if [[ "${#MISSING_TARGETS[@]}" -gt 0 ]]; then
    rustup target add --toolchain "$TOOLCHAIN" "${MISSING_TARGETS[@]}"
fi

# Build all requested targets in one cargo invocation so build scripts and
# proc-macros compile once and target builds pipeline across CPU cores.
TARGET_ARGS=()
for target in "${TARGETS[@]}"; do
    TARGET_ARGS+=(--target "$target")
done
rustup run "$TOOLCHAIN" cargo build --release --manifest-path "$ROOT/Cargo.toml" -p wbe --lib "${TARGET_ARGS[@]}"

lib_path() { echo "$ROOT/target/$1/release/libwbe.a"; }

rm -rf "$WORK" "$OUT/WBE.xcframework"
mkdir -p "$WORK/macos"
cp "$(lib_path "$MAC_ARM")" "$WORK/macos/libwbe.a"
strip -S "$WORK/macos/libwbe.a"

xcodebuild -create-xcframework \
    -library "$WORK/macos/libwbe.a" -headers "$HEADERS" \
    -output "$OUT/WBE.xcframework"

du -h "$WORK"/*/libwbe.a
echo "$inputs" > "$STAMP"
