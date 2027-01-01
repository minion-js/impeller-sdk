#!/usr/bin/env bash
# Builds the Minion-patched Impeller interop SDK for Android, iOS, Windows and the web.
#
# Usage: ./build.sh [sync|build|all] [target...]
#   sync   fetch depot_tools, check out flutter/flutter at $REVISION and run gclient sync
#   build  apply the Minion patches, build the interop SDK and package it
#   all    sync, then build (default)
#
# Android: arm64-v8a armeabi-v7a x86_64 (default on Linux).
# iOS: ios-arm64 ios-simulator-arm64 ios-simulator-x86_64 (default on macOS).
# Windows: windows-x64 windows-arm64 windows-x64-angle windows-arm64-angle (default on Windows; run from Git Bash).
# Web: wasm32 (on Linux or WSL). Name it when syncing too: only then is Emscripten fetched, and
# a sync for wasm32 alone skips the Android and Fuchsia dependencies.
#
# Environment:
#   IMPELLER_SDK_WORK  checkout and build directory (default: $HOME/impeller-sdk-work)
#   IMPELLER_SDK_OUT   where the release zips and SHA256SUMS are written (default: ./out)
#   MINION_RELEASE     the <n> in the <revision>-minion.<n> release tag (default: from ./RELEASE)
#   JOBS               ninja parallelism (default: host CPU count)

set -euo pipefail

case $(uname -s) in
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    Darwin) HOST_OS=macos ;;
    *) HOST_OS=linux ;;
esac

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REVISION=$(tr -d '[:space:]' < "$ROOT/REVISION")
MINION_RELEASE=${MINION_RELEASE:-$(tr -d '[:space:]' < "$ROOT/RELEASE")}
WORK=${IMPELLER_SDK_WORK:-$HOME/impeller-sdk-work}
OUT=${IMPELLER_SDK_OUT:-$ROOT/out}
JOBS=${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu)}

if [[ $HOST_OS == windows ]]; then
    # D:/... would split PATH at the drive colon.
    WORK=$(cygpath -u "$WORK")
    OUT=$(cygpath -u "$OUT")
fi

FLUTTER=$WORK/flutter
ENGINE=$FLUTTER/engine/src

export PATH=$WORK/depot_tools:$PATH
export DEPOT_TOOLS_METRICS=0
export GCLIENT_SUPPRESS_GIT_VERSION_WARNING=1

if [[ $HOST_OS == windows ]]; then
    # Build with the installed Visual Studio and Windows SDK instead of Google's toolchain package.
    export DEPOT_TOOLS_WIN_TOOLCHAIN=0
    # The engine checkout has paths beyond MAX_PATH, and the patches expect LF sources while Git
    # for Windows defaults to CRLF (core.autocrlf=true, and core.eol=native for text=auto files).
    # Apply these settings to every git call that this script and gclient make, without changing
    # the user's global git configuration.
    git_config_index=${GIT_CONFIG_COUNT:-0}
    for git_setting in core.longpaths=true core.autocrlf=false core.eol=lf; do
        export "GIT_CONFIG_KEY_$git_config_index=${git_setting%%=*}"
        export "GIT_CONFIG_VALUE_$git_config_index=${git_setting#*=}"
        git_config_index=$((git_config_index + 1))
    done
    export GIT_CONFIG_COUNT=$git_config_index
fi

log() {
    printf '\n[%s] %s\n' "$(date +%T)" "$*"
}

# Points the engine's build/vs_toolchain.py at the newest Visual Studio with the x64 C++ tools.
# Without an override it only looks for the Enterprise, Professional and Community editions in
# their default folders, which misses Build Tools.
use_visual_studio() {
    if [[ $HOST_OS != windows || -n ${GYP_MSVS_VERSION:-} ]]; then
        return
    fi

    local vswhere path version
    vswhere="$(cygpath -F 42)/Microsoft Visual Studio/Installer/vswhere.exe"
    local query=(-latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64)
    path=$("$vswhere" "${query[@]}" -property installationPath | tr -d '\r')
    version=$("$vswhere" "${query[@]}" -property installationVersion | tr -d '\r')

    case ${version%%.*} in
        17) version=2022 ;;
        18) version=2026 ;;
        *)
            echo "Visual Studio 2022 or 2026 with the C++ x64 build tools is required." >&2
            exit 1
            ;;
    esac

    export GYP_MSVS_VERSION=$version
    export "vs${version}_install=$path"
}

