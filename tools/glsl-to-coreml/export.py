"""Build FP16 Apple Neural Engine (ANE) Core ML models directly from MIT mpv GLSL shaders.

Supports both standard 16:9 anime resolutions (720p, 1080p) and arbitrary NEON-aligned WxH
aspect ratios (e.g., 1920x800 theatrical anime movies, 1440x1080 4:3 classics, 960x540 mobile).
Generated MLProgram models run natively across macOS, iOS, iPadOS, and tvOS.
"""
import argparse
import re
import shutil
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

import coremltools as ct
import numpy as np
from coremltools.converters.mil.mil import Builder as mb, types

here = Path(__file__).resolve().parent
repo_root = here.parents[1]

TARGETS = {
    "macos14": ct.target.macOS14,
    "macos15": ct.target.macOS15,
    "ios17": ct.target.iOS17,
    "ios18": ct.target.iOS18,
}


def read_shader(shaders_dir: Path, shader: str):
    lic, *layers = (shaders_dir / shader).read_text().split("//!DESC ")
    return "\n".join(l.removeprefix("// ") for l in lic.splitlines()), layers


def anime_params(layers):
    assert len(layers) == 8 and all("//!HOOK MAIN" in t for t in layers)
    for index, layer in enumerate(layers):
        size, channels = (1, 56) if index == 7 else (3, 3 if index == 0 else 8)
        w = np.full((4, channels, size, size), np.nan, dtype=np.float16)
        bias, = re.findall(r"result \+= vec4\(([^)]+)\);", layer)
        for values, group, dx, dy in re.findall(
                r"mat4\(([^)]+)\) \* go?_(\d+)(?:\(([-\d.]+), ([-\d.]+)\))?;", layer):
            mat = np.fromstring(values, sep=",").reshape(4, 4).T
            if index == 0:
                assert np.all(mat[:, 3] == 0)
            x = int(float(dx)) + 1 if dx else 0
            y = int(float(dy)) + 1 if dy else 0
            i = int(group) * 4
            w[:, i:i + 4, y, x] = mat[:, :channels]
        assert np.isfinite(w).all()
        yield w, np.fromstring(bias, sep=",").astype(np.float16)


def anime_stack(src, params, stage, outputs):
    features = []
    x = src
    for i, (w, b) in enumerate(params[:-1]):
        # Emit relu(a), relu(-a) directly to preserve the shader's g_0, g_1 order on ANE.
        pad = mb.pad(x=x, pad=[1, 1, 1, 1], mode="replicate")
        x = mb.relu(x=mb.conv(x=pad, weight=np.concatenate([w, -w]),
                              bias=np.concatenate([b, -b]), name=f"{stage}_{i}"))
        features.append(x)
    w, b = params[-1]
    return mb.conv(x=mb.concat(values=features, axis=1), weight=w[:outputs],
                   bias=b[:outputs], name=f"{stage}_residual")


def m5(shaders_dir: Path, h: int, w: int, opset):
    lic, restore = read_shader(shaders_dir, "anime4k/Anime4K_Restore_CNN_M.glsl")
    lic2, upscale = read_shader(shaders_dir, "anime4k/Anime4K_Upscale_CNN_x2_M.glsl")
    shuffle = upscale.pop()
    assert "result + MAIN_tex(MAIN_pos)" in restore[-1]
    assert "i0.y * 2 + i0.x" in shuffle and "+ MAIN_tex(MAIN_pos)" in shuffle
    r, u = list(anime_params(restore)), list(anime_params(upscale))

    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 3, h, w), dtype=types.fp16)], opset_version=opset)
    def program(rgb):
        main = mb.add(x=rgb, y=anime_stack(rgb, r, "restore", 3))
        phase = anime_stack(main, u, "upscale", 4)
        delta = mb.pixel_shuffle(x=phase, upscale_factor=2)
        base = mb.upsample_bilinear(x=main, scale_factor_height=2., scale_factor_width=2., align_corners=False)
        return mb.add(x=base, y=delta, name="upscaled")

    return program, (lic if lic == lic2 else lic + "\n" + lic2), "bloc97", {}


