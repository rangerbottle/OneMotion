"""Loopback-only library for complete drills. The short-shot API is unchanged."""
from datetime import date
from pathlib import Path
import re
import shutil
from tempfile import TemporaryDirectory
from typing import Annotated, Literal
from urllib.parse import urlparse
from uuid import UUID

from fastapi import APIRouter, BackgroundTasks, Depends, HTTPException, Request, Response, UploadFile
from fastapi.responses import FileResponse
from pydantic import BaseModel, ConfigDict, Field, ValidationError

from app.api.routes_analysis import create_analysis
from app.core.config import Settings, get_settings
from app.sync import records
from app.core.storage import analysis_lock
from app.workouts import court, form, library, worker
from app.workouts.review import read_json

VIDEO_LIMIT = 2 * 1024**3
LOG_LIMIT = 1024**2
LOCAL = {"127.0.0.1", "localhost", "::1"}


def local(request: Request, response: Response, cfg: Annotated[Settings, Depends(get_settings)]):
    origin = request.headers.get("origin")
    if (not request.client or request.client.host not in LOCAL or request.url.hostname not in LOCAL
            or (origin and (urlparse(origin).hostname not in LOCAL or origin not in
                            {v.strip() for v in cfg.allowed_origins.split(",")}))):
        raise HTTPException(403, "Local workout library only")
    if request.method != "GET" and request.headers.get("x-onemotion") != "workout":
        raise HTTPException(403, "Missing workout header")
    response.headers["Cache-Control"] = "private, no-store"
    return cfg.data_dir / "workouts"


Root = Annotated[Path, Depends(local)]
router = APIRouter(prefix="/workouts")


ready = records.ready


@router.get("")
def history(root: Root):
    return {"sessions":library.index(root), "canProcess":worker.WORKER.is_file(), "maxBytes":VIDEO_LIMIT}


@router.get("/{key}")
def session(key: UUID, root: Root, timeline: bool = False):
    folder = ready(root,key)
    day = read_json(folder/"day.json")
    if timeline:
        # Other sessions on the same date contribute counts and intervals only.
        fields = ("t", "o", "ms", "points", "rangeOverride")
        shots = [{k: shot[k] for k in fields if k in shot} for shot in day["shots"]]
        return {"day": {"key": str(key), "date": day["date"], "seconds": day["seconds"], "shots": shots}}
    day.pop("transfer", None)
    day["undoCount"] = len(day.pop("rangeUndo", []))
    day.setdefault("rangeRevision", 0)
    include_ids = day.get("syncRevision") or (root.parent / ".sync/account.json").is_file()
    for index, shot in enumerate(day["shots"]):
        if include_ids:
            shot["syncID"] = records.shot_id(day, index)
        if day.get("movie") and shot.get("r") is not None:
            shot["clipReleaseMS"] = worker.release_in_clip(day, index)
        if aid := shot.get("analysis"):
            if not (root.parent / "analyses" / f"{aid}.json").is_file():
                shot.pop("analysis")
    return dict(day=day, poses=read_json(folder/"poses.json"))


@router.get("/{key}/media/{name:path}")
def media(key: UUID, name: str, root: Root):
    folder = ready(root,key)
    if not re.fullmatch(r"(?:hands/)?[A-Za-z0-9_-]+\.(?:mp4|jpg|csv)", name):
        raise HTTPException(404)
    file = folder/name
    if not file.is_file() or not file.resolve().is_relative_to(folder.resolve()):
        raise HTTPException(404)
    return FileResponse(file, headers={"Cache-Control":"private, no-store", "X-Content-Type-Options":"nosniff"})


@router.get("/{key}/shots/{number}/form")
def motion_guide(key: UUID, number: int, root: Root, cfg: Annotated[Settings, Depends(get_settings)],
                 left: bool = False):
    day = read_json(ready(root, key) / "day.json")
    if not 1 <= number <= len(day["shots"]):
        raise HTTPException(404, "Unknown shot")
    return form.guide(cfg, day["shots"][number-1], left)


