"""Ultralytics YOLO-pose backend — working dev backend, pure CPU.

Outputs COCO-17 keypoints natively, so no schema mapping is needed
(docs/ARCHITECTURE.md §3). Weights auto-download on first use to
`models/yolo11n-pose.pt` (gitignored).

Select the largest eligible person initially, then lock geometric continuity.
Lost or ambiguous subjects produce missing frames instead of switching people.
An optional full-frame subject rectangle excludes other people from selection.
"""

from pathlib import Path
import time

from app.core.video import check_decode_budget, validate_metadata
from app.pose.subject_tracking import SubjectTracker

import cv2
import numpy as np

from app.core.config import REPO_ROOT
from app.schemas.media_source import SubjectROI
from app.schemas.pose import (
    COCO17_KEYPOINTS,
    Keypoint,
    PoseFrame,
    ShotSequence,
    empty_keypoints,
)

DEFAULT_WEIGHTS = REPO_ROOT / "models" / "yolo11n-pose.pt"


class YoloPoseBackend:
    name = "yolo"

    def __init__(self, weights_path: Path = DEFAULT_WEIGHTS, imgsz: int = 640, timeout_s: float = 120) -> None:
        from ultralytics import YOLO

        self._model = YOLO(str(weights_path))  # auto-downloads if missing
        self._imgsz = imgsz
        self._timeout_s = timeout_s

    def estimate_video(self, video_path: Path, *, subject_roi: SubjectROI | None = None) -> ShotSequence:
        cap = cv2.VideoCapture(str(video_path))
        frames: list[PoseFrame] = []
        started = time.monotonic()
        try:
            fps, width, height = validate_metadata(cap)
            idx = 0
            tracker = SubjectTracker()
            while True:
                ok, bgr = cap.read()
                if not ok:
                    break
                timestamp = cap.get(cv2.CAP_PROP_POS_MSEC)
                if not np.isfinite(timestamp) or timestamp < 0:
                    raise ValueError("invalid video timestamp")
                t_ms = int(timestamp)
                if frames and t_ms <= frames[-1].t_ms:
                    raise ValueError("video timestamps must strictly increase")
                check_decode_budget(idx, t_ms, started, self._timeout_s)
                keypoints, _ = self._estimate_bgr(
                    bgr, subject_roi=subject_roi, tracker=tracker, timestamp_ms=t_ms
                )
                check_decode_budget(idx, t_ms, started, self._timeout_s)
                frames.append(PoseFrame(frame_idx=idx, t_ms=t_ms, keypoints=keypoints or empty_keypoints()))
                idx += 1
        finally:
            cap.release()

        if not frames:
            raise ValueError(f"no person detected in any frame: {video_path}")
        return ShotSequence(
            clip_id=video_path.stem, fps=fps, width=width, height=height, frames=frames
        )

    def estimate_frame(self, image_bytes: bytes) -> PoseFrame:
        buf = np.frombuffer(image_bytes, dtype=np.uint8)
        bgr = cv2.imdecode(buf, cv2.IMREAD_COLOR)
        if bgr is None:
            raise ValueError("cannot decode image")
        keypoints, _ = self._estimate_bgr(bgr)
        if not keypoints:
            raise ValueError("no person detected in frame")
        return PoseFrame(frame_idx=0, t_ms=0, keypoints=keypoints)

    def _estimate_bgr(
        self,
        bgr: np.ndarray,
        previous_center: np.ndarray | None = None,
        subject_roi: SubjectROI | None = None,
        *,
        tracker: SubjectTracker | None = None,
        timestamp_ms: int = 0,
    ) -> tuple[list[Keypoint], np.ndarray | None]:
        h, w = bgr.shape[:2]
        results = self._model.predict(
            bgr, imgsz=self._imgsz, verbose=False, device="cpu"
        )
        result = results[0]
        if result.keypoints is None or result.keypoints.xy.shape[0] == 0:
            if tracker is not None:
                tracker.miss(timestamp_ms)
            return [], None

        boxes = result.boxes.xywh.cpu().numpy()
        areas = boxes[:, 2] * boxes[:, 3]
        centers = boxes[:, :2]
        eligible = np.arange(len(boxes))
        if subject_roi is not None:
            # Keep the full source canvas. Only constrain the identity choice;
            # cropping would change the coordinates used by camera alignment.
            left, top = subject_roi.x * w, subject_roi.y * h
            right = (subject_roi.x + subject_roi.width) * w
            bottom = (subject_roi.y + subject_roi.height) * h
            eligible = np.flatnonzero(
                (centers[:, 0] >= left) & (centers[:, 0] <= right)
                & (centers[:, 1] >= top) & (centers[:, 1] <= bottom)
            )
            if not len(eligible):
                if tracker is not None:
                    tracker.miss(timestamp_ms)
                return [], None
        if tracker is not None:
            best = tracker.choose(boxes, w, h, timestamp_ms, eligible)
            if best is None:
                return [], None
        elif previous_center is None:
            best = int(eligible[np.argmax(areas[eligible])])
        else:
            # Legacy stateless frame-helper contract. Video estimation above
            # always supplies a per-clip tracker and never takes this fallback.
            distances = np.linalg.norm(centers - previous_center, axis=1)
            normalized = distances / max(float(np.hypot(w, h)), 1.0)
            close = eligible[normalized[eligible] <= 0.25]
            best = (
                int(close[np.argmin(normalized[close])])
                if len(close)
                else int(eligible[np.argmax(areas[eligible])])
            )
        xy = result.keypoints.xy[best].cpu().numpy()  # (17, 2) pixels
        conf = (
            result.keypoints.conf[best].cpu().numpy()
            if result.keypoints.conf is not None
            else np.zeros(17)  # Missing confidence is not positive evidence.
        )

        keypoints = [
            Keypoint(
                name=name,
                x=float(np.clip(xy[i, 0] / w, 0.0, 1.0)),
                y=float(np.clip(xy[i, 1] / h, 0.0, 1.0)),
                confidence=float(conf[i]),
            )
            for i, name in enumerate(COCO17_KEYPOINTS)
        ]
        return keypoints, centers[best]
