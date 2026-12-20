from datetime import datetime
from typing import Dict, List, Optional, Union

from pydantic import (BaseModel, ConfigDict, Field, field_validator,
                      model_serializer)

from config import PUSH_SCHEDULER_MIN_INTERVAL


class NotificationSchedulerStatus:
    success = "success"
    failed = "failed"
    pending = "pending"


class NotificationSchedulerBase(BaseModel):
    name: str = Field(..., min_length=1, max_length=128)
    webhook_url: str = Field(..., min_length=1, max_length=1024)
    secret_key: Optional[str] = Field(default=None, max_length=256)
    interval: int = Field(default=60, ge=PUSH_SCHEDULER_MIN_INTERVAL)
    is_enabled: bool = True
    include_users: bool = True
    include_online: bool = False
    # takes effect only together with include_online
    include_online_keys: bool = False
    online_interval: int = Field(default=600, ge=PUSH_SCHEDULER_MIN_INTERVAL)

    @field_validator("webhook_url")
    @classmethod
    def validate_webhook_url(cls, v: str) -> str:
        v = v.strip()
        if not (v.startswith("http://") or v.startswith("https://")):
            raise ValueError("webhook_url must start with http:// or https://")
        return v


class NotificationSchedulerCreate(NotificationSchedulerBase):
    model_config = ConfigDict(
        json_schema_extra={
            "example": {
                "name": "Prometheus collector",
                "webhook_url": "https://monitoring.example.com/marzban/push",
                "secret_key": "super-secret-token",
                "interval": 60,
                "is_enabled": True,
                "include_users": True,
                "include_online": False,
                "include_online_keys": False,
                "online_interval": 600,
            }
        }
    )


class NotificationSchedulerModify(BaseModel):
    name: Optional[str] = Field(default=None, min_length=1, max_length=128)
    webhook_url: Optional[str] = Field(default=None, min_length=1, max_length=1024)
    secret_key: Optional[str] = Field(default=None, max_length=256)
    interval: Optional[int] = Field(default=None, ge=PUSH_SCHEDULER_MIN_INTERVAL)
    is_enabled: Optional[bool] = None
    include_users: Optional[bool] = None
    include_online: Optional[bool] = None
    include_online_keys: Optional[bool] = None
    online_interval: Optional[int] = Field(default=None, ge=PUSH_SCHEDULER_MIN_INTERVAL)

    @field_validator("webhook_url")
    @classmethod
    def validate_webhook_url(cls, v: Optional[str]) -> Optional[str]:
        if v is None:
            return v
        v = v.strip()
        if not (v.startswith("http://") or v.startswith("https://")):
            raise ValueError("webhook_url must start with http:// or https://")
        return v


class NotificationSchedulerResponse(NotificationSchedulerBase):
    id: int
    last_run_at: Optional[datetime] = None
    last_status: Optional[str] = None
    last_status_code: Optional[int] = None
    last_error: Optional[str] = None
    total_runs: int = 0
    failed_runs: int = 0
    created_at: Optional[datetime] = None
    updated_at: Optional[datetime] = None

    model_config = ConfigDict(from_attributes=True)


# ---------------------------------------------------------------------------
# Standardized push payload (Prometheus / Grafana friendly)
# ---------------------------------------------------------------------------

class ServerMetrics(BaseModel):
    hostname: str
    cpu_cores: int
    cpu_usage_percent: float
    mem_total: int
    mem_used: int
    mem_free: int
    mem_usage_percent: float
    disk_total: int
    disk_used: int
    disk_free: int
    disk_usage_percent: float
    load_avg_1m: float = 0.0
    load_avg_5m: float = 0.0
    load_avg_15m: float = 0.0
    uptime_seconds: int = 0
    incoming_bandwidth_speed: int = 0
    outgoing_bandwidth_speed: int = 0


class MarzbanMetrics(BaseModel):
    version: str
    total_users: int
    users_active: int
    users_disabled: int
    users_expired: int
    users_limited: int
    users_on_hold: int
    online_users: int
    total_incoming_traffic: int
    total_outgoing_traffic: int
    total_traffic: int
    nodes_total: int = 0
    nodes_connected: int = 0


class UserMetric(BaseModel):
    username: str
    status: str
    used_traffic: int
    lifetime_used_traffic: int
    data_limit: Optional[int] = None
    data_limit_reset_strategy: Optional[str] = None
    expire: Optional[int] = None
    online_at: Optional[datetime] = None
    created_at: Optional[datetime] = None
    admin: Optional[str] = None


class PrometheusSample(BaseModel):
    """A single Prometheus-style sample. Together these form an array that can
    be transformed straight into the Prometheus exposition format or pushed to
    a Pushgateway / remote-write proxy."""

    name: str
    type: str = "gauge"
    help: str = ""
    value: Union[int, float]
    labels: Dict[str, str] = {}


class OnlineMetrics(BaseModel):
    """Online keys and users of this panel by the rules of the 10-minute
    monitor (definitions in USAGE-PUSH.md).

    ``keys`` maps each online key to the seconds since its last activity,
    freshest first. It is capped at ``PUSH_ONLINE_KEYS_LIMIT``: a map shorter
    than ``keys_online`` was cut.
    """

    measured_at: int
    window_seconds: int
    tz: str
    day: str
    collected_in_ms: float = 0.0
    keys_online: int
    users_online: int
    keys_unique_today: int
    users_unique_today: int
    keys_new_today: int
    keys: Optional[Dict[str, int]] = None

    @model_serializer(mode="wrap")
    def _omit_absent_keys(self, handler):
        data = handler(self)
        if self.keys is None:
            data.pop("keys", None)
        return data


class PushMetricsPayload(BaseModel):
    schema_version: str = "1.0"
    timestamp: float
    collected_in_ms: float = 0.0
    instance: str
    scheduler_id: Optional[int] = None
    scheduler_name: Optional[str] = None
    server: ServerMetrics
    marzban: MarzbanMetrics
    prometheus: List[PrometheusSample] = []
    users: Optional[List[UserMetric]] = None
    online: Optional[OnlineMetrics] = None

    # without the block the body stays exactly what receivers already parse:
    # no `online` key at all, not `"online": null`
    @model_serializer(mode="wrap")
    def _omit_absent_online(self, handler):
        data = handler(self)
        if self.online is None:
            data.pop("online", None)
        return data
