import os
from datetime import datetime

from sqlalchemy import (
    JSON,
    BigInteger,
    Boolean,
    Column,
    DateTime,
    Enum,
    Float,
    ForeignKey,
    Integer,
    String,
    Table,
    UniqueConstraint,
    func,
)
from sqlalchemy.ext.hybrid import hybrid_property
from sqlalchemy.orm import relationship
from sqlalchemy.sql.expression import select, text

from app import xray
from app.db.base import Base
from app.models.node import NodeStatus
from app.models.proxy import (
    ProxyHostALPN,
    ProxyHostFingerprint,
    ProxyHostSecurity,
    ProxyTypes,
)
from app.models.user import ReminderType, UserDataLimitResetStrategy, UserStatus


class Admin(Base):
    __tablename__ = "admins"

    id = Column(Integer, primary_key=True)
    username = Column(String(34), unique=True, index=True)
    hashed_password = Column(String(128))
    users = relationship("User", back_populates="admin")
    created_at = Column(DateTime, default=datetime.utcnow)
    is_sudo = Column(Boolean, default=False)
    password_reset_at = Column(DateTime, nullable=True)
    telegram_id = Column(BigInteger, nullable=True, default=None)
    discord_webhook = Column(String(1024), nullable=True, default=None)
    users_usage = Column(BigInteger, nullable=False, default=0)
    usage_logs = relationship("AdminUsageLogs", back_populates="admin")


class AdminUsageLogs(Base):
    __tablename__ = "admin_usage_logs"

    id = Column(Integer, primary_key=True)
    admin_id = Column(Integer, ForeignKey("admins.id"))
    admin = relationship("Admin", back_populates="usage_logs")
    used_traffic_at_reset = Column(BigInteger, nullable=False)
    reset_at = Column(DateTime, default=datetime.utcnow)


class User(Base):
    __tablename__ = "users"

    id = Column(Integer, primary_key=True)
    username = Column(String(34, collation='NOCASE'), unique=True, index=True)
    proxies = relationship("Proxy", back_populates="user", cascade="all, delete-orphan")
    status = Column(Enum(UserStatus), nullable=False, default=UserStatus.active)
    used_traffic = Column(BigInteger, default=0)
    node_usages = relationship("NodeUserUsage", back_populates="user", cascade="all, delete-orphan")
    notification_reminders = relationship("NotificationReminder", back_populates="user", cascade="all, delete-orphan")
    data_limit = Column(BigInteger, nullable=True)
    data_limit_reset_strategy = Column(
        Enum(UserDataLimitResetStrategy),
        nullable=False,
        default=UserDataLimitResetStrategy.no_reset,
    )
    usage_logs = relationship("UserUsageResetLogs", back_populates="user")  # maybe rename it to reset_usage_logs?
    expire = Column(Integer, nullable=True)
    admin_id = Column(Integer, ForeignKey("admins.id"))
    admin = relationship("Admin", back_populates="users")
    sub_revoked_at = Column(DateTime, nullable=True, default=None)
    sub_updated_at = Column(DateTime, nullable=True, default=None)
    sub_last_user_agent = Column(String(512), nullable=True, default=None)
    created_at = Column(DateTime, default=datetime.utcnow)
    note = Column(String(500), nullable=True, default=None)
    online_at = Column(DateTime, nullable=True, default=None)
    on_hold_expire_duration = Column(BigInteger, nullable=True, default=None)
    on_hold_timeout = Column(DateTime, nullable=True, default=None)

    # * Positive values: User will be deleted after the value of this field in days automatically.
    # * Negative values: User won't be deleted automatically at all.
    # * NULL: Uses global settings.
    auto_delete_in_days = Column(Integer, nullable=True, default=None)

    edit_at = Column(DateTime, nullable=True, default=None)
    last_status_change = Column(DateTime, default=datetime.utcnow, nullable=True)

    next_plan = relationship(
        "NextPlan",
        uselist=False,
        back_populates="user",
        cascade="all, delete-orphan"
    )

    # bandwidth cap; deleting the user drops its blacklist entry with it
    blacklist_entry = relationship(
        "BlacklistUser",
        uselist=False,
        back_populates="user",
        cascade="all, delete-orphan"
    )

    @hybrid_property
    def reseted_usage(self) -> int:
        return int(sum([log.used_traffic_at_reset for log in self.usage_logs]))

    @reseted_usage.expression
    def reseted_usage(cls):
        return (
            select(func.sum(UserUsageResetLogs.used_traffic_at_reset)).
            where(UserUsageResetLogs.user_id == cls.id).
            label('reseted_usage')
        )

    @property
    def lifetime_used_traffic(self) -> int:
        return int(
            sum([log.used_traffic_at_reset for log in self.usage_logs])
            + self.used_traffic
        )

    @property
    def last_traffic_reset_time(self):
        return self.usage_logs[-1].reset_at if self.usage_logs else self.created_at

    @property
    def excluded_inbounds(self):
        _ = {}
        for proxy in self.proxies:
            _[proxy.type] = [i.tag for i in proxy.excluded_inbounds]
        return _

    @property
    def inbounds(self):
        _ = {}
        for proxy in self.proxies:
            _[proxy.type] = []
            excluded_tags = [i.tag for i in proxy.excluded_inbounds]
            for inbound in xray.config.inbounds_by_protocol.get(proxy.type, []):
                if inbound["tag"] not in excluded_tags:
                    _[proxy.type].append(inbound["tag"])

        return _


