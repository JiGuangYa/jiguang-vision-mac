#!/usr/bin/env python3
"""Build the fixed RGB/Float16 MLPrograms. Use build-coreml-models.sh for pinned dependencies."""

import argparse
import hashlib
import json
import math
import platform
import runpy
import statistics
import subprocess
import tempfile
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
from PIL import Image
from safetensors.torch import load_file
from torch import nn
from torch.nn import functional as F

SCRIPTS = Path(__file__).resolve().parent
MODELS = SCRIPTS.parent / "vendor/models"
RELEASES = "https://github.com/xinntao/Real-ESRGAN/releases/download/"
ANIME_PTH = RELEASES + "v0.2.5.0/realesr-animevideov3.pth"
ANIME_SHA = "b8a8376811077954d82ca3fcf476f1ac3da3e8a68a4f4d71363008000a18b75d"
NCNN_ZIP = RELEASES + "v0.2.5.0/realesrgan-ncnn-vulkan-20220424-macos.zip"
ZIP_SHA = "e0ad05580abfeb25f8d8fb55aaf7bedf552c375b5b4d9bd3c8d59764d2cc333a"
BIN_SHA = "548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d"
PARAM_SHA = {
    2: "b88ff4f00ebf019a7fdac17fdd45a7fd3665d37509efc5baf2e4da2e24420a04",
    3: "d1a5755008791d09b57e3425fc9dd0bd26b00fdf79c606210bc0e693f8230881",
    4: "850a248e7c14c27e5bd8cf7265113a9441036a7db63963bb8aa5169d788a435e",
}
# A real, textured architectural photograph. Only its hash and crop information ship.
PHOTO = ("https://raw.githubusercontent.com/pytorch/vision/"
         "9024472707f0d9956f1a076248326c84deb24830/gallery/assets/leaning_tower.jpg")
PHOTO_SHA = "6c4f164de83969d75acc2dd9231d2793131125f9fcb9034bbb45660e40cd2ffc"
MIN_PSNR = 45.0
TIMED_RUNS = 7


@dataclass(frozen=True)
class Model:
    name: str
    scale: int
    tile: int
    architecture: str
    source: str
    source_sha256: str
    license: str = "BSD-3-Clause"

    @property
    def metadata(self):
        return {"jgv.model": self.name, "jgv.scale": str(self.scale),
                "jgv.tile": str(self.tile), "jgv.license": self.license}

    @property
    def anime_video(self):
        return self.architecture == "SRVGGNetCompact-16"


CATALOG = [
    Model("span-photo-x2", 2, 512, "SPAN",
          "https://huggingface.co/Phips/2xNomosUni_span_multijpg_ldl/resolve/main/"
          "2xNomosUni_span_multijpg_ldl.safetensors",
          "a3d35e01b8b71b4b3041ad1686f8ebd7bc4e1f3a10378319c2ac61c78b67012a",
          "CC-BY-4.0 (Philip Hofmann) + Apache-2.0 (SPAN)"),
    Model("realesr-general-wdn-x4v3", 4, 256, "SRVGGNetCompact-32",
          RELEASES + "v0.2.5.0/realesr-general-wdn-x4v3.pth",
          "1641f8c4464b9f097c9fdda5589273713f67cf59f3d909e0bd688f0cee269dca"),
    Model("realesrgan-x2plus", 2, 256, "RRDBNet-23",
          RELEASES + "v0.2.1/RealESRGAN_x2plus.pth",
          "49fafd45f8fd7aa8d31ab2a22d14d91b536c34494a5cfe31eb5d89c2fa266abb"),
    Model("realesrnet-x4plus", 4, 256, "RRDBNet-23",
          RELEASES + "v0.1.1/RealESRNet_x4plus.pth",
          "a820b9bde89a874d7599d545567308ce6c128fc8754a53208eda016d40aa81df"),
    Model("realesrgan-x4plus", 4, 256, "RRDBNet-23",
          RELEASES + "v0.1.0/RealESRGAN_x4plus.pth",
          "4fa0d38905f75ac06eb49a7951b426670021be3018265fd191d2125df9d682f1"),
    Model("realesrgan-x4plus-anime", 4, 256, "RRDBNet-6",
          RELEASES + "v0.2.2.4/RealESRGAN_x4plus_anime_6B.pth",
          "f872d837d3c90ed2e05227bed711af5671a6fd1c9f7d7e91c911a61f155e99da"),
    *[Model(f"realesr-animevideov3-x{s}", s, 256, "SRVGGNetCompact-16",
            NCNN_ZIP + f"#models/realesr-animevideov3-x{s}.bin", BIN_SHA) for s in (2, 3)],
    Model("realesr-animevideov3-x4", 4, 256, "SRVGGNetCompact-16", ANIME_PTH, ANIME_SHA),
]
BY_NAME = {m.name: m for m in CATALOG}


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def check_hash(path, expected):
    actual = sha256(path)
    if actual != expected:
        raise ValueError(f"{path.name} SHA-256 mismatch: expected {expected}, got {actual}")


