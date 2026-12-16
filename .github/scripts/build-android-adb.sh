#!/usr/bin/env bash
#
# Cross-compile Android arm64 adb using nmeum/android-tools.
#
# The adb executable is renamed to libadb.so to be placed in jniLibs and
# executed directly from nativeLibraryDir at runtime. Since nmeum/android-tools
# is designed for desktop Linux/macOS packaging rather than Android targets,
# this script performs three steps:
#
#   1. Statically builds nmeum's dependencies for Android arm64 (brotli/lz4/zstd/pcre2/protobuf);
#   2. Applies Termux's Android compatibility patches to nmeum's source (works out of the box on API 30+);
#   3. Builds only the adb target with the NDK and verifies that the final binary only links against Android system libraries.
#
# Output: $OUTPUT_DIR/libadb.so (AArch64 PIE executable, stripped).
#
# Overridable environment variables:
#   ANDROID_NDK_HOME         Path to NDK; auto-detected from ANDROID_SDK_ROOT/ndk if unset.
#   ANDROID_SDK_ROOT         Falls back to ANDROID_HOME if unset.
#   ANDROID_NDK_VERSION      Expected NDK version (default: 29.0.14206865).
#   ANDROID_API_LEVEL        Target Android API level (default: 30).
#   WORK_DIR                 Intermediate build directory (default: <repo>/build-adb-nmeum).
#   OUTPUT_DIR               Output directory (default: <repo>/out).
#   PROTOC / CMAKE / NINJA / PKG_CONFIG_BIN  Override host tools (for local testing).
#   FORCE_REBUILD_DEPS=1     Ignore dependency build cache and force rebuild.
#
set -euo pipefail

REPO_ROOT="${GITHUB_WORKSPACE:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
ANDROID_API_LEVEL="${ANDROID_API_LEVEL:-30}"
ANDROID_NDK_VERSION="${ANDROID_NDK_VERSION:-29.0.14206865}"

resolve_sha256() {
    local current_ver="$1" default_ver="$2" default_sha="$3" override_sha="${4:-}"
    if [[ -n "$override_sha" ]]; then
        printf '%s' "$override_sha"
    elif [[ "$current_ver" == "$default_ver" ]]; then
        printf '%s' "$default_sha"
    else
        printf ''
    fi
}

# Pin default versions and checksums to ensure reproducible CI builds.
ANDROID_TOOLS_VERSION="${ANDROID_TOOLS_VERSION:-37.0.1}"
ANDROID_TOOLS_SHA256="$(resolve_sha256 "$ANDROID_TOOLS_VERSION" "37.0.1" "bf9647dd9cdfebf9540765c075c002b4a562bae911d226ef47be4db38a37cc03" "${ANDROID_TOOLS_SHA256:-}")"

BROTLI_VERSION="${BROTLI_VERSION:-1.1.0}"
BROTLI_SHA256="$(resolve_sha256 "$BROTLI_VERSION" "1.1.0" "e720a6ca29428b803f4ad165371771f5398faba397edf6778837a18599ea13ff" "${BROTLI_SHA256:-}")"

LZ4_VERSION="${LZ4_VERSION:-1.10.0}"
LZ4_SHA256="$(resolve_sha256 "$LZ4_VERSION" "1.10.0" "537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b" "${LZ4_SHA256:-}")"

ZSTD_VERSION="${ZSTD_VERSION:-1.5.7}"
ZSTD_SHA256="$(resolve_sha256 "$ZSTD_VERSION" "1.5.7" "37d7284556b20954e56e1ca85b80226768902e2edabd3b649e9e72c0c9012ee3" "${ZSTD_SHA256:-}")"

PCRE2_VERSION="${PCRE2_VERSION:-10.44}"
PCRE2_SHA256="$(resolve_sha256 "$PCRE2_VERSION" "10.44" "86b9cb0aa3bcb7994faa88018292bc704cdbb708e785f7c74352ff6ea7d3175b" "${PCRE2_SHA256:-}")"

PROTOBUF_TAG="${PROTOBUF_TAG:-21.12}"
PROTOBUF_VERSION="${PROTOBUF_VERSION:-3.${PROTOBUF_TAG}}"
PROTOBUF_SHA256="$(resolve_sha256 "$PROTOBUF_TAG" "21.12" "4eab9b524aa5913c6fffb20b2a8abf5ef7f95a80bc0701f3a6dbb4c607f73460" "${PROTOBUF_SHA256:-}")"
PROTOC_LINUX_SHA256="$(resolve_sha256 "$PROTOBUF_TAG" "21.12" "3a4c1e5f2516c639d3079b1586e703fc7bcfa2136d58bda24d1d54f949c315e8" "${PROTOC_LINUX_SHA256:-}")"

