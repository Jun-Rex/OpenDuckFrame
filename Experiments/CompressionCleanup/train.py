#!/usr/bin/env python3
"""usage: train.py DATA_DIR MINUTES OUTPUT.pt SET...   (sets as written by prepare.py, such as tos960)"""
import math, sys, time
import numpy as np, torch
from model import Clean

data, minutes, out, names = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4:]
torch.manual_seed(1)
rng = np.random.default_rng(1)
dev = "mps"
sets = [(np.load(f"{data}/{n}-y.npy"), np.load(f"{data}/{n}-x.npy")) for n in names]
share = np.array([len(s[0]) for s in sets], float)
share /= share.sum()
test = [rng.permutation(len(s[0]))[:256] for s in sets]
rest = [np.setdiff1d(np.arange(len(s[0])), t) for s, t in zip(sets, test)]
net = Clean().to(dev)
average = {k: v.detach().clone() for k, v in net.state_dict().items()}
rate = 5e-4
optimizer = torch.optim.AdamW(net.parameters(), lr=rate, weight_decay=0, betas=(0.9, 0.99))


def load(s, i):
    i = np.sort(i)
    return (torch.from_numpy(s[0][i]).to(dev).float().div_(255)[:, None], torch.from_numpy(s[1][i]).to(dev).float().div_(255))


def vary(y, x):
    for flip in (lambda t: t.flip(-1), lambda t: t.flip(-2), lambda t: t.transpose(-1, -2)):
        if rng.random() < .5:
            y, x = flip(y), flip(x)
    return y, x.flip(1) if rng.random() < .5 else x


def loss(p, y):
    e = (p - y)[..., 6:-6, 6:-6]
    spectrum = torch.view_as_real(torch.fft.rfft2(e.squeeze(1), norm="ortho")).abs().mean()
    edges = (e[..., 1:] - e[..., :-1]).abs().mean() + (e[..., 1:, :] - e[..., :-1, :]).abs().mean()
    return torch.sqrt(e*e + 1e-6).mean() + 0.25*edges + 0.03*spectrum


def psnr(p, y):
    return -10*torch.log10(((p.clamp(0, 1) - y)[..., 6:-6, 6:-6]**2).mean((1, 2, 3)) + 1e-9)


def report():
    kept = {k: v.clone() for k, v in net.state_dict().items()}
    net.load_state_dict(average)
    line = []
    with torch.no_grad():
        for name, s, t in zip(names, sets, test):
            pairs = [load(s, t[i:i+32]) for i in range(0, len(t), 32)]
            before = torch.cat([psnr(x[:, 1:2], y) for y, x in pairs]).mean()
            after = torch.cat([psnr(net(*x.split(1, 1)), y) for y, x in pairs]).mean()
            line.append(f"{name} {float(before):.2f}→{float(after):.2f}")
    net.load_state_dict(kept)
    return "  ".join(line)


start, step, mark = time.time(), 0, 0
while (used := time.time() - start) < minutes*60:
    done = used/(minutes*60)
    for g in optimizer.param_groups:
        g["lr"] = rate*(step/300 if step < 300 else 0.5*(1 + math.cos(math.pi*done)) + 0.005)
    k = rng.choice(len(sets), p=share)
    y, x = vary(*load(sets[k], rng.choice(rest[k], 32, replace=False)))
    optimizer.zero_grad(set_to_none=True)
    loss(net(*x.split(1, 1)), y).backward()
    torch.nn.utils.clip_grad_norm_(net.parameters(), 0.5)
    optimizer.step()
    step += 1
    with torch.no_grad():
        for name, v in net.state_dict().items():
            average[name].lerp_(v, 0.001 if step > 1000 else 0.05)
    if used - mark > 300:
        mark = used
        torch.save(average, out)
        print(f"{used/60:.0f} min, {step} steps: {report()}", flush=True)
torch.save(average, out)
print(step, "steps:", report())