def artcnn(shaders_dir: Path, h: int, w: int, opset):
    lic, layers = read_shader(shaders_dir, "artcnn/ArtCNN_C4F16.glsl")
    assert len(layers) == 8 and "i0.y * 2 + i0.x" in layers.pop()
    params = []
    for i, layer in enumerate(layers):
        out, inp = (4 if i == 6 else 16), (1 if i == 0 else 16)
        weight = np.full((out, inp, 3, 3), np.nan, dtype=np.float16)
        bias = np.full(out, np.nan, dtype=np.float16)
        for dst, values in re.findall(r"V4 result(\d) = V4\(([^)]*)\);", layer):
            j = int(dst) * 4
            bias[j:j + 4] = np.fromstring(values, sep=",")
        entries = re.findall(r"result(\d) \+= [MV]4\(([^)]*)\) \* inp_(\d)_(\d)_(\d);", layer)
        for dst, values, src, x, y in entries:
            j, k = int(dst) * 4, int(src) * 4
            weight[j:j + 4, k:k + 4, int(y), int(x)] = np.fromstring(values, sep=",").reshape(-1, 4).T
        assert np.isfinite(bias).all() and np.isfinite(weight).all()
        assert ("max(result" in layer) == (1 <= i <= 4)
        params.append((weight, bias))
    shape = (1, 1, h, w)

    @mb.program(input_specs=[mb.TensorSpec(shape=shape, dtype=types.fp16)], opset_version=opset)
    def program(luma):
        x = luma
        for i, (weight, bias) in enumerate(params):
            if i == 6:
                x = mb.add(x=x, y=skip)
            x = mb.conv(x=x, weight=weight, bias=bias, pad_type="same", name=f"art{i}")
            if i == 0:
                skip = x
            if 1 <= i <= 4:
                x = mb.relu(x=x)
        x = mb.pixel_shuffle(x=x, upscale_factor=2)
        return mb.clip(x=x, alpha=np.float16(0), beta=np.float16(1), name="upscaled")

    gray = ct.colorlayout.GRAYSCALE_FLOAT16
    program.functions["main"].set_output_types([ct.ImageType(name="upscaled", color_layout=gray)])
    options = dict(inputs=[ct.ImageType(name="luma", shape=shape, color_layout=gray)],
                   outputs=[ct.ImageType(name="upscaled", color_layout=gray)])
    return program, lic, "Joao Chrisostomo, Kacper Michajłow", options


def parse_size(token: str) -> tuple[int, int]:
    m = re.fullmatch(r"(\d+)x(\d+)", token.strip().lower())
    if not m:
        raise argparse.ArgumentTypeError(f"Invalid size '{token}', expected WxH (e.g. 1920x1080 or 1920x800)")
    w, h = int(m.group(1)), int(m.group(2))
    if w < 64 or h < 64 or (w % 8) != 0 or (h % 2) != 0:
        raise argparse.ArgumentTypeError(f"Size {w}x{h} must be >=64x64 with width divisible by 8 and even height")
    return w, h


