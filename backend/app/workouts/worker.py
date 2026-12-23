"""One local CPU/GPU job at a time. Uploaded originals are temporary."""
from pathlib import Path
import logging
import shutil
import subprocess
import threading

import imageio_ffmpeg
from fastapi import HTTPException

from app.core.config import REPO_ROOT
from .library import commit, transition
from .review import day_data, read_json

WORKER = REPO_ROOT / "apps/ios/.build/release/onemotion-workout"
SLOT = threading.BoundedSemaphore(1)
logger = logging.getLogger(__name__)


def clip_bounds(day: dict, index: int) -> tuple[float, float]:
    shots = day["shots"]
    shot = shots[index]
    release = shot.get("r")
    pivot = release if release is not None else shot["t"] - 1.0
    start = max(0, pivot - 1.5, shots[index-1]["t"] + 0.1 if index else 0)
    end = min(day["seconds"], pivot + 1.0, shots[index+1]["t"] if index+1 < len(shots) else day["seconds"])
    return start, end


def release_in_clip(day: dict, index: int) -> int | None:
    """A whole-drill observation is a playback anchor only, never a new score."""
    release = day["shots"][index].get("r")
    if release is not None:
        start, end = clip_bounds(day, index)
        if start <= release < end:
            return round((release-start)*1000)
    return None


def trim(movie: Path, dest: Path, day: dict, index: int) -> Path:
    start, end = clip_bounds(day, index)
    if end - start < 0.5:
        raise HTTPException(422, "Insufficient video around this shot")
    clip = dest / "shot.mp4"
    try:
        subprocess.run([
            imageio_ffmpeg.get_ffmpeg_exe(), "-nostdin", "-v", "error", "-protocol_whitelist", "file",
            "-f", "mov", "-ss", str(start), "-i", movie, "-t", str(end-start), "-map", "0:v:0", "-an",
            "-map_metadata", "-1", "-c:v", "libx264", "-preset", "veryfast", "-crf", "16",
            "-threads", "2", "-pix_fmt", "yuv420p", clip
        ], check=True, timeout=30, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as exc:
        raise HTTPException(422, "Could not extract shot") from exc
    return clip


def process(folder: Path, status: dict, source: Path):
    try:
        transition(folder, status, "scan")
        with (folder/"progress.log").open("wb") as progress:
            subprocess.run([WORKER, source, source.parent], stdin=subprocess.DEVNULL,
                           stdout=progress, stderr=subprocess.DEVNULL, check=True, timeout=7200)
        record = source.parent / "workout.json"
        raw = read_json(record)
        if not raw["attempts"]:
            transition(folder, status, "empty", frames=raw["frames"])
            return
        transition(folder, status, "replay", frames=raw["frames"], count=len(raw["attempts"]))
        proxy = source.parent / "replay.mp4"
        subprocess.run([
            imageio_ffmpeg.get_ffmpeg_exe(), "-nostdin", "-v", "error", "-protocol_whitelist", "file",
            "-f","mov","-i",source,"-map","0:v:0","-map_metadata","-1","-an","-t","7200",
            "-vf","scale=1280:1280:force_original_aspect_ratio=decrease:force_divisible_by=2,fps=30",
            "-c:v","libx264","-preset","veryfast","-threads","4","-crf","21","-pix_fmt","yuv420p",
            "-movflags","+faststart",proxy], check=True, timeout=2700, stderr=subprocess.DEVNULL)
        (folder / "hands").mkdir()
        poses = {}
        day = day_data(dict(date=status["date"], original=source, proxy=proxy, workout=record,
                            spatial=source.parent), folder, poses)
        day["selected"] = next((i for i,s in enumerate(day["shots"],1) if s.get("id")),1)
        commit(folder,status,day,poses)
    except Exception:
        logger.exception("Workout processing failed for %s", folder.name)
        for item in folder.glob("*.mp4"):
            item.unlink(missing_ok=True)
        shutil.rmtree(folder/"hands",ignore_errors=True)
        transition(folder,status,"failed")
    finally:
        shutil.rmtree(source.parent,ignore_errors=True)
        SLOT.release()
