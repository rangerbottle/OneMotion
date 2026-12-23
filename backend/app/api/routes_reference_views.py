"""Read-only, precomputed Curry angles for inline viewing, never scoring."""

from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import FileResponse

from app.analysis.biomechanics import compute_frame_biomechanics
from app.benchmarks.reference_views import (
    LoadedReferenceView,
    ReferenceViewUnavailable,
    list_reference_views,
    load_reference_view,
)
from app.core.config import Settings, get_settings
from app.schemas.reference_view import ReferenceViewReplay, ReferenceViewSummary
from app.schemas.template import ReplayWindow

router = APIRouter()
Cfg = Annotated[Settings, Depends(get_settings)]


def _load(cfg: Settings, reference_id: str) -> LoadedReferenceView:
    try:
        return load_reference_view(cfg, reference_id)
    except KeyError:
        raise HTTPException(404, "no such Curry viewing angle")
    except ReferenceViewUnavailable as exc:
        raise HTTPException(503, str(exc))


@router.get("/reference-views", response_model=list[ReferenceViewSummary])
def reference_views(cfg: Cfg) -> list[ReferenceViewSummary]:
    return list_reference_views(cfg)


@router.get("/reference-views/{reference_id}/replay", response_model=ReferenceViewReplay)
def reference_view_replay(reference_id: str, cfg: Cfg) -> ReferenceViewReplay:
    loaded = _load(cfg, reference_id)
    definition, seq, phases = loaded.definition, loaded.sequence, loaded.phases
    dip, release = phases[0], phases[3]
    return ReferenceViewReplay(
        reference_id=definition.id, display_name=definition.display_name, view=definition.view,
        source_start_ms=definition.source_start_ms, source_end_ms=definition.source_end_ms,
        video_url=f"/api/v1/reference-views/{definition.id}/video", sequence=seq, phases=phases,
        biomechanics=compute_frame_biomechanics(seq, phases, timing_reliable=False),
        window=ReplayWindow(
            start_ms=phases[0].start_ms, end_ms=phases[-1].end_ms,
            duration_ms=max(phases[-1].end_ms - phases[0].start_ms, 1), fps=seq.fps,
            dip_anchor_ms=dip.anchor_ms if dip.anchor_ms is not None else dip.start_ms,
            release_anchor_ms=release.anchor_ms if release.anchor_ms is not None else release.start_ms,
        ),
    )


@router.get("/reference-views/{reference_id}/video")
def reference_view_video(reference_id: str, cfg: Cfg) -> FileResponse:
    loaded = _load(cfg, reference_id)
    return FileResponse(loaded.video_path, media_type="video/mp4", filename=loaded.video_path.name)
