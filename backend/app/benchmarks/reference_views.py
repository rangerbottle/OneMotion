"""Verified, precomputed viewing angles; never an analysis-template registry.

Offline preparation writes data/reference_views/catalog.json with source/model
digests and per-view video/replay digests. Replay files contain only {sequence,
phases}; phases and poses use the trimmed video's local clock. Runtime requests
read these artifacts and never run pose inference or alter benchmark scores.
"""

from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path

from pydantic import BaseModel, ConfigDict

from app.benchmarks.templates import ACTIVE_TEMPLATE_ID, load_template, template_source_video_path
from app.core.artifacts import verify_analysis_artifacts
from app.core.config import Settings
from app.schemas.analysis import PhaseSegment
from app.schemas.pose import COCO17_KEYPOINTS, ShotSequence
from app.schemas.reference_view import ReferenceCameraView, ReferenceViewSummary


@dataclass(frozen=True)
class ReferenceViewDefinition:
    id: str
    display_name: str
    view: ReferenceCameraView
    source_start_ms: int
    source_end_ms: int


# The reviewed windows apply to these full-source bytes. A different edit or
# recording requires a new source/window review, even if its benchmark is valid.
REFERENCE_SOURCE_SHA256 = "2ae1f1a8a23d65f38e3004e83d7a2b2b45ce0094a930b8ebf6e0b772c9905c1c"

# Coarse, manually reviewed labels describe the actual footage, not exact yaw.
# In particular, neither oblique view is represented as a pure 90-degree view.
REFERENCE_VIEWS = (
    ReferenceViewDefinition("curry_oblique_side", "Oblique-side", "oblique", 0, 3000),
    ReferenceViewDefinition("curry_rear", "Rear", "rear", 11300, 14500),
    ReferenceViewDefinition("curry_front_oblique", "Front-oblique", "front", 24500, 27533),
)


class ReferenceViewUnavailable(ValueError):
    """Prepared local viewing evidence is absent or does not match this release."""


class _SavedReplay(BaseModel):
    model_config = ConfigDict(extra="forbid")
    sequence: ShotSequence
    phases: list[PhaseSegment]


@dataclass(frozen=True)
class LoadedReferenceView:
    definition: ReferenceViewDefinition
    video_path: Path
    sequence: ShotSequence
    phases: list[PhaseSegment]


def reference_view_definition(reference_id: str) -> ReferenceViewDefinition:
    for definition in REFERENCE_VIEWS:
        if definition.id == reference_id:
            return definition
    raise KeyError(reference_id)