GTEST_VERSION="${GTEST_VERSION:-1.14.0}"
GTEST_PROD_SHA256="$(resolve_sha256 "$GTEST_VERSION" "1.14.0" "3c6301ef533db8686e474dd5a0de4d98a31cbb630e2273f712472d1be25aa261" "${GTEST_PROD_SHA256:-}")"

# Termux Android compatibility patches corresponding to nmeum 37.0.1; re-verify when upgrading nmeum.
TERMUX_PATCHES_COMMIT="${TERMUX_PATCHES_COMMIT:-70c84082251d8aaec08bdc5be326535622dea697}"

WORK_DIR="${WORK_DIR:-$REPO_ROOT/build-adb-nmeum}"
OUTPUT_DIR="${OUTPUT_DIR:-$REPO_ROOT/out}"
SRC_DIR="$WORK_DIR/src"
DOWNLOAD_DIR="$WORK_DIR/downloads"
BUILD_DIR="$WORK_DIR/build"
PREFIX="$WORK_DIR/android-prefix"
TERMUX_DIR="$WORK_DIR/termux-packages"

CMAKE_BIN="${CMAKE:-cmake}"
NINJA_BIN="${NINJA:-ninja}"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

sha256_verify() {
    local expected="$1" file="$2"
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s  %s\n' "$expected" "$file" | sha256sum -c -
    else
        printf '%s  %s\n' "$expected" "$file" | shasum -a 256 -c -
    fi
}

fetch() {
    local url="$1" file="$2" expected="${3:-}"
    if [[ -s "$file" ]]; then
        if [[ -z "$expected" ]] || sha256_verify "$expected" "$file" >/dev/null 2>&1; then
            return
        fi
        rm -f "$file"
    fi
    mkdir -p "$(dirname "$file")"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$file" "$url"
    if [[ -n "$expected" ]]; then
        sha256_verify "$expected" "$file"
    fi
}

extract_tarball() {
    local archive="$1" dest="$2"
    rm -rf "$dest"
    mkdir -p "$dest"
    tar -xf "$archive" -C "$dest" --strip-components=1
}

find_ndk() {
    # Prefer the pinned NDK version (installed by setup-android in CI) over
    # the runner's pre-installed ANDROID_NDK_HOME.
    local sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
    if [[ -n "$sdk" && -f "$sdk/ndk/$ANDROID_NDK_VERSION/build/cmake/android.toolchain.cmake" ]]; then
        ANDROID_NDK_HOME="$sdk/ndk/$ANDROID_NDK_VERSION"
        return
    fi
    if [[ -n "${ANDROID_NDK_HOME:-}" && -f "$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" ]]; then
        return
    fi
    if [[ -n "${ANDROID_NDK_LATEST_HOME:-}" && -f "$ANDROID_NDK_LATEST_HOME/build/cmake/android.toolchain.cmake" ]]; then
        ANDROID_NDK_HOME="$ANDROID_NDK_LATEST_HOME"
        return
    fi
    if [[ -n "$sdk" && -d "$sdk/ndk" ]]; then
        ANDROID_NDK_HOME="$(find "$sdk/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
    fi
    [[ -n "${ANDROID_NDK_HOME:-}" ]] || die "Android NDK not found. Set ANDROID_NDK_HOME or install NDK $ANDROID_NDK_VERSION."
    [[ -f "$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" ]] || die "Invalid ANDROID_NDK_HOME: $ANDROID_NDK_HOME"
}

check_host_tools() {
    command -v "$CMAKE_BIN" >/dev/null 2>&1 || die "cmake not found ($CMAKE_BIN)"
    command -v "$NINJA_BIN" >/dev/null 2>&1 || die "ninja not found ($NINJA_BIN)"
    command -v patch >/dev/null 2>&1 || die "patch not found"
    command -v git >/dev/null 2>&1 || die "git not found"
    command -v curl >/dev/null 2>&1 || die "curl not found"
    command -v unzip >/dev/null 2>&1 || die "unzip not found"

    if [[ -z "${PKG_CONFIG_BIN:-}" ]]; then
        PKG_CONFIG_BIN="$(command -v pkg-config || command -v pkgconf || true)"
    fi
    [[ -n "$PKG_CONFIG_BIN" ]] || die "pkg-config / pkgconf not found"
    export PKG_CONFIG_BIN
}

