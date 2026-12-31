#!/usr/bin/env bash
# Local test-build script for Localdesk (Windows + Android).
#
# Usage:
#   ./build_local.sh            # build both
#   ./build_local.sh windows    # Windows only
#   ./build_local.sh android    # Android only
#
# Outputs:
#   builds/windows/   - full portable app folder (Localdesk.exe + DLLs; the exe
#                      needs its sibling DLLs to run, so the whole Release
#                      directory is copied, not just the .exe) plus, when the
#                      portable packer deps are available, Localdesk-<ver>-install.exe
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
    if [[ ! -f "$rel_dir/Localdesk.exe" ]]; then
        echo "error: $rel_dir/Localdesk.exe not found after build" >&2
        exit 1
    fi

    mkdir -p "$BUILDS_DIR/windows"
    rm -rf "$BUILDS_DIR/windows/Localdesk"
    cp -r "$rel_dir" "$BUILDS_DIR/windows/Localdesk"
    echo "Windows build copied to $BUILDS_DIR/windows/Localdesk/"

    # Best-effort: also package the self-extracting installer. Needs the
    # portable packer's python deps; a failure here is non-fatal because the
    # Release bundle above is already usable.
    local version
    version="$(grep -m1 '^version' Cargo.toml | sed 's/.*"\([^"]*\)".*/\1/')"
    if (cd libs/portable && python generate.py \
            -f "../../$rel_dir" -o . \
            -e "../../$rel_dir/Localdesk.exe" >/dev/null); then
        local installer="Localdesk-${version}-install.exe"
        if [[ -f target/release/rustdesk-portable-packer.exe ]]; then
            mv -f target/release/rustdesk-portable-packer.exe "$installer"
            cp "$installer" "$BUILDS_DIR/windows/"
            echo "Installer copied to $BUILDS_DIR/windows/$installer"
        fi
    else
        echo "warning: portable installer packaging failed; Release bundle is still usable" >&2
    fi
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

    # OpenSSL comes from the vcpkg arm64-android triplet. Its objects
    # reference a few symbols missing from bionic at --platform 21
    # (stdin/stderr, __*_chk); getrandom_shim.o below covers those.
    export VCPKG_ROOT
    export OPENSSL_DIR="$VCPKG_ROOT/installed/arm64-android"
    export OPENSSL_STATIC=1
    export OPENSSL_NO_VENDOR=1

    # libsodium-sys's build script picks its prebuilt MSVC lib whenever the
    # *host* is Windows (cfg!(windows) bug, same class as hwcodec), so
    # cross-compiling to Android would link a Windows .lib. Point it at the
    # arm64 libsodium.a built by `vcpkg install libsodium:arm64-android`.
    local syslibs="$PWD/target/android-syslibs"
    if [[ ! -f "$syslibs/libsodium.a" ]]; then
        echo "error: $syslibs/libsodium.a missing; run:" >&2
        echo "  cd ~/vcpkg && ./vcpkg install libsodium:arm64-android" >&2
        echo "  then copy installed/arm64-android/lib/libsodium.a there" >&2
        exit 1
    fi
    export SODIUM_LIB_DIR="$syslibs"

    # getrandom() only exists in bionic from API 28; the vcpkg libsodium.a
    # (and std) reference it even at --platform 21. Link a small shim that
    # wraps the syscall with a /dev/urandom fallback. Target-scoped rustflags
    # keep it off the host (build-script/proc-macro) link.
    local shim_c="$syslibs/getrandom_shim.c"
    local shim_o="$syslibs/getrandom_shim.o"
    if [[ ! -f "$shim_c" ]]; then
        cat > "$shim_c" <<'EOF'
#define _GNU_SOURCE
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <string.h>
#include <stdio.h>

/* bionic exposes stdin/stdout/stderr as macros over __sF; the OpenSSL
 * objects reference them as real symbols instead. */
#undef stdin
#undef stdout
#undef stderr

/*
 * Backports for symbols missing from bionic at --platform 21:
 *
 * - getrandom() was added in API 28. Wrap the raw syscall with a
 *   /dev/urandom fallback for kernels older than 3.17.
 * - stdin/stdout/stderr globals were added in API 28 (referenced only by
 *   OpenSSL's UI code, which is never exercised).
 * - __poll_chk / __memchr_chk are fortify wrappers emitted by the vcpkg
 *   Android OpenSSL build; pass through to the real functions.
 */

ssize_t getrandom(void *buf, size_t buflen, unsigned int flags)
{
    long ret = syscall(__NR_getrandom, buf, buflen, flags);
    if (ret >= 0 || errno != ENOSYS) {
        return ret;
    }

    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return -1;
    }

    char *p = buf;
    size_t remaining = buflen;
    while (remaining > 0) {
        ssize_t n = read(fd, p, remaining);
        if (n <= 0) {
            int saved = errno;
            close(fd);
            errno = saved;
            return -1;
        }
        p += n;
        remaining -= n;
    }
    close(fd);
    return (ssize_t)buflen;
}

FILE *stdin;
FILE *stdout;
FILE *stderr;

int __poll_chk(struct pollfd *fds, nfds_t nfds, int timeout, size_t fdssize)
{
    (void)fdssize;
    return poll(fds, nfds, timeout);
}

void *__memchr_chk(const void *s, int c, size_t n, size_t slen)
{
    (void)slen;
    return memchr(s, c, n);
}
EOF
    fi
    if [[ ! -f "$shim_o" ]]; then
        "$ndk_home/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android21-clang.cmd" \
            -O2 -c "$shim_c" -o "$shim_o"
    fi
    export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="-C link-arg=$(cygpath -m "$shim_o")"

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
    restore_gradle() { git checkout -- flutter/android/app/build.gradle 2>/dev/null || true; }
    trap restore_gradle EXIT

    # Android Studio's bundled JBR (Java 25) is too new for this project's
    # Gradle 8.11, and Flutter prefers it over JAVA_HOME, so point the
    # Flutter tool at a JDK 17 via --jdk-dir (JDK17= overrides the path).
    local jdk17="${JDK17:-/c/Users/nicks/AppData/Local/Programs/Eclipse Adoptium/jdk-17.0.19.10-hotspot}"
    if [[ -x "$jdk17/bin/java.exe" ]]; then
        "$FLUTTER" config --jdk-dir "$(cygpath -m "$jdk17")" >/dev/null
        export JAVA_HOME="$(cygpath -m "$jdk17")"
    fi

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
