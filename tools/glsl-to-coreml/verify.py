"""Verify compiled Core ML ANE models against scalar GLSL reference semantics."""
import argparse
import re
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np

here = Path(__file__).resolve().parent
repo_root = here.parents[1]


def anime(shaders_dir: Path, name: str, rgb: np.ndarray):
    shader = shaders_dir / "anime4k" / f"Anime4K_{name}.glsl"
    blocks = shader.read_text().split("//!DESC ")[1:]
    main = np.pad(rgb, ((0, 0), (0, 0), (0, 1)))
    history = []
    for layer in blocks[:8]:
        bias, = re.findall(r"result \+= vec4\((.*)\);", layer)
        result = np.broadcast_to(np.fromstring(bias, sep=","), main.shape).copy()
        last = history[-2:] if history else [main]
        padded = [np.pad(x, ((1, 1), (1, 1), (0, 0)), mode="edge") for x in last]
        for line in layer.splitlines():
            if "mat4(" not in line:
                continue
            values, sample = line.split("mat4(")[1].split(") * ")
            weights = np.fromstring(values, sep=",").reshape(4, 4)
            if sample.startswith("go_"):
                tap, offsets = sample.removeprefix("go_").split("(")
                x, y = [int(float(v)) + 1 for v in offsets[:-2].split(",")]
                data = padded[int(tap)][y:y + rgb.shape[0], x:x + rgb.shape[1]]
            else:
                data = history[int(sample[2:-1])]
            result += data @ weights
        history.extend((result.clip(min=0), (-result).clip(min=0)))
    if len(blocks) == 8:
        return rgb + result[:, :, :3]

    def interp(x, axis):
        index = np.arange(x.shape[axis] * 2)
        adj = np.clip(index // 2 + 2 * (index % 2) - 1, 0, x.shape[axis] - 1)
        return .75 * np.take(x, index // 2, axis=axis) + .25 * np.take(x, adj, axis=axis)

    result2 = interp(interp(rgb, 0), 1)
    for j in range(2):
        for i in range(2):
            result2[j::2, i::2] += result[:, :, 2 * j + i, None]
    return result2


def art(shaders_dir: Path, x: np.ndarray):
    path = shaders_dir / "artcnn/ArtCNN_C4F16.glsl"
    for i, block in enumerate(path.read_text().split("//!DESC ")[1:8]):
        if i == 6:
            x = x + skip
        pad = np.pad(x, ((1, 1), (1, 1), (0, 0)))
        channels = []
        for line in block.splitlines():
            if "V4 result" in line:
                bias = np.fromstring(line.split("V4(")[1][:-2], sep=",")
                channels.append(np.broadcast_to(bias, (*x.shape[:2], 4)).copy())
            elif "result" in line and "+=" in line:
                mat, loc = line.split("(", 1)[1].split(") * inp_")
                group, dx, dy = map(int, loc[:-1].split("_"))
                weights = np.fromstring(mat, sep=",").reshape(-1, 4)
                output = int(line.split("result")[1][0])
                channels[output] += pad[dy:dy + x.shape[0], dx:dx + x.shape[1], 4 * group:4 * (group + 1)] @ weights
        x = np.concatenate(channels, axis=2)
        if not i:
            skip = x
        elif i <= 4:
            x = x.clip(min=0)
    h, w = x.shape[:2]
    return x.reshape(h, w, 2, 2).transpose(0, 2, 1, 3).reshape(h * 2, w * 2, 1).clip(0, 1)


def validate(tmp: Path, shaders_dir: Path, models_dir: Path):
    if models_dir.resolve() == (repo_root / "models/prebuilt").resolve():
        missing = [f"{family}_{height}.mlmodelc" for family in ("M5", "ArtCNN") for height in (720, 1080)
                   if not (models_dir / f"{family}_{height}.mlmodelc").is_dir()]
        if missing:
            raise ValueError(f"Missing prebuilt models: {', '.join(missing)}")
    y, x = np.indices((64, 64))
    pattern = np.stack((25 + 3 * x, 37 + 2 * y, 195 - 2 * x), axis=2).astype(np.uint8)
    pattern[y == x + 3] = [28, 206, 241]
    pattern[(x >= 24) & (y < 48)] = [207, 45, 14]
    pattern[(x - 29) ** 2 + (y - 39) ** 2 < 113] = [14, 24, 170]
    raw = tmp / "pattern.bin"
    pattern.transpose(2, 0, 1).tofile(raw)
    rgb = np.tile(pattern, (2, 2, 1)).astype(np.float64) / 255
    # A 128x128 input includes the receptive field around the output crop. For
    # smaller inputs the reference must pad at the actual image boundary.
    reference = {}
    run = tmp / "check"
    subprocess.run(["swiftc", "-parse-as-library", "-O", here / "Check.swift", "-o", run], check=True)
    checked = 0
    for family in ("M5", "ArtCNN"):
        paths = sorted(models_dir.glob(f"{family}_*.mlmodelc"),
                       key=lambda p: tuple(int(n) for n in re.findall(r"\d+", p.stem.removeprefix(f"{family}_"))))
        for path in paths:
            name = path.stem
            log = subprocess.check_output([run, path, raw, tmp / "out"], text=True)
            size = next(line for line in log.splitlines() if line.startswith("SIZE,"))
            w, h = map(int, size.split(",")[1:])
            key = family, min(h, 128), min(w, 128)
            if key not in reference:
                image = rgb[:h, :w]
                if family == "M5":
                    restored = anime(shaders_dir, "Restore_CNN_M", image)
                    reference[key] = anime(shaders_dir, "Upscale_CNN_x2_M", restored)
                else:
                    reference[key] = art(shaders_dir, image[:, :, :1])
            expected = reference[key]
            ms = [float(line.split(",")[-1]) for line in log.splitlines() if line.startswith("MS,")]
            ane_ops = sum(1 for line in log.splitlines() if line.startswith("PLAN,") and line.endswith(",ANE"))
            total_ops = sum(1 for line in log.splitlines() if line.startswith("PLAN,"))
            actual = np.fromfile(tmp / "out", dtype="<f2").reshape(-1, 128, 128).transpose(1, 2, 0)
            err = np.abs(actual - expected[:128, :128]) * 255
            print(f"{name} ane_ops={ane_ops}/{total_ops} cold_ms={ms[0]:.3f} warm_median_ms={np.median(ms[1:]):.3f} "
                  f"mae_255={err.mean():.4f} p99_255={np.percentile(err, 99):.4f} max_255={err.max():.4f}")
            if not total_ops or ane_ops != total_ops:
                raise ValueError(f"{name}: not all compute plan operations prefer ANE")
            if not (err.mean() < 1 and np.percentile(err, 99) < 4):
                raise ValueError(f"{name}: pixel error exceeds tolerance")
            checked += 1
    if not checked:
        raise ValueError(f"No compiled M5/ArtCNN .mlmodelc models found in {models_dir}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Verify ANE placement, latency, and pixel accuracy of compiled models.")
    parser.add_argument("--shaders", type=Path, default=repo_root / "models/shaders")
    parser.add_argument("--models", type=Path, default=repo_root / "models/prebuilt")
    args = parser.parse_args()
    with TemporaryDirectory() as temp:
        validate(Path(temp), args.shaders, args.models)
