# `cli` — Marzban CLI

Точка входа: корневой `marzban-cli.py` (Typer). Подкоманды — модули в
`cli/`. Для Sauce добавлены management push-scheduler'ов
(`cli/notification.py`): create/list/update/delete/test deliver, блок
`online` (`--include-online`, `--online-keys`, `--online-interval`, команда
`online [--keys]`) — и
мониторинг аномалий (`cli/anomaly.py`): settings/configure/enable/disable/
report + CRUD вебхуков (включая авто-замедление нарушителей — флаги
`--throttle*` у `configure`).

```bash
python marzban-cli.py --help
python marzban-cli.py notification --help
python marzban-cli.py anomaly --help
```

CLI ходит в ту же БД/логику, что и API; это не отдельный сервис.

Исключение — окно детектора аномалий: оно живёт в памяти процесса панели,
поэтому `anomaly report` и `anomaly send-now` из CLI видят пустое окно.
Настройки править из CLI можно, живую картину смотреть — только через API
или дашборд.

`notification online` такого ограничения не имеет: блок считается прямо из
БД, память процесса панели ему не нужна.
