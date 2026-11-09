from functools import lru_cache
from typing import Literal

from pydantic import Field, SecretStr
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="MYRSS_", env_file=".env", extra="ignore")
    database_url: str = "postgresql+psycopg://myrss:myrss@127.0.0.1:55432/myrss"
    fetch_proxy: str | None = None
    deepseek_api_key: SecretStr | None = None
    deepseek_base_url: str = "https://api.deepseek.com"
    deepseek_model: str = "deepseek-flash"
    # "haiku" runs batches through the local Claude CLI, so it only works on hosts that have it.
    translation_backend: Literal["deepseek", "haiku"] = "deepseek"
    claude_executable: str = "claude"
    claude_model: str = "haiku"
    chat_daily_usd: float = Field(default=5.0, ge=0)
    chat_session_dir: str = "/data/claude-chat"
    chat_claude_settings: str | None = None
    translation_max_articles: int = Field(default=0, ge=0)
    # Safety fuse against runaway retry loops, not a spending target.
    translation_daily_usd: float = Field(default=20.0, ge=0)
    translation_concurrency: int = Field(default=6, ge=1, le=16)
    image_dir: str = "/data/images"
    image_max_bytes: int = Field(default=20 * 1024 * 1024, ge=1024)
    pipeline_workers: int = Field(default=6, ge=1, le=16)
    pipeline_give_up_hours: int = Field(default=72, ge=1)
    translation_input_usd_per_million: float = Field(default=0.30, gt=0)
    translation_output_usd_per_million: float = Field(default=1.20, gt=0)
    translation_cache_hit_usd_per_million: float = Field(default=0.006, gt=0)
    translation_max_chars: int = Field(default=24000, ge=1000, le=100000)
    allowed_origins: list[str] = []
    browser_target_hosts: list[str] = [
        "www.zhihu.com", "zhuanlan.zhihu.com", "zhihu.com", "space.bilibili.com", "www.bilibili.com",
        "bbs.uestc.edu.cn"
    ]
    browser_worker_enabled: bool = False
    browser_create_blank_group: bool = False
    worker_poll_seconds: float = Field(default=2, ge=0.1, le=60)
    lease_seconds: int = Field(default=120, ge=60)
    request_limit: int = 300
    image_request_limit: int = 6000
    create_limit: int = 10
    trusted_rsshub_id: str = "internal-rsshub"
    trusted_rsshub_url: str | None = None
    trusted_rsshub_alias_host: str = "rsshub.app"
    trusted_rsshub_route_prefixes: list[str] = ["/zhihu", "/bilibili", "/github", "/anthropic", "/openai"]


@lru_cache
def settings() -> Settings:
    return Settings()
