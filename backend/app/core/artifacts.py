"""Immutable local artifact manifest verification."""

import hashlib
import importlib.util
import json
from pathlib import Path

from app.core.config import Settings


def model_artifact_key(cfg: Settings) -> str:
    """Keep legacy YOLO pins; opt-in RTMO pins its actual local ONNX path."""
    if cfg.pose_backend != "rtmo":
        return "models/yolo11n-pose.pt"
    return cfg.model_path.resolve().relative_to(cfg.artifact_manifest.resolve().parent.parent).as_posix()


def verify_analysis_artifacts(cfg: Settings) -> list[str]:
    """The same pinned inputs gate readiness and actual analysis requests."""
    try:
        model_key = model_artifact_key(cfg)
    except ValueError:
        return ["RTMO model must be inside the local artifact release root"]
    if cfg.pose_backend == "rtmo" and cfg.model_path.suffix.lower() != ".onnx":
        return ["RTMO requires an explicit local ONNX model and matching reference release"]
    failures = verify_manifest(cfg.artifact_manifest, {
        model_key: cfg.model_path,
        "data/benchmarks/curry_v3.json": cfg.benchmark_path,
        "data/raw_videos/curry/curry_v3_reference.mp4": cfg.raw_videos_dir / "curry_v3_reference.mp4",
    })
    if failures or cfg.pose_backend != "rtmo":
        return failures
    # The COCO schema alone does not make two models interchangeable. A new
    # backend must use a reference extracted with those exact pose weights.
    from app.schemas.benchmark import BenchmarkProfile

    try:
        profile = BenchmarkProfile.model_validate_json(cfg.benchmark_path.read_text(encoding="utf-8"))
        manifest = json.loads(cfg.artifact_manifest.read_text(encoding="utf-8"))
        model_hash = next(item["sha256"] for item in manifest["artifacts"] if item["path"] == model_key)
    except (OSError, ValueError, KeyError, StopIteration):
        return ["RTMO reference provenance is unavailable"]
    if profile.backend != "rtmo" or profile.provenance.get("model_sha256") != model_hash:
        return ["RTMO requires a reference built with the same backend and pose-model SHA-256"]
    missing = [name for name in ("rtmlib", "onnxruntime", "tqdm") if importlib.util.find_spec(name) is None]
    if missing:
        return [f"RTMO optional inference dependencies are unavailable: {', '.join(missing)}"]
    return []


def verify_manifest(manifest_path: Path, resolved_paths: dict[str, Path] | None = None) -> list[str]:
    if not manifest_path.is_file():
        return [f"artifact manifest missing: {manifest_path}"]
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"artifact manifest is invalid: {exc}"]
    if not isinstance(manifest, dict) or not isinstance(manifest.get("artifacts"), list) or not manifest["artifacts"]:
        return ["artifact manifest must contain a nonempty artifact list"]
    root = manifest_path.parent.parent
    failures = []
    seen = set()
    for artifact in manifest["artifacts"]:
        if not isinstance(artifact, dict) or not isinstance(artifact.get("path"), str):
            failures.append("invalid artifact entry")
            continue
        name = artifact["path"]
        if name in seen:
            failures.append(f"duplicate artifact: {name}")
            continue
        seen.add(name)
        path = (resolved_paths or {}).get(name, root / name)
        if not path.is_file():
            failures.append(f"artifact missing: {path}")
            continue
        try:
            expected_size = artifact.get("size")
            if expected_size is not None and path.stat().st_size != expected_size:
                failures.append(f"artifact size mismatch: {path}")
                continue
            with path.open("rb") as handle:
                digest = hashlib.file_digest(handle, "sha256").hexdigest()
        except OSError as exc:
            failures.append(f"artifact unreadable: {path}: {exc}")
            continue
        if digest != artifact.get("sha256"):
            failures.append(f"artifact checksum mismatch: {path}")
    if resolved_paths:
        failures.extend(f"required artifact not pinned: {name}" for name in resolved_paths if name not in seen)
    return failures
