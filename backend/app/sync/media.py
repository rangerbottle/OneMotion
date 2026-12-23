"""Resume by verified byte offset. Only an audio-free, validated proxy is published."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import threading

from fastapi import HTTPException
import imageio_ffmpeg

from app.core.storage import analysis_lock
from app.workouts import library
from app.workouts.review import read_json
from . import records, account

LIMIT = 2 * 1024**3
BLOCK = 4 * 1024**2
SLOT = threading.BoundedSemaphore()


def progress(root, key):
    folder = records.ready(root, key)
    day = read_json(folder/"day.json")
    path = account.directory(root)/f"{key}.part"
    return {"offset": path.stat().st_size if path.exists() else 0,
            "state": "available" if day.get("movie") else day.get("syncMedia", "none")}


def append(root, key, token, offset, size, digest, payload, tasks):
    if not (16 <= size <= LIMIT and 0 < len(payload) <= BLOCK and 0 <= offset < offset+len(payload) <= size):
        raise HTTPException(413, "Video limit")
    folder = records.ready(root, key)
    part = account.directory(root)/f"{key}.part"
    device = account.verify(account.read(root), token)
    with analysis_lock(root.parent, str(key)):
        day = read_json(folder/"day.json")
        if day.get("movie"):
            return {"offset": size, "state":"available"}
        if day.get("syncMedia") == "processing":
            raise HTTPException(409, "Already processing")
        if offset == 0 and (payload[4:8] != b"ftyp" or len(payload)<16):
            raise HTTPException(415, "Use an MP4 or MOV")
        upload = dict(digest=digest, size=size, device=device)
        if offset == 0 and (not part.exists() or day.get("transfer") != upload):
            if shutil.disk_usage(part.parent).free < size*2:
                raise HTTPException(507, "Not enough space")
            day.update(transfer=upload, syncMedia="uploading")
            library.save(folder/"day.json", day)
            part.write_bytes(b"")
        if day.get("transfer") != upload or not part.exists() or part.stat().st_size != offset:
            raise HTTPException(409, "Offset changed")
        with part.open("ab") as file:
            file.write(payload)
        end = offset+len(payload)
        if end == size:
            day["syncMedia"] = "processing"
            library.save(folder/"day.json", day)
            tasks.add_task(finish, root, key, upload)
        return {"offset": end, "state": day["syncMedia"]}


def encode(part, result, seconds):
    import cv2
    video = cv2.VideoCapture(str(part))
    try:
        fps = video.get(cv2.CAP_PROP_FPS)
        frames = video.get(cv2.CAP_PROP_FRAME_COUNT)
        area = video.get(cv2.CAP_PROP_FRAME_WIDTH)*video.get(cv2.CAP_PROP_FRAME_HEIGHT)
        if not (0 < fps <= 120.1 and 0 < frames <= 230400 and 0 < area <= 4096*2160
                and abs(frames/fps-seconds) < 1.0):
            raise ValueError("Unexpected dimensions or duration")
    finally:
        video.release()
    subprocess.run([imageio_ffmpeg.get_ffmpeg_exe(), "-nostdin", "-v", "error",
                    "-protocol_whitelist","file", "-f","mov", "-i",part,
                    "-map","0:v:0", "-an", "-map_metadata","-1", "-map_chapters","-1",
                    "-t",str(min(7200, seconds+0.25)), "-frames:v","230400",
                    "-vf","scale=1280:1280:force_original_aspect_ratio=decrease:force_divisible_by=2,fps=30",
                    "-c:v","libx264","-preset","veryfast","-threads","4","-crf","21","-pix_fmt","yuv420p",
                    "-movflags","+faststart", "-y",result], timeout=2700, check=True, stderr=subprocess.DEVNULL)


def finish(root, key, upload):
    folder = records.ready(root, key)
    part = account.directory(root)/f"{key}.part"
    result = part.with_suffix(".mp4")
    ok = False
    try:
        with SLOT:
            with part.open("rb") as file:
                if hashlib.file_digest(file, "sha256").hexdigest() != upload["digest"]:
                    raise ValueError("Digest mismatch")
            encode(part, result, read_json(folder/"day.json")["seconds"])
            ok = True
    except (ValueError, OSError, subprocess.SubprocessError):
        pass
    finally:
        with analysis_lock(root.parent, str(key)):
            day = read_json(folder/"day.json")
            if day.get("transfer") == upload:
                data = account.read(root)
                if ok and any(d["id"] == upload["device"] for d in data.get("devices", [])):
                    result.replace(folder/"synced.mp4")
                    day.update(movie="synced.mp4", syncMedia="available")
                else:
                    day["syncMedia"] = "failed"
                day.pop("transfer", None)
                library.save(folder/"day.json", day)
                part.unlink(missing_ok=True)
            result.unlink(missing_ok=True)


def clean(root: Path, startup=False):
    # Do not resurrect a transfer after revocation or a crash while transcoding.
    devices = {d["id"] for d in account.read(root).get("devices", [])}
    for status in root.glob("*/day.json"):
        if status.parent.is_symlink() or status.is_symlink():
            continue
        try:
            from uuid import UUID
            key = str(UUID(status.parent.name))
            with analysis_lock(root.parent, key):
                day = read_json(status)
                job = day.get("transfer")
                if not job:
                    continue
                part = account.directory(root) / f"{key}.part"
                # A crash can happen after the final write but before the state flips.
                # Allow the phone to resend that movie without re-creating the workout.
                interrupted = startup and (day["syncMedia"] == "processing" or not part.exists()
                                           or part.stat().st_size >= job["size"])
                if job["device"] not in devices or interrupted:
                    day.pop("transfer")
                    day["syncMedia"] = "none"
                    library.save(status, day)
                    for ext in (".part", ".mp4"):
                        (account.directory(root)/(key+ext)).unlink(missing_ok=True)
        except (ValueError, OSError, KeyError):
            continue