def compile_mlpackage(pkg_path: Path, out_dir: Path):
    if subprocess.run(["xcrun", "-f", "coremlcompiler"],
                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
        subprocess.run(["xcrun", "coremlcompiler", "compile", pkg_path, out_dir], check=True)
        return
    # Command Line Tools-only macOS lacks Xcode's coremlcompiler; use CoreML.framework directly.
    compiled = Path(ct.models.utils.compile_model(str(pkg_path)))
    dst = out_dir / f"{pkg_path.stem}.mlmodelc"
    if compiled.resolve() == dst.resolve():
        return
    try:
        # Finish copying before replacing a previous export, even across volumes.
        with TemporaryDirectory(dir=out_dir) as tmp:
            staged = Path(tmp) / "new"
            previous = Path(tmp) / "previous"
            shutil.copytree(compiled, staged)
            if dst.exists():
                if dst.is_symlink() or not (dst / "coremldata.bin").is_file():
                    raise FileExistsError(f"Refusing to replace a non-model directory: {dst}")
                dst.rename(previous)
            try:
                staged.rename(dst)
            except OSError:
                if previous.exists():
                    previous.rename(dst)
                raise
    finally:
        shutil.rmtree(compiled, ignore_errors=True)


def build(name: str, w: int, h: int, shaders_dir: Path, out_dir: Path, work_dir: Path, target_key: str):
    opset = TARGETS[target_key]
    program, lic, author, opts = (m5 if name == "M5" else artcnn)(shaders_dir, h, w, opset)
    model = ct.convert(program, source="milinternal", convert_to="mlprogram", skip_model_load=True,
                       minimum_deployment_target=opset, compute_precision=ct.precision.FLOAT16, **opts)
    spec = model.get_spec().description
    assert spec.output[0].name == "upscaled"
    if name == "M5":
        assert tuple(spec.output[0].type.multiArrayType.shape) == (1, 3, 2 * h, 2 * w)
        assert spec.input[0].name == "rgb"
    else:
        assert spec.output[0].type.imageType.width == 2 * w and spec.input[0].name == "luma"
    model.license = lic
    model.author = author
    model.short_description = f"{name} 2x {w}x{h} FP16"
    # Standard 16:9 keeps <Family>_<H>.mlmodelc; custom aspect ratios emit <Family>_<W>x<H>.mlmodelc.
    stem = f"{name}_{h}" if (w * 9 == h * 16) else f"{name}_{w}x{h}"
    pkg_path = work_dir / f"{stem}.mlpackage"
    model.save(pkg_path)
    out_dir.mkdir(parents=True, exist_ok=True)
    compile_mlpackage(pkg_path, out_dir)
    print(f"Built {out_dir / f'{stem}.mlmodelc'} ({w}x{h} -> {2*w}x{2*h}, target={target_key})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Convert Anime4K / ArtCNN mpv GLSL shaders into ANE Core ML models.")
    parser.add_argument("families", nargs="*", default=["M5", "ArtCNN"], metavar="FAMILY",
                        help="Shader families to convert (default: M5 ArtCNN)")
    parser.add_argument("--shaders", type=Path, default=repo_root / "models/shaders",
                        help="Directory containing anime4k/ and artcnn/ .glsl files")
    parser.add_argument("--out", type=Path, default=repo_root / "models/prebuilt",
                        help="Output directory for compiled .mlmodelc bundles")
    parser.add_argument("--heights", type=int, nargs="+", default=[720, 1080],
                        help="Input 16:9 frame heights to generate when --sizes is not set (default: 720 1080)")
    parser.add_argument("--sizes", type=parse_size, nargs="+", default=None,
                        help="Explicit WxH input resolutions (e.g. --sizes 1920x800 1440x1080 960x540)")
    parser.add_argument("--target", choices=sorted(TARGETS), default="macos15",
                        help="Core ML deployment target (macos15 also supports iOS/tvOS 18+; macos14 supports iOS/tvOS 17+)")
    args = parser.parse_args()

    # argparse in Python 3.12 checks the entire default list against choices for nargs="*".
    for family in args.families:
        if family not in ("M5", "ArtCNN"):
            parser.error(f"unknown family {family!r}; expected M5 or ArtCNN")
    if not args.sizes and any(h < 64 or h % 18 for h in args.heights):
        parser.error("--heights requires 16:9 heights >= 64 divisible by 18; use --sizes for other shapes")
    resolutions = args.sizes or [(h * 16 // 9, h) for h in args.heights]
    with TemporaryDirectory() as tmp:
        work_dir = Path(tmp)
        for family in args.families:
            for width, height in resolutions:
                build(family, width, height, args.shaders, args.out, work_dir, args.target)
