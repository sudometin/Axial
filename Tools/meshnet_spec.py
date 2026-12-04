"""MeshNet specifications for the BrainChop models bundled with Axial.

Weights and architecture come from BrainChop (MIT License, (c) 2024-2026
spikedoanz, Sergey Plis -- https://github.com/neuroneural/brainchop).
The numbers below mirror brainchop's generated model_def.h headers.
"""
import numpy as np

SPECS = {
    "mindgrab": dict(
        file="mindgrab.bin", chan=15, nclass=2, has_affine=False,
        dilation=[16, 8, 4, 2, 1] * 5,
        # weights already stored in (dz, dy, dx) tap order
        transpose_taps=False,
        norm=dict(q_low=0.02, q_high=0.98, eps=0.001, clamp=True, mode="linear"),
        labels=["Background", "Brain"],
    ),
    "mindmap": dict(
        file="mindmap.bin", chan=24, nclass=18, has_affine=True,
        dilation=[1, 3, 5, 7, 13, 19, 31, 19, 13, 7, 5, 3, 1],
        transpose_taps=True,
        norm=dict(q_low=0.05, q_high=0.95, eps=0.0, clamp=False, mode="rank"),
        labels=None,
    ),
    "mindsnap": dict(
        file="mindsnap.bin", chan=24, nclass=104, has_affine=True,
        dilation=[1, 3, 5, 7, 13, 19, 31, 19, 13, 7, 5, 3, 1],
        transpose_taps=True,
        norm=dict(q_low=0.05, q_high=0.95, eps=0.0, clamp=False, mode="rank"),
        labels=None,
    ),
}


def load_layers(spec, weights):
    """Returns (layers, classifier_w[chan, ncls], classifier_b[ncls]).

    Each layer: dict(kernel[3,3,3,in,out] indexed [dz,dy,dx], dilation, scale, bias).
    Volume axis convention: array[z, y, x] with x = NIfTI i (fastest).
    """
    chan, ncls = spec["chan"], spec["nclass"]
    off = 0
    layers = []
    for li, d in enumerate(spec["dilation"]):
        cin = 1 if li == 0 else chan
        k = weights[off:off + 27 * cin * chan].reshape(3, 3, 3, cin, chan)
        off += 27 * cin * chan
        if spec["transpose_taps"]:
            k = k.transpose(2, 1, 0, 3, 4)  # stored [dx,dy,dz] -> [dz,dy,dx]
        scale = np.ones(chan, np.float32)
        bias = np.zeros(chan, np.float32)
        if spec["has_affine"]:
            aff = weights[off:off + chan * chan].reshape(chan, chan)
            off += chan * chan
            bias = weights[off:off + chan].copy()
            off += chan
            scale = np.diag(aff).copy()
        layers.append(dict(kernel=np.ascontiguousarray(k), dilation=d, scale=scale, bias=bias))
    cw = weights[off:off + chan * ncls].reshape(chan, ncls)
    off += chan * ncls
    cb = weights[off:off + ncls]
    off += ncls
    assert off == weights.size, (off, weights.size)
    return layers, cw, cb


def normalize(u8, norm):
    v = u8.astype(np.float32)
    flat = np.sort(u8.ravel())
    n = flat.size
    if norm["mode"] == "linear":
        lo = float(np.quantile(flat, norm["q_low"]))
        hi = float(np.quantile(flat, norm["q_high"]))
    else:
        lo = float(flat[int(n * norm["q_low"])])
        hi = float(flat[int(np.ceil(n * norm["q_high"])) - 1])
    den = hi - lo + norm["eps"]
    if not den > 0:
        den = 1.0
    v = (v - lo) / den
    if norm["clamp"]:
        v = np.clip(v, 0, 1)
    return v.astype(np.float32), lo, den
