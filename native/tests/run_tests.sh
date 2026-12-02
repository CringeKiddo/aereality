#!/usr/bin/env bash
# Desktop tests for the pure parts of the NeuFlow / split-shader work. Needs g++, python3, numpy. Run from anywhere:  bash native/tests/run_tests.sh
# (The Vulkan code, the shader and the Dart cannot be tested here: they need the Android toolchain / a phone.)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "== 1. neuflow_core.h (letterbox, resample, flow crop, fp16) vs numpy, with the project's float flags =="
g++ -std=c++17 -O3 -ffast-math -Wall -Wextra "$here/neuflow_core_test.cpp" -o "$tmp/nf_test"
( cd "$tmp" && NF_TEST_BIN="$tmp/nf_test" python3 "$here/check_core.py" 2>&1 | grep -v -i warning | grep -v "ref_h =" )

echo "== 2. split shader bundle: real C++ parser vs tools/make_shader_bundle.py =="
python3 - "$here" "$tmp" <<'PY'
import re, sys, struct, os, subprocess
here, tmp = sys.argv[1], sys.argv[2]
s = open(os.path.join(here, '..', 'vulkan_processor.cpp')).read()
a = s.index('constexpr uint32_t kBundleMagic'); b = s.index('// -----', s.index('static bool parseBundle'))
open(os.path.join(tmp, 'bt.cpp'), 'w').write('#include <cstdint>\n#include <cstdio>\n#include <cstring>\n#include <fstream>\n#include <vector>\nstruct VulkanContext { static constexpr int kMaxPasses = 40; };\n' + s[a:b] + '''
int main(int, char** argv) { std::ifstream f(argv[1], std::ios::binary); std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
 std::vector<BundleEntry> e; const char* why = ""; bool ok = isBundle(b.data(), (int)b.size()) && parseBundle(b.data(), (int)b.size(), e, why);
 std::printf("%d %zu %s\\n", ok ? 1 : 0, e.size(), why); }''')
subprocess.check_call(['g++', '-std=c++17', '-O2', '-ffast-math', os.path.join(tmp, 'bt.cpp'), '-o', os.path.join(tmp, 'bt')])
ids = [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,21,22,23,24,25,26,27,28,29,31,32,33,34,35,36,37]
os.makedirs(os.path.join(tmp, 'm'))
for i in ids: open(os.path.join(tmp, 'm', 'pass_%d.spv' % i), 'wb').write(struct.pack('<I', 0x07230203) + os.urandom(16 + 4 * i))
bld = os.path.join(here, '..', '..', 'tools', 'make_shader_bundle.py')
subprocess.check_call([sys.executable, bld, os.path.join(tmp, 'g.spv'), os.path.join(tmp, 'm'), '--expect', ','.join(map(str, ids))], stdout=subprocess.DEVNULL)
out = subprocess.run([os.path.join(tmp, 'bt'), os.path.join(tmp, 'g.spv')], capture_output=True, text=True).stdout.split()
assert out[:2] == ['1', str(len(ids))], out
g = bytearray(open(os.path.join(tmp, 'g.spv'), 'rb').read())
for name, mut in (('bad version', lambda t: struct.pack_into('<I', t, 4, 9)), ('no pass 0', lambda t: struct.pack_into('<I', t, 12, 1)), ('pass id 99', lambda t: struct.pack_into('<I', t, 12, 99)), ('unaligned offset', lambda t: struct.pack_into('<I', t, 16, 2))):
    t = bytearray(g); mut(t); open(os.path.join(tmp, 'x.spv'), 'wb').write(t)
    r = subprocess.run([os.path.join(tmp, 'bt'), os.path.join(tmp, 'x.spv')], capture_output=True, text=True).stdout.split()
    assert r[0] == '0', (name, r)
print("bundle parser: good bundle accepted, 4 corruptions rejected: PASS")
PY
echo "ALL DESKTOP TESTS PASSED"