@router.post("/{key}/shots/{number}/analysis")
def compare(key: UUID, number: int, root: Root, cfg: Annotated[Settings, Depends(get_settings)]):
    """Cut one local replay window. Use the existing upload and scoring path unchanged."""
    folder = ready(root, key)
    day = read_json(folder / "day.json")
    if not 1 <= number <= len(day["shots"]):
        raise HTTPException(404, "Unknown shot")
    if not day.get("movie"):
        raise HTTPException(422, "This log has no video")
    movie = folder / day["movie"]
    if not movie.is_file() or not movie.resolve().is_relative_to(folder.resolve()):
        raise HTTPException(404, "Missing replay")
    if not worker.SLOT.acquire(blocking=False):
        raise HTTPException(429, "Workout analysis busy")
    try:
        with TemporaryDirectory(dir=folder) as temp:
            clip = worker.trim(movie, Path(temp), day, number - 1)
            result = create_analysis(UploadFile(clip.open("rb"), filename="shot.mp4"), cfg)
        # Reload under lock so a simultaneous correction is preserved.
        with analysis_lock(root.parent, str(key)):
            day = read_json(folder / "day.json")
            day["shots"][number-1]["analysis"] = result.analysis_id
            library.save(folder / "day.json", day)
        return {"analysis": result.analysis_id}
    finally:
        worker.SLOT.release()


