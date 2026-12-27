# Game motion prediction

The Metal path in `Apps/Mac/Capture/SPGamePredictor.metal` estimates displacement
from the latest two captures. A six-input, eight-unit ReLU network predicts how
much of each tile's motion to carry forward by half a frame. The final gain is
clamped to [0, 1]. Before using that estimate, the predictor rejects frames
whose mean gain across active tiles is below 0.35. It cannot anticipate an
unseen turn or reconstruct pixels that are missing from both captures. All 65 learned coefficients, including biases, are compiled from
`Modules/VideoEnhancement/SPGamePredictionWeights.h`.

When an object uncovers part of the background, the previous picture may
have no corresponding patch. A tile may borrow a displacement if at least
three of its eight neighbors independently pass the matching thresholds
and agree within one pixel per axis. Ties between distant directions,
strong conflicting foreground matches and stationary tiles keep their
local estimate. Neighbors cannot change frame acceptance. The warp preserves
stationary pixels and rejects samples beyond the image.

## Reproduce

From the repository root, run `python3 Experiments/GamePrediction/train.py`.
The only extra Python dependency is NumPy. It trains in memory, reports errors
against three controls and compares the regenerated header with the source.
Use `--stress` for a second holdout and two turn scenarios. Use `--export`
only to replace the header after the quality checks. The original Python
3.14.6 and NumPy 2.5.4 run and an arm64 NumPy 2.5.5 run with one BLAS
thread reproduced the same header SHA-256.

```text
cdd249577bf40d99f401c47a784ad7e23b0bfe44089bd07ba55a646d1365e200
```

Training uses 480 synthetic 128 × 128 grayscale triplets (30,720 tiles, seed
43951). Each has two input frames and a reference half a frame later. The
16 × 16 tile matcher computes the best, competing and stationary errors, local
texture, motion magnitude and disagreement with adjacent tiles. Each target is
the gain with the least absolute error on that tile among 0, 0.25, 0.5, 0.75
and 1. The loss weights each tile by the range of these errors. Adam fits the
model with Huber loss for 36 epochs (seed 426). No game assets, user captures
or pretrained weights enter the process.

## Validation scope

Development used seed 9027 for the loss, rejection thresholds and neighbor
vote. Two disjoint CPU evaluations used seeds 73511 and 461789. Each table
reports mean absolute luma error in 8-bit levels against a known future
picture. Lower is better. All warp variants share matching, flow smoothing,
stationary-pixel protection and boundary checks. Guarded estimates also
reject unreliable tiles and entire frames. Learned adds the network to the
guarded estimate. Consensus adds the neighbor vote to the learned estimate.

| Motion | Triplets | Hold | Constant velocity | Guarded | Learned | Consensus |
|---|---:|---:|---:|---:|---:|---:|
| Pan | 60 | 36.7124 | 13.1119 | 13.3854 | 13.4276 | 9.1961 |
| Acceleration | 60 | 32.6223 | 18.2029 | 17.9326 | 17.8248 | 16.2194 |
| Occlusion | 60 | 35.4002 | 16.7153 | 16.7918 | 16.9050 | 13.0022 |
| HUD | 60 | 34.5290 | 26.2654 | 26.5118 | 25.7572 | 22.8510 |
| Cut | 60 | 3.4270 | 32.8505 | 17.9201 | 3.4270 | 3.4270 |
| Static | 60 | 3.9663 | 3.9288 | 3.9456 | 3.9453 | 3.9458 |
| Excluding cuts | 300 | 28.6461 | 15.6448 | 15.7134 | 15.5720 | 13.0429 |
| All | 360 | 24.4429 | 18.5124 | 16.0812 | 13.5478 | 11.4402 |

The second split doubles the count per class with fresh inputs.

| Motion | Triplets | Hold | Constant velocity | Guarded | Learned | Consensus |
|---|---:|---:|---:|---:|---:|---:|
| Pan | 120 | 33.0230 | 11.3549 | 11.3775 | 11.2530 | 7.8761 |
| Acceleration | 120 | 34.3842 | 17.4311 | 17.4553 | 17.0932 | 14.9529 |
| Occlusion | 120 | 34.8814 | 17.0934 | 17.1861 | 17.0531 | 13.5240 |
| HUD | 120 | 33.9450 | 28.6685 | 28.6668 | 28.3144 | 26.0158 |
| Cut | 120 | 3.1082 | 31.0046 | 21.1009 | 3.1082 | 3.1082 |
| Static | 120 | 2.9726 | 2.9306 | 2.9406 | 2.9397 | 2.9342 |
| Excluding cuts | 600 | 27.8412 | 15.4957 | 15.5252 | 15.3307 | 13.0606 |
| All | 720 | 23.7191 | 18.0805 | 16.4545 | 13.2936 | 11.4018 |

The cut fixture changes scenes between the inputs, then holds the new
scene apart from noise. Both sets deliberately overrepresent cuts. The
small regression in static scenes on the first split did not repeat on the
second. These CPU approximations omit GPU texture precision, chroma,
game interaction, queue behavior and presentation timing.

Seed 27971 adds two separate stress cases, 120 triplets each. At horizontal
speeds of 19 to 29 pixels per frame, beyond the 14-pixel search radius,
both guarded models held 119 of 120 frames. For a 90-degree turn *after*
the last observation the CPU MAE was 35.5761 for holding, 37.6160 for the
learned estimate and 38.0601 with consensus. No predictor using only the
input pair can see that turn. Use ordinary interpolation when such artifacts
matter more than waiting for the next capture.

Run `bash Scripts/test_game_prediction.sh` on a Mac with the Metal compiler
for synthetic BGRA and NV12 tests. These include a 16 × 16 newly visible
patch, fixed HUD strokes, cuts and geometry and color changes. Recheck both
CPU and GPU behavior after changing the matcher, rejection rules or horizon.
