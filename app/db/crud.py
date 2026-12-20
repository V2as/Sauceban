"""
Functions for managing proxy hosts, users, user templates, nodes, and administrative tasks.
"""

from datetime import datetime, timedelta
from enum import Enum
from typing import Dict, List, Optional, Tuple, Union

from sqlalchemy import and_, delete, func, or_
from sqlalchemy.orm import Query, Session, joinedload
from sqlalchemy.sql.functions import coalesce

from app.db.models import (
    JWT,
    TLS,
    Admin,
    AdminUsageLogs,
    AnomalyScheduler,
    AnomalySettings,
    BandwidthSettings,
    BlacklistUser,
    NextPlan,
    Node,
    NodeUsage,
    NodeUserUsage,
    NotificationReminder,
    NotificationScheduler,
    Proxy,
    ProxyHost,
    ProxyInbound,
    ProxyTypes,
    System,
    User,
    UserTemplate,
    UserUsageResetLogs,
)
from app.models.admin import AdminCreate, AdminModify, AdminPartialModify
from app.models.node import NodeCreate, NodeModify, NodeStatus, NodeUsageResponse
from app.models.proxy import ProxyHost as ProxyHostModify
from app.models.user import (
    ReminderType,
    UserCreate,
    UserDataLimitResetStrategy,
    UserModify,
    UserResponse,
    UserStatus,
    UserUsageResponse,
)
from app.models.notification_scheduler import (
    NotificationSchedulerCreate,
    NotificationSchedulerModify,
)
from app.models.anomaly import (
    AnomalySchedulerCreate,
    AnomalySchedulerModify,
    AnomalySettingsModify,
)
from app.models.blacklist import BlacklistEntryModify, GlobalLimitModify
from app.models.user_template import UserTemplateCreate, UserTemplateModify
from app.utils.helpers import calculate_expiration_days, calculate_usage_percent
from config import NOTIFY_DAYS_LEFT, NOTIFY_REACHED_USAGE_PERCENT, USERS_AUTODELETE_DAYS


def add_default_host(db: Session, inbound: ProxyInbound):
    """
    Adds a default host to a proxy inbound.

    Args:
        db (Session): Database session.
        inbound (ProxyInbound): Proxy inbound to add the default host to.
    """
    host = ProxyHost(remark="🚀 Marz ({USERNAME}) [{PROTOCOL} - {TRANSPORT}]", address="{SERVER_IP}", inbound=inbound)
    db.add(host)
    db.commit()


def get_or_create_inbound(db: Session, inbound_tag: str) -> ProxyInbound:
    """
    Retrieves or creates a proxy inbound based on the given tag.

    Args:
        db (Session): Database session.
        inbound_tag (str): The tag of the inbound.

    Returns:
        ProxyInbound: The retrieved or newly created proxy inbound.
    """
    inbound = db.query(ProxyInbound).filter(ProxyInbound.tag == inbound_tag).first()
    if not inbound:
        inbound = ProxyInbound(tag=inbound_tag)
        db.add(inbound)
        db.commit()
        add_default_host(db, inbound)
        db.refresh(inbound)
    return inbound


def get_hosts(db: Session, inbound_tag: str) -> List[ProxyHost]:
    """
    Retrieves hosts for a given inbound tag.

    Args:
        db (Session): Database session.
        inbound_tag (str): The tag of the inbound.

    Returns:
        List[ProxyHost]: List of hosts for the inbound.
    """
    inbound = get_or_create_inbound(db, inbound_tag)
    return inbound.hosts


def add_host(db: Session, inbound_tag: str, host: ProxyHostModify) -> List[ProxyHost]:
    """
    Adds a new host to a proxy inbound.

    Args:
        db (Session): Database session.
        inbound_tag (str): The tag of the inbound.
        host (ProxyHostModify): Host details to be added.

    Returns:
        List[ProxyHost]: Updated list of hosts for the inbound.
    """
    inbound = get_or_create_inbound(db, inbound_tag)
    inbound.hosts.append(
        ProxyHost(
            remark=host.remark,
            address=host.address,
            port=host.port,
            path=host.path,
            sni=host.sni,
            host=host.host,
            inbound=inbound,
            security=host.security,
            alpn=host.alpn,
            fingerprint=host.fingerprint
        )
    )
    db.commit()
    db.refresh(inbound)
    return inbound.hosts


def update_hosts(db: Session, inbound_tag: str, modified_hosts: List[ProxyHostModify]) -> List[ProxyHost]:
    """
    Updates hosts for a given inbound tag.

    Args:
        db (Session): Database session.
        inbound_tag (str): The tag of the inbound.
        modified_hosts (List[ProxyHostModify]): List of modified hosts.

    Returns:
        List[ProxyHost]: Updated list of hosts for the inbound.
    """
    inbound = get_or_create_inbound(db, inbound_tag)
    inbound.hosts = [
        ProxyHost(
            remark=host.remark,
            address=host.address,
            port=host.port,
            path=host.path,
            sni=host.sni,
            host=host.host,
            inbound=inbound,
            security=host.security,
            alpn=host.alpn,
            fingerprint=host.fingerprint,
            allowinsecure=host.allowinsecure,
            is_disabled=host.is_disabled,
            mux_enable=host.mux_enable,
            fragment_setting=host.fragment_setting,
            noise_setting=host.noise_setting,
            random_user_agent=host.random_user_agent,
            use_sni_as_host=host.use_sni_as_host,
        ) for host in modified_hosts
    ]
    db.commit()
    db.refresh(inbound)
    return inbound.hosts


def get_user_queryset(db: Session) -> Query:
    """
    Retrieves the base user query with joined admin details.

    Args:
        db (Session): Database session.

    Returns:
        Query: Base user query.
    """
    return db.query(User).options(joinedload(User.admin)).options(joinedload(User.next_plan))


def get_user(db: Session, username: str) -> Optional[User]:
    """
    Retrieves a user by username.

    Args:
        db (Session): Database session.
        username (str): The username of the user.

    Returns:
        Optional[User]: The user object if found, else None.
    """
    return get_user_queryset(db).filter(User.username == username).first()


def get_user_by_id(db: Session, user_id: int) -> Optional[User]:
    """
    Retrieves a user by user ID.

    Args:
        db (Session): Database session.
        user_id (int): The ID of the user.

    Returns:
        Optional[User]: The user object if found, else None.
    """
    return get_user_queryset(db).filter(User.id == user_id).first()


UsersSortingOptions = Enum('UsersSortingOptions', {
    'username': User.username.asc(),
    'used_traffic': User.used_traffic.asc(),
    'data_limit': User.data_limit.asc(),
    'expire': User.expire.asc(),
    'created_at': User.created_at.asc(),
    '-username': User.username.desc(),
    '-used_traffic': User.used_traffic.desc(),
    '-data_limit': User.data_limit.desc(),
    '-expire': User.expire.desc(),
    '-created_at': User.created_at.desc(),
})


