// =============================================================================
// AEReality / Shaderly - libneuflow_runner.so
//
// ONNX Runtime (Mobile / Android AAR, C++ API) wrapper for the NeuFlow v2 optical-flow network.
//
// A SEPARATE shared library on purpose: libvulkan_processor.so (the boot-critical grade engine) never links or loads onnxruntime. Dart opens this
// library lazily the first time the Motion S screen needs a flow field, so the 40 MB model and the runtime cost nothing at app start (the app already
// runs close to the memory limit during the one-time shader compile).
//
// Contract with the model (NeuFlow_v2/NeuFlow/neuflow.py, forward(img0, img1)):
//   * two inputs img0 / img1, [1, 3, H, W], 0..255 (the network divides by 255 itself), RGB (the training loaders use PIL = RGB).
//   * H, W fixed at export time (init_bhwd bakes the grids in) and multiples of 16.
//   * one output: flow [1, 2, H, W] in INPUT pixels, displacement img0 -> img1.
// The code reads names / shapes / element type from the model at load time instead of assuming them, so a single-input [1, 6, H, W] export, an
// fp16 export or an NHWC flow output also work. Flow is requested as (img0 = CURRENT, img1 = PREVIOUS): the displacement of every pixel of the current
// frame back to where it was, i.e. -velocity. That field lives on the CURRENT frame's grid, so nothing has to be warped.
//
// Nothing here touches Vulkan. The pure maths is in neuflow_core.h (desktop-tested).
// =============================================================================
#include <onnxruntime_cxx_api.h>

#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "neuflow_core.h"

#if defined(__has_include)
#if __has_include(<nnapi_provider_factory.h>)
#include <nnapi_provider_factory.h>
#define NF_HAVE_NNAPI 1
#endif
#endif
#ifndef NF_HAVE_NNAPI
#define NF_HAVE_NNAPI 0
#endif

#ifdef __ANDROID__
#include <android/log.h>
#define NFLOG(...) __android_log_print(ANDROID_LOG_INFO, "NeuFlow", __VA_ARGS__)
#else
#define NFLOG(...) (std::printf(__VA_ARGS__), std::printf("\n"))
#endif

extern "C" {
struct NfOptions {
    float holdThreshold;   // mean luma difference (0..255) below which the frame counts as a held duplicate (default 0.6)
    float cutThreshold;    // mean luma difference above which it is a hard scene cut (default 38)
    int32_t swapRB;        // 1 = feed B, G, R (only for a model exported from the BGR demo script)
    float valueMax;        // 255 = the network divides by 255 itself (default), 1 = it expects 0..1
};
struct NfStats {
    float diff;            // mean luma difference between the two frames (0..255)
    int32_t prepMs;
    int32_t inferMs;
    int32_t flowW;         // size of the returned field
    int32_t flowH;
    int32_t inputW;        // network input size in use
    int32_t inputH;
};
}

namespace {

enum : int32_t { kOk = 0, kCut = 1, kHold = 2, kNeedPrev = 3, kNotOpen = -1, kBadArgs = -2, kCapacity = -3, kOrtError = -4, kBadOutput = -5 };

struct State {
    std::mutex mu;
    std::unique_ptr<Ort::Env> env;
    std::unique_ptr<Ort::Session> session;
    std::vector<std::string> inNames;
    std::string outName;
    int inW = 0, inH = 0;
    bool sixChannel = false;     // one input with 6 channels instead of two with 3
    bool fp16In = false, fp16Out = false;
    bool flowHWC = false;        // output is [.., H, W, 2]
    std::string error;
    nf::Prepped cache;           // the last CURRENT frame, reused as PREVIOUS by the next call (temporal cache)
    std::vector<float> scratchF;
    std::vector<uint16_t> scratchH;
    std::vector<float> flowF;
};

State& S() {
    static State s;
    return s;
}

void setErr(State& s, const char* fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    s.error = buf;
    NFLOG("error: %s", buf);
}

int64_t msSince(const std::chrono::steady_clock::time_point& t0) {
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
}

}  // namespace

