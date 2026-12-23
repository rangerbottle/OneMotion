"""Local Curry viewing angles, deliberately separate from scoring templates."""

from typing import Literal

from pydantic import BaseModel, Field

from app.schemas.analysis import PhaseSegment
from app.schemas.pose import ShotSequence
from app.schemas.template import BiomechanicsFrame, ReplayWindow

ReferenceCameraView = Literal["oblique", "rear", "front"]


class ReferenceViewSummary(BaseModel):
    id: str
    display_name: str
    view: ReferenceCameraView
    source_start_ms: int = Field(ge=0)
    source_end_ms: int = Field(gt=0)
    available: bool
    unavailable_reason: str | None = None
    video_url: str | None = None
    replay_url: str | None = None
    scoring_eligible: Literal[False] = False


class ReferenceViewReplay(BaseModel):
    reference_id: str
    display_name: str
    view: ReferenceCameraView
    source_start_ms: int = Field(ge=0)
    source_end_ms: int = Field(gt=0)
    video_url: str
    sequence: ShotSequence
    phases: list[PhaseSegment]
    biomechanics: list[BiomechanicsFrame]
    window: ReplayWindow
    timing_mode: Literal["unknown"] = "unknown"
    timing_reliable: Literal[False] = False
    scoring_eligible: Literal[False] = False
