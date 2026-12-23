"""The entire remote attack surface. The owner-only routes live on the loopback app."""
from collections import deque
import time
from typing import Annotated
from uuid import UUID

from fastapi import BackgroundTasks, Depends, FastAPI, HTTPException, Query, Request
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, Field, ValidationError

from app.workouts.review import read_json
from . import account, media, records


class Invitation(BaseModel):
    code: str = Field(min_length=40, max_length=64)


async def limited(request, limit, model=None):
    data = bytearray()
    async for part in request.stream():
        if len(data)+len(part)>limit:
            raise HTTPException(413)
        data.extend(part)
    if not model:
        return data
    try:
        return model.model_validate_json(data)
    except ValidationError:
        raise HTTPException(422, "Invalid payload") from None


def phone_app(root):
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    attempts = deque()

    @app.middleware("http")
    async def guard(request, next_handler):
        if request.headers.get("origin") or request.url.scheme != "https":
            return JSONResponse({"detail":"Use the paired app over HTTPS"},status_code=403)
        response = await next_handler(request)
        response.headers.update({"Cache-Control":"private, no-store", "X-Content-Type-Options":"nosniff"})
        return response

    @app.post("/sync/v1/pair")
    async def pair(request: Request):
        now = time.monotonic()
        while attempts and attempts[0] <= now - 60:
            attempts.popleft()
        if len(attempts) >= 12:
            raise HTTPException(429, "Try again in a minute")
        attempts.append(now)
        ticket = await limited(request, 512, Invitation)
        return account.claim(root, ticket.code)

    def authenticate(request: Request):
        scheme, _, token = request.headers.get("authorization", "").partition(" ")
        if scheme != "Bearer" or not 40 <= len(token) <= 64:
            raise HTTPException(401, "Pair this device")
        account.verify(account.read(root), token)
        return token

    Auth = Annotated[str, Depends(authenticate)]

    @app.delete("/sync/v1/device")
    def unlink(token: Auth):
        account.revoke(root, token=token)
        media.clean(root)
        return {"ok":True}

    @app.get("/sync/v1/index")
    def index(token: Auth):
        return {"profile":account.profile(account.read(root)), "sessions":records.index(root)}

    @app.patch("/sync/v1/language")
    async def language(request: Request, token: Auth):
        return account.language(root, await limited(request, 256, account.Language), token)

    @app.get("/sync/v1/workouts/{key}")
    def fetch(key: UUID, token: Auth):
        return records.transfer(read_json(records.ready(root,key)/"day.json"))

    @app.put("/sync/v1/workouts/{key}")
    async def write(key: UUID, request: Request, token: Auth):
        from starlette.concurrency import run_in_threadpool
        payload = await limited(request, 2*1024**2, records.Record)
        if payload.id != key:
            raise HTTPException(422, "Mismatched workout")
        account.verify(account.read(root), token)
        return await run_in_threadpool(records.store, root, payload)

    @app.get("/sync/v1/workouts/{key}/media")
    def state(key: UUID, token: Auth):
        return media.progress(root, key)

    @app.put("/sync/v1/workouts/{key}/media")
    async def send(key: UUID, request: Request, token: Auth, tasks: BackgroundTasks, offset: int, size: int,
                   digest: str = Query(pattern="^[a-f0-9]{64}$")):
        from starlette.concurrency import run_in_threadpool
        payload = await limited(request, media.BLOCK)
        return await run_in_threadpool(media.append, root, key, token, offset, size, digest, payload, tasks)

    @app.get("/sync/v1/workouts/{key}/replay")
    def replay(key: UUID, token: Auth):
        folder = records.ready(root, key)
        name = read_json(folder/"day.json").get("movie")
        movie = (folder/(name or "")).resolve()
        if not movie.is_relative_to(folder.resolve()) or movie.suffix != ".mp4" or not movie.is_file():
            raise HTTPException(404, "No replay available")
        return FileResponse(movie, media_type="video/mp4")

    return app


def remote_app():
    """Optional, behind a dedicated administrator-managed HTTPS reverse proxy only."""
    from app.core.config import get_settings
    cfg = get_settings()
    if not cfg.sync_https_origin:
        raise RuntimeError("Set ONEMOTION_SYNC_HTTPS_ORIGIN first")
    return phone_app(cfg.data_dir / "workouts")

