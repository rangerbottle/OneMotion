"""Runtime settings, read from ONEMOTION_* environment variables."""

from functools import lru_cache
from pathlib import Path
from typing import Literal

from pydantic_settings import BaseSettings, SettingsConfigDict
from pydantic import Field

REPO_ROOT = Path(__file__).resolve().parents[3]


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_prefix="ONEMOTION_", env_file=".env", extra="ignore"
    )

    data_dir: Path = REPO_ROOT / "data"
    pose_backend: Literal["rfdetr", "mediapipe", "yolo", "rtmo"] = "yolo"
    model_path: Path = REPO_ROOT / "models" / "yolo11n-pose.pt"
    ball_model_path: Path = REPO_ROOT / "models" / "yolo11n.pt"
    ball_min_conf: float = Field(default=0.25, ge=0.0, le=1.0)
    # Larger inference size than the pose model: a basketball is a small,
    # fast object — 640 misses most frames on 480p clips.
    ball_imgsz: int = Field(default=1280, ge=320, le=1920)
    artifact_manifest: Path = REPO_ROOT / "infra" / "artifacts.json"
    media_ttl_hours: int = Field(default=24, ge=1)
    analysis_concurrency: int = Field(default=1, ge=1, le=4)
    analysis_timeout_s: float = Field(default=120, gt=0, le=600)
    allowed_origins: str = "http://localhost:3000"
    warm_model: bool = False
    sync_port: int = Field(default=8443, ge=1, le=65535)
    sync_https_origin: str | None = None
    # Roboflow API key, required only when pose_backend = "rfdetr".
    rf_api_key: str | None = None
    # Frame-by-frame comparison domain (players / action templates / clips).
    compare_camera_match_ratio: float = Field(default=0.5, ge=0.0, le=1.0)
    compare_camera_suspect_ratio: float = Field(default=0.25, ge=0.0, le=1.0)

    @property
    def compare_dir(self) -> Path:
        return self.data_dir / "compare"

    @property
    def training_sessions_dir(self) -> Path:
        return self.data_dir / "training" / "sessions"

    @property
    def compare_players_dir(self) -> Path:
        return self.compare_dir / "players"

    @property
    def compare_templates_dir(self) -> Path:
        return self.compare_dir / "templates"

    @property
    def compare_clips_dir(self) -> Path:
        return self.compare_dir / "clips"

    @property
    def compare_comparisons_dir(self) -> Path:
        return self.compare_dir / "comparisons"

    @property
    def compare_reports_dir(self) -> Path:
        return self.compare_dir / "reports"

    @property
    def compare_videos_dir(self) -> Path:
        return self.compare_dir / "videos"

    @property
    def benchmark_path(self) -> Path:
        return self.data_dir / "benchmarks" / "curry_v3.json"

    @property
    def benchmarks_dir(self) -> Path:
        return self.data_dir / "benchmarks"

    @property
    def analyses_dir(self) -> Path:
        return self.data_dir / "analyses"

    @property
    def uploads_dir(self) -> Path:
        return self.data_dir / "uploads"

    @property
    def keypoints_dir(self) -> Path:
        return self.data_dir / "keypoints"

    @property
    def raw_videos_dir(self) -> Path:
        return self.data_dir / "raw_videos" / "curry"

    @property
    def reference_views_dir(self) -> Path:
        return self.data_dir / "reference_views"


@lru_cache
def get_settings() -> Settings:
    """Shared settings instance; routes depend on this so tests can override it."""
    return Settings()


settings = get_settings()
