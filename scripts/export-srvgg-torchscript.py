#!/usr/bin/env python3

import argparse
from pathlib import Path

import torch
from torch import nn
from torch.nn import functional as F


class SRVGGNetCompact(nn.Module):
    """Official Real-ESRGAN compact x4 VGG inference architecture."""

    def __init__(self, convolutions: int = 32, upscale: int = 4) -> None:
        super().__init__()
        self.upscale = upscale
        layers: list[nn.Module] = [nn.Conv2d(3, 64, 3, 1, 1), nn.PReLU(64)]
        for _ in range(convolutions):
            layers.extend((nn.Conv2d(64, 64, 3, 1, 1), nn.PReLU(64)))
        layers.append(nn.Conv2d(64, 3 * upscale * upscale, 3, 1, 1))
        self.body = nn.ModuleList(layers)
        self.upsampler = nn.PixelShuffle(upscale)

    def forward(self, value: torch.Tensor) -> torch.Tensor:
        result = value
        for layer in self.body:
            result = layer(result)
        result = self.upsampler(result)
        return result + F.interpolate(value, scale_factor=self.upscale, mode="nearest")


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("weights", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--weak-denoise-weights", type=Path)
    parser.add_argument("--denoise-strength", type=float, default=1.0)
    return parser.parse_args()


def checkpoint_parameters(path: Path) -> dict[str, torch.Tensor]:
    checkpoint = torch.load(path, map_location="cpu", weights_only=True)
    parameters = checkpoint.get("params_ema", checkpoint.get("params"))
    if parameters is None:
        raise RuntimeError(f"{path} does not contain params_ema or params")
    return parameters


def main() -> None:
    arguments = parse_arguments()
    if not 0 <= arguments.denoise_strength <= 1:
        raise ValueError("denoise strength must be between zero and one")

    parameters = checkpoint_parameters(arguments.weights)
    if arguments.denoise_strength != 1:
        if arguments.weak_denoise_weights is None:
            raise ValueError("weak-denoise weights are required for blended export")
        weak_parameters = checkpoint_parameters(arguments.weak_denoise_weights)
        if parameters.keys() != weak_parameters.keys():
            raise RuntimeError("strong and weak-denoise checkpoints do not match")
        strength = arguments.denoise_strength
        parameters = {
            key: value * strength + weak_parameters[key] * (1 - strength)
            for key, value in parameters.items()
        }

    model = SRVGGNetCompact().eval()
    model.load_state_dict(parameters, strict=True)

    torch.manual_seed(20260728)
    example = torch.rand(1, 3, 64, 64)
    validation = torch.rand(1, 3, 80, 72)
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
