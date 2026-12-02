// =============================================================================
// AEReality / Shaderly - NeuFlow motion blur settings
//
//  * MotionBlurParamsNative : ffi.Struct mirror of `struct MotionBlurParams` in native/motion_blur_params.h (nine 4-byte fields, 36 bytes). Change both together.
//  * MotionBlurSettings      : the plain Dart value the UI edits. Clamps every value, converts to / from a List<double> (that is how it crosses the isolate
//                              boundary) and writes itself into a native struct.
//  * MotionBlurPresets       : Quick Presets shown at the top of the Motion S screen.
//
// Defaults are tuned for anime / 3D character edits (shutter 0.85, streak 2.4, edge snap 0.85): heavy-ish streaks, glowing highlights, cel outlines protected.
// =============================================================================

import 'dart:ffi' as ffi;
import 'dart:math' as math;

final class MotionBlurParamsNative extends ffi.Struct {
  @ffi.Int32()
  external int enabled;
  @ffi.Int32()
  external int qualityPreset;
  @ffi.Float()
  external double shutterAngle;
  @ffi.Float()
  external double shutterPhase;
  @ffi.Int32()
  external int samples;
  @ffi.Float()
  external double streakIntensity;
  @ffi.Float()
  external double edgeSnap;
  @ffi.Float()
  external double motionThreshold;
  @ffi.Float()
  external double maxBlurClamp;
}

class MotionBlurSettings {
  bool enabled;
  int qualityPreset; // 0 = Fast (256), 1 = Balanced (384), 2 = Ultra (512)
  double shutterAngle; // 0 .. 2   (x 360 = degrees; 0.5 = 180 deg)
  double shutterPhase; // -0.5 .. 0.5
  int samples; // 8 .. 32
  double streakIntensity; // 1 .. 3
  double edgeSnap; // 0 .. 1
  double motionThreshold; // 0 .. 0.05
  double maxBlurClamp; // 0.01 .. 0.25

  MotionBlurSettings({
    this.enabled = true,
    this.qualityPreset = 1,
    this.shutterAngle = 0.85,
    this.shutterPhase = 0.0,
    this.samples = 16,
    this.streakIntensity = 2.4,
    this.edgeSnap = 0.85,
    this.motionThreshold = 0.001,
    this.maxBlurClamp = 0.10,
  });

  static const List<int> qualitySizes = [256, 384, 512];
  static const List<String> qualityNames = ['Fast', 'Balanced', 'Ultra'];

  /// Network proxy size (square) of the chosen quality tier.
  int get proxySize => qualitySizes[qualityPreset.clamp(0, 2).toInt()];

  MotionBlurSettings clone() => MotionBlurSettings(
        enabled: enabled,
        qualityPreset: qualityPreset,
        shutterAngle: shutterAngle,
        shutterPhase: shutterPhase,
        samples: samples,
        streakIntensity: streakIntensity,
        edgeSnap: edgeSnap,
        motionThreshold: motionThreshold,
        maxBlurClamp: maxBlurClamp,
      );

  void copyFrom(MotionBlurSettings o) {
    enabled = o.enabled;
    qualityPreset = o.qualityPreset;
    shutterAngle = o.shutterAngle;
    shutterPhase = o.shutterPhase;
    samples = o.samples;
    streakIntensity = o.streakIntensity;
    edgeSnap = o.edgeSnap;
    motionThreshold = o.motionThreshold;
    maxBlurClamp = o.maxBlurClamp;
  }

  /// Puts every value inside its legal range (NaN / infinity fall back to the default). Called before the values go anywhere.
  MotionBlurSettings sanitized() {
    double f(double v, double lo, double hi, double def) => (v.isNaN || v.isInfinite) ? def : math.min(hi, math.max(lo, v));
    return MotionBlurSettings(
      enabled: enabled,
      qualityPreset: qualityPreset.clamp(0, 2).toInt(),
      shutterAngle: f(shutterAngle, 0.0, 2.0, 0.85),
      shutterPhase: f(shutterPhase, -0.5, 0.5, 0.0),
      samples: samples.clamp(8, 32).toInt(),
      streakIntensity: f(streakIntensity, 1.0, 3.0, 2.4),
      edgeSnap: f(edgeSnap, 0.0, 1.0, 0.85),
      motionThreshold: f(motionThreshold, 0.0, 0.05, 0.001),
      maxBlurClamp: f(maxBlurClamp, 0.01, 0.25, 0.10),
    );
  }

  /// Flat list for isolate messages (order = field order).
  List<double> toList() => [
        enabled ? 1.0 : 0.0,
        qualityPreset.toDouble(),
        shutterAngle,
        shutterPhase,
        samples.toDouble(),
        streakIntensity,
        edgeSnap,
        motionThreshold,
        maxBlurClamp,
      ];

