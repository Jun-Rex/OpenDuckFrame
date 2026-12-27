"""Fit confidence for a future game-frame warp on procedural luma sequences."""

import argparse
from hashlib import sha256
from pathlib import Path

import numpy as np

SIZE = 128
TILE = 16
RADIUS = 14
Y, X = np.mgrid[:SIZE, :SIZE]
KINDS = ("pan", "acceleration", "occlusion", "hud", "cut", "static")
NAMES = ("best", "second", "zero", "texture", "speed", "disagreement")
HEADER = Path(__file__).resolve().parents[2] / "Modules/VideoEnhancement/SPGamePredictionWeights.h"


def lookup(image, x, y):
    """Bilinear sampling, integer coordinates at pixel centers."""
    x = np.clip(x, 0, image.shape[1] - 1)
    y = np.clip(y, 0, image.shape[0] - 1)
    i, j = x.astype(np.int32), y.astype(np.int32)
    u, v = x - i, y - j
    k, m = np.minimum(i + 1, image.shape[1] - 1), np.minimum(j + 1, image.shape[0] - 1)
    return (1 - v) * ((1 - u) * image[j, i] + u * image[j, k]) + v * ((1 - u) * image[m, i] + u * image[m, k])


def texture(rng):
    # Vary spatial frequencies and edge contrast independently for each layer.
    y, x = np.mgrid[:SIZE + 64, :SIZE + 64]
    field = 0
    for scale in (2, 7, 20):
        n = (SIZE + 64) // scale + 2
        field += rng.uniform(0, 1) * lookup(rng.normal(size=(n, n)), x / scale, y / scale)
    return 0.5 + rng.uniform(.08, .5) * np.tanh(field * rng.uniform(.5, 3))


def triplet(rng, kind):
    """Two inputs and their held-out half-step future."""
    background, front = texture(rng), texture(rng)
    velocity = rng.uniform(-13, 13, 2)
    if rng.random() < .3:
        velocity = np.round(velocity / 4) * 4
    if kind == "static":
        velocity[:] = 0
    acceleration = rng.uniform(-3, 3, 2) if kind == "acceleration" else np.zeros(2)
    object_speed = rng.uniform(-12, 12, 2)
    cx, cy = rng.integers(25, SIZE - 25, 2)
    w, h = rng.integers(16, 52, 2)
    noise = rng.choice([0., .003, .012, .035])
    for t in (-1., 0., .5):
        dx, dy = velocity * t + .5 * acceleration * t * (t + 1)
        image = lookup(background, X + 32 - dx, Y + 32 - dy)
        if kind == "occlusion":
            x, y = X - object_speed[0] * t, Y - object_speed[1] * t
            inside = (abs(x - cx) < w) & (abs(y - cy) < h)
            image = np.where(inside, lookup(front, x + 32, y + 32), image)
        elif kind == "hud":
            bars = (X > 6) & (X < 110) & ((Y % 22) < 3)
            cross = ((abs(X - cx) <= 1) & (abs(Y - cy) < 15)) | ((abs(X - cx) < 15) & (abs(Y - cy) <= 1))
            image = np.where(cross | bars, .96, image)
        elif kind == "cut" and t >= 0:
            image = front[32:32 + SIZE, 32:32 + SIZE]
        yield np.rint(np.clip(image + rng.normal(0, noise, image.shape), 0, 1) * 255) / 255


def offsets(radius, stride):
    pairs = [(x, y) for y in range(-radius, radius + 1, stride) for x in range(-radius, radius + 1, stride)]
    return np.array(sorted(pairs, key=lambda d: d[0] ** 2 + d[1] ** 2))


