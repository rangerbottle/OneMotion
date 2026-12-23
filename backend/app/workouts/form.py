"""Private, display-only motion samples. The Swift worker also runs on iPhone."""
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from fastapi import HTTPException

from app.core.artifacts import verify_analysis_artifacts
from app.core.config import Settings
from . import library, worker
from .review import read_json


def guide(cfg: Settings, shot: dict, left: bool = False) -> dict:
    if not worker.WORKER.is_file() or verify_analysis_artifacts(cfg):
        raise HTTPException(503, "Verified local motion guide unavailable")
    try:
        manifest = read_json(cfg.artifact_manifest)
        if manifest["active_template"] != "curry_v3":
            raise ValueError("Inactive template")
        digest = next(a["sha256"] for a in manifest["artifacts"]
                      if a["path"] == "data/benchmarks/curry_v3.json")
        with TemporaryDirectory(dir=cfg.data_dir) as tmp:
            folder = Path(tmp)
            library.save(folder / "input.json", dict(digest=digest, ms=shot.get("ms"),
                                                       readings=shot.get("readings"), left=left))
            subprocess.run([worker.WORKER, cfg.benchmark_path, folder, "--guide"], check=True,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=10)
            result = read_json(folder / "form.json")
            if not all(0 < len(result[key]) <= 128 and any(s["dt"] == 0 for s in result[key])
                       for key in ("base", "tuned")):
                raise ValueError("Missing release")
            return result
    except (StopIteration, TypeError, KeyError, ValueError, OSError, subprocess.SubprocessError) as exc:
        raise HTTPException(503, "Motion guide unavailable. Check the local processor and reference.") from exc


def calibrate(folder: Path, day: dict) -> list:
    """Refresh derived units in the caller's pending transaction, without a movie or benchmark."""
    if not day.get("scale"):
        return []
    if not worker.WORKER.is_file():
        raise HTTPException(503, "Local calibration processor unavailable")
    try:
        with TemporaryDirectory(dir=folder) as tmp:
            root = Path(tmp)
            data = {field: day.get(field) for field in ("scale", "court", "shots")}
            library.save(root / "input.json", data)
            subprocess.run([worker.WORKER, root / "input.json", root, "--calibrate"], check=True,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=10)
            metrics = read_json(root / "metrics.json")
            if not isinstance(metrics, list):
                raise ValueError("Invalid calibration")
            for shot, value in zip(day["shots"], metrics, strict=True):
                if value is not None and not isinstance(value, dict):
                    raise ValueError("Invalid measurement")
                if shot.get("readings") is not None:
                    shot["readings"]["metric"] = value
            return metrics
    except (TypeError, ValueError, OSError, subprocess.SubprocessError) as exc:
        raise HTTPException(503, "Could not update measurements. Check the local processor.") from exc
