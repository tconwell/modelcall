from typing import Optional

from pydantic import Field, SecretStr, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

PLACEHOLDER_KEYS = {"your-secret-api-key", "changeme", "change-me"}


class DatabaseSettings(BaseSettings):
    """Just the database connection: all that `modelcall migrate` and `modelcall doctor` need."""

    model_config = SettingsConfigDict(env_prefix="MODELCALL_", env_file=".env", extra="ignore")

    database_url: str


class Settings(DatabaseSettings):
    """Engine configuration, read from MODELCALL_* environment variables (or .env).

    Provider credentials are read by the provider SDKs from their usual
    variables (ANTHROPIC_API_KEY, OPENAI_API_KEY) or from the variable a model
    profile names in params.api_key_env.
    """

    api_key: Optional[SecretStr] = Field(default=None, description="Key callers (and the SQL bridge) present to the "
                                                                    "engine; required to serve, not for one-shot commands")
    host: str = "127.0.0.1"
    port: int = 8420
    request_timeout: float = Field(default=120.0, gt=0, description="Per provider request, seconds")
    max_retries: int = Field(default=2, ge=0, description="Retries after the first attempt")
    default_concurrency: int = Field(default=8, ge=1, description="Concurrent requests per model profile")
    max_inputs: int = Field(default=1000, ge=1, description="Max inputs in one /v1/run request")
    worker_batch_size: int = Field(default=50, ge=1, description="Work items claimed per round")
    worker_lease_seconds: float = Field(default=300.0, gt=0, description="Lease on claimed items; heartbeats renew it")
    worker_poll_seconds: float = Field(default=5.0, gt=0, description="Max wait between rounds without a notification")
    worker_retry_base_seconds: float = Field(default=10.0, ge=0, description="First retry delay; doubles per attempt")
    worker_max_attempts: int = Field(default=5, ge=1, description="Attempts per item before it fails")
    review_database_url: Optional[str] = Field(default=None, description="Login (member of modelcall_reviewer) that the "
                                                                          "web review page acts through")
    worker_batch_poll_seconds: float = Field(default=60.0, gt=0, description="How often provider batches are polled")

    @field_validator("api_key")
    @classmethod
    def strong_api_key(cls, value: Optional[SecretStr]) -> Optional[SecretStr]:
        if value is None:
            return value
        key = value.get_secret_value()
        if len(key) < 16 or key.lower() in PLACEHOLDER_KEYS:
            raise ValueError("MODELCALL_API_KEY must be a real secret of at least 16 characters")
        return value
