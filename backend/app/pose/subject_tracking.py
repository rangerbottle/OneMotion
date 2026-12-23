"""Per-clip geometric continuity, not an appearance/identity recognizer.

A target is selected once. Missing or ambiguous evidence produces a gap rather
than silently promoting a nearby/larger person. Once continuity is lost, the
rest of that clip stays missing; a new upload starts a fresh tracker.
"""

import numpy as np


def _iou(a: np.ndarray, b: np.ndarray) -> float:
    low = np.maximum(a[:2] - a[2:] / 2, b[:2] - b[2:] / 2)
    high = np.minimum(a[:2] + a[2:] / 2, b[:2] + b[2:] / 2)
    intersection = float(np.prod(np.maximum(high - low, 0)))
    union = float(np.prod(a[2:]) + np.prod(b[2:]) - intersection)
    return intersection / union if union > 0 else 0.0


class SubjectTracker:
    """Conservative bbox association in normalized full-canvas coordinates.

    Scale/motion gates are heuristic, not validated identity probabilities.
    Brief gaps (<=300 video ms) require stronger overlap to resume. Ambiguous
    associations or longer gaps terminate the lock instead of reassigning it.
    """

    def __init__(self, max_gap_ms: int = 300) -> None:
        self.max_gap_ms = max_gap_ms
        self._box: np.ndarray | None = None
        self._last_seen_ms = 0
        self._missing = False
        self.lost = False

    def miss(self, t_ms: int) -> None:
        if self._box is not None:
            self._missing = True
            if t_ms - self._last_seen_ms > self.max_gap_ms:
                self.lost = True

    def choose(self, boxes: np.ndarray, width: int, height: int, t_ms: int,
               eligible: np.ndarray | None = None) -> int | None:
        if self.lost:
            return None
        if self._missing and t_ms - self._last_seen_ms > self.max_gap_ms:
            self.lost = True
            return None
        if width <= 0 or height <= 0:
            self.miss(t_ms)
            return None
        boxes = np.asarray(boxes, dtype=float).reshape(-1, 4)
        candidates = np.arange(len(boxes)) if eligible is None else eligible
        candidates = [int(i) for i in candidates
                      if np.all(np.isfinite(boxes[i])) and np.all(boxes[i, 2:] > 0)]
        if not candidates:
            self.miss(t_ms)
            return None
        normalized = boxes / np.array([width, height, width, height])
        if self._box is None:
            best = max(candidates, key=lambda i: float(np.prod(normalized[i, 2:])))
        else:
            previous = self._box
            diagonal = max(float(np.linalg.norm(previous[2:])), 1e-6)
            ranked = []
            for index in candidates:
                box = normalized[index]
                size_ratio = box[2:] / previous[2:]
                motion = float(np.linalg.norm(box[:2] - previous[:2])) / diagonal
                overlap = _iou(previous, box)
                # Reject major scale jumps and translations even if this person
                # would have won the old full-image nearest-center heuristic.
                if np.any(size_ratio < .6) or np.any(size_ratio > 1.67):
                    continue
                if motion > .35 or overlap < (.6 if self._missing else .25):
                    continue
                scale_cost = float(np.mean(np.abs(np.log(size_ratio))))
                ranked.append((motion + .6 * (1 - overlap) + .2 * scale_cost, index))
            ranked.sort()
            if not ranked:
                self.miss(t_ms)
                return None
            if len(ranked) > 1 and ranked[1][0] - ranked[0][0] < .12:
                # Geometry cannot tell which crossing person is the shooter.
                self.lost = True
                return None
            best = ranked[0][1]
        self._box = normalized[best].copy()
        self._last_seen_ms = t_ms
        self._missing = False
        return best