class Correction(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")
    shot: int = Field(ge=1)
    outcome: int = Field(ge=-1, le=1)
    previous: int | None = Field(default=None, ge=-1, le=1)
    syncID: str | None = Field(default=None, max_length=36)


@router.patch("/{key}")
def correct(key: UUID, change: Correction, root: Root):
    folder = ready(root,key)
    with analysis_lock(root.parent, str(key)):
        day = read_json(folder/"day.json")
        if change.shot > len(day["shots"]):
            raise HTTPException(404, "Unknown shot")
        shot = day["shots"][change.shot-1]
        if ((change.syncID and change.syncID != records.shot_id(day, change.shot-1))
                or (change.previous is not None and shot["o"] not in (change.previous, change.outcome))):
            raise HTTPException(409, "Shot changed on another device")
        shot.setdefault("original",shot["o"])
        shot["manual"] = change.outcome != shot["original"]
        shot["o"] = change.outcome
        records.save_day(folder, day)
    return dict(**library.summary(day),syncRevision=day["syncRevision"])


class CourtPoint(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")
    x: float = Field(ge=0, le=1)
    y: float = Field(ge=0, le=1)


class CourtRequest(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")
    shot: int = Field(ge=1, le=1500)
    corners: list[CourtPoint] | None = Field(default=None, min_length=4, max_length=4)


@router.post("/{key}/court")
def map_workout(key: UUID, request: CourtRequest, root: Root):
    folder = ready(root, key)
    original = read_json(folder / "day.json")
    corners = None if request.corners is None else [v.model_dump() for v in request.corners]
    result = court.map_workout(folder, original, corners, request.shot-1)
    if corners is None:
        return {"proposal": result.get("proposal")}
    with analysis_lock(root.parent, str(key)):
        day = read_json(folder / "day.json")
        if (day.get("court") != original.get("court") or
                [records.shot_id(day, i) for i in range(len(day["shots"]))] !=
                [records.shot_id(original, i) for i in range(len(original["shots"]))]):
            raise HTTPException(409, "Court changed. Reload and try again.")
        day["court"] = dict(shot=request.shot, corners=corners)
        details = result.get("details") or [None] * len(day["shots"])
        day["rangeRevision"] = day.get("rangeRevision", 0) + 1
        for shot, points, stance, detail in zip(day["shots"], result["values"], result["stances"], details, strict=True):
            shot["points"] = points
            shot["rangeInfo"] = detail
            if stance:
                shot["stance"] = stance
        metrics = form.calibrate(folder, day)
        records.save_day(folder, day)
    return {"court": day["court"], "values": result["values"], "visible": [bool(s) for s in result["stances"]],
            "syncRevision":day["syncRevision"], "metrics": metrics, "details": details, "rangeRevision": day["rangeRevision"]}


class ScaleRequest(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")
    heightCM: int = Field(ge=90, le=250)
    hoopCM: int = Field(ge=150, le=350)


@router.patch("/{key}/scale")
def set_scale(key: UUID, request: ScaleRequest, root: Root):
    folder = ready(root, key)
    with analysis_lock(root.parent, str(key)):
        day = read_json(folder / "day.json")
        if not any(s.get("readings", {}).get("support") for s in day["shots"]):
            raise HTTPException(422, "Reanalyze the original movie to measure stance")
        day["scale"] = request.model_dump()
        metrics = form.calibrate(folder, day)
        library.save(folder / "day.json", day)
    return {"scale": day["scale"], "metrics": metrics}


class RangeCorrection(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")
    shot: int = Field(ge=1, le=1500)
    points: int | None = Field(ge=0, le=3)


@router.patch("/{key}/range")
def correct_range(key: UUID, change: RangeCorrection, root: Root):
    folder = ready(root, key)
    with analysis_lock(root.parent, str(key)):
        day = read_json(folder / "day.json")
        result = court.edit_ranges(day, [change.shot], change.points, overwrite=True)
        shot = day["shots"][change.shot-1]
        records.save_day(folder, day)
    return {"points": shot.get("rangeOverride", shot.get("points")), **result}


class RangeVersion(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")
    revision: int = Field(ge=0)


class RangeBatch(RangeVersion):
    shots: list[Annotated[int, Field(ge=1, le=1500)]] = Field(min_length=1, max_length=1500)
    points: int | None = Field(ge=0, le=3)
    overwrite: bool = False
    spot: CourtPoint | None = None


@router.patch("/{key}/ranges")
def mark_ranges(key: UUID, change: RangeBatch, root: Root):
    folder = ready(root, key)
    with analysis_lock(root.parent, str(key)):
        day = read_json(folder / "day.json")
        result = court.edit_ranges(day, change.shots, change.points, revision=change.revision,
                                   overwrite=change.overwrite, spot=change.spot.model_dump() if change.spot else None)
        if result["changes"]:
            records.save_day(folder, day)
    return dict(**result, syncRevision=day.get("syncRevision", 1))


@router.post("/{key}/ranges/undo")
def undo_ranges(key: UUID, change: RangeVersion, root: Root):
    folder = ready(root, key)
    with analysis_lock(root.parent, str(key)):
        day = read_json(folder / "day.json")
        result = court.edit_ranges(day, [], None, revision=change.revision, undo=True)
        records.save_day(folder, day)
    return dict(**result, syncRevision=day.get("syncRevision", 1))


class LogShot(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    seconds: float = Field(ge=0, le=7200)
    outcome: Literal["made","missed","review"]
    ms: int | None = Field(default=None,ge=130,le=600)
    points: int | None = Field(default=None, ge=2, le=3)


class PhoneLog(BaseModel):
    model_config = ConfigDict(extra="forbid")
    version: Literal[1]
    date: date
    seconds: float = Field(gt=0,le=7200)
    shots: list[LogShot] = Field(min_length=1,max_length=1500)


@router.post("/log", status_code=201)
async def import_log(request: Request, root: Root):
    data = bytearray()
    async for part in request.stream():
        if len(data)+len(part) > LOG_LIMIT:
            raise HTTPException(413)
        data.extend(part)
    try:
        record = PhoneLog.model_validate_json(data)
    except ValidationError as exc:
        raise HTTPException(422,"Invalid OneMotion log") from exc
    times = [s.seconds for s in record.shots]
    if times != sorted(times) or times[-1] > record.seconds:
        raise HTTPException(422,"Invalid shot order")
    day = dict(date=record.date.isoformat(), seconds=record.seconds, selected=1, movie=None,
               shots=[dict(t=s.seconds,o={"made":1,"missed":0,"review":-1}[s.outcome],
                           ms=s.ms,r=None,rim=None, **({"points": s.points} if s.points else {})) for s in record.shots])
    folder,status = library.begin(root,day["date"],"ios")
    library.commit(folder,status,day,{})
    return status


@router.post("/video", status_code=202)
async def upload(request: Request, training_date: date, background: BackgroundTasks, root: Root):
    if not worker.WORKER.is_file():
        raise HTTPException(503,"Build the macOS workout worker first")
    length = request.headers.get("content-length","")
    if not length.isdigit() or not 16 <= int(length) <= VIDEO_LIMIT:
        raise HTTPException(413,"Choose a video up to 2 GiB")
    if not worker.SLOT.acquire(blocking=False):
        raise HTTPException(429,"Workout already in progress")
    folder = None
    try:
        folder,status = library.begin(root,training_date.isoformat(),"video")
        scratch = folder/"input"
        scratch.mkdir()
        movie = scratch/"source.mov"
        received = 0
        with movie.open("xb") as file:
            async for part in request.stream():
                received += len(part)
                if received > int(length):
                    raise HTTPException(413)
                file.write(part)
        with movie.open("rb") as file:
            header = file.read(16)
        if received != int(length) or header[4:8] != b"ftyp":
            raise HTTPException(415,"Choose a MOV or MP4 movie")
        background.add_task(worker.process,folder,status,movie)
        return status
    except BaseException:
        worker.SLOT.release()
        if folder:
            shutil.rmtree(folder,ignore_errors=True)
        raise
