"""CPU COCO-17 adapters for explicit local RTMPose/RTMO models.

RTMO is opt-in through ONEMOTION_POSE_BACKEND=rtmo and a local ONNX model;
YOLO remains the default. RTMPose remains an evaluation-only adapter. No model
is downloaded by this adapter, and optional runtime imports remain lazy.
RTMPose uses a local YOLOX person detector, selects the shared geometric target,
then runs top-down pose on that bbox while retaining original image coordinates.
RTMO association uses its native detector boxes, with the same NMS ordering
as its official keypoint postprocessor. Geometry is not appearance identity.

Raw finite [0,1] model confidences are retained, not rescaled across models.
Missing, invalid, off-canvas or out-of-schema evidence becomes confidence zero.
SimCC responses are not calibrated probabilities, even when in that range.
"""

from pathlib import Path
import time
from typing import Callable, Literal

import cv2
import numpy as np

from app.core.video import MAX_PIXELS, check_decode_budget, validate_metadata
from app.pose.subject_tracking import SubjectTracker
from app.schemas.media_source import SubjectROI
from app.schemas.pose import COCO17_KEYPOINTS, Keypoint, PoseFrame, ShotSequence, empty_keypoints


def _local_model(path: Path | str | None, label: str) -> str:
    if path is None or "://" in str(path):
        raise ValueError(f"{label} requires an explicit local ONNX model file")
    model = Path(path).expanduser().resolve()
    if not model.is_file():
        raise FileNotFoundError(f"{label} model is missing: {model}")
    return str(model)


def _input_size(value: tuple[int, int]) -> tuple[int, int]:
    if len(value) != 2 or any(type(item) is not int or item <= 0 for item in value):
        raise ValueError("model input size must contain two positive integers")
    return tuple(value)


