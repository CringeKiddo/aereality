#!/usr/bin/env python3
"""Packs one small SPIR-V module per shader pass into the split bundle that native/vulkan_processor.cpp understands.

Usage: make_shader_bundle.py OUT.spv --expect 0,1,2,... DIR   (DIR contains pass_<id>.spv)

Layout (little endian u32 words):  magic 0x544C5053 ("SPLT") | version 1 | count | count x {passId, byteOffset, byteSize} | module data (4-byte aligned)
Exit code != 0 (and no output file) when anything is wrong, so CI can fall back to the plain single-module shader.
"""
import struct, sys, os, argparse

MAGIC = 0x544C5053
SPIRV_MAGIC = 0x07230203

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('out')
    ap.add_argument('dir')
    ap.add_argument('--expect', required=True, help='comma separated pass ids that MUST be present')
    a = ap.parse_args()
    expect = [int(x) for x in a.expect.split(',') if x.strip() != '']
    mods = []
    for pid in expect:
        path = os.path.join(a.dir, 'pass_%d.spv' % pid)
        if not os.path.isfile(path):
            print('missing module for pass %d (%s)' % (pid, path)); return 2
        data = open(path, 'rb').read()
        if len(data) < 20 or len(data) % 4 != 0 or struct.unpack('<I', data[:4])[0] != SPIRV_MAGIC:
            print('pass %d: not a valid SPIR-V module' % pid); return 3
        mods.append((pid, data))
    table_end = 12 + 12 * len(mods)
    off = table_end
    table = b''
    blob = b''
    for pid, data in mods:
        table += struct.pack('<III', pid, off, len(data))
        blob += data
        off += len(data)
    out = struct.pack('<III', MAGIC, 1, len(mods)) + table + blob
    assert len(out) % 4 == 0
    open(a.out, 'wb').write(out)
    print('bundle: %d modules, %d bytes' % (len(mods), len(out)))
    return 0

if __name__ == '__main__':
    sys.exit(main())