excluded_inbounds_association = Table(
    "exclude_inbounds_association",
    Base.metadata,
    Column("proxy_id", ForeignKey("proxies.id")),
    Column("inbound_tag", ForeignKey("inbounds.tag")),
)

template_inbounds_association = Table(
    "template_inbounds_association",
    Base.metadata,
    Column("user_template_id", ForeignKey("user_templates.id")),
    Column("inbound_tag", ForeignKey("inbounds.tag")),
)


class NextPlan(Base):
    __tablename__ = 'next_plans'

    id = Column(Integer, primary_key=True)
    user_id = Column(Integer, ForeignKey('users.id'), nullable=False)
    data_limit = Column(BigInteger, nullable=False)
    expire = Column(Integer, nullable=True)
    add_remaining_traffic = Column(Boolean, nullable=False, default=False, server_default='0')
    fire_on_either = Column(Boolean, nullable=False, default=True, server_default='0')

    user = relationship("User", back_populates="next_plan")


class UserTemplate(Base):
    __tablename__ = "user_templates"

    id = Column(Integer, primary_key=True)
    name = Column(String(64), nullable=False, unique=True)
    data_limit = Column(BigInteger, default=0)
    expire_duration = Column(BigInteger, default=0)  # in seconds
    username_prefix = Column(String(20), nullable=True)
    username_suffix = Column(String(20), nullable=True)

    inbounds = relationship(
        "ProxyInbound", secondary=template_inbounds_association
    )


class UserUsageResetLogs(Base):
    __tablename__ = "user_usage_logs"

    id = Column(Integer, primary_key=True)
    user_id = Column(Integer, ForeignKey("users.id"))
    user = relationship("User", back_populates="usage_logs")
    used_traffic_at_reset = Column(BigInteger, nullable=False)
    reset_at = Column(DateTime, default=datetime.utcnow)


class Proxy(Base):
    __tablename__ = "proxies"

    id = Column(Integer, primary_key=True)
    user_id = Column(Integer, ForeignKey("users.id"))
    user = relationship("User", back_populates="proxies")
    type = Column(Enum(ProxyTypes), nullable=False)
    settings = Column(JSON, nullable=False)
    excluded_inbounds = relationship(
        "ProxyInbound", secondary=excluded_inbounds_association
    )


class ProxyInbound(Base):
    __tablename__ = "inbounds"

    id = Column(Integer, primary_key=True)
    tag = Column(String(256), unique=True, nullable=False, index=True)
    hosts = relationship(
        "ProxyHost", back_populates="inbound", cascade="all, delete-orphan"
    )