def download(work, url, expected):
    path = work / url.rsplit("/", 1)[-1]
    if not path.exists():
        subprocess.run(["curl", "-fsSL", "--retry", "3", "--connect-timeout", "20",
                        "--max-time", "900", "--output", str(path), url], check=True)
    check_hash(path, expected)
    return path


def photo_tensor(path, tile):
    with Image.open(path) as image:
        x, y = (image.width - tile) // 2, (image.height - tile) // 2
        if min(x, y) < 0:
            raise ValueError(f"{path} is smaller than {tile} × {tile}")
        crop = image.crop((x, y, x + tile, y + tile)).convert("RGB")
        pixels = np.asarray(crop, dtype=np.float32) / 255.0
    return torch.from_numpy(pixels).permute(2, 0, 1).unsqueeze(0).contiguous()


def ncnn_files(spec, destination, work):
    # setup-macos.sh already installs these. A clean checkout can also build standalone.
    for root in (destination.parent / "realesrgan", MODELS / "realesrgan", work):
        param, weights = (root / (spec.name + suffix) for suffix in (".param", ".bin"))
        if param.is_file() and weights.is_file():
            break
    else:
        with zipfile.ZipFile(download(work, NCNN_ZIP, ZIP_SHA)) as archive:
            for target in (param, weights):
                target.write_bytes(archive.read("models/" + target.name))
    check_hash(param, PARAM_SHA[spec.scale])
    check_hash(weights, BIN_SHA)
    return param, weights


def anime_state(model, param, weights, scale):
    """Decode the three pinned v3 graphs. They all do PixelShuffle(4) before the residual."""
    graph = [line.split() for line in param.read_text().splitlines()[2:]]
    if scale < 4:
        resize = graph.pop()
        if resize[0] != "Interp" or resize[6] != "0=3" or any(
            float(field.split("=")[1]) != scale / 4 for field in resize[7:]
        ):
            raise ValueError(f"Unexpected bicubic scale in {param.name}")
    if graph[-3][0] != "PixelShuffle" or graph[-3][-1] != "0=4":
        raise ValueError(f"Unexpected shuffle in {param.name}")
    state = {}
    with weights.open("rb") as stream:
        # NCNN stores tagged FP16 convolution kernels in OIHW order. Convolution
        # biases and PReLU slopes are untagged FP32. All counts here are 4-aligned.
        for key, tensor in model.state_dict().items():
            layer = graph[2 + int(key.split(".")[1])]
            kernel = tensor.ndim == 4
            if kernel and (layer[0] != "Convolution" or stream.read(4) != b"\x47\x6b\x30\x01"):
                raise ValueError(f"Unexpected NCNN convolution at {key}")
            values = np.fromfile(stream, dtype="<f2" if kernel else "<f4", count=tensor.numel())
            state[key] = torch.from_numpy(values).reshape_as(tensor).float()
        if stream.read(1):
            raise ValueError(f"Trailing NCNN weights in {weights.name}")
    return state


def ncnn_reference(param, weights, x):
    """Evaluate the unmodified upstream graph independently, without PNG rounding or tile padding."""
    import ncnn

    with ncnn.Net() as net:
        net.opt.use_vulkan_compute = False
        net.opt.use_fp16_packed = net.opt.use_fp16_storage = net.opt.use_fp16_arithmetic = False
        net.opt.num_threads = 4
        if net.load_param(str(param)) or net.load_model(str(weights)):
            raise ValueError(f"NCNN failed to load {param.name}")
        with net.create_extractor() as ex:
            if ex.input("data", ncnn.Mat(x[0].numpy()).clone()):
                raise ValueError("NCNN input failed")
            status, result = ex.extract("output")
            if status:
                raise ValueError("NCNN inference failed")
            return np.array(result, copy=True)[None]


