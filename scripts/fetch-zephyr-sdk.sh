#!/usr/bin/env bash
# Assemble the Zephyr SDK 0.17.4 inside the mysbx-embedded sandbox.
#
# The full SDK bundle is ~1.9 GiB with every toolchain; we need only
# RISC-V (esp32c6) plus host tools. The release ships split artifacts:
#   - zephyr-sdk-<ver>_linux-x86_64_minimal.tar.xz  (cmake glue, ~70 MiB)
#   - toolchain_linux-x86_64_riscv64-zephyr-elf.tar.xz (~134 MiB)
#   - hosttools_linux-x86_64.tar.xz (~71 MiB, installs via self-extracting
#     script; needs `xz` and `file`)
#
# The prebuilt binaries are glibc-linked and request
# /lib64/ld-linux-x86-64.so.2, which does not exist in the sandbox
# (bwrap private /dev, no FHS). We patchelf every ELF binary's
# interpreter and rpath onto the nix glibc instead.
#
# Idempotent: skips what is already assembled.
set -euo pipefail

SDK_VER=0.17.4
SDK_DIR="$HOME/.local/share/zephyr-sdk/$SDK_VER"
BASE_URL="https://github.com/zephyrproject-rtos/sdk-ng/releases/download/v$SDK_VER"

if [[ -x "$SDK_DIR/riscv64-zephyr-elf/bin/riscv64-zephyr-elf-gcc" && -d "$SDK_DIR/sysroots" && -f "$SDK_DIR/cmake/Zephyr-sdkConfig.cmake" ]]; then
  echo "zephyr-sdk $SDK_VER already assembled at $SDK_DIR"
  exit 0
fi

# tools not in the profile
XZBIN=$(dirname "$(nix build --no-link --print-out-paths nixpkgs#xz)")/bin
FILEBIN=$(dirname "$(nix build --no-link --print-out-paths nixpkgs#file)")/bin
PATCHELF=$(nix build --no-link --print-out-paths nixpkgs#patchelf)/bin/patchelf
GLIBC=$(nix build --no-link --print-out-paths nixpkgs#glibc)
mkdir -p "$HOME/.local/share/zephyr-sdk"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "==> fetching SDK components (minimal + riscv64 + hosttools)"
curl -sL -o "$TMP/minimal.tar.xz"   "$BASE_URL/zephyr-sdk-$SDK_VER"_linux-x86_64_minimal.tar.xz &
curl -sL -o "$TMP/riscv.tar.xz"     "$BASE_URL/toolchain_linux-x86_64_riscv64-zephyr-elf.tar.xz" &
curl -sL -o "$TMP/hosttools.tar.xz" "$BASE_URL/hosttools_linux-x86_64.tar.xz" &
wait

echo "==> extracting"
PATH="$XZBIN:$PATH" tar -xf "$TMP/minimal.tar.xz" -C "$TMP"
PATH="$XZBIN:$PATH" tar -xf "$TMP/riscv.tar.xz" -C "$TMP"
mkdir -p "$SDK_DIR"
mv "$TMP/zephyr-sdk-$SDK_VER"/* "$SDK_DIR"/

# hosttools: self-extracting installer inside the minimal bundle; run
# the tarball variant directly instead (same content)
PATH="$XZBIN:$PATH" tar -xf "$TMP/hosttools.tar.xz" -C "$TMP"
sh "$TMP/zephyr-sdk-x86_64-hosttools-standalone-0.10.sh" -y -d "$SDK_DIR" <<< /dev/null 2>/dev/null \
  || PATH="$FILEBIN:$XZBIN:$PATH" sh "$SDK_DIR/zephyr-sdk-x86_64-hosttools-standalone-0.10.sh" -y -d "$SDK_DIR"

echo "==> patchelfing ELF binaries (sandbox has no /lib64)"
find "$SDK_DIR" -type f -perm -u+x -o -type f -name '*.so*' | while read -r f; do
  if head -c4 "$f" 2>/dev/null | od -An -tx1 | grep -q '7f 45 4c 46'; then
    "$PATCHELF" --set-interpreter "$GLIBC/lib/ld-linux-x86-64.so.2" \
                --set-rpath "$GLIBC/lib" "$f" 2>/dev/null || true
  fi
done

echo "==> done: $SDK_DIR"
"$SDK_DIR/riscv64-zephyr-elf/bin/riscv64-zephyr-elf-gcc" --version | head -1
