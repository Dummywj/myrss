from functools import lru_cache
from typing import Literal

from pydantic import Field, SecretStr, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="MYRSS_", env_file=".env", extra="ignore")
    database_url: str = "postgresql+psycopg://myrss:myrss@127.0.0.1:55432/myrss"
    fetch_proxy: str | None = None
    deepseek_api_key: SecretStr | None = None
    deepseek_base_url: str = "https://api.deepseek.com"
    deepseek_model: str = "deepseek-flash"
    translation_backend: Literal["deepseek", "haiku", "openai"] = "deepseek"
    openai_api_key: SecretStr | None = None
    openai_base_url: str = "https://dashscope.aliyuncs.com/compatible-mode/v1"
    openai_model: str = "qwen3.8-flash"
    openai_enable_thinking: bool | None = False
    openai_input_usd_per_million: float = Field(default=0.15, gt=0)
    openai_cache_hit_usd_per_million: float = Field(default=0.015, gt=0)
    openai_output_usd_per_million: float = Field(default=0.47, gt=0)
    embedding_base_url: str = ""
    embedding_model: str = Field(default="qwen3-embedding:0.6b", min_length=1, max_length=128)
    embedding_api_key: SecretStr = SecretStr("")
    embedding_dimensions: int = Field(default=512, ge=1)
    embedding_query_timeout: float = Field(default=2.5, gt=0)
    embedding_index_timeout: float = Field(default=30, gt=0)
    haiku_transport: Literal["api", "cli"] = "api"
    anthropic_api_key: SecretStr | None = None
    anthropic_base_url: str | None = None
    anthropic_model: str | None = None
    claude_settings: str | None = None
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
    anthropic_input_usd_per_million: float = Field(default=0.10, gt=0)
    anthropic_output_usd_per_million: float = Field(default=0.50, gt=0)
    anthropic_cache_write_usd_per_million: float = Field(default=0.125, gt=0)
    anthropic_cache_read_usd_per_million: float = Field(default=0.01, gt=0)
    anthropic_long_context_threshold_tokens: int = Field(default=100_000, gt=0)
    anthropic_long_context_multiplier: float = Field(default=5.0, ge=1)
    translation_batch_chars: int = Field(default=4000, ge=1000, le=20000)
    translation_prepass_enabled: bool = True
    translation_prepass_min_chars: int = Field(default=1200, ge=0)
    translation_reflect_mode: Literal["off", "long", "always"] = "long"
    # In "long" mode, reflection also runs whenever a document spans multiple translation batches.
    translation_reflect_min_chars: int = Field(default=8000, ge=0)
    translation_thinking_effort: Literal["none", "low", "medium"] = "none"
    translation_batch_thinking_effort: Literal["none", "low", "medium"] = "none"
    translation_max_chars: int = Field(default=24000, ge=1000, le=100000)
    allowed_origins: list[str] = []
    worker_poll_seconds: float = Field(default=2, ge=0.1, le=60)
    lease_seconds: int = Field(default=120, ge=60)
    request_limit: int = 300
    image_request_limit: int = 6000
    create_limit: int = 10
    trusted_rsshub_id: str = "internal-rsshub"
    trusted_rsshub_url: str | None = None
    trusted_rsshub_alias_host: str = "rsshub.app"
    trusted_rsshub_route_prefixes: list[str] = [
        "/zhihu", "/bilibili", "/github", "/anthropic", "/anthropic-sources", "/openai",
    ]

    @field_validator("openai_enable_thinking", mode="before")
    @classmethod
    def parse_openai_enable_thinking(cls, value):
        if isinstance(value, str) and value.strip().lower() == "null":
            return None
        return value


@lru_cache
def settings() -> Settings:
    return Settings()
