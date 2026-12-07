#!/usr/bin/env bash
# Builds the Minion-patched Impeller interop SDK for Android and iOS.
#
# Usage: ./build.sh [sync|build|all] [target...]
#   sync   fetch depot_tools, check out flutter/flutter at $REVISION and run gclient sync
#   build  apply the Minion patches, build the interop SDK and package it
#   all    sync, then build (default)
#
# Android: arm64-v8a armeabi-v7a x86_64 (default on Linux).
# iOS: ios-arm64 ios-simulator-arm64 ios-simulator-x86_64 (default on macOS).
#
# Environment:
#   IMPELLER_SDK_WORK  checkout and build directory (default: $HOME/impeller-sdk-work)
#   IMPELLER_SDK_OUT   where the release zips and SHA256SUMS are written (default: ./out)
#   MINION_RELEASE     the <n> in the <revision>-minion.<n> release tag (default: from ./RELEASE)
#   JOBS               ninja parallelism (default: host CPU count)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REVISION=$(tr -d '[:space:]' < "$ROOT/REVISION")
MINION_RELEASE=${MINION_RELEASE:-$(tr -d '[:space:]' < "$ROOT/RELEASE")}
WORK=${IMPELLER_SDK_WORK:-$HOME/impeller-sdk-work}
OUT=${IMPELLER_SDK_OUT:-$ROOT/out}
JOBS=${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu)}
PATCH=$ROOT/patches/interop.patch
FLUTTER=$WORK/flutter
ENGINE=$FLUTTER/engine/src

export PATH=$WORK/depot_tools:$PATH
export DEPOT_TOOLS_METRICS=0
export GCLIENT_SUPPRESS_GIT_VERSION_WARNING=1

log() {
    printf '\n[%s] %s\n' "$(date +%T)" "$*"
}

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

checkout_flutter() {
    mkdir -p "$FLUTTER"
    cd "$FLUTTER"

    if [[ ! -d .git ]]; then
        git init -q
        git remote add origin https://github.com/flutter/flutter.git
    fi

    if [[ $(git rev-parse -q --verify HEAD || true) != "$REVISION" ]]; then
        log "Fetching flutter/flutter@$REVISION"
        git fetch --depth 1 origin "$REVISION"
        git checkout -q --force "$REVISION"
    fi

    # The flutter checkout itself is unmanaged; gclient only syncs the engine dependencies.
    cat > .gclient <<'EOF'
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
    },
  },
]
EOF
}

sync() {
    mkdir -p "$WORK"
    fetch_depot_tools
    checkout_flutter

    log "gclient sync"
    cd "$FLUTTER"
    gclient sync --no-history --shallow --force --reset -j "$JOBS"
}

# Restores the pristine sources of the pinned revision, then applies the Minion patch.
apply_patch() {
    cd "$FLUTTER"
    git reset -q --hard "$REVISION"
    git apply --whitespace=nowarn "$PATCH"
    git apply --whitespace=nowarn "$ROOT/patches/vulkan-pixel-writer.patch"
    git apply --whitespace=nowarn "$ROOT/patches/canvas-atlas.patch"
    git apply --whitespace=nowarn "$ROOT/patches/live-backdrop.patch"
    git apply --whitespace=nowarn "$ROOT/patches/native-view-sync.patch"
    git apply --whitespace=nowarn "$ROOT/patches/khr-deferred-allocation.patch"
    # glslang is a separate gclient checkout and survives Flutter's reset above.
    local glslang=$ENGINE/flutter/third_party/vulkan-deps/glslang/src
    local spirv_patch=$ROOT/patches/glslang-compact-instructions.patch
    if ! git -C "$glslang" apply --reverse --check "$spirv_patch" 2>/dev/null; then
        git -C "$glslang" apply "$spirv_patch"
    fi
    log "Applied the Minion patches"
}

build_target() {
    local target=$1
    local platform=ios cpu gn_args
    local target_dir=minion_${target//-/_}
    local archive_target=$target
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
    while IFS= read -r object; do
        patched+=("$object")
    done < <("$ninja" -C "$out_dir" -t targets all |
        grep -oE '^obj/flutter/impeller/toolkit/interop/interop(_api|_base)?\.[a-z_]+\.o' |
        sort -u)

    if [[ -n ${patched[0]:-} ]]; then
        log "Compiling ${#patched[@]} interop objects for $target"
        "$ninja" -C "$out_dir" -j "$JOBS" "${patched[@]}"
    fi

    log "Building $target"
    "$ninja" -C "$out_dir" -j "$JOBS" flutter/impeller/toolkit/interop:sdk

    package_sdk "$archive_target" "$out_dir/zip_archives/$platform-$cpu/impeller_sdk.zip"
}

package_sdk() {
    local target=$1
    local source=$2
    local archive=$OUT/impeller-sdk-$target.zip
    local extra

    mkdir -p "$OUT"
    cp "$source" "$archive"

    extra=$(mktemp -d)
    cp "$ENGINE/flutter/LICENSE" "$extra/LICENSE"
    cp "$ENGINE/flutter/sky/packages/sky_engine/LICENSE" "$extra/THIRD_PARTY_LICENSES"
    cp "$PATCH" "$extra/interop.patch"
    cp "$ROOT/patches/vulkan-pixel-writer.patch" "$extra/vulkan-pixel-writer.patch"
    cp "$ROOT/patches/canvas-atlas.patch" "$extra/canvas-atlas.patch"
    cp "$ROOT/patches/live-backdrop.patch" "$extra/live-backdrop.patch"
    cp "$ROOT/patches/native-view-sync.patch" "$extra/native-view-sync.patch"
    cp "$ROOT/patches/khr-deferred-allocation.patch" "$extra/khr-deferred-allocation.patch"
    cp "$ROOT/patches/glslang-compact-instructions.patch" "$extra/glslang-compact-instructions.patch"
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
    (cd "$extra" && zip -q "$archive" LICENSE LICENSE.sdk.md THIRD_PARTY_LICENSES interop.patch vulkan-pixel-writer.patch canvas-atlas.patch live-backdrop.patch native-view-sync.patch khr-deferred-allocation.patch glslang-compact-instructions.patch MINION.md)
    rm -rf "$extra"

    log "Packaged $archive"
}

write_checksums() {
    cd "$OUT"
    shasum -a 256 impeller-sdk-*.zip > SHA256SUMS
    log "Checksums ($OUT/SHA256SUMS)"
    cat SHA256SUMS
}

build() {
    local target
    if [[ $# -eq 0 ]]; then
        if [[ $(uname -s) == Darwin ]]; then
            set -- ios-arm64 ios-simulator-arm64 ios-simulator-x86_64
        else
            set -- arm64-v8a armeabi-v7a x86_64
        fi
    fi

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
    sync) sync ;;
    build) build "$@" ;;
    all)
        sync
        build "$@"
        ;;
    *)
        sed -n '2,16p' "$0"
        exit 1
        ;;
esac
