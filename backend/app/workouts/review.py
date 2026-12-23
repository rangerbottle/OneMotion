"""Canonical workout format for the Web workspace and private offline exports."""
import csv
from datetime import date
import json
import math
from pathlib import Path
import shutil

JOINTS = (
    "root spine neck head crown leftShoulder leftElbow leftWrist "
    "rightShoulder rightElbow rightWrist leftHip leftKnee leftAnkle "
    "rightHip rightKnee rightAnkle"
).split()
BANDS = ["Too fast", "Little fast", "Perfect release", "Little slow", "Too slow"]


def band(ms, target):
    if ms is None:
        return ""
    d = ms - target
    return BANDS[2 if abs(d) <= 50 else (1 if d < 0 else 3) if abs(d) <= 100 else (0 if d < 0 else 4)]


def read_json(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def as_date(value):
    return date.fromisoformat(value).isoformat()


def homecourt(summary):
    """Keep only the aggregate screenshot fields used by the private viewer."""
    if summary is None:
        return None
    counts = ("made", "attempts", "threeMade", "threeAttempts", "seconds")
    if any(type(summary.get(k)) is not int or summary[k] < 0 for k in counts):
        raise ValueError("Invalid HomeCourt counts")
    result = {k: summary[k] for k in counts}
    if (not result["attempts"] or not result["seconds"]
            or result["threeMade"] > result["threeAttempts"]
            or not 0 <= result["made"]-result["threeMade"] <= result["attempts"]-result["threeAttempts"]):
        raise ValueError("Inconsistent HomeCourt counts")
    if "angle" in summary:
        if type(summary["angle"]) not in (int, float) or not 0 <= summary["angle"] <= 90:
            raise ValueError("Invalid angle")
        result["angle"] = summary["angle"]
    return result


def rim_center(shot):
    center = shot.get("basket", {}).get("center", {})
    xy = [center.get(k) for k in ("x", "y")]
    if all(type(v) in (int, float) and 0 <= v <= 1 for v in xy):
        return [round(v, 5) for v in xy]
    return None


def copy_media(src, target):
    src = Path(src)
    if not src.is_file() or src.suffix.lower() != ".mp4":
        raise ValueError("Expected an offline MP4 proxy")
    if src.resolve() != target.resolve():
        shutil.copyfile(src, target)
    return target.name


def timing(path):
    result = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if line.startswith("SHOT "):
            fields = line.split()
            if fields[4] != "unknown":
                result[int(fields[1])] = round(float(fields[4]), 4)
    return result


def origin(attempts, i):
    """Mirror ShotWindow's start, bounded by the preceding approach."""
    shot = attempts[i]
    t = shot["seconds"]
    start = shot["path"][0]["seconds"] if shot.get("path") else t
    previous = attempts[i-1]["seconds"] if i else None
    return max(0, t-min(4.2, max(3.2, t-start+1.45)),
               previous + min(0.45, (t-previous)/2) if i else 0)


def compact(frame, anchor):
    def point(key):
        p = frame["joints"].get(key)
        if not p:
            return None
        return [round(p[axis], 4) for axis in "xyz"]

    return dict(dt=frame["ms"]-anchor, points=[point(k) for k in JOINTS],
                palms=frame.get("palms", {}))


def hand_marks(points, cell):
    """Place crop-relative hand observations inside a letterboxed strip cell."""
    left, top, w, h = cell
    visible = {}
    for side, marks in points.items():
        if side not in ("left", "right"):
            continue
        projected = {
            name: [round((left+x*w)/176, 5), round((top+y*h)/148, 5)]
            for name, (x, y) in marks.items()
            if name in ("wrist", "knuckle", "thumb", "index", "middle", "little")
            and 0 <= x <= 1 and 0 <= y <= 1
        }
        if projected:
            visible[side] = projected
    return visible


def crop_strip(video, frames, start, target):
    """Extract real, timestamp-matched wrist details. Never fill a gap."""
    import cv2
    import numpy as np

    cells = np.zeros((148, 176*len(frames), 3), dtype=np.uint8)
    ok = []
    video.set(cv2.CAP_PROP_POS_MSEC, max(0, start+frames[0]["ms"]/1000-0.12)*1000)
    t = -1
    for i, frame in enumerate(frames):
        box = frame.get("handCrop")
        if not box:
            continue
        wanted = start + frame["ms"]/1000
        while t < wanted-0.018:
            if not video.grab():
                break
            t = video.get(cv2.CAP_PROP_POS_MSEC)/1000
        if abs(t-wanted) > 0.022:
            continue
        valid, image = video.retrieve()
        if not valid:
            continue
        (x, y), (w, h) = box
        height, width = image.shape[:2]
        crop = image[max(0,round(y*height)):round((y+h)*height),
                     max(0,round(x*width)):round((x+w)*width)]
        if not crop.size:
            continue
        scale = min(176/crop.shape[1], 148/crop.shape[0])
        a, b = max(1,round(crop.shape[1]*scale)), max(1,round(crop.shape[0]*scale))
        row, col = (148-b)//2, i*176 + (176-a)//2
        cells[row:row+b, col:col+a] = cv2.resize(crop, (a,b))
        ok.append((i, ((176-a)//2, row, a, b)))
    if ok and not cv2.imwrite(str(target), cells, [cv2.IMWRITE_JPEG_QUALITY, 91]):
        raise OSError(target)
    return ok


def evidence(cfg, out, date_key, count):
    """Include local contact sheets without modifying any detector call."""
    records = []
    for i, entry in enumerate(cfg.get("evidence", [])):
        n = entry.get("shot")
        if n is not None and (type(n) is not int or not 1 <= n <= count):
            raise ValueError("Invalid shot number in frame review")
        text = entry["note"]
        if not isinstance(text, str) or not text.strip():
            raise ValueError("Missing review note")
        source = Path(entry["sheet"])
        if source.suffix.lower() not in (".jpg", ".jpeg"):
            raise ValueError("Expected a JPEG contact sheet")
        dest = out/f"evidence-{date_key}-{i+1}.jpg"
        if source.resolve() != dest.resolve():
            shutil.copyfile(source, dest)
        records.append(dict(shot=n, note=text, file=dest.name))
    return records


def candidate_log(groups, out, date_key, shots):
    """Compare independently detected clusters to shot times without inserting shots."""
    if not groups:
        return None
    target = out/f"candidates-{date_key}.csv"
    with target.open("w", encoding="utf-8-sig", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["group", "first_s", "last_s", "shot", "contact_s", "nearest_gap_s"])
        previous = -1
        for i, times in enumerate(groups, 1):
            if (not times or any(not math.isfinite(t) or t < 0 for t in times)
                    or times != sorted(times) or times[0] <= previous):
                raise ValueError("Expected ordered candidate timestamps")
            previous = times[-1]
            gap, n = min((min(abs(t-shot["t"]) for t in times), k)
                         for k, shot in enumerate(shots, 1))
            matched = [n, shots[n-1]["t"]] if gap <= .6 else ["", ""]
            writer.writerow([i, round(times[0], 4), round(times[-1], 4), *matched, round(gap, 4)])
    return target.name


def day_data(cfg, out, poses):
    import cv2

    key = as_date(cfg["date"])
    record = read_json(cfg["workout"])
    shots = record["attempts"]
    duration = record.get("duration", record.get("seconds"))
    if not shots or not math.isfinite(duration) or duration <= 0:
        raise ValueError("A workout must include shots and duration")
    file = copy_media(cfg["proxy"], out/(key+".mp4"))
    times = (dict(enumerate(record["releases"], 1)) if "releases" in record else timing(cfg["timing"]))
    result = []
    movie = cv2.VideoCapture(str(cfg["original"]))
    if not movie.isOpened():
        raise ValueError("Cannot open source movie")
    try:
        for i, shot in enumerate(shots):
            n = i+1
            contact = shot["seconds"]
            if not 0 <= contact <= duration or (i and shots[i-1]["seconds"] > contact):
                raise ValueError("Invalid shot order")
            call = {"made": 1, "missed": 0, "review": -1}[shot["outcome"]]
            ms = shot.get("coaching", {}).get("liftToReleaseMS")
            ms = ms if ms and 130 <= ms <= 600 else None
            release = times.get(n)
            data = dict(t=round(contact, 4), o=call, ms=ms, r=release, rim=rim_center(shot))
            if shot.get("stance"):
                data["stance"] = shot["stance"]
            # Preserve the final descent on slow replays of long rim rolls.
            if shot.get("path"):
                data["exit"] = round(min(duration, contact+2.2, shot["path"][-1]["seconds"]+.38), 4)
            posefile = Path(cfg["spatial"])/f"{n}.json"
            uid = f"{key}-{n}"
            measurements = posefile.with_name(f"{n}.readings.json")
            if measurements.is_file():
                data["readings"] = read_json(measurements)
            if posefile.is_file():
                model = read_json(posefile)
                frames = model["frames"]
                start = origin(shots, i)
                anchor = model["anchor"]
                if release is None or abs(start + anchor/1000 - release) > .035:
                    raise ValueError(f"Pose time mismatch for {uid}")
                if not frames or len(frames) > 31 or any(a["ms"] >= b["ms"] for a,b in zip(frames,frames[1:])):
                    raise ValueError(f"Invalid samples for {uid}")
                packed = [compact(f, anchor) for f in frames]
                for j, cell in crop_strip(movie, frames, start, out/"hands"/(uid+".jpg")):
                    packed[j]["crop"] = True
                    marks = hand_marks(frames[j].get("handPoints", {}), cell)
                    if marks:
                        packed[j]["hands"] = marks
                poses[uid] = packed
                data["id"] = uid
            if str(n) in cfg.get("clips", {}):
                data["clip"] = copy_media(cfg["clips"][str(n)], out/(uid+"-clip.mp4"))
            result.append(data)
    finally:
        movie.release()
    selected = cfg.get("selected", 1)
    if not isinstance(selected, int) or not 1 <= selected <= len(shots):
        raise ValueError(f"Invalid featured shot for {key}")
    poster = None
    if cfg.get("poster"):
        source = Path(cfg["poster"])
        poster = f"poster-{key}-{selected}.jpg"
        if source.resolve() != (out / poster).resolve():
            shutil.copyfile(source, out / poster)
    return dict(date=key, movie=file, seconds=round(duration,3), shots=result,
                evidence=evidence(cfg, out, key, len(shots)),
                candidates=candidate_log(cfg.get("candidates"), out, key, result),
                hc=homecourt(cfg.get("homecourt")), selected=selected, poster=poster)
