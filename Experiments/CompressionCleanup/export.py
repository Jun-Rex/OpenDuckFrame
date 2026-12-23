#!/usr/bin/env python3
"""Export trained weights to the package the app ships.

usage: export.py clean.pt OUTPUT.mlpackage
Python 3.12, torch 2.7.0, coremltools 9.0, numpy 2.2.6. Xcode builds use the exported package without Python.
"""
import hashlib, sys
from pathlib import Path
import coremltools as ct, numpy as np, torch
from model import Clean


class Whole(torch.nn.Module):
    """The three pictures as channels, and a legal picture out."""
    def __init__(self, net):
        super().__init__()
        self.net = net

    def forward(self, x):
        return self.net(x[:, 0:1], x[:, 1:2], x[:, 2:3]).clamp(0, 1)


weights, out = Path(sys.argv[1]), sys.argv[2]
net = Clean()
net.load_state_dict(torch.load(weights, map_location="cpu", weights_only=True))
example = torch.rand(1, 3, 64, 96)
with torch.no_grad():
    traced = torch.jit.trace(Whole(net).eval(), example)
shape = ct.Shape((1, 3, ct.RangeDim(16, 2160, default=1080), ct.RangeDim(16, 4096, default=1920)))
package = ct.convert(traced, source="pytorch", convert_to="mlprogram",
                     inputs=[ct.TensorType(name="input", shape=shape, dtype=np.float16)],
                     outputs=[ct.TensorType(name="output", dtype=np.float16)],
                     minimum_deployment_target=ct.target.macOS14, compute_precision=ct.precision.FLOAT16)
package.author = "OpenDuckFrame"
package.license = "PolyForm-Noncommercial-1.0.0"
package.short_description = "Removes compression blocks and ringing from SDR luma, using the pictures before and after"
package.user_defined_metadata["weights_sha256"] = hashlib.sha256(weights.read_bytes()).hexdigest()
package.save(out)
made = package.predict({"input": example.numpy().astype(np.float16)})["output"]
with torch.no_grad():
    print("largest difference from PyTorch", float(np.abs(made - traced(example).numpy()).max()))
