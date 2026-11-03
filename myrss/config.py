from functools import lru_cache

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="MYRSS_", env_file=".env", extra="ignore")
    database_url: str = "postgresql+psycopg://myrss:myrss@127.0.0.1:55432/myrss"
    allowed_origins: list[str] = []
    browser_target_hosts: list[str] = [
        "www.zhihu.com", "zhuanlan.zhihu.com", "zhihu.com", "space.bilibili.com", "www.bilibili.com"
    ]
    browser_worker_enabled: bool = False
    browser_create_blank_group: bool = False
    worker_poll_seconds: float = Field(default=2, ge=0.1, le=60)
    lease_seconds: int = Field(default=120, ge=60)
    request_limit: int = 300
    create_limit: int = 10
    trusted_rsshub_id: str = "internal-rsshub"
    trusted_rsshub_url: str | None = None
    trusted_rsshub_alias_host: str = "rsshub.app"
    trusted_rsshub_route_prefixes: list[str] = ["/zhihu", "/bilibili", "/github"]


@lru_cache
def settings() -> Settings:
    return Settings()
