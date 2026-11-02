from functools import lru_cache

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="MYRSS_", env_file=".env", extra="ignore")
    database_url: str = "postgresql+psycopg://myrss:myrss@127.0.0.1:55432/myrss"
    allowed_origins: list[str] = []
    worker_poll_seconds: float = 2
    lease_seconds: int = 120
    request_limit: int = 300
    create_limit: int = 10


@lru_cache
def settings() -> Settings:
    return Settings()
