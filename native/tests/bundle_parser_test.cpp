// Tests the REAL bundle parser (text copied from native/vulkan_processor.cpp by the test script) against bundles written by tools/make_shader_bundle.py
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <vector>
struct VulkanContext { static constexpr int kMaxPasses = 40; };
constexpr uint32_t kBundleMagic = 0x544C5053u;
constexpr uint32_t kSpirvMagic = 0x07230203u;
struct BundleEntry { uint32_t pass, offset, size; };

static inline uint32_t rdU32(const uint8_t* p) { uint32_t v; std::memcpy(&v, p, 4); return v; }

static bool isBundle(const uint8_t* b, int32_t len) { return len >= 12 && rdU32(b) == kBundleMagic; }

// false = not a valid bundle (reason in `why`)
static bool parseBundle(const uint8_t* b, int32_t len, std::vector<BundleEntry>& out, const char*& why) {
    out.clear();
    why = "";
    if (len < 12 || rdU32(b) != kBundleMagic) { why = "bad magic"; return false; }
    const uint32_t version = rdU32(b + 4), count = rdU32(b + 8);
    if (version != 1) { why = "unknown bundle version"; return false; }
    if (count == 0 || count > 64) { why = "bad module count"; return false; }
    const size_t tableEnd = 12 + (size_t)count * 12;
    if (tableEnd > (size_t)len) { why = "table past the end"; return false; }
    bool havePass0 = false;
    for (uint32_t i = 0; i < count; ++i) {
        BundleEntry e{rdU32(b + 12 + i * 12), rdU32(b + 16 + i * 12), rdU32(b + 20 + i * 12)};
        if (e.pass >= (uint32_t)VulkanContext::kMaxPasses) { why = "pass id out of range"; return false; }
        if ((e.offset & 3u) || (e.size & 3u) || e.size < 20 || (size_t)e.offset < tableEnd || (size_t)e.offset + e.size > (size_t)len) { why = "module out of bounds"; return false; }
        if (rdU32(b + e.offset) != kSpirvMagic) { why = "module is not SPIR-V"; return false; }
        if (e.pass == 0) havePass0 = true;
        out.push_back(e);
    }
    if (!havePass0) { why = "pass 0 (the grade) is missing"; return false; }
    return true;
}


int main(int argc, char** argv) {
    std::ifstream f(argv[1], std::ios::binary);
    std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
    std::vector<BundleEntry> e; const char* why = "";
    bool isB = isBundle(b.data(), (int32_t)b.size());
    bool ok = isB && parseBundle(b.data(), (int32_t)b.size(), e, why);
    std::printf("%d %d %zu %s", isB ? 1 : 0, ok ? 1 : 0, e.size(), why);
    for (auto& x : e) std::printf(" [%u:%u:%u]", x.pass, x.offset, x.size);
    std::printf("\n");
    return 0;
}
