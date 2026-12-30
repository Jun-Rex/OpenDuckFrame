# Game motion prediction

The Metal predictor uses the two latest captures to estimate the picture
half a frame after the latest one. It can follow a continuing pan. It cannot
know about an action that happens after capture or reconstruct scenery hidden
in both inputs.

## Motion search

The local matcher analyzes 16 × 16 tiles. It searches every four pixels
through ±12 pixels, then checks every pixel within two pixels of the best
match. For captures at least 96 pixels on each side, the camera matcher also
checks every integer translation through ±32 pixels on each axis using 64
samples spread across the picture. It runs once per pair. A two-pixel grid
picked a wrong distant match on a repeating texture in the diagonal pan test.

The camera estimate must beat zero displacement by a margin, and each tile
checks it against its own coarse match before using it as a refinement center.
A frame with reliable camera motion beyond 14 pixels along either axis uses
the fast-pan network. Other frames use the original network. Each network has
six features, eight hidden ReLU units and 65 learned coefficients. Both use
the same six features: the best and competing errors, stationary error, local
texture, motion magnitude and disagreement with adjacent tiles.

The predicted gain is clamped to [0, 1]. The predictor rejects frames with
mean gain below 0.35 across active tiles. A disoccluded tile may borrow a
displacement when at least three neighbors agree on a direction. Strong
conflicting foreground matches and stationary tiles retain their local
estimates. This vote cannot change frame acceptance. The warp protects
stationary pixels and rejects off-image lookups.

An optional mouse hint represents the estimated displacement of the **image**
over the next half-step, in capture pixels. Increasing X points right and
increasing Y points down. The hint can adjust the estimate only when at least
40 of 64 camera samples improve on the stationary match, the direction and
speed agree, and the tile follows the camera. It adjusts only the difference
from the visual estimate, by up to four pixels. A zero hint disables it.

## Reproduce

Run `python3 Experiments/GamePrediction/train.py --stress` with NumPy. Training
runs in memory. The script checks the generated header against the source and
prints errors for independent evaluation sets. Use `--export` to write
`Modules/VideoEnhancement/SPGamePredictionWeights.h` after the checks.
The arm64 NumPy 2.5.5 run with one BLAS thread produced this SHA-256.

```text
9b96790a8726de37a94d4d992382e5063c0ee277efb2adb77a1f60f91105ef22
```

The original network uses the original local search and training seed 43951.
The second uses the extended search and seed 587201. Each trains on 480
synthetic 128 × 128 grayscale triplets, or 30,720 tiles. Fast examples
randomize the main axis and move 19–29 pixels per frame along it. Only
training uses the future picture to label the least-error gain on each tile
among 0, 0.25, 0.5, 0.75 and 1. The loss weights each tile by the range of
those errors. Adam fits each network with Huber loss for 36 epochs (seed 426).
Training requires no game assets, user captures or pretrained weights.

## Evaluation

These figures measure mean absolute luma error in 8-bit levels against
known future pictures. Lower is better. Each split contains equal parts
pan, acceleration, occlusion, HUD, cut and static scenes. The table excludes
cuts and compares networks with identical wide search and neighbor voting.
On ordinary inputs the original network alone gives the same aggregate
result to four decimals. Most of the gain on fast movement comes from
finding the correct motion.

| CPU evaluation seed | Motion | Non-cut triplets | Original network | Both networks available |
|---|---|---:|---:|---:|
| 73511 | Ordinary | 300 | 12.3051 | 12.3051 |
| 461789 | Ordinary | 600 | 12.3725 | 12.3725 |
| 391302 | Fast | 600 | 19.5687 | 19.3956 |
| 913754 | Fast | 600 | 18.6141 | 18.5351 |

On seed 27971 the original local search held 119 of 120 horizontal
19–29 pixel pans (40.1376 MAE). The updated predictor held 1 of 120
(10.6538). The second scenario turns 90 degrees **after** the last input.
Here the new estimate regressed from 38.0601 to 38.1653 and holding the
source did better at 35.5761. The simulation omits mouse input, texture
precision, chroma, queue behavior and presentation time.

Run `bash Scripts/test_game_prediction.sh` on a Mac with the Metal compiler.
Synthetic BGRA and NV12 cases cover a newly exposed patch, fixed HUD strokes,
rapid diagonal pans, cuts, geometry and color changes. A separate case
compares a matching mouse hint on an accelerating pan with steady, reversed,
perpendicular, nonfinite and excessive hints. These tests exercise the
predictor independently of game input capture, scheduling and physical
presentation.

## Optional Core ML motion search

The default Metal path evaluates 49 candidate translations per 16 × 16
tile. With Core ML enabled, Metal samples a pair of luma planes on the
same four-pixel grid, including a three-sample border. The bundled
ODFGameMotion model uses a fixed 7 × 7 convolution to subtract the current
sample from the 49 possible previous samples. Absolute value and 4 × 4
average pooling give the costs. These are analytic filters, independent of
the two trained confidence networks. Metal still performs wide camera
matching, single-pixel refinement, confidence estimation and warping.

The cost grid holds up to 128 × 72 tiles. Sources outside 640 × 360 through
2048 × 1152 retain the full Metal search without resizing. A background
load checks that the Core ML plan prefers the Neural Engine for the model.
The active backend describes whether a pair used Core ML. A plan is not a
trace of which hardware executed that pair. Missing resources and unsupported
plans leave Metal active. An inference error or three overruns in eight
attempts start a two-second Metal interval. The budget includes refinement
and warping. Repeated overload doubles the interval up to 32 seconds.
Eight on-time attempts reset it to two seconds.

To regenerate the model with coremltools 9.0 and NumPy, run
`python3 Experiments/GamePrediction/export_motion.py` from the repository
root. Run `bash Scripts/test_game_motion.sh --require-coreml` with Xcode on a
supported Mac to require actual predictions through both backends. This
checks seven synthetic 1080p cases across BGRA, limited-range and full-range
NV12, including opposite local motion, as well as cuts and fallback.

Offloading this stage can increase latency. In a synthetic M3 Air test
with 1080p BGRA and four pixels of horizontal motion per pair, two Metal
runs had median end-to-end predictor times of 1.16 and 0.91 ms. The two
Core ML runs took 2.55 and 2.46 ms. Each run measured 60 pairs after
15 warmup pairs, in Metal, Core ML, Core ML, Metal order. The timings
include GPU synchronization and exclude capture and display. The test
does not measure the effect on a running game's frame rate or power use.
This timing comparison preceded the translucent HUD protection changes.
The seven quality and fallback checks also passed with those changes.