def get_users(db: Session,
              offset: Optional[int] = None,
              limit: Optional[int] = None,
              usernames: Optional[List[str]] = None,
              search: Optional[str] = None,
              status: Optional[Union[UserStatus, list]] = None,
              sort: Optional[List[UsersSortingOptions]] = None,
              admin: Optional[Admin] = None,
              admins: Optional[List[str]] = None,
              reset_strategy: Optional[Union[UserDataLimitResetStrategy, list]] = None,
              return_with_count: bool = False) -> Union[List[User], Tuple[List[User], int]]:
    """
    Retrieves users based on various filters and options.

    Args:
        db (Session): Database session.
        offset (Optional[int]): Number of records to skip.
        limit (Optional[int]): Number of records to retrieve.
        usernames (Optional[List[str]]): List of usernames to filter by.
        search (Optional[str]): Search term to filter by username or note.
        status (Optional[Union[UserStatus, list]]): User status or list of statuses to filter by.
        sort (Optional[List[UsersSortingOptions]]): Sorting options.
        admin (Optional[Admin]): Admin to filter users by.
        admins (Optional[List[str]]): List of admin usernames to filter users by.
        reset_strategy (Optional[Union[UserDataLimitResetStrategy, list]]): Data limit reset strategy to filter by.
        return_with_count (bool): Whether to return the total count of users.

    Returns:
        Union[List[User], Tuple[List[User], int]]: List of users or tuple of users and total count.
    """
    query = get_user_queryset(db)

    if search:
        query = query.filter(or_(User.username.ilike(f"%{search}%"), User.note.ilike(f"%{search}%")))

    if usernames:
        query = query.filter(User.username.in_(usernames))

    if status:
        if isinstance(status, list):
            query = query.filter(User.status.in_(status))
        else:
            query = query.filter(User.status == status)

    if reset_strategy:
        if isinstance(reset_strategy, list):
            query = query.filter(User.data_limit_reset_strategy.in_(reset_strategy))
        else:
            query = query.filter(User.data_limit_reset_strategy == reset_strategy)

    if admin:
        query = query.filter(User.admin == admin)

    if admins:
        query = query.filter(User.admin.has(Admin.username.in_(admins)))

    if return_with_count:
        count = query.count()

    if sort:
        query = query.order_by(*(opt.value for opt in sort))

    if offset:
        query = query.offset(offset)
    if limit:
        query = query.limit(limit)

    if return_with_count:
        return query.all(), count

    return query.all()


def get_users_to_review(db: Session,
                        now_ts: float,
                        usage_percent: Optional[int] = None,
                        days_left: Optional[int] = None) -> List[User]:
    """Active users the review job has anything to do with.

    The job only acts on a user that ran out of traffic or time and, when
    reminders are enabled, on one that is close to either — for everybody else
    it walks away after two comparisons. Making the database pick those users
    is what keeps the tick affordable on a panel with tens of thousands of
    accounts: loading them all every few seconds is minutes of query time and
    a memory spike per tick.

    Args:
        now_ts: current UTC timestamp, the same one the job compares against.
        usage_percent: lowest "traffic used" reminder threshold, or None when
            reminders are off.
        days_left: largest "days until expiry" reminder threshold, or None.
    """
    has_limit = and_(User.data_limit.isnot(None), User.data_limit > 0)
    conditions = [
        and_(has_limit, User.used_traffic >= User.data_limit),
        and_(User.expire.isnot(None), User.expire <= now_ts),
    ]

    if usage_percent is not None:
        conditions.append(
            and_(has_limit, User.used_traffic >= User.data_limit * usage_percent / 100)
        )
    if days_left is not None:
        # calculate_expiration_days() floors the remaining time, so the window
        # is widened by a day to keep its last day inside the filter
        conditions.append(and_(
            User.expire.isnot(None),
            User.expire <= now_ts + (days_left + 1) * 86400,
        ))

    return (
        get_user_queryset(db)
        .filter(User.status == UserStatus.active)
        .filter(or_(*conditions))
        .all()
    )


def get_on_hold_users_to_review(db: Session, now: datetime) -> List[User]:
    """On-hold users whose hold is over: they connected, or the wait ran out."""
    return (
        get_user_queryset(db)
        .filter(User.status == UserStatus.on_hold)
        .filter(or_(
            and_(User.online_at.isnot(None),
                 User.online_at >= coalesce(User.edit_at, User.created_at)),
            and_(User.on_hold_timeout.isnot(None), User.on_hold_timeout <= now),
        ))
        .all()
    )


def get_user_usages(db: Session, dbuser: User, start: datetime, end: datetime) -> List[UserUsageResponse]:
    """
    Retrieves user usages within a specified date range.

    Args:
        db (Session): Database session.
        dbuser (User): The user object.
        start (datetime): Start date for usage retrieval.
        end (datetime): End date for usage retrieval.

    Returns:
        List[UserUsageResponse]: List of user usage responses.
    """

    usages = {0: UserUsageResponse(  # Main Core
        node_id=None,
        node_name="Master",
        used_traffic=0
    )}

    for node in db.query(Node).all():
        usages[node.id] = UserUsageResponse(
            node_id=node.id,
            node_name=node.name,
            used_traffic=0
        )

    cond = and_(NodeUserUsage.user_id == dbuser.id,
                NodeUserUsage.created_at >= start,
                NodeUserUsage.created_at <= end)

    for v in db.query(NodeUserUsage).filter(cond):
        try:
            usages[v.node_id or 0].used_traffic += v.used_traffic
        except KeyError:
            pass

    return list(usages.values())


def get_users_count(db: Session, status: UserStatus = None, admin: Admin = None) -> int:
    """
    Retrieves the count of users based on status and admin filters.

    Args:
        db (Session): Database session.
        status (UserStatus, optional): Status to filter users by.
        admin (Admin, optional): Admin to filter users by.

    Returns:
        int: Count of users matching the criteria.
    """
    query = db.query(User.id)
    if admin:
        query = query.filter(User.admin == admin)
    if status:
        query = query.filter(User.status == status)
    return query.count()


def create_user(db: Session, user: UserCreate, admin: Admin = None) -> User:
    """
    Creates a new user with provided details.

    Args:
        db (Session): Database session.
        user (UserCreate): User creation details.
        admin (Admin, optional): Admin associated with the user.

    Returns:
        User: The created user object.
    """
    excluded_inbounds_tags = user.excluded_inbounds
    proxies = []
    for proxy_type, settings in user.proxies.items():
        excluded_inbounds = [
            get_or_create_inbound(db, tag) for tag in excluded_inbounds_tags[proxy_type]
        ]
        proxies.append(
            Proxy(type=proxy_type.value,
                  settings=settings.dict(no_obj=True),
                  excluded_inbounds=excluded_inbounds)
        )

    dbuser = User(
        username=user.username,
        proxies=proxies,
        status=user.status,
        data_limit=(user.data_limit or None),
        expire=(user.expire or None),
        admin=admin,
        data_limit_reset_strategy=user.data_limit_reset_strategy,
        note=user.note,
        on_hold_expire_duration=(user.on_hold_expire_duration or None),
        on_hold_timeout=(user.on_hold_timeout or None),
        auto_delete_in_days=user.auto_delete_in_days,
        next_plan=NextPlan(
            data_limit=user.next_plan.data_limit,
            expire=user.next_plan.expire,
            add_remaining_traffic=user.next_plan.add_remaining_traffic,
            fire_on_either=user.next_plan.fire_on_either,
        ) if user.next_plan else None
    )
    db.add(dbuser)
    db.commit()
    db.refresh(dbuser)
    return dbuser


def remove_user(db: Session, dbuser: User) -> User:
    """
    Removes a user from the database.

    Args:
        db (Session): Database session.
        dbuser (User): The user object to be removed.

    Returns:
        User: The removed user object.
    """
    db.delete(dbuser)
    db.commit()
    return dbuser


def remove_users(db: Session, dbusers: List[User]):
    """
    Removes multiple users from the database.

    Args:
        db (Session): Database session.
        dbusers (List[User]): List of user objects to be removed.
    """
    for dbuser in dbusers:
        db.delete(dbuser)
    db.commit()
    return