extern "C" {

const char* nf_last_error() { return S().error.c_str(); }

void nf_close() {
    State& s = S();
    std::lock_guard<std::mutex> lk(s.mu);
    s.session.reset();
    s.env.reset();
    s.cache = nf::Prepped();
    s.inNames.clear();
    s.flowF.clear();
    s.flowF.shrink_to_fit();
    s.scratchF.clear();
    s.scratchF.shrink_to_fit();
    s.scratchH.clear();
    s.scratchH.shrink_to_fit();
}

void nf_reset() {
    State& s = S();
    std::lock_guard<std::mutex> lk(s.mu);
    s.cache = nf::Prepped();
}

int32_t nf_input_width() { return S().inW; }
int32_t nf_input_height() { return S().inH; }
int32_t nf_is_fp16() { return S().fp16In ? 1 : 0; }

// accel: 0 = CPU (XNNPACK when the build has it, else the plain CPU provider), 1 = NNAPI first (experimental; unsupported nodes stay on the CPU).
// sizeHint: network input size for a model exported with DYNAMIC height / width. A fixed-size model ignores it.
// Returns 1 = ready, 0 = failed (nf_last_error()).
int32_t nf_open(const char* modelPath, int32_t sizeHint, int32_t accel, int32_t threads) {
    State& s = S();
    std::lock_guard<std::mutex> lk(s.mu);
    s.error.clear();
    s.session.reset();
    s.env.reset();
    s.cache = nf::Prepped();
    if (modelPath == nullptr || modelPath[0] == '\0') {
        setErr(s, "no model path");
        return 0;
    }
    try {
        threads = std::max(1, std::min(8, threads <= 0 ? 4 : threads));
        s.env.reset(new Ort::Env(ORT_LOGGING_LEVEL_WARNING, "neuflow"));
        Ort::SessionOptions so;
        so.SetIntraOpNumThreads(threads);
        so.SetInterOpNumThreads(1);
        so.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_EXTENDED);   // EXTENDED, not ALL: lower peak memory while loading on a phone
        so.AddConfigEntry("session.intra_op.allow_spinning", "0");                    // idle worker threads sleep instead of burning battery / UI time
        so.DisableMemPattern();

        bool nnapi = false;
        if (accel == 1) {
#if NF_HAVE_NNAPI
            try {
                // FP16 + never the NNAPI reference CPU (it is slower than ORT's own CPU provider)
                Ort::ThrowOnError(OrtSessionOptionsAppendExecutionProvider_Nnapi(so, NNAPI_FLAG_USE_FP16 | NNAPI_FLAG_CPU_DISABLED));
                nnapi = true;
            } catch (const std::exception& e) {
                NFLOG("NNAPI provider not available (%s), using the CPU", e.what());
            }
#else
            NFLOG("this onnxruntime build has no NNAPI header, using the CPU");
#endif
        }
        if (!nnapi) {
            try {
                so.AppendExecutionProvider("XNNPACK", {{"intra_op_num_threads", std::to_string(threads)}});
                so.SetIntraOpNumThreads(1);   // XNNPACK owns its thread pool
            } catch (const std::exception& e) {
                NFLOG("XNNPACK provider not available (%s), plain CPU provider", e.what());
            }
        }

        s.session.reset(new Ort::Session(*s.env, modelPath, so));
        Ort::AllocatorWithDefaultOptions alloc;

        const size_t nIn = s.session->GetInputCount();
        const size_t nOut = s.session->GetOutputCount();
        if ((nIn != 2 && nIn != 1) || nOut < 1) {
            setErr(s, "unexpected model: %d inputs / %d outputs (NeuFlow has 2 / 1)", (int)nIn, (int)nOut);
            s.session.reset();
            return 0;
        }
        s.inNames.clear();
        for (size_t i = 0; i < nIn; ++i) s.inNames.push_back(s.session->GetInputNameAllocated(i, alloc).get());
        s.outName = s.session->GetOutputNameAllocated(nOut - 1, alloc).get();   // the LAST output is the final flow

        Ort::TypeInfo ti = s.session->GetInputTypeInfo(0);
        auto tsi = ti.GetTensorTypeAndShapeInfo();
        std::vector<int64_t> shp = tsi.GetShape();
        s.fp16In = tsi.GetElementType() == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16;
        if (shp.size() != 4) {
            setErr(s, "input 0 has rank %d, expected 4 (NCHW)", (int)shp.size());
            s.session.reset();
            return 0;
        }
        s.sixChannel = (nIn == 1) && shp[1] == 6;
        int64_t H = shp[2], W = shp[3];
        const int hint = std::max(64, (sizeHint / 16) * 16);
        if (H <= 0) H = hint;   // dynamic axes: use the quality preset size
        if (W <= 0) W = hint;
        if (H % 16 != 0 || W % 16 != 0) {
            setErr(s, "model input %dx%d is not a multiple of 16", (int)W, (int)H);
            s.session.reset();
            return 0;
        }
        s.inW = (int)W;
        s.inH = (int)H;

        Ort::TypeInfo to = s.session->GetOutputTypeInfo(nOut - 1);
        auto tso = to.GetTensorTypeAndShapeInfo();
        s.fp16Out = tso.GetElementType() == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16;
        std::vector<int64_t> os = tso.GetShape();
        s.flowHWC = os.size() >= 3 && os.back() == 2 && os[os.size() - 3] != 2;
        NFLOG("model ready: input %dx%d (%s%s), %s, flow %s, provider %s", s.inW, s.inH, s.fp16In ? "fp16" : "fp32", s.sixChannel ? ", 6ch" : "",
              s.fp16Out ? "fp16 out" : "fp32 out", s.flowHWC ? "NHWC" : "NCHW", nnapi ? "NNAPI+CPU" : "XNNPACK/CPU");
        return 1;
    } catch (const std::exception& e) {
        setErr(s, "could not load the model: %s", e.what());
        s.session.reset();
        return 0;
    }
}