class ProxyHost(Base):
    __tablename__ = "hosts"
    # __table_args__ = (
    #     UniqueConstraint('inbound_tag', 'remark'),
    # )

    id = Column(Integer, primary_key=True)
    remark = Column(String(256), unique=False, nullable=False)
    address = Column(String(256), unique=False, nullable=False)
    port = Column(Integer, nullable=True)
    path = Column(String(256), unique=False, nullable=True)
    sni = Column(String(1000), unique=False, nullable=True)
    host = Column(String(1000), unique=False, nullable=True)
    security = Column(
        Enum(ProxyHostSecurity),
        unique=False,
        nullable=False,
        default=ProxyHostSecurity.inbound_default,
    )
    alpn = Column(
        Enum(ProxyHostALPN),
        unique=False,
        nullable=False,
        default=ProxyHostSecurity.none,
        server_default=ProxyHostSecurity.none.name
    )
    fingerprint = Column(
        Enum(ProxyHostFingerprint),
        unique=False,
        nullable=False,
        default=ProxyHostSecurity.none,
        server_default=ProxyHostSecurity.none.name
    )

    inbound_tag = Column(String(256), ForeignKey("inbounds.tag"), nullable=False)
    inbound = relationship("ProxyInbound", back_populates="hosts")
    allowinsecure = Column(Boolean, nullable=True)
    is_disabled = Column(Boolean, nullable=True, default=False)
    mux_enable = Column(Boolean, nullable=False, default=False, server_default='0')
    fragment_setting = Column(String(100), nullable=True)
    noise_setting = Column(String(2000), nullable=True)
    random_user_agent = Column(Boolean, nullable=False, default=False, server_default='0')
    use_sni_as_host = Column(Boolean, nullable=False, default=False, server_default="0")


class System(Base):
    __tablename__ = "system"

    id = Column(Integer, primary_key=True)
    uplink = Column(BigInteger, default=0)
    downlink = Column(BigInteger, default=0)


class JWT(Base):
    __tablename__ = "jwt"

    id = Column(Integer, primary_key=True)
    secret_key = Column(
        String(64), nullable=False, default=lambda: os.urandom(32).hex()
    )


class TLS(Base):
    __tablename__ = "tls"

    id = Column(Integer, primary_key=True)
    key = Column(String(4096), nullable=False)
    certificate = Column(String(2048), nullable=False)


class Node(Base):
    __tablename__ = "nodes"

    id = Column(Integer, primary_key=True)
    name = Column(String(256, collation='NOCASE'), unique=True)
    address = Column(String(256), unique=False, nullable=False)
    port = Column(Integer, unique=False, nullable=False)
    api_port = Column(Integer, unique=False, nullable=False)
    xray_version = Column(String(32), nullable=True)
    status = Column(Enum(NodeStatus), nullable=False, default=NodeStatus.connecting)
    last_status_change = Column(DateTime, default=datetime.utcnow)
    message = Column(String(1024), nullable=True)
    created_at = Column(DateTime, default=datetime.utcnow)
    uplink = Column(BigInteger, default=0)
    downlink = Column(BigInteger, default=0)
    user_usages = relationship("NodeUserUsage", back_populates="node", cascade="all, delete-orphan")
    usages = relationship("NodeUsage", back_populates="node", cascade="all, delete-orphan")
    usage_coefficient = Column(Float, nullable=False, server_default=text("1.0"), default=1)


class NodeUserUsage(Base):
    __tablename__ = "node_user_usages"
    __table_args__ = (
        UniqueConstraint('created_at', 'user_id', 'node_id'),
    )

    id = Column(Integer, primary_key=True)
    created_at = Column(DateTime, unique=False, nullable=False)  # one hour per record
    user_id = Column(Integer, ForeignKey("users.id"))
    user = relationship("User", back_populates="node_usages")
    node_id = Column(Integer, ForeignKey("nodes.id"))
    node = relationship("Node", back_populates="user_usages")
    used_traffic = Column(BigInteger, default=0)


class NodeUsage(Base):
    __tablename__ = "node_usages"
    __table_args__ = (
        UniqueConstraint('created_at', 'node_id'),
    )

    id = Column(Integer, primary_key=True)
    created_at = Column(DateTime, unique=False, nullable=False)  # one hour per record
    node_id = Column(Integer, ForeignKey("nodes.id"))
    node = relationship("Node", back_populates="usages")
    uplink = Column(BigInteger, default=0)
    downlink = Column(BigInteger, default=0)


class NotificationReminder(Base):
    __tablename__ = "notification_reminders"

    id = Column(Integer, primary_key=True)
    user_id = Column(Integer, ForeignKey("users.id"))
    user = relationship("User", back_populates="notification_reminders")
    type = Column(Enum(ReminderType), nullable=False)
    threshold = Column(Integer, nullable=True)
    expires_at = Column(DateTime, nullable=True)
    created_at = Column(DateTime, default=datetime.utcnow)