def update_user(db: Session, dbuser: User, modify: UserModify) -> User:
    """
    Updates a user with new details.

    Args:
        db (Session): Database session.
        dbuser (User): The user object to be updated.
        modify (UserModify): New details for the user.

    Returns:
        User: The updated user object.
    """
    added_proxies: Dict[ProxyTypes, Proxy] = {}
    if modify.proxies:
        for proxy_type, settings in modify.proxies.items():
            dbproxy = db.query(Proxy) \
                .where(Proxy.user == dbuser, Proxy.type == proxy_type) \
                .first()
            if dbproxy:
                dbproxy.settings = settings.dict(no_obj=True)
            else:
                new_proxy = Proxy(type=proxy_type, settings=settings.dict(no_obj=True))
                dbuser.proxies.append(new_proxy)
                added_proxies.update({proxy_type: new_proxy})
        for proxy in dbuser.proxies:
            if proxy.type not in modify.proxies:
                db.delete(proxy)
    if modify.inbounds:
        for proxy_type, tags in modify.excluded_inbounds.items():
            dbproxy = db.query(Proxy) \
                .where(Proxy.user == dbuser, Proxy.type == proxy_type) \
                .first() or added_proxies.get(proxy_type)
            if dbproxy:
                dbproxy.excluded_inbounds = [get_or_create_inbound(db, tag) for tag in tags]

    if modify.status is not None:
        dbuser.status = modify.status

    if modify.data_limit is not None:
        dbuser.data_limit = (modify.data_limit or None)
        if dbuser.status not in (UserStatus.expired, UserStatus.disabled):
            if not dbuser.data_limit or dbuser.used_traffic < dbuser.data_limit:
                if dbuser.status != UserStatus.on_hold:
                    dbuser.status = UserStatus.active

                for percent in sorted(NOTIFY_REACHED_USAGE_PERCENT, reverse=True):
                    if not dbuser.data_limit or (calculate_usage_percent(
                            dbuser.used_traffic, dbuser.data_limit) < percent):
                        reminder = get_notification_reminder(db, dbuser.id, ReminderType.data_usage, threshold=percent)
                        if reminder:
                            delete_notification_reminder(db, reminder)

            else:
                dbuser.status = UserStatus.limited

    if modify.expire is not None:
        dbuser.expire = (modify.expire or None)
        if dbuser.status in (UserStatus.active, UserStatus.expired):
            if not dbuser.expire or dbuser.expire > datetime.utcnow().timestamp():
                dbuser.status = UserStatus.active
                for days_left in sorted(NOTIFY_DAYS_LEFT):
                    if not dbuser.expire or (calculate_expiration_days(
                            dbuser.expire) > days_left):
                        reminder = get_notification_reminder(
                            db, dbuser.id, ReminderType.expiration_date, threshold=days_left)
                        if reminder:
                            delete_notification_reminder(db, reminder)
            else:
                dbuser.status = UserStatus.expired

    if modify.note is not None:
        dbuser.note = modify.note or None

    if modify.data_limit_reset_strategy is not None:
        dbuser.data_limit_reset_strategy = modify.data_limit_reset_strategy.value

    if modify.on_hold_timeout is not None:
        dbuser.on_hold_timeout = modify.on_hold_timeout

    if modify.on_hold_expire_duration is not None:
        dbuser.on_hold_expire_duration = modify.on_hold_expire_duration

    if modify.next_plan is not None:
        dbuser.next_plan = NextPlan(
            data_limit=modify.next_plan.data_limit,
            expire=modify.next_plan.expire,
            add_remaining_traffic=modify.next_plan.add_remaining_traffic,
            fire_on_either=modify.next_plan.fire_on_either,
        )
    elif dbuser.next_plan is not None:
        db.delete(dbuser.next_plan)

    dbuser.edit_at = datetime.utcnow()

    db.commit()
    db.refresh(dbuser)
    return dbuser


def reset_user_data_usage(db: Session, dbuser: User) -> User:
    """
    Resets the data usage of a user and logs the reset.

    Args:
        db (Session): Database session.
        dbuser (User): The user object whose data usage is to be reset.

    Returns:
        User: The updated user object.
    """
    usage_log = UserUsageResetLogs(
        user=dbuser,
        used_traffic_at_reset=dbuser.used_traffic,
    )
    db.add(usage_log)

    dbuser.used_traffic = 0
    dbuser.node_usages.clear()
    if dbuser.status not in (UserStatus.expired or UserStatus.disabled):
        dbuser.status = UserStatus.active.value

    if dbuser.next_plan:
        db.delete(dbuser.next_plan)
        dbuser.next_plan = None
    db.add(dbuser)

    db.commit()
    db.refresh(dbuser)
    return dbuser


def reset_user_by_next(db: Session, dbuser: User) -> User:
    """
    Resets the data usage of a user based on next user.

    Args:
        db (Session): Database session.
        dbuser (User): The user object whose data usage is to be reset.

    Returns:
        User: The updated user object.
    """

    if (dbuser.next_plan is None):
        return

    usage_log = UserUsageResetLogs(
        user=dbuser,
        used_traffic_at_reset=dbuser.used_traffic,
    )
    db.add(usage_log)

    dbuser.node_usages.clear()
    dbuser.status = UserStatus.active.value

    dbuser.data_limit = dbuser.next_plan.data_limit + \
        (0 if dbuser.next_plan.add_remaining_traffic else dbuser.data_limit - dbuser.used_traffic)
    dbuser.expire = dbuser.next_plan.expire

    dbuser.used_traffic = 0
    db.delete(dbuser.next_plan)
    dbuser.next_plan = None
    db.add(dbuser)

    db.commit()
    db.refresh(dbuser)
    return dbuser


def revoke_user_sub(db: Session, dbuser: User) -> User:
    """
    Revokes the subscription of a user and updates proxies settings.

    Args:
        db (Session): Database session.
        dbuser (User): The user object whose subscription is to be revoked.

    Returns:
        User: The updated user object.
    """
    dbuser.sub_revoked_at = datetime.utcnow()

    user = UserResponse.model_validate(dbuser)
    for proxy_type, settings in user.proxies.copy().items():
        settings.revoke()
        user.proxies[proxy_type] = settings
    dbuser = update_user(db, dbuser, user)

    db.commit()
    db.refresh(dbuser)
    return dbuser


def update_user_sub(db: Session, dbuser: User, user_agent: str) -> User:
    """
    Updates the user's subscription details.

    Args:
        db (Session): Database session.
        dbuser (User): The user object whose subscription is to be updated.
        user_agent (str): The user agent string to update.

    Returns:
        User: The updated user object.
    """
    dbuser.sub_updated_at = datetime.utcnow()
    dbuser.sub_last_user_agent = user_agent

    db.commit()
    db.refresh(dbuser)
    return dbuser


def reset_all_users_data_usage(db: Session, admin: Optional[Admin] = None):
    """
    Resets the data usage for all users or users under a specific admin.

    Args:
        db (Session): Database session.
        admin (Optional[Admin]): Admin to filter users by, if any.
    """
    query = get_user_queryset(db)

    if admin:
        query = query.filter(User.admin == admin)

    for dbuser in query.all():
        dbuser.used_traffic = 0
        if dbuser.status not in [UserStatus.on_hold, UserStatus.expired, UserStatus.disabled]:
            dbuser.status = UserStatus.active
        dbuser.usage_logs.clear()
        dbuser.node_usages.clear()
        if dbuser.next_plan:
            db.delete(dbuser.next_plan)
            dbuser.next_plan = None
        db.add(dbuser)

    db.commit()


def disable_all_active_users(db: Session, admin: Optional[Admin] = None):
    """
    Disable all active users or users under a specific admin.

    Args:
        db (Session): Database session.
        admin (Optional[Admin]): Admin to filter users by, if any.
    """
    query = db.query(User).filter(User.status.in_((UserStatus.active, UserStatus.on_hold)))
    if admin:
        query = query.filter(User.admin == admin)

    query.update({User.status: UserStatus.disabled, User.last_status_change: datetime.utcnow()}, synchronize_session=False)

    db.commit()


