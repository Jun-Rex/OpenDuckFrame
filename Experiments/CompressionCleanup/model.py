import torch, torch.nn.functional as F
from torch import nn


class Clean(nn.Module):
    """Takes the luma of three pictures and returns the middle one corrected. Works at half size, so 1080p stays affordable."""
    def __init__(self, features=64, blocks=8):
        super().__init__()
        self.head = nn.Conv2d(12, features, 3, padding=1)
        self.body = nn.ModuleList(nn.Sequential(nn.Conv2d(features, features, 3, padding=1), nn.ReLU(),
                                                nn.Conv2d(features, features, 3, padding=1)) for _ in range(blocks))
        self.tail = nn.Conv2d(features, 4, 3, padding=1)
        nn.init.zeros_(self.tail.weight)
        nn.init.zeros_(self.tail.bias)

    def forward(self, previous, current, following):
        head = self.head(F.pixel_unshuffle(torch.cat([previous, current, following], 1), 2))
        y = head
        for block in self.body:
            y = y + block(y)
        return current + F.pixel_shuffle(self.tail(y + head), 2)