# The engine pins Windows SDK 10.0.22621.0. windows-toolchain.patch reads WINDOWS_SDK_VERSION,
# which selects the newest installed SDK when the pinned one is missing.
use_windows_sdk() {
    if [[ $HOST_OS != windows || -n ${WINDOWS_SDK_VERSION:-} ]]; then
        return
    fi

    local include
    include="$(cygpath -F 42)/Windows Kits/10/Include"
    if [[ ! -d $include/10.0.22621.0/um ]]; then
        WINDOWS_SDK_VERSION=$(find "$include" -mindepth 1 -maxdepth 1 -name '10.0.*' -printf '%f\n' |
            sort -t . -k 3,3n | tail -n 1)
        export WINDOWS_SDK_VERSION
    fi
}

use_visual_studio
use_windows_sdk

# Puts depot_tools' bundled Python first on PATH. On Windows, python3 is otherwise often the
# Microsoft Store stub, and the engine's gn script and build actions need Python 3.
use_depot_tools_python() {
    if [[ $HOST_OS != windows ]]; then
        return
    fi

    local reldir=$WORK/depot_tools/python3_bin_reldir.txt
    if [[ ! -f $reldir ]]; then
        log "Bootstrapping depot_tools"
        cmd //c "$(cygpath -w "$WORK/depot_tools/bootstrap/win_tools.bat")"
    fi

    local bin
    bin=$(tr -d '\r\n' < "$reldir")
    PATH=$WORK/depot_tools/${bin//\\//}:$PATH
}

# Patches for the flutter checkout, in the order they are applied. glslang-compact-instructions.patch
# applies to the separate glslang checkout. Every SDK zip includes all of them.
FLUTTER_PATCHES=(
    windows-toolchain
    interop
    vulkan-pixel-writer
    canvas-atlas
    live-backdrop
    native-view-sync
    khr-deferred-allocation
    external-texture
    wasm
    desktop-memory
    gles-runtime-stage
    hdr-output
    nested-text
    backdrop-tint-layer
    reuse-backdrop-targets
    translation-cache
    optional-vulkan
)
# Keep the standard SDK unchanged. Only canvas hosts request the import API.
if [[ ${IMPELLER_GPU_CANVAS:-0} == 1 ]]; then
    FLUTTER_PATCHES+=(android-hardware-buffer)
fi

# Maps an Android ABI to the engine's --android-cpu value.
android_cpu() {
    case $1 in
        arm64-v8a) echo arm64 ;;
        armeabi-v7a) echo arm ;;
        x86_64) echo x64 ;;
        *)
            echo "Unsupported SDK target: $1" >&2
            exit 1
            ;;
    esac
}

fetch_depot_tools() {
    if [[ -d $WORK/depot_tools/.git ]]; then
        return
    fi

    log "Cloning depot_tools"
    git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git \
        "$WORK/depot_tools"
}

# Prints the extra gclient variables for the given targets.
gclient_vars() {
    local target wasm=false other=false
    for target in "$@"; do
        if [[ $target == wasm32 ]]; then
            wasm=true
        else
            other=true
        fi
    done

    if [[ $wasm == true ]]; then
        echo '      "download_emsdk": True,'
        if [[ $other == false ]]; then
            echo '      "download_android_deps": False,'
            echo '      "download_fuchsia_deps": False,'
        fi
    fi
}