def activate_all_disabled_users(db: Session, admin: Optional[Admin] = None):
    """
    Activate all disabled users or users under a specific admin.

    Args:
        db (Session): Database session.
        admin (Optional[Admin]): Admin to filter users by, if any.
    """
    query_for_active_users = db.query(User).filter(User.status == UserStatus.disabled)
    query_for_on_hold_users = db.query(User).filter(
        and_(
            User.status == UserStatus.disabled, User.expire.is_(
                None), User.on_hold_expire_duration.isnot(None), User.online_at.is_(None)
        ))
    if admin:
        query_for_active_users = query_for_active_users.filter(User.admin == admin)
        query_for_on_hold_users = query_for_on_hold_users.filter(User.admin == admin)

    query_for_on_hold_users.update(
        {User.status: UserStatus.on_hold, User.last_status_change: datetime.utcnow()}, synchronize_session=False)
    query_for_active_users.update(
        {User.status: UserStatus.active, User.last_status_change: datetime.utcnow()}, synchronize_session=False)

    db.commit()


def autodelete_expired_users(db: Session,
                             include_limited_users: bool = False) -> List[User]:
    """
    Deletes expired (optionally also limited) users whose auto-delete time has passed.

    Args:
        db (Session): Database session
        include_limited_users (bool, optional): Whether to delete limited users as well.
            Defaults to False.

    Returns:
        list[User]: List of deleted users.
    """
    target_status = (
        [UserStatus.expired] if not include_limited_users
        else [UserStatus.expired, UserStatus.limited]
    )

    auto_delete = coalesce(User.auto_delete_in_days, USERS_AUTODELETE_DAYS)

    query = db.query(
        User, auto_delete,  # Use global auto-delete days as fallback
    ).filter(
        auto_delete >= 0,  # Negative values prevent auto-deletion
        User.status.in_(target_status),
    ).options(joinedload(User.admin))

    # TODO: Handle time filter in query itself (NOTE: Be careful with sqlite's strange datetime handling)
    expired_users = [
        user
        for (user, auto_delete) in query
        if user.last_status_change + timedelta(days=auto_delete) <= datetime.utcnow()
    ]

    if expired_users:
        remove_users(db, expired_users)

    return expired_users


def get_all_users_usages(
        db: Session, admin: Admin, start: datetime, end: datetime
) -> List[UserUsageResponse]:
    """
    Retrieves usage data for all users associated with an admin within a specified time range.

    This function calculates the total traffic used by users across different nodes,
    including a "Master" node that represents the main core.

    Args:
        db (Session): Database session for querying.
        admin (Admin): The admin user for which to retrieve user usage data.
        start (datetime): The start date and time of the period to consider.
        end (datetime): The end date and time of the period to consider.

    Returns:
        List[UserUsageResponse]: A list of UserUsageResponse objects, each representing
        the usage data for a specific node or the main core.
    """
    usages = {0: UserUsageResponse(  # Main Core
        node_id=None,
        node_name="Master",
        used_traffic=0
    )}

    for node in db.query(Node).all():
        usages[node.id] = UserUsageResponse(
            node_id=node.id,
            node_name=node.name,
            used_traffic=0
        )

    admin_users = set(user.id for user in get_users(db=db, admins=admin))

    cond = and_(
        NodeUserUsage.created_at >= start,
        NodeUserUsage.created_at <= end,
        NodeUserUsage.user_id.in_(admin_users)
    )

    for v in db.query(NodeUserUsage).filter(cond):
        try:
            usages[v.node_id or 0].used_traffic += v.used_traffic
        except KeyError:
            pass

    return list(usages.values())


def update_user_status(db: Session, dbuser: User, status: UserStatus) -> User:
    """
    Updates a user's status and records the time of change.

    Args:
        db (Session): Database session.
        dbuser (User): The user to update.
        status (UserStatus): The new status.

    Returns:
        User: The updated user object.
    """
    dbuser.status = status
    dbuser.last_status_change = datetime.utcnow()
    db.commit()
    db.refresh(dbuser)
    return dbuser


def set_owner(db: Session, dbuser: User, admin: Admin) -> User:
    """
    Sets the owner (admin) of a user.

    Args:
        db (Session): Database session.
        dbuser (User): The user object whose owner is to be set.
        admin (Admin): The admin to set as owner.

    Returns:
        User: The updated user object.
    """
    dbuser.admin = admin
    db.commit()
    db.refresh(dbuser)
    return dbuser


def start_user_expire(db: Session, dbuser: User) -> User:
    """
    Starts the expiration timer for a user.

    Args:
        db (Session): Database session.
        dbuser (User): The user object whose expiration timer is to be started.

    Returns:
        User: The updated user object.
    """
    expire = int(datetime.utcnow().timestamp()) + dbuser.on_hold_expire_duration
    dbuser.expire = expire
    dbuser.on_hold_expire_duration = None
    dbuser.on_hold_timeout = None
    db.commit()
    db.refresh(dbuser)
    return dbuser


def get_system_usage(db: Session) -> System:
    """
    Retrieves system usage information.

    Args:
        db (Session): Database session.

    Returns:
        System: System usage information.
    """
    return db.query(System).first()


def get_jwt_secret_key(db: Session) -> str:
    """
    Retrieves the JWT secret key.

    Args:
        db (Session): Database session.

    Returns:
        str: JWT secret key.
    """
    return db.query(JWT).first().secret_key


def get_tls_certificate(db: Session) -> TLS:
    """
    Retrieves the TLS certificate.

    Args:
        db (Session): Database session.

    Returns:
        TLS: TLS certificate information.
    """
    return db.query(TLS).first()


def get_admin(db: Session, username: str) -> Admin:
    """
    Retrieves an admin by username.

    Args:
        db (Session): Database session.
        username (str): The username of the admin.

    Returns:
        Admin: The admin object.
    """
    return db.query(Admin).filter(Admin.username == username).first()


def create_admin(db: Session, admin: AdminCreate) -> Admin:
    """
    Creates a new admin in the database.

    Args:
        db (Session): Database session.
        admin (AdminCreate): The admin creation data.

    Returns:
        Admin: The created admin object.
    """
    dbadmin = Admin(
        username=admin.username,
        hashed_password=admin.hashed_password,
        is_sudo=admin.is_sudo,
        telegram_id=admin.telegram_id if admin.telegram_id else None,
        discord_webhook=admin.discord_webhook if admin.discord_webhook else None
    )
    db.add(dbadmin)
    db.commit()
    db.refresh(dbadmin)
    return dbadmin


def update_admin(db: Session, dbadmin: Admin, modified_admin: AdminModify) -> Admin:
    """
    Updates an admin's details.

    Args:
        db (Session): Database session.
        dbadmin (Admin): The admin object to be updated.
        modified_admin (AdminModify): The modified admin data.

    Returns:
        Admin: The updated admin object.
    """
    if modified_admin.is_sudo:
        dbadmin.is_sudo = modified_admin.is_sudo
    if modified_admin.password is not None and dbadmin.hashed_password != modified_admin.hashed_password:
        dbadmin.hashed_password = modified_admin.hashed_password
        dbadmin.password_reset_at = datetime.utcnow()
    if modified_admin.telegram_id:
        dbadmin.telegram_id = modified_admin.telegram_id
    if modified_admin.discord_webhook:
        dbadmin.discord_webhook = modified_admin.discord_webhook

    db.commit()
    db.refresh(dbadmin)
    return dbadmin


def partial_update_admin(db: Session, dbadmin: Admin, modified_admin: AdminPartialModify) -> Admin:
    """
    Partially updates an admin's details.

    Args:
        db (Session): Database session.
        dbadmin (Admin): The admin object to be updated.
        modified_admin (AdminPartialModify): The modified admin data.

    Returns:
        Admin: The updated admin object.
    """
    if modified_admin.is_sudo is not None:
        dbadmin.is_sudo = modified_admin.is_sudo
    if modified_admin.password is not None and dbadmin.hashed_password != modified_admin.hashed_password:
        dbadmin.hashed_password = modified_admin.hashed_password
        dbadmin.password_reset_at = datetime.utcnow()
    if modified_admin.telegram_id is not None:
        dbadmin.telegram_id = modified_admin.telegram_id
    if modified_admin.discord_webhook is not None:
        dbadmin.discord_webhook = modified_admin.discord_webhook

    db.commit()
    db.refresh(dbadmin)
    return dbadmin


