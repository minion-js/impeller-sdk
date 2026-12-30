# Minion Impeller SDK

Builds of Flutter's [Impeller interop SDK](https://github.com/flutter/flutter/tree/master/engine/src/flutter/impeller/toolkit/interop)
(`impeller_sdk.zip`) for Android, iOS, Windows and the web. The patches expose typography features
that the engine's text stack (`txt` / SkParagraph) already implements, extend the Vulkan backend
for Minion's renderer, and package the SDK for each target.

> **Status:** Minion uses the Android, Windows and web builds. It has no iOS host.

## Contents

- [What the patches add](#what-the-patches-add)
- [Release assets](#release-assets)
- [Building](#building)
    - [Windows](#windows)
    - [wasm32 in WSL](#wasm32-in-wsl)
    - [Patches](#patches)
    - [GitHub Actions](#github-actions)
- [Changing a patch](#changing-a-patch)
- [License](#license)

## Targets

- Engine: flutter/flutter at the commit in [`REVISION`](REVISION)
  (`685f4cfaa9d07d1504a7d1bf8a8daa8573000d57`), the revision Minion pins.
- Android ABIs: `arm64-v8a`, `armeabi-v7a`, `x86_64`.
- iOS targets: arm64 devices and arm64 or x86_64 simulators.
- Windows targets: `windows-x64`, `windows-arm64`, `windows-x64-angle` and `windows-arm64-angle`. The
  `-angle` targets leave out Impeller's Vulkan backend; the others have both backends. All of them
  ship ANGLE with Direct3D 11 and WARP and keep the runtime compiler for OpenGL ES effects.
- Web target: `wasm32` (OpenGL ES 3 on WebGL 2, static library).
- Releases: `<revision>-minion.<n>`, where `<n>` is [`RELEASE`](RELEASE).

## What the patches add

`include/impeller.h` defines `IMPELLER_MINION_EXTENSIONS` (currently `11`). Guard every use so the
same code still compiles against the stock SDK:

```c
#if defined(IMPELLER_MINION_EXTENSIONS) && IMPELLER_MINION_EXTENSIONS >= 1
ImpellerParagraphStyleSetLetterSpacing(style, 1.5f);
#endif
```

`IMPELLER_VERSION` is unchanged.

| Feature                                        | API                                                                                                          |
| ---------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| Letter spacing                                 | `ImpellerParagraphStyleSetLetterSpacing`                                                                     |
| Word spacing                                   | `ImpellerParagraphStyleSetWordSpacing`                                                                       |
| Even leading for line height                   | `ImpellerParagraphStyleSetHalfLeading`                                                                       |
| OpenType features (`tnum`, `liga`, `smcp`, …)  | `ImpellerParagraphStyleSetFontFeature`, `ImpellerParagraphStyleClearFontFeatures`                            |
| Variable font axes (`wght`, `wdth`, `opsz`, …) | `ImpellerParagraphStyleSetFontVariationAxis`, `ImpellerParagraphStyleClearFontVariationAxes`                 |
| Text shadows                                   | `ImpellerTextShadow`, `ImpellerParagraphStyleAddTextShadow`, `ImpellerParagraphStyleClearTextShadows`        |
| Inline placeholders                            | `ImpellerPlaceholderStyle`, `ImpellerParagraphBuilderAddPlaceholder`, `ImpellerParagraphGetPlaceholderRects` |
| Boxes for a text range                         | `ImpellerParagraphGetRectsForRange`                                                                          |

Decoration color and style need no patch: the stock `ImpellerTextDecoration` already carries
`color`, `style` (solid, double, dotted, dashed, wavy) and `thickness_multiplier`.

The rect queries fill a caller buffer and return the total count. Pass `NULL` and `0` to count
first, or a buffer that is usually large enough and retry when the count is larger:

```c
ImpellerRect rects[16];
uint32_t count = ImpellerParagraphGetPlaceholderRects(paragraph, rects, 16);
```

A placeholder is one U+FFFC character (one UTF-16 code unit) in every index the paragraph
reports. Placeholders cut off by `ImpellerParagraphStyleSetMaxLines` are missing from the end of
the placeholder rects. `impeller.hpp` has matching C++ wrappers. The header comments in
[`patches/interop.patch`](patches/interop.patch) document every parameter.

### Windows backdrop tint layers

On Windows, the SDK has `ImpellerDisplayListBuilderSaveBackdropTintLayer`. It has no extension
level of its own: the header declares it under `_WIN32`, since release `minion.15`.
Use it for a backdrop filter when the only draw inside the layer is a rectangular tint.
The renderer uses a single-sample attachment when the layer and transformed bounds align
with device pixels. The backdrop filter and the window target keep their existing sampling.

### Vulkan surfaces

Extension level 2 exposes `ImpellerVulkanSwapchainCreateWithSizeNew` and
`ImpellerVulkanSwapchainSetSize`. On Android, pass the current physical size from
the surface lifecycle at creation and update it on the render thread before acquiring
another drawable after a resize. A call with positive dimensions takes ownership of
the surface at creation, including when Vulkan swapchain creation fails.

Extension level 3 adds `ImpellerSurfaceCreateVulkanOffscreenNew`. It returns a reusable
Vulkan surface and a separately retained RGBA8 texture. Draw the backdrop or effect pass
into the surface, then sample its texture on the same context and render thread. Each
draw clears to transparent and uses an offscreen submission. The surface has depth
and stencil for Impeller clips and does not require an Android window or CPU readback.

Extension level 3 also exposes Impeller's runtime stage compiler through
`ImpellerFragmentProgramCompileVulkanNew` on Android, and on Windows since extension
level 9. Builds without Vulkan (iOS, wasm32) return `NULL`. The synchronous call takes self-contained
GLSL and can run on a worker thread without a graphics context. Use
`ImpellerFragmentProgramVisitVulkanBindings` to discover the packed uniforms and
sampler order before recording the effect into a display list.
Vulkan IPLR output from this compiler records the sampler bindings from SPIR-V
so a dual-sampler effect can keep declaration order at the API boundary.
Stages without binding metadata use the existing sequential binding fallback.

Extension level 4 adds `ImpellerFragmentProgramCompileVulkanCachedNew`. It uses
the app's code cache to retain the exact compiled stage and its reflection across
launches. Cache reads and writes run on the caller's compiler worker. The cache
keeps up to 128 stage entries of at most 512 KiB each. A missing, incompatible
or damaged entry falls back to compilation.

Extension level 3 exposes `kImpellerPixelFormatRGBA32Float` for sampled textures
uploaded through `ImpellerTextureCreateWithContentsNew`. Minion uses it for
full-precision image LUT atlases.

With extension level 3, `ImpellerContextCreateVulkanWithCacheDirectoryNew` accepts an
existing application-owned directory for the Vulkan pipeline cache. Impeller checks
cache compatibility with the current driver. The interop swapchain schedules writes
on Impeller workers periodically and when the swapchain is released.
Extension level 4 also lets an idle embedder schedule that write through
`ImpellerContextPersistVulkanPipelineCache`.

Extension level 5 exposes `ImpellerFragmentProgramPrepareVulkanRect`. It registers
the fragment and sends the source-over rectangle pipeline to Impeller's Vulkan
compile queue. Call it on a worker, retain the context and program, and serialize
a program's first preparation with its first draw. It takes the target used by
the draw, either the multisampled window or the single-sample RGBA8 scratch
surface. Impeller still resolves the pipeline descriptor for the actual pass.
Extension level 6 exposes `ImpellerFragmentProgramPrepareVulkanRectVariants`.
It can enqueue both targets after registering the stage once. A backdrop shader
can draw to the window and be replayed into the scratch surface of a later
backdrop in the same display list.

Extension level 7 lets a renderer use one transient buffer arena for a
sequence of Vulkan offscreen passes. Submit each pass with
`ImpellerSurfaceDrawVulkanOffscreenPass`, then call
`ImpellerContextFinishVulkanOffscreenPasses` on the same render thread,
including when the sequence exits early. Each pass still submits in order.
New passes start on a non-coherent memory atom boundary, and the final reset
records the submission that last used the arena.

Extension level 8 can group a backdrop's capture and blur passes between
`ImpellerContextBeginVulkanOffscreenBatch` and
`ImpellerContextSubmitVulkanOffscreenBatch`. It uses Impeller's ordered
command buffer queue and fence tracking. A direct queue submission on the
recording thread drains the preceding work first. Drivers with Impeller's
batching workaround continue to submit each pass. Submit an open group before
drawing to the window or advancing the transient arena.

Extension level 9 ([`patches/external-texture.patch`](patches/external-texture.patch)) adds:

- `ImpellerTextureCreateVulkanExternalNew` imports a Direct3D 11 texture shared
  through an NT handle (`IDXGIResource1::CreateSharedHandle`) as a sampled Vulkan
  texture with `VK_KHR_external_memory_win32`, without copying it. Windows video and
  camera frames use it. Elsewhere, or when the device cannot import the format, it
  returns `NULL`.
- `ImpellerSurfaceReadPixelsNew` copies a Vulkan offscreen surface into a caller
  buffer (tightly packed premultiplied RGBA8, top row first) and waits for the GPU,
  for golden test captures. It returns `false` for other surfaces and without Vulkan.
- `kImpellerPixelFormatBGRA8888` for BGRA frames and images.
- The runtime stage compiler on Windows (see extension level 3).

The wasm32 SDK has the same header and extension level. Its OpenGL ES entry points
(`ImpellerContextCreateOpenGLESNew`, `ImpellerSurfaceCreateWrappedFBONew`,
`ImpellerTextureCreateWithOpenGLTextureHandleNew`, …), typography and display list
extensions work on WebGL 2. The Vulkan entry points exist and fail: they return
`NULL` or `false`.

Vulkan swapchain drawables use Impeller's per-window surface context. The final
onscreen command buffer is submitted with the swapchain's acquire semaphore and the
transition to the presentation layout. Offscreen draws continue to use the device context.

`ImpellerVulkanSwapchainCreateAHBNew` can present Android hardware buffers through
SurfaceControl. It accepts a borrowed native window and the size from Android's
surface lifecycle. Callers can use the KHR factory if the device cannot create
the hardware-buffer swapchain. On Android 12 and later, the first native-owned
buffer transaction enables SurfaceControl back pressure, so a newer transaction
waits for the pending buffer instead of replacing it.

Unexpected KHR presentation errors propagate to the embedder through the existing
`ImpellerSurfacePresent` result. Out-of-date and suboptimal surfaces keep Impeller's
existing acquire-time recovery path.

## Release assets

```
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-android-arm64-v8a.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-android-armeabi-v7a.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-android-x86_64.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-ios-arm64.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-ios-simulator-arm64.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-ios-simulator-x86_64.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-windows-x64.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-windows-arm64.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-windows-x64-angle.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-windows-arm64-angle.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/impeller-sdk-wasm32.zip
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/SHA256SUMS
```

A release can hold only some of the targets. `SHA256SUMS` lists the files of a release.

Each zip includes `include/impeller.h`, `include/impeller.hpp`, `README.md`, `examples/` and
`LICENSE.sdk.md`, and the libraries of its platform:

| Platform | Libraries                                                                                                                                                                                                                                      |
| -------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Android  | `lib/libimpeller.so`, `lib/libimpeller.a`                                                                                                                                                                                                      |
| iOS      | `lib/libimpeller.a` (link the one for the app's destination and CPU)                                                                                                                                                                           |
| Windows  | `lib/impeller.dll`, its import library `lib/impeller.dll.lib`, the static `lib/impeller.lib` and `bin/impellerc.exe`; ANGLE's `lib/libEGL.dll` and `lib/libGLESv2.dll` with their import libraries and `include/{EGL,GLES2,GLES3,KHR}` headers |
| wasm32   | `lib/libimpeller.a`                                                                                                                                                                                                                            |

Every zip also includes `LICENSE` (Flutter's BSD-3-Clause license), `THIRD_PARTY_LICENSES` (the
engine's license list for bundled third-party code), `MINION.md` and the patches it was built
with. Android libraries retain their debug symbols. Strip them when packaging an Android app.

The Windows DLL links the C runtime statically and imports only Windows system DLLs
(`KERNEL32.dll`, `USER32.dll`, `SHLWAPI.dll` and, delay-loaded for crash stack traces,
`dbghelp.dll`); the caller passes Vulkan's `vkGetInstanceProcAddr` to
`ImpellerContextCreateVulkanNew`. The Windows DLL also has Impeller's OpenGL ES backend
(`ImpellerContextCreateOpenGLESNew`) for systems without Vulkan 1.1. Its zip bundles ANGLE from
the engine checkout, built for Direct3D 11 (WARP when there is no GPU), which provides that
OpenGL ES; ANGLE's license is `LICENSE.angle`. Its DLLs link the C runtime statically and import
only Windows system DLLs. The wasm32 archive is built with the
engine's Emscripten (3.1.70) with `-pthread` and `-sSUPPORT_LONGJMP=wasm`, without C++
exceptions or LTO, so the archive holds wasm objects rather than LLVM bitcode. It links into
Emscripten modules built with the same Emscripten version, `-pthread` and `-fwasm-exceptions`, as
the Minion web runtime is; ICU, which Skia's paragraph layout needs, is inside the archive. It
needs WebGL 2 (`-sMIN_WEBGL_VERSION=2`). The OpenGL ES context gets its functions through the
callback passed to `ImpellerContextCreateOpenGLESNew`, so `-sGL_ENABLE_GET_PROC_ADDRESS=1` is
needed for `emscripten_webgl_get_proc_address`. The font manager is empty: register fonts with
`ImpellerTypographyContextRegisterFont`.

## Building

Android and wasm32 targets need a Linux x64 host (WSL 2 works). iOS targets need macOS with
Xcode, the iOS SDKs and the Metal compiler. Windows targets need Windows. Allow space for a
~30 GB checkout and ~10 GB of build output per target.

```sh
./build.sh sync                 # depot_tools, flutter/flutter at REVISION, gclient sync
./build.sh build                # the host's default targets (Android, iOS or Windows)
./build.sh build arm64-v8a      # one Android ABI
./build.sh build ios-arm64      # one iOS device build
./build.sh build ios-simulator-arm64  # one Apple silicon simulator build
./build.sh build windows-arm64  # one Windows build
./build.sh build windows-x64-angle  # one Windows build without Vulkan
./build.sh sync wasm32          # also fetch Emscripten; skip Android and Fuchsia dependencies
./build.sh build wasm32         # the web build
./build.sh all                  # sync + build
```

### Windows

Run `build.sh` from Git Bash. It uses the installed Visual Studio and Windows SDK instead of
Google's toolchain package (`DEPOT_TOOLS_WIN_TOOLCHAIN=0`) and depot_tools' Python. It needs:

- Visual Studio 2022 or 2026 (Build Tools are enough) with the C++ x64/x86 build tools, and the
  ARM64 build tools for `windows-arm64`. The newest installation with the x64 tools is used;
  set `GYP_MSVS_VERSION` and `vs<version>_install` to pick another.
- A Windows 10 or 11 SDK with the Debugging Tools for Windows (the engine copies
  `dbghelp.dll`). Without the pinned 10.0.22621.0, the newest installed SDK is used; set
  `WINDOWS_SDK_VERSION` to pick another ([`windows-toolchain.patch`](patches/windows-toolchain.patch)).
- Long paths enabled in Windows (`LongPathsEnabled`). The script makes its git calls use long
  paths and LF line endings without changing the global git configuration.
- ~70 GB for the checkout and two targets. Put `IMPELLER_SDK_WORK` on a large disk:

```sh
IMPELLER_SDK_WORK=D:/impeller-sdk-work ./build.sh all
```

### wasm32 in WSL

The web build runs on Linux. On Windows, use a WSL 2 distribution and keep the checkout in its
own file system (not under `/mnt`), which is much faster:

```powershell
wsl --install Ubuntu-24.04 --name impeller-wasm --location <folder>
```

```sh
apt-get install -y git curl python3 xz-utils unzip zip pkg-config lsb-release file bzip2
cd /mnt/<drive>/<path>/impeller-sdk    # this repository, through the Windows mount
IMPELLER_SDK_WORK=$HOME/impeller-sdk-work ./build.sh all wasm32
```

`sync wasm32` sets `download_emsdk` so that gclient fetches and activates the engine's pinned
Emscripten under `engine/src/flutter/prebuilts/emsdk`. A sync for wasm32 alone also skips the
Android and Fuchsia dependencies (~13 GB in total). The zip is written to `out/` of this
repository.

| Variable            | Default               | Meaning                                                 |
| ------------------- | --------------------- | ------------------------------------------------------- |
| `IMPELLER_SDK_WORK` | `~/impeller-sdk-work` | depot_tools, the flutter checkout and build directories |
| `IMPELLER_SDK_OUT`  | `./out`               | release zips and `SHA256SUMS`                           |
| `MINION_RELEASE`    | `RELEASE`             | `<n>` written into `MINION.md`                          |
| `JOBS`              | host CPU count        | ninja parallelism                                       |

`build` resets the flutter checkout to `REVISION` before applying the patches, so it can be rerun
after editing a patch; ninja only recompiles what changed. Every target builds
`flutter/impeller/toolkit/interop:sdk`:

| Target  | Flutter configuration                                                                                                                                 |
| ------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- |
| Android | `--android --android-cpu=<cpu> --no-lto`                                                                                                              |
| iOS     | `--ios`, adding `--simulator --simulator-cpu=<cpu>` for simulator builds                                                                              |
| Windows | `--runtime-mode release`, adding `--windows-cpu arm64` for arm64 (Flutter's `windows_host_engine` and `windows_arm_host_engine` builders), `--no-lto` |
| wasm32  | `--wasm --runtime-mode release`; ninja target `impeller_sdk`                                                                                          |

The wasm32 SDK builds in its own Emscripten toolchain, `//build/toolchain/wasm:impeller_sdk`
([`wasm.patch`](patches/wasm.patch)). It compiles with `-pthread` and `-sSUPPORT_LONGJMP=wasm`,
turns off LTO, builds fml's ICU loader (`fml_wasm_icu`, off upstream on wasm) and loads only the targets the
SDK needs; in the default wasm toolchain, the interop and renderer tests would pull in the Dart
runtime, which does not build for WebAssembly.

### Patches

[`patches/`](patches) holds one patch per change, applied to the flutter checkout in this order:

| Patch                     | Change                                                                                                                                                                                                                         |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `windows-toolchain`       | Select an installed Windows SDK (`WINDOWS_SDK_VERSION`)                                                                                                                                                                        |
| `interop`                 | Typography, Vulkan surfaces, offscreen passes and the runtime stage compiler (extension levels 1–8)                                                                                                                            |
| `vulkan-pixel-writer`     | Write uploads directly into Vulkan staging memory                                                                                                                                                                              |
| `canvas-atlas`            | Ordered texture atlas drawing                                                                                                                                                                                                  |
| `live-backdrop`           | Material stages from the live backdrop                                                                                                                                                                                         |
| `native-view-sync`        | Android hardware buffer presents in window transactions                                                                                                                                                                        |
| `khr-deferred-allocation` | Allocate KHR swapchain buffers on first acquire                                                                                                                                                                                |
| `external-texture`        | Direct3D 11 texture import and surface readback (extension level 9)                                                                                                                                                            |
| `wasm`                    | The wasm32 target: GLSL ES 3.00 shaders on WebGL 2, `-pthread`, wasm setjmp, no LTO, the static SDK zip                                                                                                                        |
| `desktop-memory`          | On Windows, build uncommon pipelines on first use, request the minimum KHR swapchain images and start with a smaller glyph atlas and smaller frame buffers                                                                     |
| `gles-runtime-stage`      | Compile Minion runtime effects for OpenGL ES (`ImpellerFragmentProgramCompileGLESNew`), visit their tightly packed inputs, and let live backdrops use GLES stages (extension level 10)                                         |
| `hdr-output`              | `kImpellerPixelFormatRGBA16Float`, RGBA16F Vulkan offscreen surfaces, extended-range scRGB Vulkan swapchains (`VK_EXT_swapchain_colorspace`) and RGBA16F GLES layers under an RGBA16F default framebuffer (extension level 11) |
| `nested-text`             | Collect glyphs with the transform a nested display list is drawn with after `ImpellerDisplayListBuilderResetTransform`, so that its text is not left out                                                                       |
| `backdrop-tint-layer`     | On Windows, draw a backdrop filter with a rectangular tint in a single-sample layer                                                                                                                                            |
| `reuse-backdrop-targets`  | Reuse the render targets of large backdrops that change size                                                                                                                                                                   |
| `translation-cache`       | Reuse the multisampled target of a translated layer; the header defines `IMPELLER_MINION_TRANSLATION_CACHE`                                                                                                                    |
| `optional-vulkan`         | Keep the GLES effect compiler and separate GLES shader outputs when building without Vulkan                                                                                                                                    |

Two patches apply to separate checkouts: `angle-msvc` to ANGLE, on Windows only (it uses the
Microsoft CRT nothrow allocation overloads), and `glslang-compact-instructions` to glslang (it fills
the instruction table only when it is needed).

### GitHub Actions

Run the **Build** workflow manually to upload one artifact per target: the Android ABIs and
`wasm32` on `runner` (Linux), the iOS targets on `ios_runner` (macOS) and the Windows targets
`windows-x64` and `windows-arm64` on `windows_runner`. It does not build the `-angle` targets;
build those with `build.sh`. `targets` limits a test run to the targets you name. Each job checks
the extension level and the exported functions of its SDK; the wasm32 job also links the archive
into a pthread module. Select `skip_ios` for a test run without iOS. Select `release` to publish
the zips of these targets and a `SHA256SUMS` file under `<revision>-minion.<n>`; the release needs
every job to succeed. [`build.yml`](.github/workflows/build.yml)

## Changing a patch

1. Apply the patches before the one to change with `build.sh`, or by hand in the order above,
   and stage the result in the synced checkout with `git add -A`.
2. Apply the patch to change, edit the interop sources or SDK build rules, then regenerate it
   from this repository with
   `git -C "${IMPELLER_SDK_WORK:-$HOME/impeller-sdk-work}/flutter" diff > patches/<name>.patch`.
   The patches after it must still apply.
3. Bump `IMPELLER_MINION_EXTENSIONS` in the patched header when the API changes, and `RELEASE`
   for every new release on the same engine revision.
4. Moving to a new engine revision means updating `REVISION`, resetting `RELEASE` to `1` and
   rebasing the patches.

## License

The scripts, workflow and documentation here are MIT licensed ([`LICENSE`](LICENSE)). The patches
and all SDK builds are Flutter engine code under Flutter's BSD 3-Clause license, with bundled
third-party code under its own licenses; see [`NOTICE`](NOTICE).
