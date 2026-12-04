"""Converts the extension's upscaler networks (extension/models/*.json) into
Core ML programs for the native player.

Usage: tools/.venv/bin/python tools/make_coreml.py <model.json> <out.mlpackage> [--shape HxW ...]

The network: luma (full range, 0..1, half float) [1,1,H,W] -> conv layers ->
4 channels -> 2x2 depth-to-space -> luma at 2x [1,1,2H,2W]. Same maths as
metalHdrNetLayerWgsl in extension/shaders.js: 'same' zero padding, ReLU /
PReLU, and 'addInput' (the layer's input is the previous output plus layer j's).

The Neural Engine only runs fixed shapes (a flexible size runs on the CPU, 6x
slower), so the package holds one function per frame size ("s720x1280"),
sharing the weights; the player pads other sizes up to the nearest one.
"""
import json
import sys

import numpy as np
import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types

# Common video sizes (H, W). Bigger than 1920x1088 isn't upscaled by the network.
DEFAULT_SHAPES = [
    (360, 640), (480, 640), (480, 720), (480, 854), (576, 720), (544, 1280), (540, 960),
    (720, 1280), (816, 1920), (872, 1920), (1080, 1440), (1088, 1920),
]


def build(model, h, w):
    layers = model["layers"]
    assert model["scale"] == 2 and model["input"] == "luma" and layers[-1]["out"] == 4
    assert model.get("range", "full") == "full" and model.get("output") == "absolute" and model.get("padding") == "zero"

    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 1, h, w), dtype=types.fp16)], opset_version=ct.target.macOS15)
    def prog(y):
        outs = []
        x = y
        for li, L in enumerate(layers):
            k, cin, cout = L["k"], L["in"], L["out"]
            wt = np.asarray(L["w"], dtype=np.float32).reshape(cout, cin, k, k).astype(np.float16)
            b = np.asarray(L["b"], dtype=np.float32).astype(np.float16)
            inp = x
            if L.get("addInput") is not None:
                inp = mb.add(x=x, y=outs[L["addInput"]])
            x = mb.conv(x=inp, weight=wt, bias=b, pad_type="same", strides=[1, 1], dilations=[1, 1], name=f"conv{li}")
            act = L.get("act", "none")
            if act == "relu":
                x = mb.relu(x=x)
            elif act == "prelu":
                x = mb.prelu(x=x, alpha=np.asarray(L["alpha"], dtype=np.float32).astype(np.float16))
            elif act != "none":
                raise ValueError(f"unsupported activation {act}")
            outs.append(x)
        # channel (i*2 + j) -> pixel (2y + i, 2x + j), as metalHdrNetShuffleWgsl
        return mb.depth_to_space(x=x, block_size=2, name="luma2x")

    m = ct.convert(prog, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS15,
                   compute_precision=ct.precision.FLOAT16,
                   inputs=[ct.TensorType(name="y", shape=(1, 1, h, w), dtype=np.float16)],
                   outputs=[ct.TensorType(name="luma2x", dtype=np.float16)])
    m.short_description = f"{model['name']}: 2x luma upscaler. {model.get('source', '')}"
    return m


def main(a):
    import os
    import shutil
    import tempfile
    from coremltools.models.utils import MultiFunctionDescriptor, save_multifunction
    src, dst = a[0], a[1]
    shapes = [tuple(int(v) for v in a[i + 1].split("x")) for i, v in enumerate(a) if v == "--shape"] or DEFAULT_SHAPES
    model = json.load(open(src))
    tmp = tempfile.mkdtemp()
    desc = MultiFunctionDescriptor()
    for h, w in shapes:
        p = os.path.join(tmp, f"s{h}x{w}.mlpackage")
        build(model, h, w).save(p)
        desc.add_function(p, src_function_name="main", target_function_name=f"s{h}x{w}")
    desc.default_function_name = f"s{shapes[0][0]}x{shapes[0][1]}"
    if os.path.exists(dst):
        shutil.rmtree(dst)
    save_multifunction(desc, dst)
    shutil.rmtree(tmp)
    print(dst)


if __name__ == "__main__":
    main(sys.argv[1:])
