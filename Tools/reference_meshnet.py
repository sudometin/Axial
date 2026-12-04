"""Slow NumPy reference of MeshNet inference, used to validate the Core ML export.
Usage: python3 reference_meshnet.py <model> <conformed_256_uint8.nii.gz> <out_labels.npy>
"""
import sys, time
import numpy as np, nibabel as nib
from meshnet_spec import SPECS, load_layers, normalize

def gelu(x):
    return 0.5 * x * (1 + np.tanh(0.7978845608 * (x + 0.044715 * x ** 3)))

def conv(src, kernel, d, slab=16):
    """Dilated 3x3x3 convolution with zero padding, computed in z-slabs to bound memory."""
    Z, Y, X, cin = src.shape
    cout = kernel.shape[-1]
    out = np.zeros((Z, Y, X, cout), np.float32)
    for z0 in range(0, Z, slab):
        z1 = min(Z, z0 + slab)
        acc = np.zeros((z1 - z0, Y, X, cout), np.float32)
        for tz in range(3):
            oz = (tz - 1) * d
            a0, a1 = max(z0, -oz), min(z1, Z - oz)          # output z range with a valid source
            if a1 <= a0:
                continue
            for ty in range(3):
                oy = (ty - 1) * d
                y0, y1 = max(0, -oy), min(Y, Y - oy)
                for tx in range(3):
                    ox = (tx - 1) * d
                    x0, x1 = max(0, -ox), min(X, X - ox)
                    view = src[a0 + oz:a1 + oz, y0 + oy:y1 + oy, x0 + ox:x1 + ox]
                    acc[a0 - z0:a1 - z0, y0:y1, x0:x1] += view @ kernel[tz, ty, tx]
        out[z0:z1] = acc
    return out


def run(name, u8):
    spec = SPECS[name]
    w = np.fromfile("../Axial/ML/Weights/" + spec["file"], dtype="<f4")
    layers, cw, cb = load_layers(spec, w)
    x, lo, den = normalize(u8, spec["norm"])
    print("normalize", lo, den)
    x = x[..., None]
    for i, L in enumerate(layers):
        t = time.time()
        x = conv(x, L["kernel"], L["dilation"])
        m = np.zeros(x.shape[-1]); v = np.zeros(x.shape[-1])
        for c in range(x.shape[-1]):
            ch = x[..., c].astype(np.float64)
            m[c] = ch.mean(); v[c] = ch.var()
        gain = (L["scale"] / np.sqrt(np.maximum(v, 0) + 1e-5)).astype(np.float32)
        shift = (L["bias"] - m * gain).astype(np.float32)
        for z0 in range(0, x.shape[0], 16):
            sl = x[z0:z0 + 16] * gain + shift
            x[z0:z0 + 16] = gelu(sl)
        print(f"layer {i} d={L['dilation']} {time.time() - t:.1f}s", flush=True)
    labels = np.zeros(x.shape[:3], np.uint8)
    for z0 in range(0, x.shape[0], 16):
        labels[z0:z0 + 16] = np.argmax(x[z0:z0 + 16] @ cw + cb, axis=-1)
    return labels

if __name__ == "__main__":
    name, path, out = sys.argv[1:4]
    img = nib.load(path)
    data = np.asarray(img.dataobj)
    u8 = np.clip(np.rint(data), 0, 255).astype(np.uint8)
    arr = np.ascontiguousarray(u8.transpose(2, 1, 0))  # [z, y, x]
    labels = run(name, arr)
    np.save(out, labels)
    print("label counts", np.bincount(labels.ravel()))
