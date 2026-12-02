// =============================================================================
// AEReality / Shaderly - MotionBlurParams: the creative controls of the NeuFlow motion blur.
//
// ABI: nine 4-byte fields, no padding (36 bytes). The Dart mirror is class MotionBlurParamsNative in lib/motion_blur_params.dart.
// Change both together or neither. `enabled` is an int32 (not a C++ bool) so both sides agree on the size.
// =============================================================================
#pragma once
#include <cstdint>

extern "C" {
struct MotionBlurParams {
    int32_t enabled;            // 0 / 1
    int32_t qualityPreset;      // 0 = Fast (256), 1 = Balanced (384), 2 = Ultra (512): the NeuFlow proxy size
    float   shutterAngle;       // 0 .. 2    exposure as a fraction of a frame: 0.5 = 180 deg (natural), 1.0 = 360 deg (heavy streaks)
    float   shutterPhase;       // -0.5 .. 0.5   0 = centred both ways, -0.5 = trail behind the motion, +0.5 = leads it
    int32_t samples;            // 8 .. 32   samples along the streak
    float   streakIntensity;    // 1 .. 3    power-mean exponent in linear light: 1 = plain average, higher = highlights smear brighter
    float   edgeSnap;           // 0 .. 1    joint-bilateral edge awareness of the upsampled flow (anti-jello)
    float   motionThreshold;    // 0 .. 0.05 velocity (fraction of the frame per frame) below which a pixel is left untouched
    float   maxBlurClamp;       // 0.01 .. 0.25  longest streak as a fraction of the frame diagonal
};
}
static_assert(sizeof(MotionBlurParams) == 36, "MotionBlurParams must stay 36 bytes (Dart mirror)");

// Slots of the Motion S block inside the uniform buffer (motionS[i] in the shader = MOS(i)). The native side writes the blur controls there,
// so the Dart side never needs these numbers. 160..191 is the NeuFlow block; 0..15 and 80..88 keep their old meaning (header, Glitch Edge).
namespace mo_slots {
constexpr int kShutterAngle = 160;
constexpr int kShutterPhase = 161;
constexpr int kSamples = 162;
constexpr int kStreak = 163;
constexpr int kEdgeSnap = 164;
constexpr int kThreshold = 165;
constexpr int kMaxBlur = 166;
constexpr int kFlowValid = 167;   // 1 = a NeuFlow field was uploaded for this frame
constexpr int kFlowW = 168;       // size of the uploaded field (texels)
constexpr int kFlowH = 169;
}  // namespace mo_slots