def match(previous, current):
    """Mirror the two GPU searches and their six inference features."""
    sample_y, sample_x = np.mgrid[1:TILE:4, 1:TILE:4]
    y, x = np.mgrid[:SIZE:TILE, :SIZE:TILE]
    x = x.ravel()[:, None] + sample_x.ravel()
    y = y.ravel()[:, None] + sample_y.ravel()
    # The Metal linear filter samples the center of each 2x2 group.
    padded = np.pad(previous, RADIUS, mode="edge")
    field = (padded[:-1, :-1] + padded[1:, :-1] + padded[:-1, 1:] + padded[1:, 1:]) / 4
    now = (current[y, x] + current[y + 1, x] + current[y, x + 1] + current[y + 1, x + 1]) / 4

    def errors(offset):
        ref = field[y[:, None] + RADIUS + offset[:, :, 1, None], x[:, None] + RADIUS + offset[:, :, 0, None]]
        return abs(ref - now[:, None]).mean(axis=2)

    coarse = offsets(12, 4)
    costs = errors(coarse[None])
    center = coarse[costs.argmin(axis=1)]
    fine = center[:, None] + offsets(2, 1)
    refined = errors(fine)
    best = refined.min(axis=1)
    # Break ties toward the shortest displacement.
    index = np.where(refined == best[:, None], (fine ** 2).sum(axis=2), np.inf).argmin(axis=1)
    motion = fine[np.arange(len(index)), index]
    motion[costs[:, 0] <= 1 / 255] = 0
    separate = np.max(abs(fine - motion[:, None]), axis=2) >= 2
    second = np.where(separate, refined, np.inf).min(axis=1)
    detail = abs(now - now.mean(axis=1, keepdims=True)).mean(axis=1)
    grid = motion.reshape(SIZE // TILE, SIZE // TILE, 2)
    neighbors = np.pad(grid, ((1, 1), (1, 1), (0, 0)), mode="edge")
    adjacent = [neighbors[1:-1, :-2], neighbors[1:-1, 2:], neighbors[2:, 1:-1], neighbors[:-2, 1:-1]]
    difference = np.linalg.norm(adjacent - grid, axis=-1).mean(axis=0).ravel()
    speed = np.linalg.norm(motion, axis=1)
    return motion, np.column_stack([best, second, costs[:, 0], detail,
                                    np.minimum(speed / RADIUS, 1), np.minimum(difference / RADIUS, 1)])


def warp(current, motion, gain, previous=None):
    dx, dy = (motion * gain * .5).T.reshape(2, SIZE // TILE, SIZE // TILE)
    if previous is None:
        u, v = X + dx[Y // TILE, X // TILE], Y + dy[Y // TILE, X // TILE]
    else:
        # Reconstruct the interpolated flow and keep static HUD samples.
        px, py = (X + .5) / TILE - .5, (Y + .5) / TILE - .5
        u, v = X + lookup(dx, px, py), Y + lookup(dy, px, py)
    valid = (u >= 0) & (v >= 0) & (u <= SIZE - 1) & (v <= SIZE - 1)
    moved = lookup(current, u, v)
    if previous is not None:
        valid &= (current != previous) & (moved != lookup(previous, u, v))
    return np.where(valid, moved, current)


def train_data(rng, count):
    data = []
    for i in range(count):
        previous, current, future = triplet(rng, KINDS[i % len(KINDS)])
        motion, features = match(previous, current)
        # Label the gain from the actual future image, never fed to the model.
        gains = np.linspace(0., 1., 5)
        costs = []
        for g in gains:
            diff = abs(warp(current, motion, g) - future)
            costs.append(diff.reshape(SIZE // TILE, TILE, SIZE // TILE, TILE).mean(axis=(1, 3)).ravel())
        target = gains[np.argmin(costs, axis=0)]
        data.append(np.column_stack([features, target, np.ptp(costs, axis=0)]))
    return np.concatenate(data)


def fit(data, rng):
    x = data[:, :6]
    target = data[:, 6:7]
    weight = data[:, 7:8] / np.mean(data[:, 7])
    center, scale = x.mean(axis=0), x.std(axis=0)
    x = (x - center) / scale
    w = rng.normal(0, .3, (6, 8))
    b = np.zeros(8)
    v = rng.normal(0, .25, (8, 1))
    c = np.array([.5])
    params = (w, b, v, c)
    m = [np.zeros_like(p) for p in params]
    s = [np.zeros_like(p) for p in params]
    step = 0
    for epoch in range(36):
        order = rng.permutation(len(x))
        for start in range(0, len(x), 256):
            subset = order[start:start + 256]
            block = x[subset]
            h = np.maximum(block @ w + b, 0)
            # Huber loss keeps ambiguous motion from shrinking reliable translations.
            residual = np.clip(h @ v + c - target[subset], -.075, .075) * weight[subset] / len(subset)
            dh = (residual @ v.T) * (h > 0)
            grad = (block.T @ dh, dh.sum(axis=0), h.T @ residual, residual.sum(axis=0))
            step += 1
            for i, (p, g) in enumerate(zip(params, grad)):
                m[i] = .9 * m[i] + .1 * g
                s[i] = .999 * s[i] + .001 * g * g
                p -= (.008 if epoch < 24 else .002) * (m[i] / (1 - .9 ** step)) / (np.sqrt(s[i] / (1 - .999 ** step)) + 1e-8)
    # Fold normalization into the learned affine transform.
    return tuple(np.float32(a) for a in (w / scale[:, None], b - (center / scale) @ w, v[:, 0], c[0]))


def header(model):
    w, b, v, c = model

    def affine(names, weights, bias):
        terms = [f"{'+' if a >= 0 else '-'} {abs(a):.8e}f * {n}" for n, a in zip(names, weights)]
        return f"{bias:.8e}f" + "".join("\n        " + " ".join(terms[i:i + 2]) for i in range(0, len(terms), 2))

    result = ["// Generated by Experiments/GamePrediction/train.py. Inputs are normalized to [0, 1].",
              "#pragma once", "", "static inline float spGamePredictionGain(float best, float second, float zero,",
              "                                         float texture, float speed, float disagreement) {"]
    for i in range(len(v)):
        result.append(f"    const float h{i} = {affine(NAMES, w[:, i], b[i])};")
    names = [f"(h{i} > 0.f ? h{i} : 0.f)" for i in range(len(v))]
    result += [f"    const float value = {affine(names, v, c)};",
               "    return value <= 0.f ? 0.f : value >= 1.f ? 1.f : value;", "}", ""]
    return "\n".join(result)


def consensus(motion, features, gain, reliable):
    """Mirror the eight-neighbor Metal vote after frame rejection."""
    side = SIZE // TILE
    y, x = np.mgrid[:side, :side]
    dy, dx = np.delete(np.mgrid[-1:2, -1:2].reshape(2, -1), 4, axis=1)
    i, j = y.reshape(-1, 1) + dy, x.reshape(-1, 1) + dx
    inside = (i >= 0) & (j >= 0) & (i < side) & (j < side)
    neighbors = np.where(inside, i * side + j, 0)
    valid = inside & reliable[neighbors]
    vectors = motion[neighbors]
    agree = np.max(abs(vectors[:, :, None] - vectors[:, None, :]), axis=-1) <= 1
    votes = (agree & valid[:, None, :]).sum(axis=-1) * valid
    winner = np.argmax(votes, axis=1)
    rows = np.arange(len(motion))
    support = votes[rows, winner]
    distant = np.max(abs(vectors - vectors[rows, winner][:, None]), axis=-1) > 2
    split = np.any(distant & (votes == support[:, None]), axis=1)
    members = agree[rows, winner] & valid
    average = (vectors * members[:, :, None]).sum(axis=1) / support.clip(min=1)[:, None]
    strong = (gain >= .90) & (features[:, 0] < .20 * features[:, 2])
    foreground = strong & (np.max(abs(motion - average), axis=1) > 1)
    use = (features[:, 2] > 1 / 255) & (support >= 3) & ~split & ~foreground
    return np.where(use[:, None], average, motion * gain[:, None])


def guarded(previous, current, motion, features, gain, vote=False):
    # Match the low-confidence tile and frame rejection in SPGamePredictor.
    active = features[:, 2] > 1 / 255
    valid = active & (features[:, 0] < np.minimum(.16, .95 * features[:, 2]))
    gain = np.where(valid, gain, 0)
    if not active.any() or np.floor(gain * 1024 + .5).sum() < .35 * 1024 * active.sum():
        return current
    if vote:
        return warp(current, consensus(motion, features, gain, valid), 1, previous)
    return warp(current, motion, gain[:, None], previous)


def evaluate(model, count, seed):
    w, b, v, c = model
    rng = np.random.default_rng(seed)
    metrics = {k: [] for k in KINDS}
    for i in range(count):
        kind = KINDS[i % len(KINDS)]
        previous, current, future = triplet(rng, kind)
        motion, features = match(previous, current)
        gain = np.clip(np.maximum(features.astype(np.float32) @ w + b, 0) @ v + c, 0, 1)
        estimates = (current, warp(current, motion, 1, previous),
                     guarded(previous, current, motion, features, 1),
                     guarded(previous, current, motion, features, gain),
                     guarded(previous, current, motion, features, gain, vote=True))
        metrics[kind].append([abs(image - future).mean() * 255 for image in estimates])
    overall = np.mean(np.concatenate(list(metrics.values())), axis=0)
    print("Half-step luma MAE (8-bit units): hold / constant / guarded / guarded + learned / with consensus")
    for kind, rows in metrics.items():
        print(f"{kind:12} {len(rows):3}", np.round(np.mean(rows, axis=0), 4))
    noncuts = np.concatenate([rows for kind, rows in metrics.items() if kind != "cut"])
    print(f"{'without cuts':12} {len(noncuts):3}", np.round(noncuts.mean(axis=0), 4))
    print(f"{'all':12} {count:3}", np.round(overall, 4))
    if not overall[3] < min(overall[:3]):
        raise ValueError("Model failed to beat all three controls on the held-out set")
    if not (overall[4] < min(overall[:4]) and noncuts[:, 4].mean() < noncuts[:, 3].mean()):
        raise ValueError("Consensus failed to improve both total and non-cut errors")


def evaluate_turns(model, count, seed):
    """Stress motion outside the search window and an unobserved change in direction."""
    w, b, v, c = model
    rng = np.random.default_rng(seed)
    for turn in (False, True):
        rows = []
        for _ in range(count):
            image = texture(rng)
            speed = rng.uniform(4, 13) if turn else rng.uniform(19, 29)
            step = rng.choice([-1, 1]) * speed
            noise = rng.choice([0., .01, .035])

            def frame(t):
                dx, dy = (0, step * t) if turn and t > 0 else (step * t, 0)
                pixels = lookup(image, X + 32 - dx, Y + 32 - dy) + rng.normal(0, noise, X.shape)
                return np.rint(np.clip(pixels, 0, 1) * 255) / 255

            previous, current, future = map(frame, (-1., 0., .5))
            motion, features = match(previous, current)
            gain = np.clip(np.maximum(features.astype(np.float32) @ w + b, 0) @ v + c, 0, 1)
            old = guarded(previous, current, motion, features, gain)
            new = guarded(previous, current, motion, features, gain, vote=True)
            if (old is current) != (new is current):
                raise ValueError("Consensus changed frame rejection")
            rows.append([new is current, *[abs(e - future).mean() * 255 for e in (current, old, new)]])
        print("Unseen turn" if turn else "Beyond search", f"held {int(np.sum(rows, axis=0)[0])}/{count}",
              "MAE hold / learned / consensus", np.round(np.mean(rows, axis=0)[1:], 4))


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--export", action="store_true", help="replace the shipping header after evaluation")
    cli.add_argument("--stress", action="store_true", help="also check an independent split and sudden turns")
    args = cli.parse_args()
    rng = np.random.default_rng(43951)
    model = fit(train_data(rng, 480), np.random.default_rng(426))
    evaluate(model, 360, 73511)
    if args.stress:
        evaluate(model, 720, 461789)
        evaluate_turns(model, 120, 27971)
    contents = header(model)
    print("Header SHA-256", sha256(contents.encode()).hexdigest())
    if args.export:
        HEADER.write_text(contents)
    elif HEADER.exists():
        print("Identical to checked-in header:", HEADER.read_text() == contents)


if __name__ == "__main__":
    main()