class AnimeResize(nn.Module):
    """Lower v3's half-pixel bicubic resize to operations supported by macOS 13 MLProgram."""

    def __init__(self, scale):
        super().__init__()
        self.scale = scale
        # Each group of four source samples produces 'scale' phases. Derive the
        # cubic coefficients on unit impulses for the middle group, including one
        # neighbour on each side, then form the separable 2D kernels in RGB order.
        impulses = torch.eye(12).view(12, 1, 1, 12)
        phases = F.interpolate(impulses, size=(1, 3 * scale), mode="bicubic", align_corners=False)
        taps = phases[3:9, 0, 0, scale:2 * scale].T
        kernel = torch.einsum("yi,xj->yxij", taps, taps).reshape(scale**2, 1, 6, 6)
        self.register_buffer("kernel", kernel.repeat(3, 1, 1, 1))

    def forward(self, x):
        padded = F.pad(x, (1, 1, 1, 1), mode="replicate")
        phases = F.conv2d(padded, self.kernel, stride=4, groups=3)
        return F.pixel_shuffle(phases, self.scale)


class Clamp(nn.Module):
    def forward(self, x):
        return torch.clamp(x, 0.0, 1.0)


def compact(convolutions):
    cls = runpy.run_path(str(SCRIPTS / "export-srvgg-torchscript.py"))["SRVGGNetCompact"]
    return cls(convolutions, upscale=4).eval()


def load_network(spec, weights, x):
    if spec.architecture == "SPAN":
        from spandrel.architectures.SPAN import SPAN

        # This checkpoint has biases, no no_norm flag, and 20 unfused Conv3XC
        # branches. The upstream forward normalizes RGB as (x - mean) * 255.
        model = SPAN(num_in_ch=3, num_out_ch=3, feature_channels=48, upscale=2,
                     bias=True, norm=True, img_range=255.0)
        state = load_file(weights)
    else:
        checkpoint = torch.load(weights, map_location="cpu", weights_only=True)
        if spec.architecture.startswith("SRVGG"):
            model = compact(16 if spec.anime_video else 32)
            state = checkpoint["params"]
        else:
            cls = runpy.run_path(str(SCRIPTS / "export-x2plus-torchscript.py"))["NCNNCompatibleRealESRGANX2"]
            model = cls()
            state = checkpoint["params_ema"]
            if spec.scale == 2:
                if not torch.equal(model.unshuffle(x), F.pixel_unshuffle(x, 2)):
                    raise ValueError("Incorrect pixel-unshuffle channel order")
                state["unshuffle.weight"] = model.unshuffle.weight
            else:
                # The x4 variants take RGB directly. The rest matches x2plus.
                model.unshuffle = nn.Identity()
                model.conv_first = nn.Conv2d(3, 64, 3, padding=1)
                if spec.architecture == "RRDBNet-6":
                    model.body = model.body[:6]
    model.load_state_dict(state, strict=True)
    return model.eval()


def prepare_model(spec, destination, work, x):
    resize = nn.Identity()
    ncnn_output = None
    metrics = {}
    if spec.anime_video:
        param, weights = ncnn_files(spec, destination, work)
        ncnn_output = ncnn_reference(param, weights, x)
        model = compact(16)
        model.load_state_dict(anime_state(model, param, weights, spec.scale), strict=True)
        raw = model(x)
        if spec.scale < 4:
            # Apply bicubic *before* clamping, exactly as the x2/x3 .param graphs do.
            resize = AnimeResize(spec.scale)
            reference = F.interpolate(raw, scale_factor=spec.scale / 4, mode="bicubic", align_corners=False)
            torch.testing.assert_close(resize(raw), reference, atol=1e-4, rtol=0)
        else:
            reference = raw
        error = float((reference - torch.from_numpy(ncnn_output)).abs().max())
        if not error < 1e-3:
            raise ValueError(f"PyTorch reconstruction vs NCNN error {error}")
        metrics["ncnn_reconstruction_max_error"] = error
        ncnn_output = np.clip(ncnn_output, 0, 1)
    if not spec.anime_video or spec.scale == 4:
        model = load_network(spec, download(work, spec.source, spec.source_sha256), x)
        reference = model(x)
        if spec.architecture == "SPAN":
            # The reference pass above re-fused each branch from the trained
            # weights. Trace those exact 3x3 convolutions, not stale eval buffers.
            for name, layer in list(model.named_modules()):
                if hasattr(layer, "eval_conv"):
                    model.set_submodule(name, layer.eval_conv)
    graph = nn.Sequential(model, resize, Clamp()).eval()
    return graph, reference.clamp(0, 1).numpy(), ncnn_output, metrics


