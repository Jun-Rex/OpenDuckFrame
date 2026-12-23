# Compression cleanup

The export option **Remove compression blocks** runs a small network over the luma of three
neighbouring pictures and corrects the middle one before any scaling or frame generation.
Chroma is left as it is. The app ships the exported package
`Apps/Mac/Resources/Models/ODFCompression.mlpackage`; nothing here is needed to build it.

- `model.py`: the network, 600,000 parameters working at half size.
- `prepare.py`: cuts training pairs. Each film is compressed with H.264, HEVC, MPEG-4 and AV1
  at several strengths, at 960 and 1920 pixels wide. Six seconds around every two-second
  comparison clip are kept out of training.
- `train.py`: trains with an averaged copy of the weights and prints PSNR on held-out patches.
- `export.py`: writes the Core ML package and compares it with PyTorch.

The films are [Tears of Steel](https://mango.blender.org) and [Hero](https://studio.blender.org/projects/hero/),
both by the Blender Foundation under CC BY. No other footage or pretrained weights were used.

Eight held-out two-second clips, 960 pixels wide and strongly compressed, against their originals:

| | VMAF | VMAF NEG |
|---|---:|---:|
| Enlarged as they are | 79.6 | 76.7 |
| Cleaned, then enlarged | 82.3 | 78.6 |

The same clips with light compression lose about 0.7 VMAF and 1.8 NEG when enlarged after cleaning,
so the option stays off unless someone asks for it.
