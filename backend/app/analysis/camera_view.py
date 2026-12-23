"""Conservative, uncalibrated body-projection hints for reference browsing.

This does not estimate camera yaw. Apparent torso breadth changes with camera
position, body orientation, anatomy and perspective. In particular, broad
front/rear projections cannot be separated from COCO torso points alone.
Use only raw measured points: interpolation must not manufacture view evidence.
"""

import numpy as np

from app.schemas.analysis import CameraViewEstimate, PhaseSegment
from app.schemas.pose import ShotSequence

CONF_MIN = 0.5
MAX_SAMPLES = 120
MIN_VALID = 5
MIN_COVERAGE = 0.65
SIDE_MAX = 0.35
FRONTAL_MIN = 0.75
NAMES = ("left_shoulder", "right_shoulder", "left_hip", "right_hip")
LIMITATION = "This is an uncalibrated 2D body-projection hint; it does not measure camera yaw or establish scoring eligibility."


def _family(ratio: float) -> str:
    if ratio <= SIDE_MAX:
        return "side"
    if ratio >= FRONTAL_MIN:
        return "frontal_or_rear"
    return "oblique"


def estimate_camera_view(seq: ShotSequence, phases: list[PhaseSegment]) -> CameraViewEstimate:
    result = CameraViewEstimate(
        view="unknown", confidence=0.0, coverage=0.0, sampled_frames=0,
        valid_frames=0, reasons=[LIMITATION],
    )
    dip = next((item for item in phases if item.phase == "dip"), None)
    release = next((item for item in phases if item.phase == "release"), None)
    if not seq.frames or dip is None or release is None:
        result.reasons.insert(0, "A complete shot window with dip and release boundaries is unavailable.")
        return result
    start, end = dip.start_frame, release.end_frame
    if not (0 <= start <= end < len(seq.frames)):
        result.reasons.insert(0, "The saved shot boundaries do not match the pose sequence.")
        return result

    result.window_start_ms, result.window_end_ms = seq.frames[start].t_ms, seq.frames[end].t_ms
    indices = np.linspace(start, end, min(end - start + 1, MAX_SAMPLES), dtype=int)
    result.sampled_frames = len(indices)
    ratios, strengths, timestamps = [], [], []
    for index in indices:
        frame = seq.frames[int(index)]
        points = {item.name: item for item in frame.keypoints}
        if any(name not in points or points[name].confidence < CONF_MIN for name in NAMES):
            continue
        xy = [np.array([points[name].x * seq.width, points[name].y * seq.height]) for name in NAMES]
        left_shoulder, right_shoulder, left_hip, right_hip = xy
        torso = float(np.linalg.norm((left_shoulder + right_shoulder - left_hip - right_hip) / 2))
        if not np.isfinite(torso) or torso < max(8.0, min(seq.width, seq.height) * 0.03):
            continue
        breadth = (np.linalg.norm(left_shoulder - right_shoulder) + np.linalg.norm(left_hip - right_hip)) / 2
        ratio = float(breadth / torso)
        if not np.isfinite(ratio) or ratio > 2:
            continue
        ratios.append(ratio)
        strengths.append(min(points[name].confidence for name in NAMES))
        timestamps.append(frame.t_ms)

    result.valid_frames = len(ratios)
    result.coverage = round(len(ratios) / max(len(indices), 1), 3)
    if len(ratios) < MIN_VALID or result.coverage < MIN_COVERAGE:
        result.reasons.insert(0, "Too few raw, confident shoulder and hip measurements are visible across the shot.")
        return result
    if len(set(timestamps)) < MIN_VALID or timestamps[-1] - timestamps[0] < 100:
        result.reasons.insert(0, "The visible torso samples do not span enough distinct video frames.")
        return result

    median = float(np.median(ratios))
    result.projected_body_width_ratio = round(median, 3)
    spread = float(np.quantile(ratios, 0.9) - np.quantile(ratios, 0.1))
    halves = abs(float(np.median(ratios[:len(ratios) // 2])) - float(np.median(ratios[len(ratios) // 2:])))
    family = _family(median)
    agreement = sum(_family(ratio) == family for ratio in ratios) / len(ratios)
    if spread > 0.25 or halves > 0.18 or agreement < 0.8:
        result.reasons.insert(0, "Torso projection changes during the shot; body rotation, camera motion or tracking changes prevent a stable view suggestion.")
        return result
    if min(abs(median - SIDE_MAX), abs(median - FRONTAL_MIN)) < 0.035:
        result.reasons.insert(0, "The observed projection is too close to a view-category boundary for an automatic suggestion.")
        return result

    stability = max(0.0, 1.0 - spread / 0.5)
    # Evidence is heuristic, not ground-truth calibration. Never label it a
    # 100% match; even stable torso projection has the limitations above.
    result.confidence = round(min(0.85, result.coverage * float(np.mean(strengths)) * stability), 3)
    result.view = family
    result.recommended_views = ["front", "rear"] if family == "frontal_or_rear" else [family]
    if family == "frontal_or_rear":
        result.reasons.insert(0, "The torso has a broad projection. Front and rear remain ambiguous; inspect both reference views.")
    elif family == "side":
        result.reasons.insert(0, "The shoulder and hip breadths remain narrow relative to torso height, suggesting a side-like body projection.")
    else:
        result.reasons.insert(0, "The torso has a stable intermediate breadth, suggesting an oblique body projection.")
    return result