checkout_flutter() {
    mkdir -p "$FLUTTER"
    cd "$FLUTTER"

    if [[ ! -d .git ]]; then
        git init -q
        git remote add origin https://github.com/flutter/flutter.git
    fi
    if [[ $HOST_OS == windows ]]; then
        git config core.longpaths true
        git config core.autocrlf false
        git config core.eol lf
    fi

    if [[ $(git rev-parse -q --verify HEAD || true) != "$REVISION" ]]; then
        log "Fetching flutter/flutter@$REVISION"
        git fetch --depth 1 origin "$REVISION"
        git checkout -q --force "$REVISION"
    fi

    # The flutter checkout itself is unmanaged; gclient only syncs the engine dependencies.
    cat > .gclient <<EOF
solutions = [
  {
    "name": ".",
    "url": "https://github.com/flutter/flutter.git",
    "deps_file": "DEPS",
    "managed": False,
    "custom_deps": {},
    "custom_vars": {
      "setup_githooks": False,
      "download_esbuild": False,
$(gclient_vars "$@")
    },
  },
]
EOF
}

sync() {
    mkdir -p "$WORK"
    fetch_depot_tools
    use_depot_tools_python
    checkout_flutter "$@"

    log "gclient sync"
    cd "$FLUTTER"
    gclient sync --no-history --shallow --force --reset -j "$JOBS"
}

# Restores the pristine sources of the pinned revision, then applies the Minion patches.
apply_patch() {
    local patch path
    cd "$FLUTTER"
    git reset -q --hard "$REVISION"
    for patch in "${FLUTTER_PATCHES[@]}"; do
        # The reset keeps the files that an earlier run's patches created.
        git apply --summary "$ROOT/patches/$patch.patch" |
            sed -n 's/^ create mode [0-7]* //p' |
            while IFS= read -r path; do
                rm -f -- "$path"
            done
        git apply --whitespace=nowarn "$ROOT/patches/$patch.patch"
    done
    # glslang is a separate gclient checkout and survives Flutter's reset above.
    local glslang=$ENGINE/flutter/third_party/vulkan-deps/glslang/src
    local spirv_patch=$ROOT/patches/glslang-compact-instructions.patch
    if ! git -C "$glslang" apply --reverse --check "$spirv_patch" 2>/dev/null; then
        git -C "$glslang" apply "$spirv_patch"
    fi
    if [[ $HOST_OS == windows ]]; then
        local angle=$ENGINE/flutter/third_party/angle
        local angle_patch=$ROOT/patches/angle-msvc.patch
        if ! git -C "$angle" apply --reverse --check "$angle_patch" 2>/dev/null; then
            git -C "$angle" apply "$angle_patch"
        fi
    fi
    log "Applied the Minion patches"
}