class NotificationScheduler(Base):
    """A configurable scheduler that periodically pushes server/marzban
    statistics to a webhook endpoint. Each scheduler is independent and can
    have its own interval and secret key, allowing pushes to N webhooks."""

    __tablename__ = "notification_schedulers"

    id = Column(Integer, primary_key=True)
    name = Column(String(128), nullable=False)
    webhook_url = Column(String(1024), nullable=False)
    # secret used to authenticate/sign the webhook request (optional)
    secret_key = Column(String(256), nullable=True, default=None)
    # send interval in seconds
    interval = Column(Integer, nullable=False, default=60, server_default=text("60"))
    is_enabled = Column(Boolean, nullable=False, default=True, server_default="1")
    # whether to include the full users list (with per-user traffic) in the payload
    include_users = Column(Boolean, nullable=False, default=True, server_default="1")
    # the `online` block: counters, optionally the map of online keys; it rides
    # on the first successful push of every `online_interval`-second slot
    include_online = Column(Boolean, nullable=False, default=False, server_default="0")
    include_online_keys = Column(Boolean, nullable=False, default=False, server_default="0")
    online_interval = Column(Integer, nullable=False, default=600, server_default=text("600"))

    # runtime status bookkeeping
    last_run_at = Column(DateTime, nullable=True, default=None)
    last_status = Column(String(16), nullable=True, default=None)  # success | failed | pending
    last_status_code = Column(Integer, nullable=True, default=None)
    last_error = Column(String(1024), nullable=True, default=None)
    total_runs = Column(BigInteger, nullable=False, default=0, server_default="0")
    failed_runs = Column(BigInteger, nullable=False, default=0, server_default="0")

    created_at = Column(DateTime, default=datetime.utcnow)
    updated_at = Column(DateTime, default=datetime.utcnow, onupdate=datetime.utcnow)


class AnomalySettings(Base):
    """Single-row configuration of the traffic-anomaly monitor.

    Kept apart from the webhook targets below so monitoring can be switched on
    (and inspected in the dashboard) without configuring any receiver, and so
    that the thresholds — what counts as an anomaly — are defined once for the
    whole panel."""

    __tablename__ = "anomaly_settings"

    id = Column(Integer, primary_key=True)
    is_enabled = Column(Boolean, nullable=False, default=False, server_default="0")
    # how often the online-IP snapshot is taken, in seconds
    sample_interval = Column(Integer, nullable=False, default=30, server_default=text("30"))
    # length of the sliding window the rules are evaluated over, in seconds
    window_seconds = Column(Integer, nullable=False, default=300, server_default=text("300"))

    # thresholds; 0 disables the individual rule
    # /24 (IPv4) or /64 (IPv6) networks connected at the same instant
    max_concurrent_networks = Column(Integer, nullable=False, default=2, server_default=text("2"))
    # distinct networks anywhere in the window
    max_subnets = Column(Integer, nullable=False, default=3, server_default=text("3"))
    # raw source IPs in the window (only counted once they span 2+ networks)
    max_ips = Column(Integer, nullable=False, default=6, server_default=text("6"))
    # consecutive samples a rule must fire on before anything is reported
    min_hits = Column(Integer, nullable=False, default=2, server_default=text("2"))
    # load gate: below this rate a sharing report is not worth sending (0 = off)
    min_traffic_rate_mbps = Column(Float, nullable=False, default=0.0, server_default=text("0"))
    # report when the user exceeds this multiple of its own baseline (0 = off)
    traffic_spike_ratio = Column(Float, nullable=False, default=0.0, server_default=text("0"))
    # per-user re-report suppression, in seconds
    cooldown_seconds = Column(Integer, nullable=False, default=900, server_default=text("900"))

    # whether raw source IPs are part of the pushed evidence
    include_ips = Column(Boolean, nullable=False, default=True, server_default="1")
    max_ips_in_report = Column(Integer, nullable=False, default=20, server_default=text("20"))

    # automatic response: cap the offender's bandwidth for a while instead of
    # only reporting it. The cap itself lives in `blacklist_users`.
    throttle_enabled = Column(Boolean, nullable=False, default=False, server_default="0")
    throttle_mbps = Column(Integer, nullable=False, default=10, server_default=text("10"))
    throttle_seconds = Column(Integer, nullable=False, default=3600, server_default=text("3600"))
    # lowest severity worth throttling; kept apart from the per-webhook floor
    # because reporting an anomaly and punishing it are different decisions
    throttle_min_severity = Column(
        String(16), nullable=False, default="high", server_default="high"
    )

    created_at = Column(DateTime, default=datetime.utcnow)
    updated_at = Column(DateTime, default=datetime.utcnow, onupdate=datetime.utcnow)


