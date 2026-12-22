"""Compare shared sources and shipped resources without rebuilding the player."""
import argparse
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory


root = Path(__file__).resolve().parents[1]
engine = root / "plugin/mpv-apple-engine"
swift = root / "plugin/aroha-video-plugin"
files = ("video/filter/vf_vtinterp.m", "video/out/aroha_neural.h", "video/out/aroha_sr.h")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mpv-source", type=Path, help="Patched mpv source tree, before compilation")
    parser.add_argument("--player", type=Path, help="Aroha player repository")
    parser.add_argument("--app", type=Path, help="Packaged Aroha.app, e.g. from a mounted DMG")
    args = parser.parse_args()
    errors = []

    def compare(src, dst):
        if not src.is_file() or not dst.is_file() or not src.stat().st_size or src.read_bytes() != dst.read_bytes():
            errors.append(f"Missing or different: {src} vs {dst}")

    # Extract only the three new source files; this does not require an mpv checkout.
    with TemporaryDirectory() as tmp:
        patches = sorted((engine / "patches").glob("900[12]-*.patch"))
        subprocess.run(["git", "apply", *(f"--include={f}" for f in files), *patches], cwd=tmp, check=True)
        for name in files:
            standalone = engine / Path(name).name
            compare(standalone, Path(tmp) / name)
            if args.mpv_source:
                compare(standalone, args.mpv_source / name)
    if args.player:
        compare(swift / "PreInterpWorker.swift", args.player / "Sources/ArohaPlugins/Video/PreInterpWorker.swift")
        compare(swift / "PreInterpRegression.swift", args.player / "Tools/PreInterpRegression.swift")
    for target in (args.player, args.app / "Contents" if args.app else None):
        if target:
            for family in ("ArtCNN", "M5"):
                for height in (720, 1080):
                    model = Path(f"{family}_{height}.mlmodelc")
                    for file in ("analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin"):
                        compare(root / "models/prebuilt" / model / file, target / "Resources/Neural" / model / file)
    if errors:
        raise SystemExit("\n".join(errors))
    print("Shared files match. Verify the linked libmpv version and playback separately.")


if __name__ == "__main__":
    main()
