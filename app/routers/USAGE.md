# `app/routers` — HTTP API

Все роуты монтируются в `api_router` → `app.include_router` в
`app/__init__.py`. Префикс админки обычно `/api/...`; подписки — отдельно
(`subscription.py`, путь из `XRAY_SUBSCRIPTION_PATH`).

| Файл | Зона |
|---|---|
| `admin.py` | админы, токен |
| `user.py` / `user_template.py` | пользователи и шаблоны |
| `node.py` / `core.py` / `system.py` | ноды, ядро Xray, система |
| `subscription.py` | выдача клиентских конфигов |
| `notification.py` | event-webhooks **и** CRUD push-scheduler'ов |
| `anomaly.py` | настройки детектора аномалий, его вебхуки, live-отчёт |
| `blacklist.py` | лимиты канала: на отдельного пользователя и общий на каждый адрес |
| `home.py` | корень / редиректы |

Новый эндпоинт: роутер → pydantic в `app/models` → crud в `app/db/crud.py`.
Push management API подробно — корневой `USAGE-ADD-PUSH.md`, API аномалий —
`USAGE-ANOMALY.md`.

`GET /api/notification/metrics/online` (sudo) — блок `online` без push'а,
для монитора, который опрашивает панели. Кэш общий с push'ами
(`PUSH_METRICS_CACHE_TTL`); `preview` и `trigger` считают заново.

`/api/anomaly/*` требует sudo-админа. `GET /report` — read-only: не двигает
счётчики подряд-срабатываний и cooldown'ы, поэтому его можно опрашивать не
влияя на то, что уйдёт в вебхуки.

`/api/blacklist/*` тоже sudo-only. Записи адресуются **именем пользователя**,
а не id записи — так эндпоинты совпадают по форме с `/api/user/{username}`.
В ответе, кроме полей таблицы, живое состояние ядра (`active_ips`,
`shaped_bytes`, `dropped_packets`); мутации не ждут `tc`, а ставят задачу
синхронизации. Контракт — `USAGE-BLACKLIST.md`.

Общий лимит (каждому адресу по `global_mbps`) — там же:
`GET`/`PUT /api/blacklist/settings`, плюс блок `status.global_limit` в
`GET /api/blacklist` и `GET /api/blacklist/status`. `/settings` объявлен **до**
`/{username}`, иначе путь съел бы маршрут пользователя.
