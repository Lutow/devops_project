"""Runtime configuration, read from environment variables (12-factor)."""

import os
from dataclasses import dataclass


@dataclass(frozen=True)
class Settings:
    database_url: str
    log_level: str
    app_version: str
    db_connect_retries: int
    db_connect_delay_s: float


def get_settings() -> Settings:
    # No default: credentials must never be baked into the code or the image.
    database_url = os.getenv("DATABASE_URL")
    if not database_url:
        raise RuntimeError("DATABASE_URL environment variable is required")
    return Settings(
        database_url=database_url,
        log_level=os.getenv("LOG_LEVEL", "INFO").upper(),
        app_version=os.getenv("APP_VERSION", "dev"),
        db_connect_retries=int(os.getenv("DB_CONNECT_RETRIES", "10")),
        db_connect_delay_s=float(os.getenv("DB_CONNECT_DELAY_S", "2")),
    )


settings = get_settings()