def remove_admin(db: Session, dbadmin: Admin) -> Admin:
    """
    Removes an admin from the database.

    Args:
        db (Session): Database session.
        dbadmin (Admin): The admin object to be removed.

    Returns:
        Admin: The removed admin object.
    """
    db.delete(dbadmin)
    db.commit()
    return dbadmin


def get_admin_by_id(db: Session, id: int) -> Admin:
    """
    Retrieves an admin by their ID.

    Args:
        db (Session): Database session.
        id (int): The ID of the admin.

    Returns:
        Admin: The admin object.
    """
    return db.query(Admin).filter(Admin.id == id).first()


def get_admin_by_telegram_id(db: Session, telegram_id: int) -> Admin:
    """
    Retrieves an admin by their Telegram ID.

    Args:
        db (Session): Database session.
        telegram_id (int): The Telegram ID of the admin.

    Returns:
        Admin: The admin object.
    """
    return db.query(Admin).filter(Admin.telegram_id == telegram_id).first()


def get_admins(db: Session,
               offset: Optional[int] = None,
               limit: Optional[int] = None,
               username: Optional[str] = None) -> List[Admin]:
    """
    Retrieves a list of admins with optional filters and pagination.

    Args:
        db (Session): Database session.
        offset (Optional[int]): The number of records to skip (for pagination).
        limit (Optional[int]): The maximum number of records to return.
        username (Optional[str]): The username to filter by.

    Returns:
        List[Admin]: A list of admin objects.
    """
    query = db.query(Admin)
    if username:
        query = query.filter(Admin.username.ilike(f'%{username}%'))
    if offset:
        query = query.offset(offset)
    if limit:
        query = query.limit(limit)
    return query.all()


def reset_admin_usage(db: Session, dbadmin: Admin) -> int:
    """
    Retrieves an admin's usage by their username.
    Args:
        db (Session): Database session.
        dbadmin (Admin): The admin object to be updated.
    Returns:
        Admin: The updated admin.
    """
    if (dbadmin.users_usage == 0):
        return dbadmin

    usage_log = AdminUsageLogs(
        admin=dbadmin,
        used_traffic_at_reset=dbadmin.users_usage
    )
    db.add(usage_log)
    dbadmin.users_usage = 0

    db.commit()
    db.refresh(dbadmin)
    return dbadmin


def create_user_template(db: Session, user_template: UserTemplateCreate) -> UserTemplate:
    """
    Creates a new user template in the database.

    Args:
        db (Session): Database session.
        user_template (UserTemplateCreate): The user template creation data.

    Returns:
        UserTemplate: The created user template object.
    """
    inbound_tags: List[str] = []
    for _, i in user_template.inbounds.items():
        inbound_tags.extend(i)
    dbuser_template = UserTemplate(
        name=user_template.name,
        data_limit=user_template.data_limit,
        expire_duration=user_template.expire_duration,
        username_prefix=user_template.username_prefix,
        username_suffix=user_template.username_suffix,
        inbounds=db.query(ProxyInbound).filter(ProxyInbound.tag.in_(inbound_tags)).all()
    )
    db.add(dbuser_template)
    db.commit()
    db.refresh(dbuser_template)
    return dbuser_template


def update_user_template(
        db: Session, dbuser_template: UserTemplate, modified_user_template: UserTemplateModify) -> UserTemplate:
    """
    Updates a user template's details.

    Args:
        db (Session): Database session.
        dbuser_template (UserTemplate): The user template object to be updated.
        modified_user_template (UserTemplateModify): The modified user template data.

    Returns:
        UserTemplate: The updated user template object.
    """
    if modified_user_template.name is not None:
        dbuser_template.name = modified_user_template.name
    if modified_user_template.data_limit is not None:
        dbuser_template.data_limit = modified_user_template.data_limit
    if modified_user_template.expire_duration is not None:
        dbuser_template.expire_duration = modified_user_template.expire_duration
    if modified_user_template.username_prefix is not None:
        dbuser_template.username_prefix = modified_user_template.username_prefix
    if modified_user_template.username_suffix is not None:
        dbuser_template.username_suffix = modified_user_template.username_suffix

    if modified_user_template.inbounds:
        inbound_tags: List[str] = []
        for _, i in modified_user_template.inbounds.items():
            inbound_tags.extend(i)
        dbuser_template.inbounds = db.query(ProxyInbound).filter(ProxyInbound.tag.in_(inbound_tags)).all()

    db.commit()
    db.refresh(dbuser_template)
    return dbuser_template


def remove_user_template(db: Session, dbuser_template: UserTemplate):
    """
    Removes a user template from the database.

    Args:
        db (Session): Database session.
        dbuser_template (UserTemplate): The user template object to be removed.
    """
    db.delete(dbuser_template)
    db.commit()


def get_user_template(db: Session, user_template_id: int) -> UserTemplate:
    """
    Retrieves a user template by its ID.

    Args:
        db (Session): Database session.
        user_template_id (int): The ID of the user template.

    Returns:
        UserTemplate: The user template object.
    """
    return db.query(UserTemplate).filter(UserTemplate.id == user_template_id).first()


def get_user_templates(
        db: Session, offset: Union[int, None] = None, limit: Union[int, None] = None) -> List[UserTemplate]:
    """
    Retrieves a list of user templates with optional pagination.

    Args:
        db (Session): Database session.
        offset (Union[int, None]): The number of records to skip (for pagination).
        limit (Union[int, None]): The maximum number of records to return.

    Returns:
        List[UserTemplate]: A list of user template objects.
    """
    dbuser_templates = db.query(UserTemplate)
    if offset:
        dbuser_templates = dbuser_templates.offset(offset)
    if limit:
        dbuser_templates = dbuser_templates.limit(limit)

    return dbuser_templates.all()


def get_node(db: Session, name: str) -> Optional[Node]:
    """
    Retrieves a node by its name.

    Args:
        db (Session): The database session.
        name (str): The name of the node to retrieve.

    Returns:
        Optional[Node]: The Node object if found, None otherwise.
    """
    return db.query(Node).filter(Node.name == name).first()


def get_node_by_id(db: Session, node_id: int) -> Optional[Node]:
    """
    Retrieves a node by its ID.

    Args:
        db (Session): The database session.
        node_id (int): The ID of the node to retrieve.

    Returns:
        Optional[Node]: The Node object if found, None otherwise.
    """
    return db.query(Node).filter(Node.id == node_id).first()


def get_nodes(db: Session,
              status: Optional[Union[NodeStatus, list]] = None,
              enabled: bool = None) -> List[Node]:
    """
    Retrieves nodes based on optional status and enabled filters.

    Args:
        db (Session): The database session.
        status (Optional[Union[NodeStatus, list]]): The status or list of statuses to filter by.
        enabled (bool): If True, excludes disabled nodes.

    Returns:
        List[Node]: A list of Node objects matching the criteria.
    """
    query = db.query(Node)

    if status:
        if isinstance(status, list):
            query = query.filter(Node.status.in_(status))
        else:
            query = query.filter(Node.status == status)

    if enabled:
        query = query.filter(Node.status != NodeStatus.disabled)

    return query.all()


