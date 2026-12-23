"""Small, explicit wire format. Media paths, model artifacts and Photos IDs never cross it."""
from datetime import date as CalendarDate, datetime, timezone
from pathlib import Path
from typing import Literal
from uuid import UUID, uuid5

from fastapi import HTTPException
from pydantic import BaseModel, ConfigDict, Field, model_validator

from app.core.storage import analysis_lock
from app.workouts import library, court
from app.workouts.review import read_json


class Model(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False, strict=True)


class Spot(Model):
    x: float = Field(gt=0, lt=1)
    y: float = Field(gt=0, lt=1)


class Shot(Model):
    id: UUID
    seconds: float = Field(ge=0, le=7200)
    outcome: Literal["made", "missed", "review"]
    manual: bool
    points: int | None = Field(default=None, ge=2, le=3)
    mark: int | None = None
    spot: Spot | None = None
    ms: int | None = Field(default=None, ge=130, le=600)
    assessed: list[str] = Field(default_factory=list, max_length=12)
    flagged: list[str] = Field(default_factory=list, max_length=12)

    @model_validator(mode="after")
    def valid(self):
        if self.mark not in (0, 2, 3, None):
            raise ValueError("Unknown range")
        if self.spot and self.mark is not None:
            raise ValueError("A spot and a range are mutually exclusive")
        checks = {"Shoulder line", "Trunk balance", "Hip rise & lift", "Hip opening & lift",
                  "Ball pocket", "Wrist separation", "Shooting hand", "Guide hand", "Release line"}
        if not set(self.flagged + self.assessed) <= checks:
            raise ValueError("Unknown measurement")
        return self


class Record(Model):
    id: UUID
    date: CalendarDate
    started: float = Field(ge=0, le=4102444800)
    drill: str = Field(pattern=r"^[A-Za-z0-9_-]{1,80}$")
    duration: float = Field(gt=0, le=7200)
    shots: list[Shot] = Field(min_length=1, max_length=1500)
    revision: int = Field(ge=0)

    @model_validator(mode="after")
    def order(self):
        times = [s.seconds for s in self.shots]
        if (times != sorted(times) or times[-1] > self.duration
                or len(set(s.id for s in self.shots)) != len(times)):
            raise ValueError("Invalid timeline")
        return self


def shot_id(day, index):
    return day["shots"][index].get("syncID") or str(uuid5(UUID(day["key"]), str(index)))


def transfer(day):
    def shot(s, index):
        pin = s.get("spotOverride")
        return dict(id=shot_id(day, index), seconds=s["t"], outcome=["review", "missed", "made"][s["o"]+1],
                    manual=s.get("manual", "original" in s and s["original"] != s["o"]),
                    points=s.get("points") or None, mark=None if pin else s.get("rangeOverride"), spot=pin,
                    ms=s.get("ms"), assessed=s.get("assessed", []), flagged=s.get("flagged", []))
    start = datetime.fromisoformat(day["date"]+"T12:00:00").replace(tzinfo=timezone.utc).timestamp()
    return dict(id=day["key"], date=day["date"], started=day.get("started", start),
                drill=day.get("drill", "shoot"), duration=day["seconds"], revision=day.get("syncRevision", 1),
                shots=[shot(s,i) for i,s in enumerate(day["shots"])])


def ready(root, key):
    folder = root / str(key)
    status = folder / "status.json"
    if folder.is_symlink() or not status.is_file() or read_json(status)["phase"] != "ready":
        raise HTTPException(404, "Workout unavailable")
    return folder


def save_day(folder, day):
    day["syncRevision"] = day.get("syncRevision", 1) + 1
    library.save(folder/"day.json", day)


def index(root: Path):
    items = []
    for file in root.glob("*/day.json"):
        try:
            folder = ready(root, UUID(file.parent.name))
            day = read_json(folder/"day.json")
            if day["shots"]:
                items.append(dict(id=folder.name, revision=day.get("syncRevision", 1),
                                  movie=bool(day.get("movie")), date=day["date"],
                                  media=day.get("syncMedia", "available" if day.get("movie") else "none")))
        except (OSError, KeyError, ValueError, HTTPException):
            continue
    return sorted(items, key=lambda item: (item["date"], item["id"]))


def store(root: Path, record: Record):
    """Compare-and-swap the timeline. Preserve observations by shot identity, never by array offset."""
    key = str(record.id)
    with analysis_lock(root.parent, key):
        folder = root/key
        existing = folder.exists()
        if existing:
            ready(root, key)
            day = read_json(folder/"day.json")
            current = transfer(day)
            proposed = record.model_dump(mode="json")
            if {**proposed, "revision":current["revision"]} == current:
                return current  # Lost response: replay is a no-op.
            if (record.revision != current["revision"] or
                    any(current[k] != proposed[k] for k in ("started", "date", "duration", "drill"))):
                raise HTTPException(409, "Revision changed")
        else:
            if record.revision != 0:
                raise HTTPException(409, "Unknown base version")
            day = dict(key=key, date=record.date.isoformat(), started=record.started, drill=record.drill,
                       seconds=record.duration, shots=[], movie=None, selected=1, syncRevision=1)
        old = {shot_id(day, i):s for i,s in enumerate(day["shots"])}
        new = []
        ranges_changed = list(old) != [str(item.id) for item in record.shots]
        for item in record.shots:
            sid = str(item.id)
            s = old.get(sid)
            call = {"review":-1, "missed":0, "made":1}[item.outcome]
            if s is None:
                if existing and not item.manual:
                    raise HTTPException(422, "Additional shots must be manual")
                s = dict(syncID=sid, t=item.seconds, r=None, rim=None, o=call)
            elif s["t"] != item.seconds:
                raise HTTPException(409, "Time changed")
            if s["o"] != call:
                s.setdefault("original", s["o"])
            spot = item.spot.model_dump() if item.spot else None
            mark = court.spot_points(**spot) if spot else item.mark
            ranges_changed |= (s.get("rangeOverride"), s.get("spotOverride"), s.get("points") or None) != (
                mark, spot, item.points)
            court._set_mark(s, {"points": mark, "spot": spot})
            s.update(syncID=sid, o=call, manual=item.manual, points=item.points, ms=item.ms,
                     assessed=item.assessed, flagged=item.flagged)
            new.append(s)
        if ranges_changed:
            day.pop("rangeUndo", None)
            day["rangeRevision"] = day.get("rangeRevision", 0)+1
        day.update(shots=new, selected=min(day.get("selected",1), len(new)))
        if existing:
            save_day(folder, day)
        else:
            # Publish the whole folder at once, including on first upload.
            from tempfile import TemporaryDirectory
            root.mkdir(parents=True, exist_ok=True)
            with TemporaryDirectory(dir=root) as temp:
                staging, status = library.begin(Path(temp), day["date"], "ios", record.id)
                library.commit(staging, status, day, {})
                staging.rename(folder)
        return transfer(day)

