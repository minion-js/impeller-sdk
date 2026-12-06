# Minion Impeller SDK

Builds of Flutter's [Impeller interop SDK](https://github.com/flutter/flutter/tree/master/engine/src/flutter/impeller/toolkit/interop)
(`impeller_sdk.zip`) for Android and iOS. The patch exposes typography features that the engine's
text stack (`txt` / SkParagraph) already implements, adds explicit Vulkan drawable sizes for Android,
and enables packaging the static SDK for iOS.

- Engine: flutter/flutter at the commit in [`REVISION`](REVISION)
  (`685f4cfaa9d07d1504a7d1bf8a8daa8573000d57`), the revision Minion pins.
- Android ABIs: `arm64-v8a`, `armeabi-v7a`, `x86_64`.
- iOS targets: arm64 devices and arm64 or x86_64 simulators.
- Releases: `<revision>-minion.<n>`, where `<n>` is [`RELEASE`](RELEASE).

## What the patch adds

`include/impeller.h` defines `IMPELLER_MINION_EXTENSIONS` (currently `8`). Guard every use so the
same code still compiles against the stock SDK:

```c
#if defined(IMPELLER_MINION_EXTENSIONS) && IMPELLER_MINION_EXTENSIONS >= 1
ImpellerParagraphStyleSetLetterSpacing(style, 1.5f);
#endif
```

`IMPELLER_VERSION` is unchanged.

| Feature | API |
| --- | --- |
| Letter spacing | `ImpellerParagraphStyleSetLetterSpacing` |
| Word spacing | `ImpellerParagraphStyleSetWordSpacing` |
| Even leading for line height | `ImpellerParagraphStyleSetHalfLeading` |
| OpenType features (`tnum`, `liga`, `smcp`, …) | `ImpellerParagraphStyleSetFontFeature`, `ImpellerParagraphStyleClearFontFeatures` |
| Variable font axes (`wght`, `wdth`, `opsz`, …) | `ImpellerParagraphStyleSetFontVariationAxis`, `ImpellerParagraphStyleClearFontVariationAxes` |
| Text shadows | `ImpellerTextShadow`, `ImpellerParagraphStyleAddTextShadow`, `ImpellerParagraphStyleClearTextShadows` |
| Inline placeholders | `ImpellerPlaceholderStyle`, `ImpellerParagraphBuilderAddPlaceholder`, `ImpellerParagraphGetPlaceholderRects` |
| Boxes for a text range | `ImpellerParagraphGetRectsForRange` |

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

Android extension level 3 also exposes Impeller's runtime stage compiler through
`ImpellerFragmentProgramCompileVulkanNew`. The synchronous call takes self-contained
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
https://github.com/minion-js/impeller-sdk/releases/download/<revision>-minion.<n>/SHA256SUMS
```

Each zip includes `include/impeller.h`, `include/impeller.hpp`, `lib/libimpeller.a`,
`README.md`, `examples/` and `LICENSE.sdk.md`. Android zips also include `lib/libimpeller.so`.
On iOS, link the static library for the app's destination and CPU. Both platforms include
`LICENSE` (Flutter's BSD-3-Clause license), `THIRD_PARTY_LICENSES` (the engine's license list for
bundled third-party code), `MINION.md`, `interop.patch` and `vulkan-pixel-writer.patch`. Android libraries retain their debug
symbols. Strip them when packaging an Android app.

## Building

Android targets need a Linux x64 host (WSL 2 works). iOS targets need macOS with Xcode,
the iOS SDKs and the Metal compiler. Allow space for a ~30 GB checkout and ~10 GB of
build output per target.

```sh
./build.sh sync                 # depot_tools, flutter/flutter at REVISION, gclient sync
./build.sh build                # all Android targets on Linux or all iOS targets on macOS
./build.sh build arm64-v8a      # one Android ABI
./build.sh build ios-arm64      # one iOS device build
./build.sh build ios-simulator-arm64  # one Apple silicon simulator build
./build.sh all                  # sync + build
```

| Variable | Default | Meaning |
| --- | --- | --- |
| `IMPELLER_SDK_WORK` | `~/impeller-sdk-work` | depot_tools, the flutter checkout and build directories |
| `IMPELLER_SDK_OUT` | `./out` | release zips and `SHA256SUMS` |
| `MINION_RELEASE` | `RELEASE` | `<n>` written into `MINION.md` |
| `JOBS` | host CPU count | ninja parallelism |

`build` resets the flutter checkout to `REVISION` before applying the patch, so it can be rerun
after editing the patch; ninja only recompiles what changed. Both platforms build
`flutter/impeller/toolkit/interop:sdk`. Android uses Flutter's `--android --android-cpu=<cpu> --no-lto`
configuration. iOS uses `--ios`, adding `--simulator --simulator-cpu=<cpu>` for simulator builds.

### GitHub Actions

Run the **Build** workflow manually to upload one artifact per target. Select `skip_ios` for an
Android-only run. Select `release` to publish the built SDK zips and a `SHA256SUMS` file under
`<revision>-minion.<n>`. Use `runner` to select the Linux runner for Android and `ios_runner`
to select the macOS runner when building iOS.
[`build.yml`](.github/workflows/build.yml)

## Changing the patch

1. Edit the interop sources or SDK build rules in the synced Flutter checkout. From this
   repository, regenerate the patch with
   `git -C "${IMPELLER_SDK_WORK:-$HOME/impeller-sdk-work}/flutter" diff > patches/interop.patch`.
2. Bump `IMPELLER_MINION_EXTENSIONS` in the patched header when the API changes, and `RELEASE`
   for every new release on the same engine revision.
3. Moving to a new engine revision means updating `REVISION`, resetting `RELEASE` to `1` and
   rebasing the patch.

## License

The scripts, workflow and documentation here are MIT licensed ([`LICENSE`](LICENSE)). The patch
and all SDK builds are Flutter engine code under Flutter's BSD 3-Clause license, with bundled
third-party code under its own licenses; see [`NOTICE`](NOTICE).