def _sha(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def _digest(value) -> bool:
    return isinstance(value, str) and len(value) == 64 and all(char in "0123456789abcdef" for char in value)


def _catalog(cfg: Settings) -> dict:
    if verify_analysis_artifacts(cfg):
        raise ReferenceViewUnavailable("The current reference release is unavailable or has changed.")
    try:
        profile = load_template(cfg, ACTIVE_TEMPLATE_ID)
        source = template_source_video_path(cfg, profile)
        if source is None:
            raise ReferenceViewUnavailable("The verified full Curry source is unavailable.")
        catalog = json.loads((cfg.reference_views_dir / "catalog.json").read_text(encoding="utf-8"))
        if (not isinstance(catalog, dict) or type(catalog.get("schema_version")) is not int
                or catalog["schema_version"] != 1 or not isinstance(catalog.get("entries"), list)):
            raise ReferenceViewUnavailable("The local reference-view catalog is invalid.")
        if (not _digest(catalog.get("source_sha256")) or catalog["source_sha256"] != _sha(source)):
            raise ReferenceViewUnavailable("The reference views do not match the verified full Curry source.")
        if catalog["source_sha256"] != REFERENCE_SOURCE_SHA256:
            raise ReferenceViewUnavailable("This full source has not been reviewed for these Curry viewing angles.")
        model_hash = _sha(cfg.model_path)
        if (catalog.get("backend") != cfg.pose_backend or profile.backend != cfg.pose_backend
                or not _digest(catalog.get("model_sha256")) or catalog["model_sha256"] != model_hash
                or profile.provenance.get("model_sha256") != model_hash):
            raise ReferenceViewUnavailable("The reference views need the same pose backend and model as the current reference release.")
        ids = [entry.get("id") if isinstance(entry, dict) else None for entry in catalog["entries"]]
        if (any(not isinstance(item, str) for item in ids) or len(set(ids)) != len(ids)
                or any(item not in {definition.id for definition in REFERENCE_VIEWS} for item in ids)):
            raise ReferenceViewUnavailable("The local reference-view catalog has invalid or repeated view IDs.")
        return catalog
    except ReferenceViewUnavailable:
        raise
    except (OSError, ValueError, TypeError, KeyError) as exc:
        raise ReferenceViewUnavailable("Local Curry reference views have not been prepared for this release.") from exc


def _verified_file(root: Path, filename, expected, suffix: str) -> Path:
    if (not isinstance(filename, str) or not filename or Path(filename).name != filename
            or "\\" in filename or Path(filename).suffix.lower() != suffix or not _digest(expected)):
        raise ReferenceViewUnavailable("A reference-view artifact path or digest is invalid.")
    path = (root / filename).resolve()
    if path.parent != root.resolve() or not path.is_file() or _sha(path) != expected:
        raise ReferenceViewUnavailable("A prepared reference-view artifact is missing or has changed.")
    return path


def _validate_replay(saved: _SavedReplay, definition: ReferenceViewDefinition) -> None:
    seq, phases = saved.sequence, saved.phases
    duration = definition.source_end_ms - definition.source_start_ms
    frames = seq.frames
    if (not frames or not math.isfinite(seq.fps) or frames[0].t_ms != 0
            or frames[-1].t_ms > duration or any(a.t_ms >= b.t_ms for a, b in zip(frames, frames[1:]))):
        raise ReferenceViewUnavailable("Reference pose timestamps do not use the trimmed video's local clock.")
    if (len(frames) > 1440 or seq.fps > 120 or seq.width * seq.height > 3840 * 2160
            or any(len(frame.keypoints) != 17 or {point.name for point in frame.keypoints} != set(COCO17_KEYPOINTS)
                   for frame in frames)):
        raise ReferenceViewUnavailable("Reference poses do not match the canonical COCO-17 video-frame contract.")
    if [phase.phase for phase in phases] != ["dip", "load", "lift", "release", "follow_through"]:
        raise ReferenceViewUnavailable("Reference shot phases are incomplete or out of order.")
    for phase in phases:
        if (not 0 <= phase.start_frame <= phase.end_frame < len(frames)
                or phase.start_ms != frames[phase.start_frame].t_ms
                or phase.end_ms != frames[phase.end_frame].t_ms
                or (phase.anchor_frame is None) != (phase.anchor_ms is None)
                or phase.anchor_frame is not None and (not phase.start_frame <= phase.anchor_frame <= phase.end_frame
                    or phase.anchor_ms != frames[phase.anchor_frame].t_ms)):
            raise ReferenceViewUnavailable("Reference shot phase times do not match their source frames.")
    if any(a.end_frame > b.start_frame for a, b in zip(phases, phases[1:])):
        raise ReferenceViewUnavailable("Reference shot phases overlap out of order.")


def _load_prepared(cfg: Settings, definition: ReferenceViewDefinition, catalog: dict) -> LoadedReferenceView:
    entry = next((item for item in catalog["entries"] if item["id"] == definition.id), None)
    if entry is None:
        raise ReferenceViewUnavailable("This local Curry viewing angle has not been prepared.")
    if (type(entry.get("source_start_ms")) is not int or type(entry.get("source_end_ms")) is not int
            or entry["source_start_ms"] != definition.source_start_ms or entry["source_end_ms"] != definition.source_end_ms):
        raise ReferenceViewUnavailable("The prepared reference view does not match its reviewed source window.")
    try:
        video = _verified_file(cfg.reference_views_dir, entry.get("video_filename"), entry.get("video_sha256"), ".mp4")
        replay_file = _verified_file(cfg.reference_views_dir, entry.get("replay_filename"), entry.get("replay_sha256"), ".json")
        saved = _SavedReplay.model_validate_json(replay_file.read_text(encoding="utf-8"))
        _validate_replay(saved, definition)
        return LoadedReferenceView(definition, video, saved.sequence, saved.phases)
    except ReferenceViewUnavailable:
        raise
    except (OSError, ValueError, TypeError) as exc:
        raise ReferenceViewUnavailable("The prepared reference-view annotations are invalid.") from exc


def load_reference_view(cfg: Settings, reference_id: str) -> LoadedReferenceView:
    definition = reference_view_definition(reference_id)
    return _load_prepared(cfg, definition, _catalog(cfg))


def list_reference_views(cfg: Settings) -> list[ReferenceViewSummary]:
    catalog, unavailable = None, None
    try:
        catalog = _catalog(cfg)
    except ReferenceViewUnavailable as exc:
        unavailable = str(exc)
    result = []
    for definition in REFERENCE_VIEWS:
        reason = unavailable
        if catalog is not None:
            try:
                _load_prepared(cfg, definition, catalog)
            except ReferenceViewUnavailable as exc:
                reason = str(exc)
        base = f"/api/v1/reference-views/{definition.id}"
        result.append(ReferenceViewSummary(
            id=definition.id, display_name=definition.display_name, view=definition.view,
            source_start_ms=definition.source_start_ms, source_end_ms=definition.source_end_ms,
            available=reason is None, unavailable_reason=reason,
            video_url=f"{base}/video" if reason is None else None,
            replay_url=f"{base}/replay" if reason is None else None,
        ))
    return result
