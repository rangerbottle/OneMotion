"""A calibrated range belongs to one fixed-camera workout, never to an account."""
import math
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from fastapi import HTTPException

from . import library, worker
from .review import read_json


def map_workout(folder: Path, day: dict, corners: list[dict] | None, index: int) -> dict:
    if not day.get("movie") or not 0 <= index < len(day["shots"]):
        raise HTTPException(422, "A saved replay and a shot are required")
    movie = folder / day["movie"]
    if not movie.is_file() or not movie.resolve().is_relative_to(folder.resolve()):
        raise HTTPException(404, "Replay missing")
    anchor = day["shots"][index].get("rim")
    if not anchor:
        raise HTTPException(422, "Choose a shot with a visible hoop")
    if not worker.WORKER.is_file():
        raise HTTPException(503, "Install the local workout processor")
    if not worker.SLOT.acquire(blocking=False):
        raise HTTPException(429, "Workout analysis busy")
    try:
        with TemporaryDirectory(dir=folder) as scratch:
            temp = Path(scratch)
            request = dict(corners=corners, rim=dict(x=anchor[0], y=anchor[1]),
                           shots=[{key: shot.get(key) for key in ("t", "r", "rim", "stance")}
                                  for shot in day["shots"]])
            library.save(temp / "input.json", request)
            try:
                subprocess.run([worker.WORKER, movie, temp, "--court"], check=True,
                               stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=900 if corners else 35)
                result = read_json(temp / "court.json")
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                raise HTTPException(422, "Check lane corners and local workout processor") from exc
            if corners is not None and (len(result["values"]) != len(day["shots"]) or
                                        len(result["stances"]) != len(day["shots"]) or
                                        ("details" in result and len(result["details"]) != len(day["shots"])) or
                                        any(v not in (None, 2, 3) for v in result["values"])):
                raise HTTPException(422, "Invalid court results")
            return result
    finally:
        worker.SLOT.release()


def spot_points(x: float, y: float) -> int:
    """Manual front-foot pin on the same 15 × 14 m court as CourtCalibration."""
    if not (0 < x < 1 and 0 < y < 1):
        raise HTTPException(422, "Place the foot inside the half court")
    offset = abs(x - .5) * 15
    gap = max(offset - 6.6, math.hypot(offset, y*14 - 1.575) - 6.75)
    return 3 if gap > 1e-8 else 2


def _mark(shot: dict, number: int) -> dict:
    return dict(shot=number, points=shot.get("rangeOverride"), spot=shot.get("spotOverride"))


def _set_mark(shot: dict, mark: dict) -> None:
    for field, key in (("rangeOverride", "points"), ("spotOverride", "spot")):
        if mark[key] is None:
            shot.pop(field, None)
        else:
            shot[field] = mark[key]


def edit_ranges(day: dict, numbers: list[int], points: int | None, *,
                revision: int | None = None, overwrite: bool = False,
                spot: dict | None = None, undo: bool = False) -> dict:
    """One reversible edit on the locked day. Raw observations stay intact."""
    version = day.get("rangeRevision", 0)
    if revision is not None and revision != version:
        raise HTTPException(409, "Shot locations changed. Reload before editing.")
    if undo:
        changes = day.get("rangeUndo")
        if not changes:
            raise HTTPException(409, "No edit to undo")
        day.pop("rangeUndo")
        skipped = []
    else:
        if not numbers or len(set(numbers)) != len(numbers):
            raise HTTPException(422, "Choose distinct shots")
        if any(i < 1 or i > len(day["shots"]) for i in numbers):
            raise HTTPException(404, "Unknown shot")
        if points not in (None, 0, 2, 3):
            raise HTTPException(422, "Choose 2, 3, unplaced or automatic")
        if spot is not None:
            if len(numbers) != 1 or points is not None:
                raise HTTPException(422, "Place one foot marker at a time")
            points = spot_points(**spot)
        previous, changes, skipped = [], [], []
        for number in numbers:
            shot = day["shots"][number-1]
            if not overwrite and "rangeOverride" in shot:
                skipped.append(number)
                continue
            old = _mark(shot, number)
            new = dict(shot=number, points=points, spot=spot)
            if old != new:
                previous.append(old)
                changes.append(new)
        if previous:
            day["rangeUndo"] = previous
    for mark in changes:
        _set_mark(day["shots"][mark["shot"]-1], mark)
    if changes:
        day["rangeRevision"] = version + 1
    return dict(changes=changes, skipped=skipped, rangeRevision=day.get("rangeRevision", 0),
                undoCount=len(day.get("rangeUndo", [])))
