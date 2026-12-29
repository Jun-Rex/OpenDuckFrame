"""Build the fixed-weight coarse game motion search (coremltools 9.0, NumPy).

Each output is the mean absolute luma difference across a 4x4 descriptor,
for one of 49 displacements. The ±3 descriptor border comes from Metal, so
the edge treatment is identical to clamp_to_edge in the GPU-only path.
The two learned gain networks remain downstream of fine motion refinement.
"""
from pathlib import Path

import numpy as np
from coremltools.proto import FeatureTypes_pb2 as F
from coremltools.proto import Model_pb2 as M
from coremltools.proto import NeuralNetwork_pb2 as N

model = M.Model(specificationVersion=7)
model.description.metadata.shortDescription = "ODF game motion candidate costs at four-pixel spacing"
net = model.neuralNetwork
net.arrayInputShapeMapping = N.EXACT_ARRAY_MAPPING


def feature(fields, name, shape):
    desc = fields.add(name=name).type.multiArrayType
    desc.dataType = F.ArrayFeatureType.FLOAT16
    desc.shape.extend(shape)


def layer(source, dest):
    return net.layers.add(name=dest, input=[source], output=[dest])


def conv(source, dest, weights):
    count, channels, height, width = weights.shape
    c = layer(source, dest).convolution
    c.kernelChannels = channels
    c.outputChannels = count
    c.kernelSize.extend([height, width])
    c.stride.extend([1, 1])
    c.nGroups = 1
    c.valid.SetInParent()
    c.weights.float16Value = weights.tobytes()


feature(model.description.input, "luma", [1, 2, 294, 518])
feature(model.description.output, "cost", [1, 49, 72, 128])

offsets = np.zeros((49, 2, 7, 7), dtype="<f2")
for i in range(49):
    offsets[i, 0, i // 7, i % 7] = 1
    offsets[i, 1, 3, 3] = -1

conv("luma", "diff", offsets)
layer("diff", "positive").unary.type = N.UnaryFunctionLayerParams.ABS
pool = layer("positive", "cost").pooling
pool.type = N.PoolingLayerParams.AVERAGE
pool.kernelSize.extend([4, 4])
pool.stride.extend([4, 4])
pool.valid.SetInParent()

path = Path(__file__).resolve().parents[2] / "Apps/Mac/Resources/Models/ODFGameMotion.mlmodel"
path.write_bytes(model.SerializeToString(deterministic=True))
