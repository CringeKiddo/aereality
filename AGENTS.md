# Repo conventions

Shaderly (AEReality) is a private, offline Flutter + Dart app with a C++ Vulkan FFI core. It is not going public. Target phone: Nuu N20 (8-bit only). CI is GitHub Actions (build-apk.yml).

## Do not delete these files
- lib/export_service.dart
- lib/export_services.dart
- LegacyExportMatrix in lib/constants.dart

Intentionally kept as deprecated fallbacks by the owner.
Zero callers in the live path. Do not delete, rename, or
import them.

## Live export path
export_suite.dart -> export_matrix.dart

## Do not touch
- Anything under assets/shaders/ without reading the
  cross-batch notes in the SUMMARY files.
- UBO size is defined once in vfx_slots.dart as
  Vfx.uboFloats. Never hardcode 6144 or 5376 anywhere else.
  (The C++ side has the same number as `kUboFloats` in vulkan_processor.cpp and the shader has `float reserved[768]`;
  those three must always agree with Vfx.uboFloats. Change all of them together or none.)
- Shader passes are numbered: 1-10 original, 11-12 text
  warp, 13-17 VFX + Sapphire. Do not reuse or renumber.
  (Pass 0 is the primary grade. The pass list above is out of date: the shader header comment at `u_passIndex_dyn` is the source of truth. The next free pass number is 38;
  18 / 19 / 20 / 30 are RESERVED, their Motion S code was removed in the NeuFlow rewrite, do not reuse them.)
- Text has its own glow (textGlowDisk). Do not unify with the
  shared glow.

## Batch history
This repo was built in 9 batches. Batch 08 is polish. Batch 09
is Motion S. Do not start Motion S before batch 08 is signed
off.


## Motion S = NeuFlow optical-flow motion blur (rewrite)

The old Motion S blur (CPU global-motion estimate, block-matching flow passes 18/19/20, Lucas-Kanade pass 30, Smear / Duplicate modes) is GONE. Now:

* Flow: `native/neuflow_runner.cpp` -> **libneuflow_runner.so** (ONNX Runtime). A SEPARATE library, loaded lazily from Dart (`lib/neuflow_bridge.dart`) the first time Motion S needs flow.
  `libvulkan_processor.so` must NEVER link onnxruntime (boot memory). Pure maths (letterbox, resample, fp16, scene diff, flow crop) = `native/neuflow_core.h`, desktop-tested in
  `native/tests/` (build with g++, check with numpy). Flow is requested as (img0 = current, img1 = previous) and negated: velocity on the CURRENT frame's grid, nothing is warped.
* Blur: shader pass **37** (joint-bilateral flow snap, 1/4 res -> `mo_vel`) + pass **21** (linear-light power-mean streak, IGN jitter). Parameters: `struct MotionBlurParams`
  (`native/motion_blur_params.h` <-> `MotionBlurParamsNative` in `lib/motion_blur_params.dart`, 36 bytes, change both). Native writes them into `motionS[160..169]`.
* The project builds with `-ffast-math`: NEVER use `std::isfinite` / `isnan` on data that may contain NaN (use the bit tests `nf::isFiniteBits` / `moFiniteBits`).
* No flow for a frame (frame 0, scene cut, effect off) = pass 21 copies the frame bit-exactly. Held (duplicate) frames: the previous field is carried with x0.85 per held frame.
* The model file lives in `assets/models/` (see the README there). ORT headers/libs: CI unpacks the onnxruntime-android AAR into `native/third_party/onnxruntime/` (not committed).
* Nothing in this rewrite could be compiled where it was written: the first CI run is the first compile of the shader, the C++ and the Dart.


## Split shader bundle (boot-crash fix: the single 915 KB module made the Mali driver run out of memory while compiling)

* `assets/shaders/aereality_core.spv` is produced by CI and is EITHER a plain SPIR-V module OR a bundle of one small module per pass (magic `SPLT`, `tools/make_shader_bundle.py`,
  parsed by `parseBundle()` in `native/vulkan_processor.cpp`). Dart treats it as opaque bytes. Native detects the magic; plain SPIR-V behaves exactly as before.
* Each pass module is built with `glslangValidator -DPASS_ID=<n>` (`u_passIndex` is a constant, see the `#ifdef PASS_ID` block under the push constants) and dead-code-stripped with spirv-opt.
  Do NOT use `spirv-opt -O/-Os` there: they inline every function and can make the module bigger.
* **ADDING A NEW SHADER PASS: add its number to `PASSES` in `.github/workflows/build-apk.yml`.** In split mode `recordPass()` skips (and logs) a pass that has no pipeline.
  Never add a reserved number (18 / 19 / 20 / 30): with no branch for it, `main()` falls through to the full grade code.
* Pipelines are bound inside `recordPass()` (one submit may record several passes), not in `submitAndWait()`.
* If CI cannot build the split (glslang / spirv-opt / spirv-val failure, or the biggest pass is not clearly smaller than the whole), it ships the plain module and prints a `::warning::`.