def get_nodes_usage(db: Session, start: datetime, end: datetime) -> List[NodeUsageResponse]:
    """
    Retrieves usage data for all nodes within a specified time range.

    Args:
        db (Session): The database session.
        start (datetime): The start time of the usage period.
        end (datetime): The end time of the usage period.

    Returns:
        List[NodeUsageResponse]: A list of NodeUsageResponse objects containing usage data.
    """
    usages = {0: NodeUsageResponse(  # Main Core
        node_id=None,
        node_name="Master",
        uplink=0,
        downlink=0
    )}

    for node in db.query(Node).all():
        usages[node.id] = NodeUsageResponse(
            node_id=node.id,
            node_name=node.name,
            uplink=0,
            downlink=0
        )

    cond = and_(NodeUsage.created_at >= start, NodeUsage.created_at <= end)

    for v in db.query(NodeUsage).filter(cond):
        try:
            usages[v.node_id or 0].uplink += v.uplink
            usages[v.node_id or 0].downlink += v.downlink
        except KeyError:
            pass

    return list(usages.values())


def create_node(db: Session, node: NodeCreate) -> Node:
    """
    Creates a new node in the database.

    Args:
        db (Session): The database session.
        node (NodeCreate): The node creation model containing node details.

    Returns:
        Node: The newly created Node object.
    """
    dbnode = Node(name=node.name,
                  address=node.address,
                  port=node.port,
                  api_port=node.api_port)

    db.add(dbnode)
    db.commit()
    db.refresh(dbnode)
    return dbnode


def remove_node(db: Session, dbnode: Node) -> Node:
    """
    Removes a node from the database.

    Args:
        db (Session): The database session.
        dbnode (Node): The Node object to be removed.

    Returns:
        Node: The removed Node object.
    """
    db.delete(dbnode)
    db.commit()
    return dbnode


def update_node(db: Session, dbnode: Node, modify: NodeModify) -> Node:
    """
    Updates an existing node with new information.

    Args:
        db (Session): The database session.
        dbnode (Node): The Node object to be updated.
        modify (NodeModify): The modification model containing updated node details.

    Returns:
        Node: The updated Node object.
    """
    if modify.name is not None:
        dbnode.name = modify.name

    if modify.address is not None:
        dbnode.address = modify.address

    if modify.port is not None:
        dbnode.port = modify.port

    if modify.api_port is not None:
        dbnode.api_port = modify.api_port

    if modify.status is NodeStatus.disabled:
        dbnode.status = modify.status
        dbnode.xray_version = None
        dbnode.message = None
    else:
        dbnode.status = NodeStatus.connecting

    if modify.usage_coefficient:
        dbnode.usage_coefficient = modify.usage_coefficient

    db.commit()
    db.refresh(dbnode)
    return dbnode


def update_node_status(db: Session, dbnode: Node, status: NodeStatus, message: str = None, version: str = None) -> Node:
    """
    Updates the status of a node.

    Args:
        db (Session): The database session.
        dbnode (Node): The Node object to be updated.
        status (NodeStatus): The new status of the node.
        message (str, optional): A message associated with the status update.
        version (str, optional): The version of the node software.

    Returns:
        Node: The updated Node object.
    """
    dbnode.status = status
    dbnode.message = message
    dbnode.xray_version = version
    dbnode.last_status_change = datetime.utcnow()
    db.commit()
    db.refresh(dbnode)
    return dbnode


def create_notification_reminder(
        db: Session, reminder_type: ReminderType, expires_at: datetime, user_id: int, threshold: Optional[int] = None) -> NotificationReminder:
    """
    Creates a new notification reminder.

    Args:
        db (Session): The database session.
        reminder_type (ReminderType): The type of reminder.
        expires_at (datetime): The expiration time of the reminder.
        user_id (int): The ID of the user associated with the reminder.
        threshold (Optional[int]): The threshold value to check for (e.g., days left or usage percent).

    Returns:
        NotificationReminder: The newly created NotificationReminder object.
    """
    reminder = NotificationReminder(type=reminder_type, expires_at=expires_at, user_id=user_id)
    if threshold is not None:
        reminder.threshold = threshold
    db.add(reminder)
    db.commit()
    db.refresh(reminder)
    return reminder


def get_notification_reminder(
        db: Session, user_id: int, reminder_type: ReminderType, threshold: Optional[int] = None
) -> Union[NotificationReminder, None]:
    """
    Retrieves a notification reminder for a user.

    Args:
        db (Session): The database session.
        user_id (int): The ID of the user.
        reminder_type (ReminderType): The type of reminder to retrieve.
        threshold (Optional[int]): The threshold value to check for (e.g., days left or usage percent).

    Returns:
        Union[NotificationReminder, None]: The NotificationReminder object if found and not expired, None otherwise.
    """
    query = db.query(NotificationReminder).filter(
        NotificationReminder.user_id == user_id,
        NotificationReminder.type == reminder_type
    )

    # If a threshold is provided, filter for reminders with this threshold
    if threshold is not None:
        query = query.filter(NotificationReminder.threshold == threshold)

    reminder = query.first()

    if reminder is None:
        return None

    # Check if the reminder has expired
    if reminder.expires_at and reminder.expires_at < datetime.utcnow():
        db.delete(reminder)
        db.commit()
        return None

    return reminder


def delete_notification_reminder_by_type(
        db: Session, user_id: int, reminder_type: ReminderType, threshold: Optional[int] = None
) -> None:
    """
    Deletes a notification reminder for a user based on the reminder type and optional threshold.

    Args:
        db (Session): The database session.
        user_id (int): The ID of the user.
        reminder_type (ReminderType): The type of reminder to delete.
        threshold (Optional[int]): The threshold to delete (e.g., days left or usage percent). If not provided, deletes all reminders of that type.
    """
    stmt = delete(NotificationReminder).where(
        NotificationReminder.user_id == user_id,
        NotificationReminder.type == reminder_type
    )

    # If a threshold is provided, include it in the filter
    if threshold is not None:
        stmt = stmt.where(NotificationReminder.threshold == threshold)

    db.execute(stmt)
    db.commit()


def delete_notification_reminder(db: Session, dbreminder: NotificationReminder) -> None:
    """
    Deletes a specific notification reminder.

    Args:
        db (Session): The database session.
        dbreminder (NotificationReminder): The NotificationReminder object to delete.
    """
    db.delete(dbreminder)
    db.commit()
    return


def count_online_users(db: Session, hours: int = 24):
    twenty_four_hours_ago = datetime.utcnow() - timedelta(hours=hours)
    query = db.query(func.count(User.id)).filter(User.online_at.isnot(
        None), User.online_at >= twenty_four_hours_ago)
    return query.scalar()


# ---------------------------------------------------------------------------
# Notification schedulers (push-statistics webhooks)
# ---------------------------------------------------------------------------

def get_notification_schedulers(db: Session) -> List[NotificationScheduler]:
    """Return all configured push-statistics schedulers."""
    return db.query(NotificationScheduler).order_by(NotificationScheduler.id).all()


def get_notification_scheduler(db: Session, scheduler_id: int) -> Optional[NotificationScheduler]:
    """Return a single scheduler by its id (or None)."""
    return db.query(NotificationScheduler).filter(
        NotificationScheduler.id == scheduler_id
    ).first()


def create_notification_scheduler(
    db: Session, scheduler: NotificationSchedulerCreate
) -> NotificationScheduler:
    """Create a new push-statistics scheduler."""
    dbscheduler = NotificationScheduler(
        name=scheduler.name,
        webhook_url=scheduler.webhook_url,
        secret_key=scheduler.secret_key or None,
        interval=scheduler.interval,
        is_enabled=scheduler.is_enabled,
        include_users=scheduler.include_users,
        include_online=scheduler.include_online,
        include_online_keys=scheduler.include_online_keys,
        online_interval=scheduler.online_interval,
        last_status="pending" if scheduler.is_enabled else None,
    )
    db.add(dbscheduler)
    db.commit()
    db.refresh(dbscheduler)
    return dbscheduler


