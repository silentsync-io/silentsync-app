"""Export the fixed spatial pooling used by the local visual phrase matcher."""

from __future__ import annotations

import argparse
import os
from pathlib import Path

import coremltools as ct
from coremltools.converters.mil import Builder as mb
import numpy as np


def pooling_program(implementation: str):
    frame_shape = (1, 1, 32, 96, 96) if implementation == "strided" else (1, 32, 96, 96)

    @mb.program(input_specs=[mb.TensorSpec(frame_shape)], opset_version=ct.target.macOS15)
    def pool(video):
        if implementation == "strided":
            # Use three stride-two stages to compute the same 8×8 mean. The
            # intermediate channels preserve the four subpixel positions.
            frames = mb.reshape(x=video, shape=[32, 1, 96, 96])
            pixels = np.zeros((4, 1, 3, 3), np.float32)
            subblocks = np.zeros((4, 4, 3, 3), np.float32)
            for row in range(2):
                for column in range(2):
                    position = row * 2 + column
                    pixels[position, 0, row, column] = 1
                    subblocks[position, :, row, column] = 0.25
            block_mean = np.zeros((1, 4, 3, 3), np.float32)
            block_mean[:, :, :2, :2] = 1 / 16
            options = {"strides": [2, 2], "pad_type": "custom", "pad": [0, 1, 0, 1]}
            samples = mb.relu(x=mb.conv(x=frames, weight=pixels, **options))
            means = mb.relu(x=mb.conv(x=samples, weight=subblocks, **options))
            grid = mb.conv(x=means, weight=block_mean, **options)
        elif implementation == "depthwise":
            grid = video
            for _ in range(3):
                grid = mb.conv(x=grid, weight=np.full((32, 1, 2, 2), 0.25, np.float32),
                               groups=32, strides=[2, 2], pad_type="valid")
        else:
            frames = mb.reshape(x=video, shape=[32, 1, 96, 96])
            grid = mb.conv(x=frames, weight=np.full((1, 1, 8, 8), 1 / 64, np.float32),
                           strides=[8, 8], pad_type="valid")
        return mb.reshape(x=grid, shape=[1, 32, 144], name="pooled")
    return pool


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--implementation", choices=("strided", "direct", "depthwise"), default="strided")
    args = parser.parse_args()
    os.umask(0o077)
    args.output.mkdir(mode=0o700, parents=True, exist_ok=False)
    coreml = ct.convert(pooling_program(args.implementation), convert_to="mlprogram",
                        minimum_deployment_target=ct.target.macOS15,
                        compute_precision=ct.precision.FLOAT16, skip_model_load=True)
    coreml.save(str(args.output / "SilentPool.mlpackage"))
    rng = np.random.default_rng(42)
    frames = rng.integers(0, 256, size=(1, 32, 96, 96), dtype=np.uint8).astype(np.float32)
    frames.tofile(args.output / "input.f32")
    frames.reshape(1, 32, 12, 8, 12, 8).mean(axis=(3, 5)).tofile(args.output / "reference.f32")


if __name__ == "__main__":
    main()