  static MotionBlurSettings fromList(List<double> l) => MotionBlurSettings(
        enabled: l[0] > 0.5,
        qualityPreset: l[1].round(),
        shutterAngle: l[2],
        shutterPhase: l[3],
        samples: l[4].round(),
        streakIntensity: l[5],
        edgeSnap: l[6],
        motionThreshold: l[7],
        maxBlurClamp: l[8],
      ).sanitized();

  void writeTo(ffi.Pointer<MotionBlurParamsNative> p) {
    final s = sanitized();
    p.ref.enabled = s.enabled ? 1 : 0;
    p.ref.qualityPreset = s.qualityPreset;
    p.ref.shutterAngle = s.shutterAngle;
    p.ref.shutterPhase = s.shutterPhase;
    p.ref.samples = s.samples;
    p.ref.streakIntensity = s.streakIntensity;
    p.ref.edgeSnap = s.edgeSnap;
    p.ref.motionThreshold = s.motionThreshold;
    p.ref.maxBlurClamp = s.maxBlurClamp;
  }

  /// The blur is a no-op when disabled or when the shutter is closed.
  bool get active => enabled && shutterAngle > 0.001;
}

class MotionBlurPreset {
  final String name;
  final String hint;
  final MotionBlurSettings values;
  const MotionBlurPreset(this.name, this.hint, this.values);
}

class MotionBlurPresets {
  MotionBlurPresets._();

  /// The creative values of a preset. The flow quality tier and the on / off switch are NOT part of a creative preset, except for Fast Preview.
  static final List<MotionBlurPreset> all = [
    MotionBlurPreset(
      'Subtle Cinema 180\u00B0',
      'A real movie camera: half a frame of blur, natural highlights.',
      MotionBlurSettings(shutterAngle: 0.5, shutterPhase: 0.0, samples: 16, streakIntensity: 1.3, edgeSnap: 0.75, motionThreshold: 0.001, maxBlurClamp: 0.08),
    ),
    MotionBlurPreset(
      'NodeVideo Edit',
      'Full-frame exposure with glowing streaks, the usual edit look.',
      MotionBlurSettings(shutterAngle: 1.0, shutterPhase: 0.0, samples: 20, streakIntensity: 2.2, edgeSnap: 0.8, motionThreshold: 0.001, maxBlurClamp: 0.12),
    ),
    MotionBlurPreset(
      'Heavy AE RSMB Streak',
      'Long, bright After Effects style streaks on fast motion.',
      MotionBlurSettings(qualityPreset: 2, shutterAngle: 1.6, shutterPhase: 0.0, samples: 28, streakIntensity: 2.8, edgeSnap: 0.85, motionThreshold: 0.001, maxBlurClamp: 0.18),
    ),
    MotionBlurPreset(
      'Anime / 3D Edit',
      'The app default: tuned for cel outlines and glowing highlights.',
      MotionBlurSettings(),
    ),
    MotionBlurPreset(
      'Fast Preview',
      'Smallest flow model and few samples: quickest to see what it does.',
      MotionBlurSettings(qualityPreset: 0, shutterAngle: 0.7, shutterPhase: 0.0, samples: 8, streakIntensity: 1.8, edgeSnap: 0.5, motionThreshold: 0.002, maxBlurClamp: 0.08),
    ),
  ];

  /// Applies [p] to [target]. Keeps the on / off switch; keeps the quality tier too unless the preset is explicit about it (Heavy, Fast).
  static void apply(MotionBlurPreset p, MotionBlurSettings target) {
    final keepEnabled = target.enabled;
    final keepQuality = target.qualityPreset;
    target.copyFrom(p.values);
    target.enabled = keepEnabled;
    final explicitQuality = p.name.startsWith('Heavy') || p.name.startsWith('Fast');
    if (!explicitQuality) target.qualityPreset = keepQuality;
  }

  /// Index of the preset whose creative values equal [s] (within rounding), or -1.
  static int match(MotionBlurSettings s) {
    bool near(double a, double b) => (a - b).abs() < 0.005;
    for (int i = 0; i < all.length; i++) {
      final v = all[i].values;
      if (near(v.shutterAngle, s.shutterAngle) &&
          near(v.shutterPhase, s.shutterPhase) &&
          v.samples == s.samples &&
          near(v.streakIntensity, s.streakIntensity) &&
          near(v.edgeSnap, s.edgeSnap) &&
          (v.motionThreshold - s.motionThreshold).abs() < 0.0002 &&
          near(v.maxBlurClamp, s.maxBlurClamp)) {
        return i;
      }
    }
    return -1;
  }
}
