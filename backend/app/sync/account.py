"""One personal account per Mac library. Only loopback can issue invitations."""
import base64
from contextlib import contextmanager
import hashlib
from io import BytesIO
import json
from pathlib import Path
import secrets
import time
from typing import Literal
from uuid import UUID, uuid4

from fastapi import HTTPException
from pydantic import BaseModel, ConfigDict, Field

from app.core.storage import analysis_lock
from app.workouts import library
from app.workouts.review import read_json

TTL = 180

class Language(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    language: Literal["zh", "en"]
    revision: int = Field(ge=0)


def directory(root: Path):
    folder = root.parent / ".sync"
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    return folder


@contextmanager
def transaction(root: Path, *, create=False):
    with analysis_lock(root.parent, "private-sync-account"):
        file = directory(root) / "account.json"
        if file.exists():
            data = read_json(file)
        elif create:
            data = {"id": str(uuid4()), "devices": [], "revision": 0, "enabled": False}
        else:
            raise HTTPException(401, "Not paired")
        yield data
        library.save(file, data)


def read(root: Path):
    path = root.parent / ".sync" / "account.json"
    return read_json(path) if path.is_file() else {}


def profile(data):
    return {k: data[k] for k in ("id", "name", "language", "revision")}


def language(root, change: Language, owner=None):
    with transaction(root) as data:
        if owner:
            verify(data, owner)
        if data["language"] != change.language:
            if change.revision != data["revision"]:
                raise HTTPException(409, "Preference changed")
            data.update(language=change.language, revision=data["revision"]+1)
        return profile(data)


def digest(secret):
    return hashlib.sha256(secret.encode()).hexdigest()


def invite(root, name, lang, endpoint):
    import qrcode
    from qrcode.image.svg import SvgPathImage

    code = secrets.token_urlsafe(32)
    expires = int(time.time()) + TTL
    with transaction(root, create=True) as data:
        if not data["enabled"]:
            data.setdefault("language", lang)
        data.update(name=name, enabled=True, invitation={"hash": digest(code), "expires": expires})
        # QR contents never go in URLs, query strings or third-party QR services.
        ticket = json.dumps({**endpoint, "code": code, "account": data["id"]}, separators=(",", ":"))
        out = BytesIO()
        qrcode.make(ticket, image_factory=SvgPathImage, box_size=5, border=3).save(out)
        return {"ticket": ticket, "qr": base64.b64encode(out.getvalue()).decode(), "expires": expires}


def claim(root, code):
    with transaction(root) as data:
        invite = data.pop("invitation", None)
        if (not data["enabled"] or not invite or invite["expires"] <= time.time()
                or not secrets.compare_digest(invite["hash"], digest(code))):
            raise HTTPException(401, "Invalid or expired invitation")
        if len(data["devices"]) >= 10:
            raise HTTPException(409, "Remove an old device")
        token = secrets.token_urlsafe(32)
        device = {"id": str(uuid4()), "paired": int(time.time()), "hash": digest(token)}
        data["devices"].append(device)
        return {"token": token, "device": device["id"], "profile": profile(data)}


def verify(data, token):
    if data.get("enabled") and token:
        value = digest(token)
        for device in data["devices"]:
            if secrets.compare_digest(device["hash"], value):
                return device["id"]
    raise HTTPException(401, "Device not linked")


def revoke(root: Path, device: UUID | None = None, token=None):
    with transaction(root) as data:
        target = verify(data, token) if token else str(device) if device else None
        if target is None:
            data.pop("invitation", None)
            data["enabled"] = False
        data["devices"] = [d for d in data["devices"] if target and d["id"] != target]


def cancel(root):
    with transaction(root) as data:
        data.pop("invitation", None)

