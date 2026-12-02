// Desktop test for neuflow_core.h.  Build: g++ -std=c++17 -O2 neuflow_core_test.cpp -o neuflow_core_test
// Usage: neuflow_core_test <dir>   (reads <dir>/frame.rgba + <dir>/meta.txt + <dir>/half_in.f32, writes <dir>/out_*.bin)
#include "../neuflow_core.h"
#include <cstdio>
#include <fstream>
#include <iostream>
#include <string>

static std::vector<uint8_t> readU8(const std::string& p) { std::ifstream f(p, std::ios::binary); return std::vector<uint8_t>((std::istreambuf_iterator<char>(f)), {}); }
static void writeF32(const std::string& p, const std::vector<float>& v) { std::ofstream f(p, std::ios::binary); f.write((const char*)v.data(), v.size() * 4); }
static void writeU16(const std::string& p, const std::vector<uint16_t>& v) { std::ofstream f(p, std::ios::binary); f.write((const char*)v.data(), v.size() * 2); }

int main(int argc, char** argv) {
    const std::string dir = argc > 1 ? argv[1] : ".";
    int sw, sh, iw, ih;
    { std::ifstream m(dir + "/meta.txt"); m >> sw >> sh >> iw >> ih; }
    auto rgba = readU8(dir + "/frame.rgba");
    if ((int)rgba.size() != sw * sh * 4) { std::fprintf(stderr, "bad frame size\n"); return 2; }

    nf::Letterbox lb = nf::computeLetterbox(sw, sh, iw, ih);
    { std::vector<float> v = {(float)lb.activeW, (float)lb.activeH, (float)lb.padX, (float)lb.padY, lb.scaleX, lb.scaleY}; writeF32(dir + "/out_lb.bin", v); }

    nf::Prepped p;
    nf::prepFrame(rgba.data(), sw, sh, lb, false, 255.0f, p);
    writeF32(dir + "/out_prep.bin", p.chw);

    nf::Prepped pb;
    nf::prepFrame(rgba.data(), sw, sh, lb, true, 1.0f, pb);   // BGR, 0..1
    writeF32(dir + "/out_prep_bgr01.bin", pb.chw);

    // identical frames -> diff 0 ; frame vs inverted -> large
    float dSame = nf::meanAbsLumaDiff(p, p, false, 255.0f);
    std::vector<uint8_t> inv(rgba);
    for (size_t i = 0; i < inv.size(); i += 4) { inv[i] = 255 - inv[i]; inv[i + 1] = 255 - inv[i + 1]; inv[i + 2] = 255 - inv[i + 2]; }
    nf::Prepped pi;
    nf::prepFrame(inv.data(), sw, sh, lb, false, 255.0f, pi);
    float dInv = nf::meanAbsLumaDiff(p, pi, false, 255.0f);
    { std::vector<float> v = {dSame, dInv}; writeF32(dir + "/out_diff.bin", v); }

    // flow conversion: constant flow (+8, -4) px everywhere in a 2 x inH x inW tensor, expect u = -8 / activeW, v = +4 / activeH
    std::vector<float> flow((size_t)iw * ih * 2);
    for (int i = 0; i < iw * ih; ++i) { flow[i] = 8.0f; flow[(size_t)iw * ih + i] = -4.0f; }
    flow[(size_t)(lb.padY) * iw + lb.padX] = NAN;   // NaN inside the active region must become 0
    std::vector<float> uv;
    nf::flowToVelocityUV(flow.data(), lb, uv);
    writeF32(dir + "/out_uv.bin", uv);

    // fp16
    std::vector<float> hin; { std::ifstream f(dir + "/half_in.f32", std::ios::binary); hin.resize(1 << 16); f.read((char*)hin.data(), hin.size() * 4); hin.resize(f.gcount() / 4); }
    std::vector<uint16_t> h(hin.size());
    std::vector<float> back(hin.size());
    for (size_t i = 0; i < hin.size(); ++i) { h[i] = nf::floatToHalf(hin[i]); back[i] = nf::halfToFloat(h[i]); }
    writeU16(dir + "/out_half.bin", h);
    writeF32(dir + "/out_half_back.bin", back);
    std::printf("ok\n");
    return 0;
}
