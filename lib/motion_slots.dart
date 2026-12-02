// =============================================================================
// AEReality / Shaderly - Motion S: shared settings, Glitch Edge, intermediate-video settings and uniform packing.
//
// NEUFLOW REWRITE. The motion blur itself is no longer a list of slots: its controls live in MotionBlurSettings (motion_blur_params.dart) and travel to the
// native side as a MotionBlurParams struct, which writes them into motionS[160..169] (native/motion_blur_params.h). What is left in this flat list are the
// controls that are NOT the blur:
//   header  : opacity (1), custom blend (2), blend with original (3), protect detail (4)
//   Glitch Edge (own optional effect, 80..88)
// Everything the old suite had for the removed CPU flow estimate / Lucas-Kanade / Smear / Duplicate / Main shutter is gone, together with its slot numbers
// (they are simply unused; an old save that still contains them loads fine, sanitize() ignores them).
//
// UNIFORM LAYOUT: Motion S owns floats 5376..6399 of the uniform buffer (shader: motionS[1024]). Time Slice keeps 6400..7423. Total buffer = Vfx.uboFloats.
// Header slots 5..9 and the NeuFlow block 160..169 are written by the NATIVE side, never here.
// =============================================================================

import 'dart:typed_data';

import 'vfx_slots.dart';

class MotionS {
  static const int size = 1024;
  static const int packBase = 5376;

  /// Intermediate (processed video kept in app-support/motion_s) is encoded by the phone's HARDWARE encoder (MediaCodec, MediaCodecEncoder.kt), never by FFmpeg.
  /// Codec: 'hevc' (default: better for smears and blurs at the same bitrate) or 'h264'. Runtime value: set by the PROCESS panel "Codec" chips,
  /// saved / loaded by SettingsStore (app_settings.dart).
  static String intermediateCodec = 'hevc';

  /// Bitrate of the intermediate in Mbps. One of [bitrateOptions]. Runtime value: PROCESS panel "Bitrate" chips, saved by SettingsStore.
  static const List<int> bitrateOptions = [10, 15, 25, 30, 40, 50, 80];
  static int bitrateMbps = 25;

  static String sanitizeCodec(Object? v) => v == 'h264' ? 'h264' : 'hevc';
  static int sanitizeBitrate(Object? v) => (v is num && bitrateOptions.contains(v.toInt())) ? v.toInt() : 25;

  /// Legacy software-encoder preset (libx265 / libx264). The hardware encoder has no preset; the value is kept only so a saved accent.json still loads.
  static String x265Preset = 'veryfast';

  /// Any value that is not exactly 'fast' becomes 'veryfast' (bad file, corrupted storage, a future version's value).
  static String sanitizePreset(Object? v) => v == 'fast' ? 'fast' : 'veryfast';

  // ---- header (shader slots 0..13) ----
  static const int opacity = 1, blend = 2, origMix = 3, protect = 4;
  static const int linearLight = 11; // always 1: the streak is accumulated in linear light

  // ---- Glitch Edge (own optional effect) ----
  // gHold (86) belonged to the frame hold, which needed the previous frame inside the blur pass; the NeuFlow pipeline uploads one frame only, so it was removed.
  static const int gOn = 80, gAmount = 81, gBands = 82, gBandSize = 83, gSpeed = 84, gSeed = 85, gHold = 86, gEdgeGate = 87, gChance = 88;

  static List<double> defaults() {
    final f = List<double>.filled(size, 0.0);
    f[opacity] = 1.0;
    f[blend] = 0.0; // 0 = default compositing, n = LayerBlendMode index + 1
    f[origMix] = 0.0;
    f[protect] = 0.0;
    f[linearLight] = 1.0;

    f[gOn] = 0.0;
    f[gAmount] = 0.35;
    f[gBands] = 24.0;
    f[gBandSize] = 0.035;
    f[gSpeed] = 1.0;
    f[gSeed] = 5.0;
    f[gHold] = 0.0;
    f[gEdgeGate] = 0.7;
    f[gChance] = 0.35;
    return f;
  }

  /// Fixes length / NaN so a broken save can never corrupt the GPU block. Only the slots that still exist are read.
  static List<double> sanitize(List<double>? src) {
    final d = defaults();
    if (src == null) return d;
    const keep = <int>[opacity, blend, origMix, protect, gOn, gAmount, gBands, gBandSize, gSpeed, gSeed, gEdgeGate, gChance];
    for (final i in keep) {
      if (i < src.length) {
        final v = src[i];
        if (!v.isNaN && !v.isInfinite) d[i] = v;
      }
    }
    d[opacity] = d[opacity].clamp(0.0, 1.0).toDouble();
    d[origMix] = d[origMix].clamp(0.0, 1.0).toDouble();
    d[protect] = d[protect].clamp(0.0, 1.0).toDouble();
    d[gAmount] = d[gAmount].clamp(0.0, 1.0).toDouble();
    d[gBandSize] = d[gBandSize].clamp(0.005, 0.15).toDouble();
    d[gChance] = d[gChance].clamp(0.0, 1.0).toDouble();
    d[gSpeed] = d[gSpeed].clamp(0.0, 4.0).toDouble();
    d[gEdgeGate] = d[gEdgeGate].clamp(0.0, 1.0).toDouble();
    return d;
  }

  /// The complete uniform buffer for one Motion S frame (always Vfx.uboFloats floats). Only the shared + Glitch Edge slots are filled here;
  /// the native side adds the frame header (5..9) and the NeuFlow block (160..169) from the MotionBlurParams struct.
  static Float32List pack({
    required List<double> s,
    required int w,
    required int h,
    required double timeSeconds,
  }) {
    final u = Float32List(Vfx.uboFloats);
    u[0] = timeSeconds;
    u[3] = w.toDouble();
    u[4] = h.toDouble();
    final b = packBase;
    for (int i = opacity; i <= protect; i++) {
      u[b + i] = s[i];
    }
    for (int i = gOn; i <= gChance; i++) {
      u[b + i] = s[i];
    }
    u[b + linearLight] = 1.0;
    return u;
  }
}