build_target() {
    local target=$1
    local platform=ios cpu gn_args
    local target_dir=minion_${target//-/_}
    local archive_target=$target
    # The SDK target and the toolchain directory of its objects.
    local sdk_target=flutter/impeller/toolkit/interop:sdk objects_dir=
    case $target in
        ios-arm64)
            cpu=arm64
            gn_args=(--ios)
            ;;
        ios-simulator-arm64|ios-simulator-x86_64)
            cpu=${target##*-}
            if [[ $cpu == x86_64 ]]; then
                cpu=x64
            fi
            gn_args=(--ios --simulator --simulator-cpu "$cpu")
            ;;
        windows-x64|windows-arm64|windows-x64-angle|windows-arm64-angle)
            # Flutter's windows_host_engine and windows_arm_host_engine release builders.
            platform=windows
            cpu=${target#windows-}
            cpu=${cpu%-angle}
            gn_args=(--runtime-mode release
                     --gn-args=angle_enable_vulkan=false
                     --gn-args=angle_enable_gl=false
                     --gn-args=angle_enable_swiftshader=false
                     --gn-args=angle_build_vulkan_system_info=false)
            if [[ $target == *-angle ]]; then
                gn_args+=(--gn-args=impeller_enable_vulkan=false
                          --gn-args=shell_enable_vulkan=false
                          --gn-args=test_enable_vulkan=false
                          --gn-args=skia_use_vulkan=false)
            fi
            if [[ $cpu == arm64 ]]; then
                gn_args+=(--windows-cpu arm64)
            fi
            ;;
        wasm32)
            # WebGL 2 (GLES 3) with the checkout's Emscripten. wasm.patch builds the SDK in the
            # impeller_sdk toolchain, which compiles with -pthread.
            platform=wasm
            cpu=wasm
            gn_args=(--wasm --runtime-mode release)
            sdk_target=impeller_sdk
            objects_dir=impeller_sdk/
            if [[ ! -f $ENGINE/flutter/prebuilts/emsdk/.emscripten ]]; then
                echo "Emscripten is missing; run ./build.sh sync wasm32 first." >&2
                exit 1
            fi
            ;;
        *)
            platform=android
            cpu=$(android_cpu "$target")
            gn_args=(--android --android-cpu "$cpu")
            target_dir=minion_android_$cpu
            archive_target=android-$target
            ;;
    esac
    local out_dir=$ENGINE/out/$target_dir

    log "Configuring $target ($target_dir)"
    cd "$ENGINE"
    python3 flutter/tools/gn \
        --target-dir "$target_dir" \
        "${gn_args[@]}" \
        --no-lto \
        --no-rbe

    local ninja=$FLUTTER/third_party/ninja/ninja
    local object patched=()

    # Compile the interop library sources first so a broken patch fails before the long build.
    # The examples in the same directory are not part of the SDK and need desktop GL headers.
    # Objects end in .o, or .obj on Windows.
    while IFS= read -r object; do
        patched+=("$object")
    done < <("$ninja" -C "$out_dir" -t targets all |
        grep -oE "^${objects_dir}obj/flutter/impeller/toolkit/interop/interop(_api|_base)?\.[a-z_]+\.o(bj)?\b" |
        sort -u)

    if [[ -n ${patched[0]:-} ]]; then
        log "Compiling ${#patched[@]} interop objects for $target"
        "$ninja" -C "$out_dir" -j "$JOBS" "${patched[@]}"
    fi

    log "Building $target"
    "$ninja" -C "$out_dir" -j "$JOBS" "$sdk_target"

    local angle=
    if [[ $platform == windows ]]; then
        # ANGLE (D3D11, or WARP without a GPU) for Impeller's OpenGL ES backend on systems without
        # Vulkan 1.1. The engine checkout builds it for Flutter's own Windows embedder.
        log "Building ANGLE for $target"
        "$ninja" -C "$out_dir" -j "$JOBS" libEGL.dll libGLESv2.dll
        angle=$out_dir
    fi

    package_sdk "$archive_target" "$out_dir/zip_archives/$platform-$cpu/impeller_sdk.zip" "$angle"
}

# Adds ANGLE's DLLs, import libraries, headers and license to the SDK files in `extra`. `out_dir`
# is the engine build that built libEGL.dll and libGLESv2.dll.
add_angle() {
    local extra=$1 out_dir=$2
    local angle=$ENGINE/flutter/third_party/angle
    local library header

    mkdir -p "$extra/lib" "$extra/include"
    for library in libEGL libGLESv2; do
        cp "$out_dir/$library.dll" "$out_dir/$library.dll.lib" "$extra/lib/"
    done
    for header in EGL GLES2 GLES3 KHR; do
        cp -R "$angle/include/$header" "$extra/include/"
    done
    cp "$angle/LICENSE" "$extra/LICENSE.angle"
}