// cur / prev: RGBA8, w x h. prev may be null when frameIndex == (the previous call's frameIndex + 1) (its preprocessed copy is cached).
// outUV: capacity floats, receives flowW * flowH * 2 floats (u, v interleaved) = velocity of the content as a FRACTION OF THE FRAME per frame.
// Returns kOk (flow written) / kCut (hard scene cut: no flow, nothing written) / kHold (held duplicate frame: no flow, nothing written, the caller carries
// the previous field) / kNeedPrev (the cache is empty: call again with prev) / a negative error.
int32_t nf_compute(const uint8_t* cur, const uint8_t* prev, int32_t w, int32_t h, int64_t frameIndex, const NfOptions* opt, float* outUV,
                   int32_t outCapacityFloats, NfStats* stats) {
    State& s = S();
    std::lock_guard<std::mutex> lk(s.mu);
    if (!s.session) return kNotOpen;
    if (cur == nullptr || w < 16 || h < 16 || outUV == nullptr) return kBadArgs;

    NfOptions o{0.6f, 38.0f, 0, 255.0f};
    if (opt != nullptr) o = *opt;
    const bool swapRB = o.swapRB != 0;
    const float vmax = o.valueMax > 0.0f ? o.valueMax : 255.0f;

    const auto t0 = std::chrono::steady_clock::now();
    const nf::Letterbox lb = nf::computeLetterbox(w, h, s.inW, s.inH);

    // ---- previous frame: from the cache (no second conversion) or from the pixels the caller sent ----
    nf::Prepped prevP;
    const nf::Prepped* prevPtr = nullptr;
    const bool cacheOk = s.cache.valid && frameIndex >= 0 && s.cache.index == frameIndex - 1 && s.cache.lb.activeW == lb.activeW &&
                         s.cache.lb.activeH == lb.activeH && s.cache.inW == lb.inW && s.cache.inH == lb.inH;
    if (prev == nullptr) {
        if (!cacheOk) return kNeedPrev;
        prevPtr = &s.cache;
    } else {
        nf::prepFrame(prev, w, h, lb, swapRB, vmax, prevP);
        prevPtr = &prevP;
    }
    nf::Prepped curP;
    nf::prepFrame(cur, w, h, lb, swapRB, vmax, curP);
    curP.index = frameIndex;

    const float diff = nf::meanAbsLumaDiff(curP, *prevPtr, swapRB, vmax);
    if (stats) {
        stats->diff = diff;
        stats->prepMs = (int32_t)msSince(t0);
        stats->inferMs = 0;
        stats->flowW = lb.activeW;
        stats->flowH = lb.activeH;
        stats->inputW = s.inW;
        stats->inputH = s.inH;
    }
    // Remember the current frame for the next call BEFORE any early return (a cut or a hold frame is still the next call's "previous").
    // (copied after the run below when we do run, moved here otherwise)
    if (diff >= o.cutThreshold) {
        s.cache = std::move(curP);
        return kCut;
    }
    if (diff < o.holdThreshold) {
        s.cache = std::move(curP);
        return kHold;
    }
    if ((int64_t)lb.activeW * lb.activeH * 2 > outCapacityFloats) return kCapacity;

    // ---- inference ----
    const auto t1 = std::chrono::steady_clock::now();
    try {
        const size_t plane = (size_t)s.inW * (size_t)s.inH;
        const std::vector<int64_t> shape1 = {1, 3, s.inH, s.inW};
        const std::vector<int64_t> shape6 = {1, 6, s.inH, s.inW};
        Ort::MemoryInfo mem = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
        std::vector<Ort::Value> inputs;
        std::vector<const char*> inNamePtrs;
        for (const auto& n : s.inNames) inNamePtrs.push_back(n.c_str());

        // img0 = CURRENT, img1 = PREVIOUS  ->  flow = where each current pixel came from
        const float* a = curP.chw.data();
        const float* b = prevPtr->chw.data();
        if (s.fp16In) {
            const size_t total = plane * 3 * (s.sixChannel ? 2 : 1);
            s.scratchH.resize(plane * 3 * 2);
            for (size_t i = 0; i < plane * 3; ++i) s.scratchH[i] = nf::floatToHalf(a[i]);
            for (size_t i = 0; i < plane * 3; ++i) s.scratchH[plane * 3 + i] = nf::floatToHalf(b[i]);
            (void)total;
            if (s.sixChannel) {
                inputs.push_back(Ort::Value::CreateTensor(mem, s.scratchH.data(), plane * 6 * sizeof(uint16_t), shape6.data(), shape6.size(),
                                                          ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16));
            } else {
                inputs.push_back(Ort::Value::CreateTensor(mem, s.scratchH.data(), plane * 3 * sizeof(uint16_t), shape1.data(), shape1.size(),
                                                          ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16));
                inputs.push_back(Ort::Value::CreateTensor(mem, s.scratchH.data() + plane * 3, plane * 3 * sizeof(uint16_t), shape1.data(), shape1.size(),
                                                          ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16));
            }
        } else if (s.sixChannel) {
            s.scratchF.resize(plane * 6);
            std::memcpy(s.scratchF.data(), a, plane * 3 * sizeof(float));
            std::memcpy(s.scratchF.data() + plane * 3, b, plane * 3 * sizeof(float));
            inputs.push_back(Ort::Value::CreateTensor<float>(mem, s.scratchF.data(), plane * 6, shape6.data(), shape6.size()));
        } else {
            // the cached previous tensor is read in place (no copy); CURRENT is read in place too
            inputs.push_back(Ort::Value::CreateTensor<float>(mem, const_cast<float*>(a), plane * 3, shape1.data(), shape1.size()));
            inputs.push_back(Ort::Value::CreateTensor<float>(mem, const_cast<float*>(b), plane * 3, shape1.data(), shape1.size()));
        }
        const char* outNames[1] = {s.outName.c_str()};
        std::vector<Ort::Value> outs = s.session->Run(Ort::RunOptions{nullptr}, inNamePtrs.data(), inputs.data(), inputs.size(), outNames, 1);
        if (outs.empty()) {
            setErr(s, "the model returned no output");
            return kBadOutput;
        }
        auto info = outs[0].GetTensorTypeAndShapeInfo();
        if (info.GetElementCount() != plane * 2) {
            setErr(s, "flow output has %d values, expected %d (2 x %d x %d)", (int)info.GetElementCount(), (int)(plane * 2), s.inH, s.inW);
            return kBadOutput;
        }
        s.flowF.resize(plane * 2);
        if (s.fp16Out) {
            const uint16_t* src = outs[0].GetTensorMutableData<uint16_t>();
            for (size_t i = 0; i < plane * 2; ++i) s.flowF[i] = nf::halfToFloat(src[i]);
        } else {
            std::memcpy(s.flowF.data(), outs[0].GetTensorMutableData<float>(), plane * 2 * sizeof(float));
        }
        if (s.flowHWC) {   // [H, W, 2] -> planar [2, H, W]
            std::vector<float> t(plane * 2);
            for (size_t i = 0; i < plane; ++i) {
                t[i] = s.flowF[i * 2];
                t[plane + i] = s.flowF[i * 2 + 1];
            }
            s.flowF.swap(t);
        }
    } catch (const std::exception& e) {
        setErr(s, "inference failed: %s", e.what());
        s.cache = nf::Prepped();   // do not trust the cache after an exception
        return kOrtError;
    }

    std::vector<float> uv;
    nf::flowToVelocityUV(s.flowF.data(), lb, uv);
    std::memcpy(outUV, uv.data(), uv.size() * sizeof(float));
    if (stats) stats->inferMs = (int32_t)msSince(t1);
    s.cache = std::move(curP);
    return kOk;
}

}  // extern "C"