class RtmPoseBackend:
    name = "rtmpose_experimental"

    def __init__(self, pose_model_path: Path, detector_model_path: Path | None = None, *,
                 variant: Literal["rtmpose", "rtmo"] = "rtmpose",
                 pose_input_size: tuple[int, int] | None = None,
                 detector_input_size: tuple[int, int] = (640, 640),
                 detection_threshold: float = .7, timeout_s: float = 120) -> None:
        if variant not in {"rtmpose", "rtmo"}:
            raise ValueError("variant must be rtmpose or rtmo")
        if not np.isfinite(timeout_s) or timeout_s <= 0:
            raise ValueError("timeout must be positive")
        if not np.isfinite(detection_threshold) or not 0 < detection_threshold <= 1:
            raise ValueError("detection threshold must be in (0,1]")
        pose_path = _local_model(pose_model_path, variant)
        detector_path = _local_model(detector_model_path, "YOLOX") if variant == "rtmpose" else None
        pose_size = _input_size(pose_input_size or ((192, 256) if variant == "rtmpose" else (640, 640)))
        detector_size = _input_size(detector_input_size)
        try:
            import onnxruntime as ort
            ort.disable_telemetry_events()
            from rtmlib import RTMO, RTMPose, YOLOX
            if variant == "rtmo":
                from rtmlib.tools.object_detection.post_processings import multiclass_nms
        except ImportError as exc:
            raise RuntimeError("RTM pose backends require optional rtmlib and onnxruntime CPU dependencies") from exc
        options = {"onnx_model": pose_path, "model_input_size": pose_size,
                   "to_openpose": False, "backend": "onnxruntime", "device": "cpu"}
        self._variant = variant
        self.name = "rtmo" if variant == "rtmo" else "rtmpose_experimental"
        self._timeout_s = float(timeout_s)
        self._detector = None
        if variant == "rtmpose":
            self._detector = YOLOX(onnx_model=detector_path, model_input_size=detector_size,
                                   det_mode="human", score_thr=detection_threshold,
                                   backend="onnxruntime", device="cpu")
            self._pose = RTMPose(**options)
        else:
            self._pose = RTMO(**options, score_thr=detection_threshold)
            self._rtmo_nms = multiclass_nms

    @staticmethod
    def _poses(output) -> tuple[np.ndarray, np.ndarray]:
        xy, confidence = output
        xy = np.asarray(xy, dtype=float)
        if xy.size == 0:
            return np.empty((0, 17, 2)), np.empty((0, 17))
        if xy.ndim != 3 or xy.shape[1:] != (17, 2):
            raise ValueError("RTM model must output canonical COCO-17 pixel coordinates")
        if confidence is None:
            confidence = np.zeros(xy.shape[:2])
        confidence = np.asarray(confidence, dtype=float)
        if confidence.shape != xy.shape[:2]:
            raise ValueError("RTM model confidence shape does not match COCO-17 poses")
        return xy, confidence

    @staticmethod
    def _eligible(boxes: np.ndarray, width: int, height: int, roi: SubjectROI | None) -> np.ndarray:
        eligible = np.flatnonzero(np.all(np.isfinite(boxes), axis=1) & np.all(boxes[:, 2:] > 0, axis=1))
        if roi is not None:
            centers = boxes[:, :2]
            eligible = eligible[(centers[eligible, 0] >= roi.x * width)
                                & (centers[eligible, 0] <= (roi.x + roi.width) * width)
                                & (centers[eligible, 1] >= roi.y * height)
                                & (centers[eligible, 1] <= (roi.y + roi.height) * height)]
        return eligible

    @staticmethod
    def _canonical(xy: np.ndarray, confidence: np.ndarray, width: int, height: int) -> list[Keypoint]:
        points = []
        for index, name in enumerate(COCO17_KEYPOINTS):
            coordinate, score = xy[index], float(confidence[index])
            valid = (np.all(np.isfinite(coordinate)) and np.isfinite(score) and 0 <= score <= 1
                     and 0 <= coordinate[0] <= width and 0 <= coordinate[1] <= height)
            points.append(Keypoint(name=name,
                                  x=float(coordinate[0] / width) if valid else 0.,
                                  y=float(coordinate[1] / height) if valid else 0.,
                                  confidence=score if valid else 0.))
        return points

    def _rtmo_detections(self, bgr: np.ndarray, budget_check: Callable[[], None] | None
                         ) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Return native xyxy boxes paired with official COCO-17 outputs.

        RTMO.__call__ drops boxes. Use the documented low-level stages once,
        copying boxes before postprocess divides its input array in place.
        No skeleton envelope may substitute for missing detector evidence.
        """
        empty = (np.empty((0, 4)), np.empty((0, 17, 2)), np.empty((0, 17)))
        image, ratio = self._pose.preprocess(bgr)
        outputs = self._pose.inference(image)
        if budget_check:
            budget_check()
        if not np.isscalar(ratio) or not np.isfinite(ratio) or ratio <= 0:
            return empty
        if not isinstance(outputs, (list, tuple)) or len(outputs) != 2:
            return empty
        detections, raw_poses = (np.asarray(output) for output in outputs)
        if (detections.ndim != 3 or detections.shape[0] != 1 or detections.shape[2] < 5
                or not np.issubdtype(detections.dtype, np.floating)):
            return empty
        count = detections.shape[1]
        if count == 0:
            return empty  # The official zero-detection fallback indexes pose[0].
        if raw_poses.shape != (1, count, 17, 3):
            raise ValueError("RTMO native outputs must align with canonical COCO-17 poses")
        native_boxes = detections[0, :, :4].copy()
        native_boxes /= ratio
        detection_scores = detections[0, :, 4].copy()
        _, keep = self._rtmo_nms(native_boxes, detection_scores[:, None],
                                 nms_thr=self._pose.nms_thr, score_thr=self._pose.score_thr)
        xy, confidence = self._poses(self._pose.postprocess(
            outputs, ratio, self._pose.nms_thr, self._pose.score_thr))
        if keep is None:
            return empty  # Ignore RTMO's synthetic all-zero no-detection pose.
        keep = np.asarray(keep)
        if (keep.ndim != 1 or not np.issubdtype(keep.dtype, np.integer)
                or np.any(keep < 0) or np.any(keep >= count) or len(xy) != len(keep)):
            return empty
        # Guard dependency/API changes that could reorder poses independently
        # of native boxes. The postprocessor must retain exact raw confidences.
        expected_xy = raw_poses[0, keep, :, :2] / ratio
        if (not np.array_equal(xy, expected_xy, equal_nan=True)
                or not np.array_equal(confidence, raw_poses[0, keep, :, 2], equal_nan=True)):
            return empty
        boxes = native_boxes[keep]
        valid_scores = np.isfinite(detection_scores[keep]) & (detection_scores[keep] >= 0) & (detection_scores[keep] <= 1)
        boxes[~valid_scores] = np.nan
        return boxes, xy, confidence

    def _estimate_bgr(self, bgr: np.ndarray, *, subject_roi: SubjectROI | None = None,
                      tracker: SubjectTracker | None = None, timestamp_ms: int = 0,
                      budget_check: Callable[[], None] | None = None) -> list[Keypoint]:
        if bgr.ndim != 3 or bgr.shape[2] != 3 or min(bgr.shape[:2]) <= 0:
            raise ValueError("expected a nonempty full-frame BGR image")
        height, width = bgr.shape[:2]
        if height * width > MAX_PIXELS:
            raise ValueError("image exceeds 4K pixel budget")
        tracker = tracker if tracker is not None else SubjectTracker()
        if self._variant == "rtmpose":
            detected = np.asarray(self._detector(bgr), dtype=float)
            if budget_check:
                budget_check()
            if detected.size == 0:
                tracker.miss(timestamp_ms)
                return []
            if detected.ndim != 2 or detected.shape[1] != 4:
                raise ValueError("YOLOX must output xyxy person boxes")
            boxes = np.concatenate(((detected[:, :2] + detected[:, 2:]) / 2,
                                    detected[:, 2:] - detected[:, :2]), axis=1)
            best = tracker.choose(boxes, width, height, timestamp_ms,
                                  self._eligible(boxes, width, height, subject_roi))
            if best is None:
                return []
            # RTMPose applies its own affine crop and returns full-image pixels.
            # Never pass an externally cropped image or re-normalize to the ROI.
            xy, confidence = self._poses(self._pose(bgr, bboxes=detected[best:best + 1].tolist()))
            if len(xy) != 1:
                raise ValueError("RTMPose must return one pose for the selected box")
            return self._canonical(xy[0], confidence[0], width, height)

        detected, xy, confidence = self._rtmo_detections(bgr, budget_check)
        boxes = np.concatenate(((detected[:, :2] + detected[:, 2:]) / 2,
                                detected[:, 2:] - detected[:, :2]), axis=1)
        best = tracker.choose(boxes, width, height, timestamp_ms,
                              self._eligible(boxes, width, height, subject_roi))
        return [] if best is None else self._canonical(xy[best], confidence[best], width, height)

    def estimate_video(self, video_path: Path, *, subject_roi: SubjectROI | None = None) -> ShotSequence:
        cap = cv2.VideoCapture(str(video_path))
        frames: list[PoseFrame] = []
        started = time.monotonic()
        tracker = SubjectTracker()  # Never retain identity across clips.
        try:
            fps, width, height = validate_metadata(cap)
            while True:
                ok, bgr = cap.read()
                if not ok:
                    break
                if bgr.shape[:2] != (height, width):
                    raise ValueError("decoded video dimensions changed")
                timestamp = cap.get(cv2.CAP_PROP_POS_MSEC)
                if not np.isfinite(timestamp) or timestamp < 0:
                    raise ValueError("invalid video timestamp")
                t_ms = int(timestamp)
                if frames and t_ms <= frames[-1].t_ms:
                    raise ValueError("video timestamps must strictly increase")
                index = len(frames)
                def guard():
                    check_decode_budget(index, t_ms, started, self._timeout_s)
                guard()
                points = self._estimate_bgr(bgr, subject_roi=subject_roi, tracker=tracker,
                                            timestamp_ms=t_ms, budget_check=guard)
                guard()
                frames.append(PoseFrame(frame_idx=index, t_ms=t_ms, keypoints=points or empty_keypoints()))
        finally:
            cap.release()
        if not frames:
            raise ValueError(f"no decoded video frames: {video_path}")
        return ShotSequence(clip_id=video_path.stem, fps=fps, width=width, height=height, frames=frames)

    def estimate_frame(self, image_bytes: bytes) -> PoseFrame:
        bgr = cv2.imdecode(np.frombuffer(image_bytes, dtype=np.uint8), cv2.IMREAD_COLOR)
        if bgr is None:
            raise ValueError("cannot decode image")
        points = self._estimate_bgr(bgr)
        if not points:
            raise ValueError("no person detected in frame")
        return PoseFrame(frame_idx=0, t_ms=0, keypoints=points)