package_sdk() {
    local target=$1
    local source=$2
    local angle=${3:-}
    local archive=$OUT/impeller-sdk-$target.zip
    local extra patch

    mkdir -p "$OUT"

    extra=$(mktemp -d)
    cp "$ENGINE/flutter/LICENSE" "$extra/LICENSE"
    cp "$ENGINE/flutter/sky/packages/sky_engine/LICENSE" "$extra/THIRD_PARTY_LICENSES"
    if [[ -n $angle ]]; then
        add_angle "$extra" "$angle"
        cp "$ROOT/patches/angle-msvc.patch" "$extra/"
    fi
    for patch in "${FLUTTER_PATCHES[@]}" glslang-compact-instructions; do
        cp "$ROOT/patches/$patch.patch" "$extra/$patch.patch"
    done
    # Flutter's CI adds LICENSE.sdk.md to the published SDK zips; this is the same pointer.
    cat > "$extra/LICENSE.sdk.md" <<EOF
# Minion Impeller SDK

This bundle is the Impeller interop SDK from the Flutter engine, built by
[minion-js/impeller-sdk](https://github.com/minion-js/impeller-sdk) with the bundled patches applied.

The source code is hosted at [flutter/flutter/engine/src/flutter/impeller/toolkit/interop](https://github.com/flutter/flutter/tree/$REVISION/engine/src/flutter/impeller/toolkit/interop).
The Flutter engine license is in \`LICENSE\` (BSD 3-Clause). The licenses of the bundled third-party
code are in \`THIRD_PARTY_LICENSES\`, a copy of [sky_engine/LICENSE](https://github.com/flutter/flutter/tree/$REVISION/engine/src/flutter/sky/packages/sky_engine/LICENSE).
EOF
    cat > "$extra/MINION.md" <<EOF
# Minion Impeller SDK

Impeller interop SDK built from flutter/flutter@$REVISION for $target
with the Minion interop extensions applied.

Release: $REVISION-minion.$MINION_RELEASE

The patched header defines \`IMPELLER_MINION_EXTENSIONS\`. The libraries and headers are
Flutter engine code under the BSD-3-Clause license in \`LICENSE\`.
EOF
    # Copies the engine's zip and adds the files above, replacing its LICENSE.sdk.md. zip is not
    # installed everywhere (Git Bash on Windows), Python is.
    python3 - "$source" "$archive" "$extra" <<'EOF'
import os
import shutil
import sys
import zipfile

source, archive, extra = sys.argv[1:]
added = sorted(
    os.path.relpath(os.path.join(directory, name), extra).replace(os.sep, "/")
    for directory, _, names in os.walk(extra)
    for name in names
)
with zipfile.ZipFile(source) as engine, \
        zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as bundle:
    for info in engine.infolist():
        if info.filename not in added:
            with engine.open(info) as reader, bundle.open(info, "w") as writer:
                shutil.copyfileobj(reader, writer, 1 << 20)
    for name in added:
        bundle.write(os.path.join(extra, name), name)
EOF
    rm -rf "$extra"

    log "Packaged $archive"
}

write_checksums() {
    cd "$OUT"
    # Git Bash marks binary mode with "*"; the release lists "<hash>  <file>".
    if command -v shasum > /dev/null; then
        shasum -a 256 impeller-sdk-*.zip
    else
        sha256sum impeller-sdk-*.zip
    fi | sed 's/ \*/  /' > SHA256SUMS
    log "Checksums ($OUT/SHA256SUMS)"
    cat SHA256SUMS
}

build() {
    local target
    if [[ $# -eq 0 ]]; then
        case $HOST_OS in
            macos) set -- ios-arm64 ios-simulator-arm64 ios-simulator-x86_64 ;;
            windows) set -- windows-x64 windows-arm64 windows-x64-angle windows-arm64-angle ;;
            *) set -- arm64-v8a armeabi-v7a x86_64 ;;
        esac
    fi

    use_depot_tools_python
    apply_patch

    for target in "$@"; do
        build_target "$target"
    done

    write_checksums
}

command=${1:-all}

if [[ $# -gt 0 ]]; then
    shift
fi

case $command in
    sync) sync "$@" ;;
    build) build "$@" ;;
    all)
        sync "$@"
        build "$@"
        ;;
    *)
        sed -n '2,/^$/p' "$0"
        exit 1
        ;;
esac
