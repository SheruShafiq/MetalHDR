#!/usr/bin/env python3
"""Convert an ArtCNN mpv GLSL shader (MIT, github.com/Artoriuz/ArtCNN) into a
MetalHDR model JSON (see MetalHdrNet in extension/shaders.js).

The GLSL is generated code: one compute pass per conv layer, 4 output channels
per `resultJ` vector, feature maps packed as spatial tiles. We read the
weights, biases and activations from it and map every input group back to the
output group of the previous layer through the tile offsets they share.

Usage: tools/artcnn2json.py ArtCNN_C4F16.glsl extension/models/artcnn_c4f16.json
"""
import json
import re
import sys

NUM = r'-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?'


def parse(path):
    text = open(path, encoding='utf-8').read()
    blocks = re.split(r'(?m)^//!DESC ', text)[1:]
    passes = []
    for b in blocks:
        desc = b.splitlines()[0].strip()
        binds = re.findall(r'(?m)^//!BIND (\S+)', b)
        save = (re.findall(r'(?m)^//!SAVE (\S+)', b) or [None])[0]
        passes.append({'desc': desc, 'binds': binds, 'save': save, 'body': b})
    return passes


def tile_of(expr):
    m = re.search(r'ivec2\((\d+), (\d+)\)', expr)
    return (int(m.group(1)), int(m.group(2)))


def convert(path, name):
    passes = parse(path)
    conv = [p for p in passes if 'Conv2D' in p['desc']]
    d2s = [p for p in passes if 'Depth-To-Space' in p['desc']]
    assert len(d2s) == 1 and 'clamp(result, 0.0, 1.0)' in d2s[0]['body'], 'unexpected depth-to-space pass'
    assert 'i0.y * 2 + i0.x' in d2s[0]['body'], 'unexpected depth-to-space order'

    saved_index = {}       # SAVE name -> layer index
    out_tiles = {}         # layer index -> {tile: result group}
    layers = []
    for li, p in enumerate(conv):
        body = p['body']
        bias = {int(j): [float(x) for x in re.findall(NUM, v)] for j, v in re.findall(r'V4 result(\d+) = V4\(([^)]*)\);', body)}
        groups_out = len(bias)
        # stores: result group -> tile, activation
        stores = re.findall(r'imageStore\(out_image, output_base \+ (ivec2\(\d+, \d+\)), (.*)\);', body)
        tiles = {}
        relu = None
        for t, expr in stores:
            j = int(re.search(r'result(\d+)', expr).group(1))
            tiles[tile_of(t)] = j
            r = expr.startswith('max(')
            assert relu is None or relu == r
            relu = r
        out_tiles[li] = tiles
        # loads: input group -> tile (+ which saved maps are summed)
        loads = re.findall(r'inp\[(\d+)\]\[y\]\[x\] = (.*);', body)
        first = 'LUMA_raw' in body
        add_input = None
        in_map = {}
        if not first:
            srcs = [b for b in p['binds']]
            prev = li - 1
            for g, expr in loads:
                fetched = re.findall(r'(\w+)_raw, input_base \+ (ivec2\(\d+, \d+\))', expr)
                names = [n for n, _ in fetched]
                tile = tile_of(fetched[0][1])
                assert all(tile_of(t) == tile for _, t in fetched)
                assert conv[prev]['save'] in names, f'layer {li} does not read layer {prev}'
                for n in names:
                    if n != conv[prev]['save']:
                        add_input = saved_index[n]
                in_map[int(g)] = out_tiles[prev][tile]      # this input group = that output group of the previous layer
            assert len(srcs) == (2 if add_input is not None else 1)
        in_c = 1 if first else 4 * len(loads)
        out_c = 4 * groups_out
        k = 3
        w = [0.0] * (out_c * in_c * k * k)
        if first:
            terms = re.findall(r'result(\d+) \+= V4\(([^)]*)\) \* inp_0_(\d)_(\d);', body)
            assert len(terms) == groups_out * 9
            for j, vals, x, y in terms:
                v = [float(t) for t in re.findall(NUM, vals)]
                for r in range(4):
                    w[(((4 * int(j) + r) * in_c + 0) * k + int(y)) * k + int(x)] = v[r]
        else:
            terms = re.findall(r'result(\d+) \+= M4\(([^)]*)\) \* inp_(\d+)_(\d)_(\d);', body)
            assert len(terms) == groups_out * len(loads) * 9, (len(terms), groups_out, len(loads))
            for j, vals, g, x, y in terms:
                m = [float(t) for t in re.findall(NUM, vals)]
                assert len(m) == 16
                gi = in_map[int(g)]
                for c in range(4):           # GLSL mat4 is column-major: column c = input channel c
                    for r in range(4):
                        w[(((4 * int(j) + r) * in_c + 4 * gi + c) * k + int(y)) * k + int(x)] = m[c * 4 + r]
        b = [0.0] * out_c
        for j, v in bias.items():
            b[4 * j:4 * j + 4] = v
        layer = {'k': k, 'in': in_c, 'out': out_c, 'act': 'relu' if relu else 'none', 'w': w, 'b': b}
        if add_input is not None:
            layer['addInput'] = add_input
        layers.append(layer)
        if p['save']:
            saved_index[p['save']] = li
    return {
        'name': name, 'scale': 2, 'input': 'luma', 'range': 'full', 'output': 'absolute', 'padding': 'zero',
        'source': 'ArtCNN by Joao Chrisostomo, https://github.com/Artoriuz/ArtCNN (MIT License), converted from the mpv GLSL shader',
        'layers': layers,
    }


if __name__ == '__main__':
    src, dst = sys.argv[1], sys.argv[2]
    name = re.sub(r'\.glsl$', '', src.split('/')[-1]).replace('ArtCNN_', 'ArtCNN ')
    model = convert(src, name)
    with open(dst, 'w') as f:
        json.dump(model, f, separators=(',', ':'))
    print(dst, [(L['in'], L['out'], L['act'], L.get('addInput')) for L in model['layers']])
