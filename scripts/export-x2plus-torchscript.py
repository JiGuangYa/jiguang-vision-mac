#!/usr/bin/env python3

import argparse
from pathlib import Path

import torch
from torch import nn
from torch.nn import functional as F


class ResidualDenseBlock(nn.Module):
    def __init__(self, features: int = 64, growth: int = 32) -> None:
        super().__init__()
        self.conv1 = nn.Conv2d(features, growth, 3, 1, 1)
        self.conv2 = nn.Conv2d(features + growth, growth, 3, 1, 1)
        self.conv3 = nn.Conv2d(features + growth * 2, growth, 3, 1, 1)
        self.conv4 = nn.Conv2d(features + growth * 3, growth, 3, 1, 1)
        self.conv5 = nn.Conv2d(features + growth * 4, features, 3, 1, 1)
        self.activation = nn.LeakyReLU(negative_slope=0.2, inplace=True)

    def forward(self, value: torch.Tensor) -> torch.Tensor:
        part1 = self.activation(self.conv1(value))
        part2 = self.activation(self.conv2(torch.cat((value, part1), 1)))
        part3 = self.activation(self.conv3(torch.cat((value, part1, part2), 1)))
        part4 = self.activation(self.conv4(torch.cat((value, part1, part2, part3), 1)))
        part5 = self.conv5(torch.cat((value, part1, part2, part3, part4), 1))
        return part5 * 0.2 + value


class ResidualInResidualDenseBlock(nn.Module):
    def __init__(self, features: int = 64, growth: int = 32) -> None:
        super().__init__()
        self.rdb1 = ResidualDenseBlock(features, growth)
        self.rdb2 = ResidualDenseBlock(features, growth)
        self.rdb3 = ResidualDenseBlock(features, growth)

    def forward(self, value: torch.Tensor) -> torch.Tensor:
        result = self.rdb1(value)
        result = self.rdb2(result)
        result = self.rdb3(result)
        return result * 0.2 + value


class NCNNCompatibleRealESRGANX2(nn.Module):
    """RealESRGAN_x2plus with pixel-unshuffle expressed as a fixed convolution."""

    def __init__(self) -> None:
        super().__init__()
        self.unshuffle = nn.Conv2d(3, 12, kernel_size=2, stride=2, bias=False)
        with torch.no_grad():
            self.unshuffle.weight.zero_()
            for channel in range(3):
                for row in range(2):
                    for column in range(2):
                        output_channel = channel * 4 + row * 2 + column
                        self.unshuffle.weight[output_channel, channel, row, column] = 1.0
        self.unshuffle.weight.requires_grad_(False)

        self.conv_first = nn.Conv2d(12, 64, 3, 1, 1)
        self.body = nn.Sequential(
            *(ResidualInResidualDenseBlock(64, 32) for _ in range(23))
        )
        self.conv_body = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_up1 = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_up2 = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_hr = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_last = nn.Conv2d(64, 3, 3, 1, 1)
        self.activation = nn.LeakyReLU(negative_slope=0.2, inplace=True)

    def forward(self, value: torch.Tensor) -> torch.Tensor:
        features = self.conv_first(self.unshuffle(value))
        body_features = self.conv_body(self.body(features))
        features = features + body_features
        features = self.activation(
            self.conv_up1(F.interpolate(features, scale_factor=2, mode="nearest"))
        )
        features = self.activation(
            self.conv_up2(F.interpolate(features, scale_factor=2, mode="nearest"))
        )
        return self.conv_last(self.activation(self.conv_hr(features)))


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("weights", type=Path)
    parser.add_argument("output", type=Path)
    return parser.parse_args()


def main() -> None:
    arguments = parse_arguments()
    checkpoint = torch.load(arguments.weights, map_location="cpu", weights_only=True)
    parameters = checkpoint["params_ema"]

    model = NCNNCompatibleRealESRGANX2().eval()
    missing, unexpected = model.load_state_dict(parameters, strict=False)
    if missing != ["unshuffle.weight"] or unexpected:
        raise RuntimeError(f"unexpected checkpoint keys: missing={missing}, unexpected={unexpected}")

    torch.manual_seed(20260727)
    example = torch.rand(1, 3, 64, 64)
    validation = torch.rand(1, 3, 80, 72)
    with torch.inference_mode():
        unshuffle_error = (
            model.unshuffle(example) - F.pixel_unshuffle(example, downscale_factor=2)
        ).abs().max()
    if unshuffle_error.item() != 0:
        raise RuntimeError(f"pixel-unshuffle rewrite error: {unshuffle_error.item()}")

    traced = torch.jit.trace(model, example, check_trace=False)
    traced = torch.jit.freeze(traced.eval())
    with torch.inference_mode():
        dynamic_error = (model(validation) - traced(validation)).abs().max()
    if dynamic_error.item() > 1e-5:
        raise RuntimeError(f"dynamic TorchScript validation error: {dynamic_error.item()}")

    arguments.output.parent.mkdir(parents=True, exist_ok=True)
    torch.jit.save(traced, arguments.output)
    print(f"已导出：{arguments.output}")


if __name__ == "__main__":
    main()