class AnomalyScheduler(Base):
    """A webhook target that receives traffic-anomaly reports.

    Same shape as :class:`NotificationScheduler` (independent URL, secret and
    status bookkeeping) but event-driven: a push happens when the monitor has
    something to report, and `interval` is the minimum spacing between pushes
    to this target rather than a fixed period."""

    __tablename__ = "anomaly_schedulers"

    id = Column(Integer, primary_key=True)
    name = Column(String(128), nullable=False)
    webhook_url = Column(String(1024), nullable=False)
    secret_key = Column(String(256), nullable=True, default=None)
    # minimum seconds between two pushes to this target
    interval = Column(Integer, nullable=False, default=60, server_default=text("60"))
    is_enabled = Column(Boolean, nullable=False, default=True, server_default="1")
    # lowest severity this receiver cares about: low | medium | high | critical
    min_severity = Column(String(16), nullable=False, default="low", server_default="low")
    # push a report even when no anomaly was found (heartbeat)
    send_empty = Column(Boolean, nullable=False, default=False, server_default="0")

    # runtime status bookkeeping
    last_run_at = Column(DateTime, nullable=True, default=None)
    last_status = Column(String(16), nullable=True, default=None)  # success | failed | pending
    last_status_code = Column(Integer, nullable=True, default=None)
    last_error = Column(String(1024), nullable=True, default=None)
    total_runs = Column(BigInteger, nullable=False, default=0, server_default="0")
    failed_runs = Column(BigInteger, nullable=False, default=0, server_default="0")
    total_anomalies_sent = Column(BigInteger, nullable=False, default=0, server_default="0")

    created_at = Column(DateTime, default=datetime.utcnow)
    updated_at = Column(DateTime, default=datetime.utcnow, onupdate=datetime.utcnow)


class BlacklistUser(Base):
    """A user whose bandwidth is capped ("blacklist" in the dashboard).

    Deliberately a table of its own instead of extra columns on `users`: a
    panel can be updated to this version and rolled back without touching the
    schema every other feature depends on. A row exists only while the user is
    restricted — absence means "unlimited", so the shaper's reconciler can work
    off this table alone.
    """

    __tablename__ = "blacklist_users"

    id = Column(Integer, primary_key=True)
    user_id = Column(
        Integer,
        ForeignKey("users.id", ondelete="CASCADE"),
        nullable=False,
        unique=True,
        index=True,
    )
    user = relationship("User", back_populates="blacklist_entry")
    # cap in megabits per second, applied to each direction separately
    limit_mbps = Column(Integer, nullable=False)
    # keep the entry but stop shaping (lets an operator lift a cap temporarily)
    is_enabled = Column(Boolean, nullable=False, default=True, server_default="1")
    reason = Column(String(500), nullable=True, default=None)
    # who put the cap here: an operator ("manual") or the anomaly monitor
    # ("anomaly"). Only automatic caps expire, and only they may be replaced
    # by the monitor — an operator's decision outranks the automation.
    source = Column(String(16), nullable=False, default="manual", server_default="manual")
    # when an automatic cap lifts itself; NULL means "until removed by hand"
    expires_at = Column(DateTime, nullable=True, default=None, index=True)
    created_at = Column(DateTime, default=datetime.utcnow)
    updated_at = Column(DateTime, default=datetime.utcnow, onupdate=datetime.utcnow)


class BandwidthSettings(Base):
    """Single-row configuration of the cap every address gets on its own.

    Kept in the database rather than in the environment because it is operated
    from the dashboard: a panel-wide speed limit is something you turn on and
    off while watching the server, not something you redeploy for."""

    __tablename__ = "bandwidth_settings"

    id = Column(Integer, primary_key=True)
    # master switch of the panel-wide cap; off means nothing is installed
    global_enabled = Column(Boolean, nullable=False, default=False, server_default="0")
    # megabits per second handed to each address separately, per direction
    global_mbps = Column(Integer, nullable=False, default=200, server_default=text("200"))
    created_at = Column(DateTime, default=datetime.utcnow)
    updated_at = Column(DateTime, default=datetime.utcnow, onupdate=datetime.utcnow)
