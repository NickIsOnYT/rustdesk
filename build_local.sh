#!/usr/bin/env bash
# Local test-build script for Localdesk (Windows + Android).
#
# Usage:
#   ./build_local.sh            # build both
#   ./build_local.sh windows    # Windows only
#   ./build_local.sh android    # Android only
#
# Outputs:
#   builds/windows/   - full portable app folder (rustdesk.exe + DLLs; the exe
#                      needs its sibling DLLs to run, so the whole Release
#                      directory is copied, not just the .exe)
#   builds/android/   - Localdesk-arm64.apk
#
# Notes:
#   - Android is built WITHOUT the hwcodec feature: hwcodec's build.rs uses a
#     host-side #[cfg(windows)] check, so cross-compiling from Windows tries to
#     compile win.cpp/d3d11.h and fails (upstream bug; CI builds on Linux).
#     Software codecs are used instead.
#   - The Android APK is release-signed with the debug key (same trick as CI)
#     because no release keystore (key.properties) is configured locally.

set -euo pipefail
cd "$(dirname "$0")"

TARGET="${1:-all}"
BUILDS_DIR="builds"
VCPKG_ROOT="${VCPKG_ROOT:-$HOME/vcpkg}"

# The project's pubspec only resolves correctly on the CI-pinned Flutter
# (3.24.5 for Windows x64). Newer Flutter SDKs downgrade freezed/analyzer to
# versions that generate uncompilable *.freezed.dart. Prefer a local
# flutter-3.24.5 checkout; override with FLUTTER=/path/to/flutter.
if [[ -z "${FLUTTER:-}" && -f "$HOME/develop/flutter-3.24.5/bin/flutter.bat" ]]; then
    FLUTTER="$HOME/develop/flutter-3.24.5/bin/flutter"
fi
FLUTTER="${FLUTTER:-flutter}"
if [[ "$FLUTTER" == */* ]]; then
    export PATH="$(dirname "$FLUTTER"):$PATH"
fi

if [[ "$TARGET" != "all" && "$TARGET" != "windows" && "$TARGET" != "android" ]]; then
    echo "usage: $0 [all|windows|android]" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Windows: python build.py --flutter --hwcodec --skip-portable-pack
#   1. builds libs/virtual_display/dylib
#   2. cargo build --lib --release (librustdesk.dll)
#   3. flutter build windows --release
#   4. copies dylib_virtual_display.dll into the Release bundle
# Output: flutter/build/windows/x64/runner/Release/
# ---------------------------------------------------------------------------
build_windows() {
    echo "=== Building Windows ==="

    # scrap's bindgen needs these on Windows: LLVM clang defaults _MSC_VER to
    # 1700 which breaks MSVC/SDK headers, so pass compatibility version and the
    # MSVC + Windows SDK include paths explicitly.
    export BINDGEN_EXTRA_CLANG_ARGS_x86_64_pc_windows_msvc="$(cat <<'EOF'
-isystem "C:/Program Files/LLVM/lib/clang/22/include"
-fms-compatibility-version=19.29
-isystem "C:/Program Files (x86)/Microsoft Visual Studio/2019/Community/VC/Tools/MSVC/14.29.30133/include"
-isystem "C:/Program Files (x86)/Windows Kits/10/Include/10.0.19041.0/ucrt"
-isystem "C:/Program Files (x86)/Windows Kits/10/Include/10.0.19041.0/um"
-isystem "C:/Program Files (x86)/Windows Kits/10/Include/10.0.19041.0/shared"
EOF
)"
    export BINDGEN_EXTRA_CLANG_ARGS_x86_64_pc_windows_msvc="${BINDGEN_EXTRA_CLANG_ARGS_x86_64_pc_windows_msvc//$'\n'/ }"

    # vcpkg provides ffmpeg etc. for the hwcodec feature.
    export VCPKG_ROOT

    python build.py --flutter --hwcodec --skip-portable-pack

    local rel_dir="flutter/build/windows/x64/runner/Release"
    if [[ ! -f "$rel_dir/rustdesk.exe" ]]; then
        echo "error: $rel_dir/rustdesk.exe not found after build" >&2
        exit 1
    fi

    mkdir -p "$BUILDS_DIR/windows"
    rm -rf "$BUILDS_DIR/windows/Localdesk"
    cp -r "$rel_dir" "$BUILDS_DIR/windows/Localdesk"
    echo "Windows build copied to $BUILDS_DIR/windows/Localdesk/"
}

# ---------------------------------------------------------------------------
# Android (arm64): cargo ndk + flutter build apk --split-per-abi
# ---------------------------------------------------------------------------
build_android() {
    echo "=== Building Android (arm64) ==="

    local ndk_home="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-E:/Software/AndroidNDK}}"
    local llvm_bin="$ndk_home/toolchains/llvm/prebuilt/windows-x86_64/bin"
    local sysroot="$ndk_home/toolchains/llvm/prebuilt/windows-x86_64/sysroot"
    if [[ ! -d "$ndk_home" ]]; then
        echo "error: Android NDK not found at $ndk_home (set ANDROID_NDK_HOME)" >&2
        exit 1
    fi
    export ANDROID_NDK_HOME="$ndk_home"
    export ANDROID_NDK_ROOT="$ndk_home"

    # OpenSSL and friends come from the vcpkg arm64-android triplet.
    export VCPKG_ROOT
    export OPENSSL_DIR="$VCPKG_ROOT/installed/arm64-android"
    export OPENSSL_STATIC=1
    export OPENSSL_NO_VENDOR=1

    # bindgen's libclang cannot locate the NDK builtin headers; point it at the
    # NDK sysroot and the LLVM clang resource dir explicitly.
    export BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android="--sysroot=\"$sysroot\" -isystem \"C:/Program Files/LLVM/lib/clang/22/include\""

    # Rust shared library for arm64. --features flutter only (see header note
    # on hwcodec).
    cargo ndk --platform 21 --target aarch64-linux-android build \
        --locked --release --features flutter

    local so="target/aarch64-linux-android/release/liblibrustdesk.so"
    if [[ ! -f "$so" ]]; then
        echo "error: $so not found after cargo ndk build" >&2
        exit 1
    fi

    # Stage the native libs where Gradle expects them (same as CI).
    local jni_dir="flutter/android/app/src/main/jniLibs/arm64-v8a"
    mkdir -p "$jni_dir"
    cp "$so" "$jni_dir/librustdesk.so"
    cp "$sysroot/usr/lib/aarch64-linux-android/libc++_shared.so" "$jni_dir/"

    # No release keystore locally: temporarily sign the release APK with the
    # debug key like CI does, and restore build.gradle afterwards.
    local gradle_file="flutter/android/app/build.gradle"
    sed -i 's/signingConfigs\.release/signingConfigs.debug/g' "$gradle_file"
    restore_gradle() { git checkout -- "$gradle_file" 2>/dev/null || true; }
    trap restore_gradle EXIT

    (cd flutter && "$FLUTTER" build apk --release \
        --target-platform android-arm64 --split-per-abi)

    restore_gradle
    trap - EXIT

    local apk="flutter/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk"
    if [[ ! -f "$apk" ]]; then
        echo "error: $apk not found after flutter build apk" >&2
        exit 1
    fi

    mkdir -p "$BUILDS_DIR/android"
    cp "$apk" "$BUILDS_DIR/android/Localdesk-arm64.apk"
    echo "Android build copied to $BUILDS_DIR/android/Localdesk-arm64.apk"
}

case "$TARGET" in
    windows) build_windows ;;
    android) build_android ;;
    all)     build_windows; build_android ;;
esac