cmake_build() {
    local name="$1" source="$2" build
    shift 2
    build="$BUILD_DIR/$name"
    mkdir -p "$build"
    "$CMAKE_BIN" -S "$source" -B "$build" -G Ninja \
        -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
        -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
        -DANDROID_ABI=arm64-v8a \
        -DANDROID_PLATFORM="android-$ANDROID_API_LEVEL" \
        -DANDROID_STL=c++_static \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        "$@"
    "$CMAKE_BIN" --build "$build" --parallel "$JOBS"
    "$CMAKE_BIN" --install "$build"
}

download_dependencies() {
    local source
    log "Downloading dependency sources"
    mkdir -p "$DOWNLOAD_DIR" "$SRC_DIR" "$PREFIX" "$BUILD_DIR"

    fetch "https://github.com/google/brotli/archive/refs/tags/v${BROTLI_VERSION}.tar.gz" \
        "$DOWNLOAD_DIR/brotli-${BROTLI_VERSION}.tar.gz" "$BROTLI_SHA256"
    source="$SRC_DIR/brotli-${BROTLI_VERSION}"
    [[ -d "$source" ]] || extract_tarball "$DOWNLOAD_DIR/brotli-${BROTLI_VERSION}.tar.gz" "$source"

    fetch "https://github.com/lz4/lz4/archive/refs/tags/v${LZ4_VERSION}.tar.gz" \
        "$DOWNLOAD_DIR/lz4-${LZ4_VERSION}.tar.gz" "$LZ4_SHA256"
    source="$SRC_DIR/lz4-${LZ4_VERSION}"
    [[ -d "$source" ]] || extract_tarball "$DOWNLOAD_DIR/lz4-${LZ4_VERSION}.tar.gz" "$source"

    fetch "https://github.com/facebook/zstd/archive/refs/tags/v${ZSTD_VERSION}.tar.gz" \
        "$DOWNLOAD_DIR/zstd-${ZSTD_VERSION}.tar.gz" "$ZSTD_SHA256"
    source="$SRC_DIR/zstd-${ZSTD_VERSION}"
    [[ -d "$source" ]] || extract_tarball "$DOWNLOAD_DIR/zstd-${ZSTD_VERSION}.tar.gz" "$source"

    fetch "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-${PCRE2_VERSION}/pcre2-${PCRE2_VERSION}.tar.gz" \
        "$DOWNLOAD_DIR/pcre2-${PCRE2_VERSION}.tar.gz" "$PCRE2_SHA256"
    source="$SRC_DIR/pcre2-${PCRE2_VERSION}"
    [[ -d "$source" ]] || extract_tarball "$DOWNLOAD_DIR/pcre2-${PCRE2_VERSION}.tar.gz" "$source"

    fetch "https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOBUF_TAG}/protobuf-cpp-${PROTOBUF_VERSION}.tar.gz" \
        "$DOWNLOAD_DIR/protobuf-${PROTOBUF_VERSION}.tar.gz" "$PROTOBUF_SHA256"
    source="$SRC_DIR/protobuf-${PROTOBUF_VERSION}"
    [[ -d "$source" ]] || extract_tarball "$DOWNLOAD_DIR/protobuf-${PROTOBUF_VERSION}.tar.gz" "$source"

    # ziparchive's zip_writer.h only uses the FRIEND_TEST macro from gtest_prod.h
    # and does not link against googletest. Dropping the header into the target prefix is sufficient.
    mkdir -p "$PREFIX/include/gtest"
    fetch "https://raw.githubusercontent.com/google/googletest/v${GTEST_VERSION}/googletest/include/gtest/gtest_prod.h" \
        "$PREFIX/include/gtest/gtest_prod.h" "$GTEST_PROD_SHA256"
}

resolve_host_protoc() {
    if [[ -n "${PROTOC:-}" ]]; then
        HOST_PROTOC="$PROTOC"
    elif [[ "$(uname -s)" == "Linux" && "$(uname -m)" == "x86_64" ]]; then
        local archive="$DOWNLOAD_DIR/protoc-${PROTOBUF_TAG}-linux-x86_64.zip"
        fetch "https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOBUF_TAG}/protoc-${PROTOBUF_TAG}-linux-x86_64.zip" \
            "$archive" "$PROTOC_LINUX_SHA256"
        rm -rf "$WORK_DIR/protoc"
        mkdir -p "$WORK_DIR/protoc"
        unzip -q -o "$archive" -d "$WORK_DIR/protoc"
        HOST_PROTOC="$WORK_DIR/protoc/bin/protoc"
    else
        die "Host is not Linux x86_64; please specify host protoc via PROTOC."
    fi
    [[ -x "$HOST_PROTOC" ]] || die "protoc is not executable: $HOST_PROTOC"
    "$HOST_PROTOC" --version
}

