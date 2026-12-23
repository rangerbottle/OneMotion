"""The existing loopback workout owner manages the private sync account here."""
import asyncio
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, ConfigDict, Field

from app.api.routes_workouts import Root
from app.sync import account, media, records

router = APIRouter(prefix="/account")


class Setup(BaseModel):
    model_config = ConfigDict(str_strip_whitespace=True, extra="forbid")
    name: str = Field(min_length=1, max_length=42)
    language: Literal["zh","en"]


@router.get("")
def status(root: Root, request: Request):
    state = account.read(root)
    if not state.get("enabled"):
        return {"enabled": False}
    endpoint = request.app.state.sync.endpoint
    return {"enabled":True, **account.profile(state), "url":(endpoint or {}).get("url"),
            "devices":[dict(id=d["id"], paired=d["paired"]) for d in state["devices"]],
            "sessions":records.index(root)}


@router.post("/pair")
async def pair(root: Root, request: Request, setup: Setup):
    try:
        endpoint = await request.app.state.sync.start()
        return await asyncio.to_thread(account.invite, root, setup.name, setup.language, endpoint)
    except OSError as error:
        raise HTTPException(503, "Check Wi-Fi or sync port") from error


@router.delete("/pair")
def cancel(root: Root):
    account.cancel(root)
    return {"ok": True}


@router.patch("/language")
def language(root: Root, change: account.Language):
    return account.language(root, change)


@router.delete("/devices/{device}")
def unlink(root: Root, device: UUID):
    account.revoke(root, device)
    media.clean(root)
    return {"ok":True}


@router.delete("")
async def stop(root: Root, request: Request):
    account.revoke(root)
    await request.app.state.sync.close()
    await asyncio.to_thread(media.clean, root)
    return {"ok":True}