def update_notification_scheduler(
    db: Session,
    dbscheduler: NotificationScheduler,
    modify: NotificationSchedulerModify,
) -> NotificationScheduler:
    """Partially update an existing scheduler."""
    data = modify.model_dump(exclude_unset=True)
    for field in ("name", "webhook_url", "interval", "is_enabled", "include_users",
                  "include_online", "include_online_keys", "online_interval"):
        if field in data and data[field] is not None:
            setattr(dbscheduler, field, data[field])
    if "secret_key" in data:
        dbscheduler.secret_key = data["secret_key"] or None

    db.commit()
    db.refresh(dbscheduler)
    return dbscheduler


def delete_notification_scheduler(db: Session, dbscheduler: NotificationScheduler) -> None:
    """Delete a scheduler."""
    db.delete(dbscheduler)
    db.commit()


def record_notification_scheduler_run(
    db: Session,
    scheduler_id: int,
    success: bool,
    status_code: Optional[int] = None,
    error: Optional[str] = None,
) -> None:
    """Persist the outcome of a push attempt for a scheduler."""
    dbscheduler = get_notification_scheduler(db, scheduler_id)
    if not dbscheduler:
        return
    dbscheduler.last_run_at = datetime.utcnow()
    dbscheduler.last_status = "success" if success else "failed"
    dbscheduler.last_status_code = status_code
    dbscheduler.last_error = (error or None) if not success else None
    dbscheduler.total_runs = (dbscheduler.total_runs or 0) + 1
    if not success:
        dbscheduler.failed_runs = (dbscheduler.failed_runs or 0) + 1
    db.commit()


def get_online_candidates(db: Session, since: datetime, statuses) -> list:
    """Keys in `statuses` with activity since `since`, with the columns the
    online rules read (`app/utils/online_metrics.py`)."""
    return db.query(
        User.username,
        User.status,
        User.online_at,
        User.last_status_change,
        User.edit_at,
        User.expire,
        User.data_limit,
        User.used_traffic,
        User.sub_revoked_at,
        User.on_hold_timeout,
    ).filter(
        User.status.in_(statuses),
        or_(User.online_at >= since,
            User.last_status_change >= since,
            User.edit_at >= since),
    ).all()


def get_usernames_active_since(db: Session, since: datetime, statuses) -> List[str]:
    """Names of keys with traffic since `since` in any status, plus keys in
    `statuses` edited or re-statused since then."""
    rows = db.query(User.username).filter(or_(
        User.online_at >= since,
        and_(User.status.in_(statuses),
             or_(User.last_status_change >= since, User.edit_at >= since)),
    )).all()
    return [r[0] for r in rows]


def count_users_created_since(db: Session, since: datetime) -> int:
    return int(
        db.query(func.count(User.id)).filter(User.created_at >= since).scalar() or 0
    )


# ---------------------------------------------------------------------------
# Traffic-anomaly monitor (settings + webhook targets)
# ---------------------------------------------------------------------------

def get_anomaly_settings(db: Session) -> AnomalySettings:
    """Return the monitor settings, creating the default row on first use."""
    settings = db.query(AnomalySettings).order_by(AnomalySettings.id).first()
    if settings is None:
        settings = AnomalySettings()
        db.add(settings)
        db.commit()
        db.refresh(settings)
    return settings


def update_anomaly_settings(
    db: Session, modify: AnomalySettingsModify
) -> AnomalySettings:
    """Partially update the monitor settings."""
    settings = get_anomaly_settings(db)
    data = modify.model_dump(exclude_unset=True)
    for field, value in data.items():
        if value is not None:
            setattr(settings, field, value)

    # the window must be able to hold at least one sample
    if settings.window_seconds < settings.sample_interval:
        settings.window_seconds = settings.sample_interval

    db.commit()
    db.refresh(settings)
    return settings


def get_anomaly_schedulers(db: Session) -> List[AnomalyScheduler]:
    """Return all configured anomaly webhook targets."""
    return db.query(AnomalyScheduler).order_by(AnomalyScheduler.id).all()


def get_anomaly_scheduler(db: Session, scheduler_id: int) -> Optional[AnomalyScheduler]:
    """Return a single anomaly webhook target by its id (or None)."""
    return db.query(AnomalyScheduler).filter(
        AnomalyScheduler.id == scheduler_id
    ).first()


def create_anomaly_scheduler(
    db: Session, scheduler: AnomalySchedulerCreate
) -> AnomalyScheduler:
    """Create a new anomaly webhook target."""
    dbscheduler = AnomalyScheduler(
        name=scheduler.name,
        webhook_url=scheduler.webhook_url,
        secret_key=scheduler.secret_key or None,
        interval=scheduler.interval,
        is_enabled=scheduler.is_enabled,
        min_severity=scheduler.min_severity,
        send_empty=scheduler.send_empty,
        last_status="pending" if scheduler.is_enabled else None,
    )
    db.add(dbscheduler)
    db.commit()
    db.refresh(dbscheduler)
    return dbscheduler


def update_anomaly_scheduler(
    db: Session,
    dbscheduler: AnomalyScheduler,
    modify: AnomalySchedulerModify,
) -> AnomalyScheduler:
    """Partially update an existing anomaly webhook target."""
    data = modify.model_dump(exclude_unset=True)
    for field in ("name", "webhook_url", "interval", "is_enabled",
                  "min_severity", "send_empty"):
        if field in data and data[field] is not None:
            setattr(dbscheduler, field, data[field])
    if "secret_key" in data:
        dbscheduler.secret_key = data["secret_key"] or None

    db.commit()
    db.refresh(dbscheduler)
    return dbscheduler


def delete_anomaly_scheduler(db: Session, dbscheduler: AnomalyScheduler) -> None:
    """Delete an anomaly webhook target."""
    db.delete(dbscheduler)
    db.commit()


def record_anomaly_scheduler_run(
    db: Session,
    scheduler_id: int,
    success: bool,
    status_code: Optional[int] = None,
    error: Optional[str] = None,
    anomalies_sent: int = 0,
) -> None:
    """Persist the outcome of an anomaly push attempt."""
    dbscheduler = get_anomaly_scheduler(db, scheduler_id)
    if not dbscheduler:
        return
    dbscheduler.last_run_at = datetime.utcnow()
    dbscheduler.last_status = "success" if success else "failed"
    dbscheduler.last_status_code = status_code
    dbscheduler.last_error = (error or None) if not success else None
    dbscheduler.total_runs = (dbscheduler.total_runs or 0) + 1
    if not success:
        dbscheduler.failed_runs = (dbscheduler.failed_runs or 0) + 1
    if success and anomalies_sent:
        dbscheduler.total_anomalies_sent = (
            dbscheduler.total_anomalies_sent or 0
        ) + anomalies_sent
    db.commit()


def get_users_traffic(db: Session, user_ids: List[int]) -> Dict[int, int]:
    """Cumulative `used_traffic` for the given users, keyed by id.

    Chunked so the IN list stays well below SQLite's variable limit.
    """
    traffic: Dict[int, int] = {}
    for start in range(0, len(user_ids), 500):
        chunk = user_ids[start:start + 500]
        rows = db.query(User.id, User.used_traffic).filter(User.id.in_(chunk)).all()
        for user_id, used in rows:
            traffic[user_id] = int(used or 0)
    return traffic


def get_recently_online_users(
    db: Session, since: datetime, limit: int = 100
) -> List[Tuple[int, str, int]]:
    """(id, username, used_traffic) of users seen online since `since`."""
    rows = db.query(User.id, User.username, User.used_traffic).filter(
        User.online_at.isnot(None), User.online_at >= since
    ).limit(limit).all()
    return [(r[0], r[1], int(r[2] or 0)) for r in rows]


