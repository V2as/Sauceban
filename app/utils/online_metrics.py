"""Online keys and users by the rules of the 10-minute monitor.

That monitor used to read every panel's database directly; the panel now
reports the same numbers itself, in the push ``online`` block and at
``GET /api/notification/metrics/online``. The rules are kept as the monitor
had them, quirks included, because the master compares the new series with
the old one:

* a key's activity is the latest of ``online_at``, ``last_status_change`` and
  ``edit_at`` — an edit or a status change in the panel counts as activity;
* only ``active`` / ``on_hold`` / ``limited`` keys are looked at;
* online = connected (:func:`_is_connected`) and active within
  ``PUSH_ONLINE_WINDOW``;
* a user is the key name without the ``BLACK_`` prefix and the ``S<n>``
  suffix of an extra cabinet;
* "today" is the calendar day in ``PUSH_ONLINE_TIMEZONE``.

A computation is three scans of ``users`` that return only what they count:
keys active within the window (with the columns the connection rule needs),
names of keys active today, and the number of keys created today.
"""
import re
import time
from datetime import datetime, timedelta, timezone
from threading import Lock
from typing import Optional, Tuple
from zoneinfo import ZoneInfo

from app import logger
from app.db import GetDB, crud
from app.models.notification_scheduler import OnlineMetrics
from app.models.user import UserStatus
from config import (PUSH_METRICS_CACHE_TTL, PUSH_ONLINE_KEYS_LIMIT,
                    PUSH_ONLINE_TIMEZONE, PUSH_ONLINE_WINDOW)

# the statuses the monitor read; keys in any other status never counted
_WATCHED_STATUSES = (UserStatus.active, UserStatus.on_hold, UserStatus.limited)

_KEY_PREFIX = "BLACK_"
_EXTRA_CABINET = re.compile(r"^(.+?)S\d*$")

_cache_lock = Lock()
# (expires_at, block with the full key map)
_cached: Optional[Tuple[float, OnlineMetrics]] = None


def _resolve_timezone():
    try:
        return ZoneInfo(PUSH_ONLINE_TIMEZONE)
    except Exception as err:
        logger.error(
            f"PUSH_ONLINE_TIMEZONE={PUSH_ONLINE_TIMEZONE!r} is unusable ({err}); "
            "the online day counters use UTC days"
        )
        return timezone.utc


_TZ = _resolve_timezone()
_TZ_NAME = getattr(_TZ, "key", "UTC")


def base_user_id(key: str) -> str:
    """The user a key belongs to: ``BLACK_371103580S2`` -> ``371103580``."""
    if key.startswith(_KEY_PREFIX):
        key = key[len(_KEY_PREFIX):]
    match = _EXTRA_CABINET.match(key)
    return match.group(1) if match else key


def _utc_naive(value: Optional[datetime]) -> Optional[datetime]:
    if value is not None and value.tzinfo is not None:
        return value.astimezone(timezone.utc).replace(tzinfo=None)
    return value


def _last_activity(row) -> Optional[datetime]:
    stamps = [
        _utc_naive(stamp)
        for stamp in (row.online_at, row.last_status_change, row.edit_at)
        if stamp is not None
    ]
    return max(stamps) if stamps else None


def _is_connected(row, now: datetime, now_ts: float) -> bool:
    # a subscription revoked even once counts as disconnected for good,
    # whatever the status says
    if row.sub_revoked_at is not None:
        return False
    over_limit = (
        bool(row.data_limit) and bool(row.used_traffic)
        and row.used_traffic >= row.data_limit
    )
    if row.status == UserStatus.limited:
        return not over_limit
    if row.status == UserStatus.on_hold:
        timeout = _utc_naive(row.on_hold_timeout)
        return timeout is None or timeout >= now
    if row.status == UserStatus.active:
        if row.expire and row.expire < now_ts:
            return False
        return not over_limit
    return False


def _compute() -> OnlineMetrics:
    started = time.perf_counter()
    now_ts = time.time()
    now = datetime.fromtimestamp(now_ts, timezone.utc).replace(tzinfo=None)
    window_start = now - timedelta(seconds=PUSH_ONLINE_WINDOW)
    local_now = datetime.fromtimestamp(now_ts, _TZ)
    day_start = (
        local_now.replace(hour=0, minute=0, second=0, microsecond=0)
        .astimezone(timezone.utc).replace(tzinfo=None)
    )

    with GetDB() as db:
        candidates = crud.get_online_candidates(db, window_start, _WATCHED_STATUSES)
        today = crud.get_usernames_active_since(db, day_start, _WATCHED_STATUSES)
        created_today = crud.count_users_created_since(db, day_start)

    online = []
    for row in candidates:
        seen = _last_activity(row)
        if seen is None or seen < window_start or not _is_connected(row, now, now_ts):
            continue
        online.append((max(0, int((now - seen).total_seconds())), row.username))
    online.sort()

    return OnlineMetrics(
        measured_at=int(now_ts),
        window_seconds=PUSH_ONLINE_WINDOW,
        tz=_TZ_NAME,
        day=local_now.date().isoformat(),
        collected_in_ms=round((time.perf_counter() - started) * 1000, 2),
        keys_online=len(online),
        users_online=len({base_user_id(name) for _, name in online}),
        keys_unique_today=len(today),
        users_unique_today=len({base_user_id(name) for name in today}),
        keys_new_today=created_today,
        keys={name: ago for ago, name in online[:PUSH_ONLINE_KEYS_LIMIT]},
    )


def collect_online_metrics(include_keys: bool = False,
                           use_cache: bool = True) -> OnlineMetrics:
    """The ``online`` block; the key map only when ``include_keys``.

    Cached for ``PUSH_METRICS_CACHE_TTL`` seconds like the rest of the
    payload, so schedulers and API calls landing together share one
    computation.
    """
    global _cached
    block = None
    now = time.time()

    if use_cache:
        with _cache_lock:
            if _cached and _cached[0] > now:
                block = _cached[1]

    if block is None:
        block = _compute()
        if use_cache and PUSH_METRICS_CACHE_TTL > 0:
            with _cache_lock:
                _cached = (now + PUSH_METRICS_CACHE_TTL, block)

    return block.model_copy(update=None if include_keys else {"keys": None})