def compile_model(spec, graph, work):
    # All spatial operations are fully convolutional. Use a small trace sample,
    # then validate the compiled fixed-size graph against the full FP32 photo tile.
    traced = torch.jit.trace(graph, torch.zeros(1, 3, 16, 16), check_trace=False)
    package = work / (spec.name + ".mlpackage")
    converted = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS13,
        compute_precision=ct.precision.FLOAT16, compute_units=ct.ComputeUnit.ALL,
        inputs=[ct.TensorType(name="input", shape=(1, 3, spec.tile, spec.tile), dtype=np.float16)],
        outputs=[ct.TensorType(name="output", dtype=np.float16)], skip_model_load=True,
    )
    converted.user_defined_metadata.update(spec.metadata)
    # Avoid baking a date into otherwise identical exports.
    converted.user_defined_metadata.pop("com.github.apple.coremltools.conversion_date", None)
    converted.save(str(package))
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(work)], check=True)
    compiled = package.with_suffix(".mlmodelc")
    validate_contract(spec, compiled)
    return compiled


def validate_contract(spec, path):
    info, = json.loads((path / "metadata.json").read_text())
    if (info["modelType"]["name"] != "MLModelType_mlProgram"
            or info["availability"]["macOS"] != "13.0"
            or info["storagePrecision"] != "Float16"
            or not spec.metadata.items() <= info["userDefinedMetadata"].items()):
        raise ValueError(f"{spec.name}: unexpected compiled model metadata")
    for name, size in (("input", spec.tile), ("output", spec.tile * spec.scale)):
        tensor, = info[name + "Schema"]
        if (tensor["name"] != name or tensor["type"] != "MultiArray"
                or tensor["dataType"] != "Float16" or tensor["hasShapeFlexibility"] != "0"
                or json.loads(tensor["shape"]) != [1, 3, size, size]):
            raise ValueError(f"{spec.name}: incorrect {name} tensor {tensor}")


def compare(reference, result, label):
    if result.shape != reference.shape:
        raise ValueError(f"{label}: shape mismatch {result.shape} vs {reference.shape}")
    delta = result.astype(np.float64) - reference
    mse = np.mean(delta**2)
    psnr = -10 * math.log10(max(mse, np.finfo(float).tiny))
    if not math.isfinite(psnr) or psnr < MIN_PSNR:
        raise ValueError(f"{label} PSNR {psnr:.3f} dB below {MIN_PSNR} dB")
    return psnr, float(np.abs(delta).max())


@torch.no_grad()
def build(spec, destination, work, image):
    x = photo_tensor(image, spec.tile)
    graph, reference, ncnn_output, metrics = prepare_model(spec, destination, work, x)
    compiled = compile_model(spec, graph, work)
    runtime = ct.models.CompiledMLModel(str(compiled), compute_units=ct.ComputeUnit.ALL)
    inputs = {"input": x.numpy().astype(np.float16)}
    runtime.predict(inputs)  # Exclude first use, specialization and loading.
    timings = []
    for _ in range(TIMED_RUNS):
        start = time.perf_counter()
        result = runtime.predict(inputs)["output"]
        timings.append((time.perf_counter() - start) * 1000)
    if not np.isfinite(result).all() or result.min() < 0 or result.max() > 1:
        raise ValueError(f"{spec.name}: non-finite or out-of-range output")
    metrics["psnr_db"], metrics["max_error"] = compare(reference, result, "PyTorch FP32 vs Core ML")
    if ncnn_output is not None:
        metrics["ncnn_psnr_db"], metrics["ncnn_max_error"] = compare(ncnn_output, result, "NCNN vs Core ML")
    ms = statistics.median(timings)
    tiles = math.ceil(6048 / spec.tile) * math.ceil(4032 / spec.tile)
    metrics.update(ms_per_tile=ms, runs=TIMED_RUNS, tiles_24mp=tiles, seconds_24mp=ms * tiles / 1000,
                   chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                   macOS=platform.mac_ver()[0], coremltools=ct.__version__, torch=torch.__version__,
                   photo_sha256=sha256(image), crop="center")
    return compiled, metrics


def artifact(path):
    # Hash relative paths as well as contents so a renamed or extra file invalidates the cache.
    if path.is_symlink() or not path.is_dir():
        raise ValueError(f"Expected a model directory: {path}")
    digest = hashlib.sha256()
    size = 0
    for file in sorted(path.rglob("*")):
        if file.is_symlink():
            raise ValueError(f"Unexpected symlink: {file}")
        if file.is_file():
            digest.update(file.relative_to(path).as_posix().encode() + b"\0")
            digest.update(bytes.fromhex(sha256(file)))
            size += file.stat().st_size
    return {"bytes": size, "sha256": digest.hexdigest()}