def get_anomaly_clients(db: Session, usernames: List[str]) -> Dict[str, dict]:
    """Client details for reported users, keyed by username.

    One query for the users plus one aggregate for their reset logs — the
    reported set is normally a handful of rows.
    """
    if not usernames:
        return {}

    rows = db.query(
        User.id,
        User.username,
        User.status,
        User.used_traffic,
        User.data_limit,
        User.data_limit_reset_strategy,
        User.expire,
        User.online_at,
        User.created_at,
        User.sub_updated_at,
        User.sub_last_user_agent,
        User.note,
        User.admin_id,
    ).filter(User.username.in_(usernames[:500])).all()

    user_ids = [r.id for r in rows]
    reseted = dict(
        db.query(UserUsageResetLogs.user_id,
                 func.sum(UserUsageResetLogs.used_traffic_at_reset))
        .filter(UserUsageResetLogs.user_id.in_(user_ids))
        .group_by(UserUsageResetLogs.user_id)
        .all()
    ) if user_ids else {}
    admins = dict(db.query(Admin.id, Admin.username).all())

    clients = {}
    for r in rows:
        used = int(r.used_traffic or 0)
        clients[r.username] = {
            "user_id": r.id,
            "username": r.username,
            "status": r.status.value if hasattr(r.status, "value") else str(r.status),
            "used_traffic": used,
            "lifetime_used_traffic": used + int(reseted.get(r.id, 0) or 0),
            "data_limit": int(r.data_limit) if r.data_limit is not None else None,
            "data_limit_reset_strategy": (
                r.data_limit_reset_strategy.value
                if hasattr(r.data_limit_reset_strategy, "value")
                else (str(r.data_limit_reset_strategy)
                      if r.data_limit_reset_strategy else None)
            ),
            "expire": r.expire,
            "online_at": r.online_at,
            "created_at": r.created_at,
            "sub_updated_at": r.sub_updated_at,
            "sub_last_user_agent": r.sub_last_user_agent,
            "note": r.note,
            "admin": admins.get(r.admin_id),
        }
    return clients


# ---------------------------------------------------------------------------
# Blacklist (per-user bandwidth caps)
# ---------------------------------------------------------------------------

def get_blacklist_entries(db: Session) -> List[BlacklistUser]:
    """Every cap, with its user loaded — the list the dashboard shows."""
    return (
        db.query(BlacklistUser)
        .options(joinedload(BlacklistUser.user))
        .order_by(BlacklistUser.id)
        .all()
    )


def get_blacklist_entry(db: Session, user_id: int) -> Optional[BlacklistUser]:
    """The cap of one user, or None when the user is not capped."""
    return (
        db.query(BlacklistUser)
        .options(joinedload(BlacklistUser.user))
        .filter(BlacklistUser.user_id == user_id)
        .first()
    )


def get_active_blacklist(db: Session) -> List[Tuple[int, str, int, Optional[datetime]]]:
    """(user_id, username, limit_mbps, expires_at) of the caps to install.

    Disabled entries and users that cannot pass traffic anyway are left out,
    so the reconciler never installs a rule nothing can hit. Expiry is handed
    back rather than filtered here: the caller drops the caps whose time is up
    and only then pays for the delete.
    """
    rows = (
        db.query(
            BlacklistUser.user_id,
            User.username,
            BlacklistUser.limit_mbps,
            BlacklistUser.expires_at,
        )
        .join(User, User.id == BlacklistUser.user_id)
        .filter(
            BlacklistUser.is_enabled.is_(True),
            User.status.in_((UserStatus.active, UserStatus.on_hold)),
        )
        .all()
    )
    return [(row[0], row[1], int(row[2]), row[3]) for row in rows]


def create_blacklist_entry(
    db: Session,
    dbuser: User,
    limit_mbps: int,
    is_enabled: bool = True,
    reason: Optional[str] = None,
) -> BlacklistUser:
    """Cap a user's bandwidth."""
    entry = BlacklistUser(
        user_id=dbuser.id,
        limit_mbps=limit_mbps,
        is_enabled=is_enabled,
        reason=reason or None,
    )
    db.add(entry)
    db.commit()
    db.refresh(entry)
    return entry


def update_blacklist_entry(
    db: Session, entry: BlacklistUser, modify: BlacklistEntryModify
) -> BlacklistUser:
    """Partially update a cap.

    Editing a cap the anomaly monitor installed makes it the operator's: it
    stops expiring and the monitor will not touch it again. Anything else
    would let the automation undo a decision made by hand.
    """
    data = modify.model_dump(exclude_unset=True)
    for field in ("limit_mbps", "is_enabled"):
        if data.get(field) is not None:
            setattr(entry, field, data[field])
    if "reason" in data:
        entry.reason = data["reason"] or None

    entry.source = "manual"
    entry.expires_at = None

    db.commit()
    db.refresh(entry)
    return entry


def remove_blacklist_entry(db: Session, entry: BlacklistUser) -> None:
    """Lift a cap. Deleting the user does the same through the relationship."""
    db.delete(entry)
    db.commit()


def upsert_anomaly_throttle(
    db: Session,
    user_id: int,
    limit_mbps: int,
    duration_seconds: int,
    reason: Optional[str] = None,
) -> Tuple[Optional[BlacklistUser], str]:
    """Cap an offender for a while. Returns the entry and what happened.

    Outcomes: `created`, `extended` (an automatic cap was prolonged from now),
    `manual` (an operator's cap is already in place and is left alone) and
    `missing` (the user is gone).
    """
    expires_at = datetime.utcnow() + timedelta(seconds=duration_seconds)
    entry = (
        db.query(BlacklistUser)
        .filter(BlacklistUser.user_id == user_id)
        .first()
    )

    if entry is not None:
        if entry.source != "anomaly":
            return entry, "manual"
        entry.expires_at = expires_at
        # the monitor owns this row, so a cap changed in the settings applies
        # to the offenders it is already holding
        entry.limit_mbps = limit_mbps
        entry.is_enabled = True
        if reason:
            entry.reason = reason
        db.commit()
        db.refresh(entry)
        return entry, "extended"

    if not db.query(User.id).filter(User.id == user_id).first():
        return None, "missing"

    entry = BlacklistUser(
        user_id=user_id,
        limit_mbps=limit_mbps,
        is_enabled=True,
        reason=reason or None,
        source="anomaly",
        expires_at=expires_at,
    )
    db.add(entry)
    db.commit()
    db.refresh(entry)
    return entry, "created"


def count_anomaly_throttles(db: Session) -> int:
    """How many caps the anomaly monitor is holding right now."""
    return (
        db.query(func.count(BlacklistUser.id))
        .filter(BlacklistUser.source == "anomaly")
        .scalar()
    ) or 0


def expire_anomaly_throttles(db: Session) -> List[str]:
    """Lift the automatic caps whose time is up; returns their usernames."""
    expired = (
        db.query(BlacklistUser)
        .options(joinedload(BlacklistUser.user))
        .filter(
            BlacklistUser.source == "anomaly",
            BlacklistUser.expires_at.isnot(None),
            BlacklistUser.expires_at <= datetime.utcnow(),
        )
        .all()
    )
    if not expired:
        return []

    names = [entry.user.username for entry in expired if entry.user]
    for entry in expired:
        db.delete(entry)
    db.commit()
    return names


# ---------------------------------------------------------------------------
# Bandwidth settings (the panel-wide cap every address gets on its own)
# ---------------------------------------------------------------------------

def get_bandwidth_settings(db: Session) -> BandwidthSettings:
    """Return the panel-wide limits, creating the default row on first use."""
    settings = db.query(BandwidthSettings).order_by(BandwidthSettings.id).first()
    if settings is None:
        settings = BandwidthSettings()
        db.add(settings)
        db.commit()
        db.refresh(settings)
    return settings


def update_bandwidth_settings(
    db: Session, modify: GlobalLimitModify
) -> BandwidthSettings:
    """Partially update the panel-wide limits."""
    settings = get_bandwidth_settings(db)
    for field, value in modify.model_dump(exclude_unset=True).items():
        if value is not None:
            setattr(settings, field, value)

    db.commit()
    db.refresh(settings)
    return settings
