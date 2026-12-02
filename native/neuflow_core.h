// =============================================================================
// AEReality / Shaderly - NeuFlow core (header only, NO onnxruntime / Android / Vulkan dependency)
//
// Everything the optical-flow stage does around the network itself:
//   1. UNIVERSAL PADDING  : any video size / aspect -> aspect-fit letterbox inside ONE square (or fixed WxH) network input.
//   2. PREPROCESS         : RGBA8 -> planar float RGB (NCHW), area-average downscale (bilinear when upscaling), zero padding.
//   3. SCENE ANALYSIS     : mean absolute luma difference between two preprocessed frames (hard cut / held frame detection).
//   4. POSTPROCESS        : network flow (pixels, inference space) -> cropped, sign-corrected, NORMALISED UV velocity.
//   5. fp16 helpers       : an fp16 ONNX export has half-float inputs / outputs.
//
// Kept separate from neuflow_runner.cpp so it can be compiled and tested on a desktop (see native/tests/neuflow_core_test.cpp).
// =============================================================================
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace nf {

// NaN / Inf test by BIT PATTERN. The project builds with -ffast-math (-ffinite-math-only), under which std::isfinite() may be folded to `true` and a NaN from the
// network would reach the GPU. This cannot be folded.
inline bool isFiniteBits(float v) {
    uint32_t b;
    std::memcpy(&b, &v, 4);
    return ((b >> 23) & 0xFFu) != 0xFFu;
}

// ---------------------------------------------------------------------------------------------------------------------
// 1. Letterbox
// ---------------------------------------------------------------------------------------------------------------------
struct Letterbox {
    int inW = 0, inH = 0;          // network input size
    int activeW = 0, activeH = 0;  // size of the picture inside it (aspect preserved)
    int padX = 0, padY = 0;        // offset of the picture inside the network input (centred)
    float scaleX = 1.0f;           // activeW / srcW   (inference pixels per source pixel)
    float scaleY = 1.0f;           // activeH / srcH
};

// Aspect-fit (srcW x srcH) into (inW x inH). The active size is rounded to an even number >= 8 so the crop stays symmetrical.
inline Letterbox computeLetterbox(int srcW, int srcH, int inW, int inH) {
    Letterbox lb;
    lb.inW = inW;
    lb.inH = inH;
    srcW = std::max(srcW, 1);
    srcH = std::max(srcH, 1);
    const float s = std::min((float)inW / (float)srcW, (float)inH / (float)srcH);
    int aw = (int)std::lround((float)srcW * s);
    int ah = (int)std::lround((float)srcH * s);
    aw = std::min(inW, std::max(8, aw & ~1));
    ah = std::min(inH, std::max(8, ah & ~1));
    lb.activeW = aw;
    lb.activeH = ah;
    lb.padX = (inW - aw) / 2;
    lb.padY = (inH - ah) / 2;
    lb.scaleX = (float)aw / (float)srcW;
    lb.scaleY = (float)ah / (float)srcH;
    return lb;
}

// ---------------------------------------------------------------------------------------------------------------------
// 2. Resample (separable). Downscale = exact area average (box filter with fractional coverage), upscale = bilinear.
// ---------------------------------------------------------------------------------------------------------------------
struct AxisTap {
    int start = 0;
    int count = 0;
    int wOff = 0;   // offset into the shared weight array
};

inline void buildAxis(int srcN, int dstN, std::vector<AxisTap>& taps, std::vector<float>& weights) {
    taps.assign((size_t)dstN, AxisTap());
    weights.clear();
    if (dstN <= 0 || srcN <= 0) return;
    if (srcN >= dstN) {
        // area average: dst pixel i covers [i * r, (i + 1) * r) in source pixels
        const double r = (double)srcN / (double)dstN;
        for (int i = 0; i < dstN; ++i) {
            const double a = (double)i * r, b = (double)(i + 1) * r;
            const int s0 = (int)std::floor(a);
            const int s1 = std::min(srcN, (int)std::ceil(b));
            AxisTap t;
            t.start = s0;
            t.count = std::max(1, s1 - s0);
            t.wOff = (int)weights.size();
            double sum = 0.0;
            const size_t base = weights.size();
            for (int k = 0; k < t.count; ++k) {
                const double lo = std::max(a, (double)(s0 + k));
                const double hi = std::min(b, (double)(s0 + k + 1));
                const double w = std::max(0.0, hi - lo);
                weights.push_back((float)w);
                sum += w;
            }
            if (sum <= 0.0) { weights[base] = 1.0f; sum = 1.0; }
            for (int k = 0; k < t.count; ++k) weights[base + (size_t)k] = (float)((double)weights[base + (size_t)k] / sum);
            taps[(size_t)i] = t;
        }
    } else {
        // bilinear, pixel centres (align_corners = false)
        const double r = (double)srcN / (double)dstN;
        for (int i = 0; i < dstN; ++i) {
            double c = ((double)i + 0.5) * r - 0.5;
            c = std::min(std::max(c, 0.0), (double)(srcN - 1));
            const int s0 = (int)std::floor(c);
            const int s1 = std::min(srcN - 1, s0 + 1);
            const float f = (float)(c - (double)s0);
            AxisTap t;
            t.start = s0;
            t.count = (s1 > s0) ? 2 : 1;
            t.wOff = (int)weights.size();
            if (t.count == 2) { weights.push_back(1.0f - f); weights.push_back(f); }
            else weights.push_back(1.0f);
            taps[(size_t)i] = t;
        }
    }
}

// Preprocessed frame: planar float RGB (3 * inW * inH, NCHW, values 0 .. valueMax), zero outside the active picture,
// plus a small luma thumbnail of the active picture for scene analysis.
struct Prepped {
    int inW = 0, inH = 0;
    Letterbox lb;
    std::vector<float> chw;   // 3 planes, each inW * inH
    long long index = -1;     // caller's frame number (-1 = unknown)
    bool valid = false;
};

// rgba: srcW x srcH x 4 (8 bit). swapRB: write B, G, R instead of R, G, B. valueMax: 255 = the network divides by 255 itself, 1 = 0..1 input.
inline void prepFrame(const uint8_t* rgba, int srcW, int srcH, const Letterbox& lb, bool swapRB, float valueMax, Prepped& out) {
    out.inW = lb.inW;
    out.inH = lb.inH;
    out.lb = lb;
    const size_t plane = (size_t)lb.inW * (size_t)lb.inH;
    out.chw.assign(plane * 3, 0.0f);

    std::vector<AxisTap> tx, ty;
    std::vector<float> wx, wy;
    buildAxis(srcW, lb.activeW, tx, wx);
    buildAxis(srcH, lb.activeH, ty, wy);

    // horizontal pass: srcH rows -> activeW columns, 3 channels
    std::vector<float> tmp((size_t)srcH * (size_t)lb.activeW * 3);
    for (int y = 0; y < srcH; ++y) {
        const uint8_t* row = rgba + (size_t)y * (size_t)srcW * 4;
        float* o = tmp.data() + (size_t)y * (size_t)lb.activeW * 3;
        for (int x = 0; x < lb.activeW; ++x) {
            const AxisTap& t = tx[(size_t)x];
            float r = 0.f, g = 0.f, b = 0.f;
            for (int k = 0; k < t.count; ++k) {
                const float w = wx[(size_t)(t.wOff + k)];
                const uint8_t* p = row + (size_t)(t.start + k) * 4;
                r += w * (float)p[0];
                g += w * (float)p[1];
                b += w * (float)p[2];
            }
            o[x * 3 + 0] = r;
            o[x * 3 + 1] = g;
            o[x * 3 + 2] = b;
        }
    }
    // vertical pass -> planar, placed at the pad offset
    const float k255 = valueMax / 255.0f;
    float* P0 = out.chw.data();
    float* P1 = P0 + plane;
    float* P2 = P1 + plane;
    if (swapRB) std::swap(P0, P2);
    for (int y = 0; y < lb.activeH; ++y) {
        const AxisTap& t = ty[(size_t)y];
        const size_t dstRow = (size_t)(lb.padY + y) * (size_t)lb.inW + (size_t)lb.padX;
        for (int x = 0; x < lb.activeW; ++x) {
            float r = 0.f, g = 0.f, b = 0.f;
            for (int k = 0; k < t.count; ++k) {
                const float w = wy[(size_t)(t.wOff + k)];
                const float* p = tmp.data() + ((size_t)(t.start + k) * (size_t)lb.activeW + (size_t)x) * 3;
                r += w * p[0];
                g += w * p[1];
                b += w * p[2];
            }
            P0[dstRow + (size_t)x] = r * k255;
            P1[dstRow + (size_t)x] = g * k255;
            P2[dstRow + (size_t)x] = b * k255;
        }
    }
    out.valid = true;
}

// ---------------------------------------------------------------------------------------------------------------------
// 3. Scene analysis: mean absolute luma difference (0 .. 255 scale) over the ACTIVE picture of two preprocessed frames.
//    Stride-sampled (every `step` pixel) so it costs next to nothing.
// ---------------------------------------------------------------------------------------------------------------------
inline float meanAbsLumaDiff(const Prepped& a, const Prepped& b, bool swappedRB, float valueMax) {
    if (!a.valid || !b.valid || a.inW != b.inW || a.inH != b.inH) return 255.0f;
    const Letterbox& lb = a.lb;
    const size_t plane = (size_t)a.inW * (size_t)a.inH;
    const float* ar = a.chw.data();
    const float* br = b.chw.data();
    const int rI = swappedRB ? 2 : 0, bI = swappedRB ? 0 : 2;
    const float to255 = 255.0f / valueMax;
    double acc = 0.0;
    long long n = 0;
    const int step = std::max(1, std::min(lb.activeW, lb.activeH) / 96);
    for (int y = 0; y < lb.activeH; y += step) {
        const size_t row = (size_t)(lb.padY + y) * (size_t)a.inW + (size_t)lb.padX;
        for (int x = 0; x < lb.activeW; x += step) {
            const size_t o = row + (size_t)x;
            const float la = 0.2126f * ar[plane * rI + o] + 0.7152f * ar[plane + o] + 0.0722f * ar[plane * bI + o];
            const float lbv = 0.2126f * br[plane * rI + o] + 0.7152f * br[plane + o] + 0.0722f * br[plane * bI + o];
            acc += std::fabs((double)(la - lbv));
            ++n;
        }
    }
    return n > 0 ? (float)(acc / (double)n) * to255 : 0.0f;
}

// ---------------------------------------------------------------------------------------------------------------------
// 4. Postprocess
//    flow: planar [2][inH][inW] in INFERENCE pixels, displacement current -> previous frame (img0 = current, img1 = previous).
//    The content moved the OTHER way (previous -> current), so the velocity of the content at the current frame = -flow.
//    velocityUV = -flow / (activeW, activeH), cropped to the active picture, interleaved (u, v), activeW * activeH * 2 floats.
//    Meaning: fraction of the frame width / height the content travels per frame. Independent of the source resolution.
// ---------------------------------------------------------------------------------------------------------------------
inline void flowToVelocityUV(const float* flow, const Letterbox& lb, std::vector<float>& outUV) {
    const size_t plane = (size_t)lb.inW * (size_t)lb.inH;
    outUV.resize((size_t)lb.activeW * (size_t)lb.activeH * 2);
    const float ix = 1.0f / (float)lb.activeW, iy = 1.0f / (float)lb.activeH;
    for (int y = 0; y < lb.activeH; ++y) {
        const size_t src = (size_t)(lb.padY + y) * (size_t)lb.inW + (size_t)lb.padX;
        float* o = outUV.data() + (size_t)y * (size_t)lb.activeW * 2;
        for (int x = 0; x < lb.activeW; ++x) {
            float fx = flow[src + (size_t)x];
            float fy = flow[plane + src + (size_t)x];
            if (!isFiniteBits(fx)) fx = 0.0f;
            if (!isFiniteBits(fy)) fy = 0.0f;
            o[x * 2 + 0] = -fx * ix;
            o[x * 2 + 1] = -fy * iy;
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// 5. fp16
// ---------------------------------------------------------------------------------------------------------------------
inline uint16_t floatToHalf(float f) {
    uint32_t x;
    std::memcpy(&x, &f, 4);
    const uint32_t sign = (x >> 16) & 0x8000u;
    int32_t e = (int32_t)((x >> 23) & 0xFF) - 127 + 15;
    uint32_t m = x & 0x7FFFFFu;
    if (((x >> 23) & 0xFF) == 0xFF) return (uint16_t)(sign | 0x7C00u | (m ? 0x200u : 0u));   // inf / nan
    if (e >= 31) return (uint16_t)(sign | 0x7C00u);                                         // overflow -> inf
    if (e <= 0) {
        if (e < -10) return (uint16_t)sign;                                                  // underflow -> 0
        m |= 0x800000u;
        const int shift = 14 - e;
        uint32_t half = m >> shift;
        const uint32_t rem = m & ((1u << shift) - 1u);
        const uint32_t halfway = 1u << (shift - 1);
        if (rem > halfway || (rem == halfway && (half & 1u))) ++half;
        return (uint16_t)(sign | half);
    }
    uint32_t half = ((uint32_t)e << 10) | (m >> 13);
    const uint32_t rem = m & 0x1FFFu;
    if (rem > 0x1000u || (rem == 0x1000u && (half & 1u))) ++half;                           // round to nearest even (carry into exponent is correct)
    return (uint16_t)(sign | half);
}

inline float halfToFloat(uint16_t h) {
    const uint32_t sign = ((uint32_t)h & 0x8000u) << 16;
    uint32_t e = ((uint32_t)h >> 10) & 0x1Fu;
    uint32_t m = (uint32_t)h & 0x3FFu;
    uint32_t x;
    if (e == 0) {
        if (m == 0) x = sign;
        else {
            // subnormal half -> normal float
            e = 127 - 15 + 1;
            while ((m & 0x400u) == 0) { m <<= 1; --e; }
            m &= 0x3FFu;
            x = sign | (e << 23) | (m << 13);
        }
    } else if (e == 31) {
        x = sign | 0x7F800000u | (m << 13);
    } else {
        x = sign | ((e - 15 + 127) << 23) | (m << 13);
    }
    float f;
    std::memcpy(&f, &x, 4);
    return f;
}

}  // namespace nf