def description(spec):
    data = {**vars(spec), "path": spec.name + ".mlmodelc"}
    if spec.anime_video:
        data.update(ncnn_archive=NCNN_ZIP, ncnn_archive_sha256=ZIP_SHA,
                    ncnn_param_sha256=PARAM_SHA[spec.scale], ncnn_bin_sha256=BIN_SHA)
    return data


def valid(spec, destination, record, photo_hash):
    try:
        if not description(spec).items() <= record.items():
            return False
        checks = record["validation"]
        if checks["psnr_db"] < MIN_PSNR or checks["photo_sha256"] != photo_hash:
            return False
        if spec.anime_video and (checks["ncnn_psnr_db"] < MIN_PSNR
                                 or checks["ncnn_reconstruction_max_error"] >= 1e-3):
            return False
        path = destination / record["path"]
        validate_contract(spec, path)
        return artifact(path).items() <= record.items()
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return False


def install(compiled, destination, manifest):
    # Stage and verify before replacing a working model. Keep the old directory
    # until the manifest replacement succeeds. Unrelated files are untouched.
    staged = compiled.parent / "manifest.json"
    staged.write_text(json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True,
                                allow_nan=False) + "\n")
    target = destination / compiled.name
    backup = compiled.parent / ("previous-" + compiled.name)
    if target.exists():
        if not target.is_dir() or target.is_symlink():
            raise ValueError(f"Refusing to replace {target}")
        target.rename(backup)
    try:
        compiled.rename(target)
        staged.replace(destination / "manifest.json")
    except BaseException:
        if target.exists():
            target.rename(compiled)
        if backup.exists():
            backup.rename(target)
        raise


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", nargs="?", type=Path, default=MODELS / "coreml")
    parser.add_argument("models", nargs="*", metavar="MODEL", help="Model names (default: all nine)")
    parser.add_argument("--model", action="append", choices=BY_NAME, default=[],
                        help="Select a model without specifying a destination. Repeatable.")
    parser.add_argument("--image", type=Path, help="Local test photo (center crop), default: torchvision Pisa")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--force", action="store_true", help="Rebuild even if the manifest matches")
    group.add_argument("--verify", action="store_true", help="Only check metadata, validation records and hashes")
    args = parser.parse_args()
    names = list(dict.fromkeys(args.models + args.model))
    for name in names:
        if name not in BY_NAME:
            parser.error(f"Unknown model {name!r}. Choices: {', '.join(BY_NAME)}")
    args.models = [BY_NAME[name] for name in names] or CATALOG
    args.destination = args.destination.expanduser().resolve()
    return args


def main():
    args = parse_args()
    torch.set_num_threads(4)
    destination = args.destination
    photo_hash = sha256(args.image) if args.image else PHOTO_SHA
    manifest_path = destination / "manifest.json"
    manifest = {"schemaVersion": 1, "models": {}}
    if manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text())
        if manifest.get("schemaVersion") != 1 or not isinstance(manifest.get("models"), dict):
            raise ValueError(f"Incompatible manifest: {manifest_path}")
    if not args.verify:
        destination.mkdir(parents=True, exist_ok=True)

    records = manifest["models"]
    pending = []
    for spec in args.models:
        record = records.get(spec.name, {})
        if not args.force and valid(spec, destination, record, photo_hash):
            print(f"Verified {spec.name} ({record['bytes']:,} bytes), skipping")
        else:
            pending.append(spec)
    if not pending:
        return
    if args.verify:
        raise SystemExit("Missing or invalid Core ML models: " + ", ".join(m.name for m in pending))

    subprocess.run(["xcrun", "--find", "coremlcompiler"], check=True)
    with tempfile.TemporaryDirectory(prefix=".jgv-coreml-", dir=destination.parent) as tmp:
        work = Path(tmp)
        image = args.image or download(work, PHOTO, PHOTO_SHA)
        for spec in pending:
            print(f"Building {spec.name} ({spec.tile} × {spec.tile}, {spec.scale}×)")
            compiled, metrics = build(spec, destination, work, image)
            record = {**description(spec), **artifact(compiled), "validation": metrics}
            records[spec.name] = record
            install(compiled, destination, manifest)
            if not valid(spec, destination, record, photo_hash):
                raise ValueError(f"Installed artifact verification failed: {spec.name}")
            print(f"{spec.name}: {metrics['psnr_db']:.2f} dB, max {metrics['max_error']:.6f}, "
                  f"{metrics['chip']} {metrics['ms_per_tile']:.2f} ms/tile, "
                  f"6048 × 4032 (no overlap) {metrics['seconds_24mp']:.2f} s, "
                  f"{record['bytes'] / 1e6:.3f} MB")


if __name__ == "__main__":
    main()