build_dependencies() {
    local ndk_revision stamp
    ndk_revision="$(sed -n 's/^Pkg.Revision = //p' "$ANDROID_NDK_HOME/source.properties" | head -n 1)"
    ndk_revision="${ndk_revision:-$ANDROID_NDK_VERSION}"
    stamp="$PREFIX/.deps-${ndk_revision}-api${ANDROID_API_LEVEL}-brotli${BROTLI_VERSION}-lz4${LZ4_VERSION}-zstd${ZSTD_VERSION}-pcre2${PCRE2_VERSION}-protobuf${PROTOBUF_VERSION}.stamp"

    if [[ "${FORCE_REBUILD_DEPS:-0}" != "1" && -f "$stamp" ]]; then
        log "Reusing prebuilt Android dependencies: $PREFIX"
        return
    fi

    log "Building brotli ${BROTLI_VERSION}"
    cmake_build brotli "$SRC_DIR/brotli-${BROTLI_VERSION}" \
        -DBUILD_SHARED_LIBS=OFF -DBROTLI_DISABLE_TESTS=ON

    log "Building lz4 ${LZ4_VERSION}"
    cmake_build lz4 "$SRC_DIR/lz4-${LZ4_VERSION}/build/cmake" \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
        -DLZ4_BUILD_CLI=OFF -DBUILD_TESTING=OFF

    log "Building zstd ${ZSTD_VERSION}"
    cmake_build zstd "$SRC_DIR/zstd-${ZSTD_VERSION}/build/cmake" \
        -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON \
        -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF \
        -DZSTD_BUILD_CONTRIB=OFF

    log "Building pcre2 ${PCRE2_VERSION}"
    cmake_build pcre2 "$SRC_DIR/pcre2-${PCRE2_VERSION}" \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
        -DPCRE2_STATIC_PIC=ON -DPCRE2_BUILD_PCRE2GREP=OFF \
        -DPCRE2_BUILD_TESTS=OFF

    log "Building protobuf ${PROTOBUF_VERSION} (C++, static)"
    cmake_build protobuf "$SRC_DIR/protobuf-${PROTOBUF_VERSION}" \
        -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_EXAMPLES=OFF \
        -Dprotobuf_BUILD_SHARED_LIBS=OFF \
        -Dprotobuf_BUILD_PROTOC_BINARIES=OFF \
        -Dprotobuf_BUILD_LIBPROTOC=OFF \
        -Dprotobuf_WITH_ZLIB=OFF

    touch "$stamp"
}

