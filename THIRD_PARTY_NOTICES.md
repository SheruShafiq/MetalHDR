# Third-party notices

## AMD FidelityFX Super Resolution 1.0 (FSR 1)

The upscale pass (`METALHDR_WGSL_UPSCALE`) and the sharpening function in the
final pass (`sharpen`) in `extension/shaders.js` are WGSL implementations
written for this project. They follow the algorithms of AMD FSR 1's EASU
(Edge-Adaptive Spatial Upsampling) and RCAS (Robust Contrast-Adaptive
Sharpening), including their kernel approximation and constants. FSR 1 is
published by AMD under the MIT license:

```
Copyright (c) 2021 Advanced Micro Devices, Inc. All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

## ArtCNN

The neural upscaler's networks (`extension/models/artcnn_*.json`) are the
weights of ArtCNN C4F16, C4F16_DN and C4F16_DS by Joao Chrisostomo
(https://github.com/Artoriuz/ArtCNN), converted from the project's mpv GLSL
shaders with `tools/artcnn2json.py`. The WebGPU runner that executes them
(`MetalHdrNet` in `extension/shaders.js`) is written for this project. ArtCNN
is published under the MIT license. The repository's LICENSE reads
"Copyright (c) 2024 João Chrisóstomo"; the GLSL shaders the weights were taken
from carry the header below:

```
MIT License

Copyright (c) 2024 Joao Chrisostomo, Kacper Michajłow

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## CHARGE (comparison video)

`docs/images/comparison-hdr.mp4` and `docs/images/comparison.webp` show frames
from the film [CHARGE](https://studio.blender.org/films/charge/), (CC) Blender
Foundation | studio.blender.org, under
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). HDR processing was added.
