"""Persistent, private workout records with relative media references."""
from datetime import datetime, timezone
import json
from pathlib import Path
import shutil
from uuid import UUID, uuid4, uuid5, NAMESPACE_URL

from app.core.storage import atomic_write
from .review import read_json


def save(file: Path, obj: dict):
    atomic_write(file, json.dumps(obj, allow_nan=False, ensure_ascii=False, separators=(",", ":")))


def begin(root, date, source, record_id=None):
    folder = root / str(record_id or uuid4())
    folder.mkdir(parents=True, exist_ok=False)
    status = dict(id=folder.name, date=date, source=source, phase="upload", events=[],
                  created=datetime.now(timezone.utc).isoformat())
    transition(folder, status, "upload")
    return folder, status


def transition(folder, status, phase, **extra):
    status.update(extra, phase=phase)
    status["events"].append(dict(phase=phase, at=datetime.now(timezone.utc).isoformat()))
    save(folder / "status.json", status)


def summary(day):
    shots = day["shots"]
    return dict(count=len(shots), made=sum(s["o"] == 1 for s in shots),
                pending=sum(s["o"] == -1 for s in shots), seconds=day["seconds"],
                unplaced=sum(not s.get("rangeOverride", s.get("points")) for s in shots),
                spatial=sum(bool(s.get("id")) for s in shots))


def commit(folder, status, day, poses):
    # Every referenced file has been written before the record becomes visible.
    day["key"] = folder.name
    save(folder / "poses.json", poses)
    save(folder / "day.json", day)
    transition(folder, status, "ready", **summary(day))


def recover(root: Path):
    """Single-worker service startup, before the first request can be admitted."""
    for file in root.glob("*/status.json"):
        folder = file.parent
        if folder.is_symlink() or file.is_symlink():
            continue
        try:
            UUID(folder.name)
            state = read_json(file)
            if state["phase"] in {"upload", "scan", "replay"}:
                transition(folder, state, "interrupted")
            # A terminated worker may have committed just before cleanup.
            if state.get("source") == "video":
                shutil.rmtree(folder / "input", ignore_errors=True)
        except (OSError, ValueError, KeyError, TypeError):
            continue


def index(root):
    items = []
    for file in root.glob("*/status.json"):
        if file.is_symlink() or file.parent.is_symlink():
            continue
        try:
            UUID(file.parent.name)
            meta = read_json(file)
            if meta["phase"] == "ready":
                day = read_json(file.parent / "day.json")
                meta.update(summary(day), syncRevision=day.get("syncRevision", 1),
                            syncMedia=day.get("syncMedia"), movie=bool(day.get("movie")))
            elif meta["phase"] == "scan":
                trace = file.parent / "progress.log"
                if trace.exists():
                    for line in reversed(trace.read_text(encoding="utf-8", errors="replace").splitlines()):
                        fields = line.split()
                        if len(fields) == 3 and fields[0] in ("scan","pose","done") and all(s.isdigit() for s in fields[1:]):
                            meta["step"], meta["current"], meta["total"] = fields[0], int(fields[1]), int(fields[2])
                            break
            items.append(meta)
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return sorted(items, key=lambda item:(item["date"], item["created"]))


def import_archive(source: Path, root: Path):
    """Administrator-only migration of a trusted local report. Never evaluate JS."""
    text = (source / "data.js").read_text(encoding="utf-8").strip()
    if not text.startswith("const reviewData=") or not text.endswith(";"):
        raise ValueError("Expected a OneMotion archive")
    payload = json.loads(text.removeprefix("const reviewData=")[:-1])
    for day in payload["days"]:
        date = day["date"]
        record_id = uuid5(NAMESPACE_URL, "onemotion:archive:"+date+":"+str(day["seconds"]))
        if (root / str(record_id) / "day.json").is_file():
            continue
        folder, status = begin(root,date,"archive",record_id)
        try:
            paths = [day.get(k) for k in ["movie","poster","candidates"]]
            paths.extend(e["file"] for e in day.get("evidence", []))
            paths.extend(s.get("clip") for s in day["shots"])
            poses = {s["id"]:payload["poses"][s["id"]] for s in day["shots"] if s.get("id")}
            paths.extend(f"hands/{key}.jpg" for key, frames in poses.items() if any(f.get("crop") for f in frames))
            for rel in filter(None, paths):
                path = source / rel
                if ".." in Path(rel).parts or Path(rel).is_absolute() or not path.resolve().is_relative_to(source.resolve()):
                    raise ValueError("Invalid asset")
                dest = folder / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, dest)
            commit(folder, status, day, poses)
        except Exception:
            shutil.rmtree(folder)
            raise


if __name__ == "__main__":
    import argparse
    from app.core.config import get_settings
    parser = argparse.ArgumentParser()
    parser.add_argument("archive", type=Path)
    import_archive(parser.parse_args().archive, get_settings().data_dir / "workouts")
