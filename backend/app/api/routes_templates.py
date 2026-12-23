"""Curry comparison-template registry and canonical media."""

from pathlib import Path
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import FileResponse

from app.benchmarks.templates import (
    ACTIVE_TEMPLATE_ID,
    list_templates,
    load_template,
    template_video_path,
    template_source_video_path,
)
from app.core.artifacts import verify_analysis_artifacts
from app.core.config import Settings, get_settings
from app.schemas.template import TemplateShotTiming, TemplateSummary

router = APIRouter()
Cfg = Annotated[Settings, Depends(get_settings)]


def _require_active(template_id: str) -> None:
    if template_id != ACTIVE_TEMPLATE_ID:
        raise HTTPException(
            410,
            f"template '{template_id}' is retired; use {ACTIVE_TEMPLATE_ID}",
        )


@router.get("/templates", response_model=list[TemplateSummary])
def templates(cfg: Cfg) -> list[TemplateSummary]:
    return list_templates(cfg)


@router.get("/templates/{template_id}", response_model=TemplateSummary)
def template(template_id: str, cfg: Cfg) -> TemplateSummary:
    _require_active(template_id)
    for item in list_templates(cfg):
        if item.template_id == template_id:
            return item
    raise HTTPException(404, f"no template '{template_id}'")


@router.get("/templates/{template_id}/video")
def template_video(template_id: str, cfg: Cfg) -> FileResponse:
    _require_active(template_id)
    try:
        profile = load_template(cfg, template_id)
    except (FileNotFoundError, ValueError):
        raise HTTPException(404, f"no template '{template_id}'")
    path = template_video_path(cfg, profile)
    if path is None:
        raise HTTPException(404, f"template '{template_id}' has no replay video")
    return FileResponse(path, media_type="video/mp4", filename=path.name)


@router.get("/templates/{template_id}/timing", response_model=TemplateShotTiming)
def template_timing(template_id: str, cfg: Cfg) -> TemplateShotTiming:
    _require_active(template_id)
    if verify_analysis_artifacts(cfg):
        raise HTTPException(503, "verified reference artifacts are unavailable")
    try:
        profile = load_template(cfg, template_id)
    except (FileNotFoundError, ValueError):
        raise HTTPException(503, "verified reference annotations are unavailable")
    source = next((item for item in profile.provenance.get("clips", [])
                   if Path(item.get("path", "")).name == profile.canonical_video_filename), None)
    if not source or not profile.canonical_phases or profile.canonical_sequence is None:
        raise HTTPException(404, "reference shot annotations are unavailable")
    start, end = source.get("start_ms"), source.get("end_ms")
    if (not isinstance(start, int) or not isinstance(end, int) or start < 0 or end <= start
            or start != profile.clip_start_ms or end != profile.clip_end_ms):
        raise HTTPException(404, "reference source window is not verified")
    phases = profile.canonical_phases
    frames = profile.canonical_sequence.frames
    expected = ["dip", "load", "lift", "release", "follow_through"]
    if ([p.phase for p in phases] != expected or not frames
            or any(p.start_ms < 0 or p.end_ms < p.start_ms or p.end_ms > end - start
                   or not 0 <= p.start_frame <= p.end_frame < len(frames)
                   or p.anchor_ms is not None and not p.start_ms <= p.anchor_ms <= p.end_ms
                   for p in phases)
            or any(a.end_ms > b.start_ms for a, b in zip(phases, phases[1:]))):
        raise HTTPException(404, "reference shot annotations are inconsistent")
    if any(p.start_ms != frames[p.start_frame].t_ms or p.end_ms != frames[p.end_frame].t_ms
           or p.anchor_frame is not None and (not 0 <= p.anchor_frame < len(frames)
               or p.anchor_ms != frames[p.anchor_frame].t_ms) for p in phases):
        raise HTTPException(404, "reference phase timestamps do not match source frames")
    return TemplateShotTiming(phases=phases, source_start_ms=start, source_end_ms=end,
                              timing_reliable=profile.timing_reliable)


@router.get("/templates/{template_id}/source-video")
def template_source_video(template_id: str, cfg: Cfg) -> FileResponse:
    _require_active(template_id)
    try:
        path = template_source_video_path(cfg, load_template(cfg, template_id))
    except (FileNotFoundError, ValueError):
        path = None
    if path is None:
        raise HTTPException(404, "verified full source video is unavailable")
    return FileResponse(path, media_type="video/mp4", filename=path.name)