prepare_termux_patches() {
    local patch_file
    rm -rf "$TERMUX_DIR"
    mkdir -p "$TERMUX_DIR"
    log "Fetching Termux Android compatibility patches (commit ${TERMUX_PATCHES_COMMIT})"
    git -C "$TERMUX_DIR" init -q
    git -C "$TERMUX_DIR" remote add origin https://github.com/termux/termux-packages.git
    git -C "$TERMUX_DIR" sparse-checkout init --cone
    git -C "$TERMUX_DIR" sparse-checkout set packages/android-tools
    git -C "$TERMUX_DIR" fetch --depth 1 --filter=blob:none origin "$TERMUX_PATCHES_COMMIT"
    git -C "$TERMUX_DIR" checkout -q FETCH_HEAD

    for patch_file in "$TERMUX_DIR"/packages/android-tools/*.patch; do
        echo "  applying $(basename "$patch_file")"
        patch -p1 --batch --forward -d "$NMEUM_SRC" < "$patch_file"
    done
}

prepare_nmeum_source() {
    local stamp
    stamp="$WORK_DIR/patched-${ANDROID_TOOLS_VERSION}-${TERMUX_PATCHES_COMMIT}.stamp"
    NMEUM_SRC="$SRC_DIR/android-tools-${ANDROID_TOOLS_VERSION}"

    if [[ -f "$stamp" && -d "$NMEUM_SRC" ]]; then
        log "Reusing patched nmeum/android-tools source"
        return
    fi

    log "Downloading nmeum/android-tools ${ANDROID_TOOLS_VERSION} source"
    fetch "https://github.com/nmeum/android-tools/releases/download/${ANDROID_TOOLS_VERSION}/android-tools-${ANDROID_TOOLS_VERSION}.tar.xz" \
        "$DOWNLOAD_DIR/android-tools-${ANDROID_TOOLS_VERSION}.tar.xz" "$ANDROID_TOOLS_SHA256"
    extract_tarball "$DOWNLOAD_DIR/android-tools-${ANDROID_TOOLS_VERSION}.tar.xz" "$NMEUM_SRC"
    prepare_termux_patches
    touch "$stamp"
}

build_adb() {
    local build needed lib
    build="$BUILD_DIR/nmeum"
    mkdir -p "$build" "$OUTPUT_DIR"

    log "Configuring nmeum/android-tools (Android arm64, API ${ANDROID_API_LEVEL})"
    export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig"
    export PKG_CONFIG_PATH="$PKG_CONFIG_LIBDIR"

    "$CMAKE_BIN" -S "$NMEUM_SRC" -B "$build" -G Ninja \
        -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
        -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
        -DANDROID_ABI=arm64-v8a \
        -DANDROID_PLATFORM="android-$ANDROID_API_LEVEL" \
        -DANDROID_STL=c++_static \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$WORK_DIR/install" \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_PREFIX_PATH="$PREFIX" \
        -DCMAKE_EXE_LINKER_FLAGS="-L$PREFIX/lib" \
        -DPKG_CONFIG_EXECUTABLE="$PKG_CONFIG_BIN" \
        -DProtobuf_INCLUDE_DIR="$PREFIX/include" \
        -DProtobuf_LIBRARY="$PREFIX/lib/libprotobuf.a" \
        -DProtobuf_LITE_LIBRARY="$PREFIX/lib/libprotobuf-lite.a" \
        -DProtobuf_PROTOC_EXECUTABLE="$HOST_PROTOC" \
        -DProtobuf_USE_STATIC_LIBS=ON \
        -DANDROID_TOOLS_PATCH_VENDOR=OFF \
        -DANDROID_TOOLS_USE_BUNDLED_LIBUSB=ON \
        -DANDROID_TOOLS_USE_BUNDLED_FMT=ON \
        -DANDROID_TOOLS_ADB_ENABLE_MDNS=OFF

    log "Building adb target"
    "$CMAKE_BIN" --build "$build" --target adb --parallel "$JOBS"

    local adb_bin="$build/vendor/adb"
    [[ -x "$adb_bin" ]] || die "Built adb binary not found: $adb_bin"

    local ndk_host="linux-x86_64"
    [[ "$(uname -s)" == "Darwin" ]] && ndk_host="darwin-x86_64"
    local strip="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$ndk_host/bin/llvm-strip"
    local readelf="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$ndk_host/bin/llvm-readelf"
    [[ -x "$strip" && -x "$readelf" ]] || die "llvm-strip / llvm-readelf not found in NDK"

    log "Stripping and verifying artifact"
    cp "$adb_bin" "$OUTPUT_DIR/libadb.so"
    "$strip" "$OUTPUT_DIR/libadb.so"
    chmod 0755 "$OUTPUT_DIR/libadb.so"

    local header
    header="$("$readelf" -h "$OUTPUT_DIR/libadb.so")"
    [[ "$header" == *AArch64* ]] || die "Artifact is not an AArch64 ELF binary"
    needed="$("$readelf" -d "$OUTPUT_DIR/libadb.so" | sed -n 's/.*Shared library: \[\(.*\)\].*/\1/p')"
    [[ -n "$needed" ]] || die "Failed to read dynamic dependencies"
    for lib in $needed; do
        case "$lib" in
            libc.so|libm.so|libdl.so|libz.so|liblog.so|libandroid.so) ;;
            *) die "Artifact unexpectedly depends on non-system library: $lib (NEEDED=$needed)" ;;
        esac
    done

    {
        echo "android_tools_version=$ANDROID_TOOLS_VERSION"
        echo "android_api_level=$ANDROID_API_LEVEL"
        echo "ndk=$ANDROID_NDK_HOME"
        echo "ndk_version=$(sed -n 's/^Pkg.Revision = //p' "$ANDROID_NDK_HOME/source.properties" | head -n 1)"
        echo "termux_patches_commit=$TERMUX_PATCHES_COMMIT"
        echo "protobuf_version=$PROTOBUF_VERSION"
        echo "needed_libraries=$needed"
        echo "built_by=$(basename "$CMAKE_BIN") + $(basename "$NINJA_BIN")"
    } > "$OUTPUT_DIR/build-info.txt"

    ls -lh "$OUTPUT_DIR/libadb.so"
    file "$OUTPUT_DIR/libadb.so"
    printf 'NEEDED: %s\n' "$needed"
}

main() {
    find_ndk
    check_host_tools
    log "NDK: $ANDROID_NDK_HOME"
    log "Target: android-$ANDROID_API_LEVEL / arm64-v8a"
    log "Work dir: $WORK_DIR"

    download_dependencies
    resolve_host_protoc
    build_dependencies
    prepare_nmeum_source
    build_adb

    log "Done: $OUTPUT_DIR/libadb.so"
}

main "$@"