import numpy as np, subprocess, sys, os
rng = np.random.default_rng(7)

def axis_weights(src, dst):
    """Reference: exact area average for downscale, bilinear (half-pixel) for upscale."""
    W = np.zeros((dst, src), dtype=np.float64)
    if src >= dst:
        r = src / dst
        for i in range(dst):
            a, b = i * r, (i + 1) * r
            for s in range(int(np.floor(a)), min(src, int(np.ceil(b)))):
                W[i, s] = max(0.0, min(b, s + 1) - max(a, s))
            W[i] /= W[i].sum()
    else:
        r = src / dst
        for i in range(dst):
            c = min(max((i + 0.5) * r - 0.5, 0.0), src - 1)
            s0 = int(np.floor(c)); s1 = min(src - 1, s0 + 1); f = c - s0
            W[i, s0] += 1 - f; W[i, s1] += f
    return W

def letterbox(sw, sh, iw, ih):
    s = min(iw / sw, ih / sh)
    aw = int(np.floor(sw * s + 0.5)) & ~1; ah = int(np.floor(sh * s + 0.5)) & ~1
    aw = min(iw, max(8, aw)); ah = min(ih, max(8, ah))
    return aw, ah, (iw - aw) // 2, (ih - ah) // 2

fails = 0
cases = [(1920, 1080, 384, 384), (1080, 1920, 384, 384), (1440, 1800, 512, 512), (1000, 1000, 256, 256),
         (3840, 2160, 384, 384), (320, 180, 384, 384), (1280, 720, 768, 432), (500, 333, 256, 256)]
for (sw, sh, iw, ih) in cases:
    yy, xx = np.mgrid[0:sh, 0:sw]
    base = (60 + 130 * (np.sin(xx / 37.0) * np.cos(yy / 53.0) * 0.5 + 0.5)).astype(np.float64)
    frame = np.stack([base, 255 - base, np.clip(base * 0.5 + (xx * 255 // max(sw, 1)) * 0.5, 0, 255), np.full_like(base, 255)], axis=-1)
    frame = np.clip(frame + rng.integers(-20, 21, size=frame.shape), 0, 255).astype(np.uint8); frame[..., 3] = 255
    open('frame.rgba', 'wb').write(frame.tobytes())
    open('meta.txt', 'w').write(f"{sw} {sh} {iw} {ih}")
    half_in = np.concatenate([rng.normal(0, 3, 20000), rng.uniform(-70000, 70000, 2000), rng.uniform(-1e-7, 1e-7, 2000),
                              np.array([0, -0.0, 65504, 65520, 1e-8, 6.1e-5, 5.96e-8])]).astype(np.float32)
    open('half_in.f32', 'wb').write(half_in.tobytes())
    subprocess.check_call(['/tmp/nf_t', '.'], stdout=subprocess.DEVNULL)

    aw, ah, px, py = letterbox(sw, sh, iw, ih)
    lb = np.fromfile('out_lb.bin', dtype=np.float32)
    ok = (int(lb[0]), int(lb[1]), int(lb[2]), int(lb[3])) == (aw, ah, px, py)
    ok &= abs(lb[4] - aw / sw) < 1e-6 and abs(lb[5] - ah / sh) < 1e-6
    # aspect preserved within 1 px of rounding
    ar_err = abs(aw / ah - sw / sh) / (sw / sh)
    ok &= ar_err < 0.03

    Wx = axis_weights(sw, aw); Wy = axis_weights(sh, ah)
    ref = np.zeros((3, ih, iw), dtype=np.float64)
    for c in range(3):
        img = frame[..., c].astype(np.float64)
        ref[c, py:py + ah, px:px + aw] = Wy @ img @ Wx.T
    got = np.fromfile('out_prep.bin', dtype=np.float32).reshape(3, ih, iw)
    err = np.abs(got - ref).max()
    ok &= err < 2e-3
    # padding must be exactly zero
    pad = got.copy(); pad[:, py:py + ah, px:px + aw] = 0
    ok &= np.abs(pad).max() == 0

    bgr = np.fromfile('out_prep_bgr01.bin', dtype=np.float32).reshape(3, ih, iw)
    ok &= np.abs(bgr[0] - ref[2] / 255).max() < 1e-5 and np.abs(bgr[2] - ref[0] / 255).max() < 1e-5

    d = np.fromfile('out_diff.bin', dtype=np.float32)
    ok &= d[0] == 0 and d[1] > 20

    uv = np.fromfile('out_uv.bin', dtype=np.float32).reshape(ah, aw, 2)
    exp_u, exp_v = -8.0 / aw, 4.0 / ah
    uv2 = uv.copy(); uv2[0, 0] = [exp_u, exp_v]    # NaN was injected into the x plane only: u must be 0, v stays finite
    ok &= uv[0, 0, 0] == 0 and abs(uv[0, 0, 1] - exp_v) < 1e-7 and np.abs(uv2[..., 0] - exp_u).max() < 1e-7 and np.abs(uv2[..., 1] - exp_v).max() < 1e-7

    hb = np.fromfile('out_half.bin', dtype=np.uint16)
    ref_h = half_in.astype(np.float16).view(np.uint16)
    n_bad = int(np.sum(hb != ref_h))
    back = np.fromfile('out_half_back.bin', dtype=np.float32)
    back_ok = np.array_equal(back.view(np.uint32), ref_h.view(np.float16).astype(np.float32).view(np.uint32))
    ok &= n_bad == 0 and back_ok
    print(f"{sw}x{sh} -> {iw}x{ih}: active {aw}x{ah} pad ({px},{py}) maxerr {err:.2e} fp16 mismatches {n_bad} -> {'PASS' if ok else 'FAIL'}")
    fails += (not ok)
print("ALL PASS" if fails == 0 else f"{fails} FAILED")
sys.exit(fails)
