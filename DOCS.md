# Sauceban — Документация по командам

Базовый формат вызова:

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- <команда> [опции]
```

> Скрипт передаётся по конвейеру, а не через `bash -c "$(curl …)" @`. Linux
> ограничивает **один аргумент** 128 КБ (`MAX_ARG_STRLEN`), независимо от
> `ARG_MAX`, а `sauceme.sh` этот размер перерос — старая форма падает с
> `Argument list too long` на любой команде.

Если скрипт уже установлен локально (через `install-script`), можно использовать короткий формат:

```bash
marzban <команда> [опции]
```

---

## Содержание

- [install](#install) — Установка Marzban
- [update](#update) — Обновление до последней версии
- [uninstall](#uninstall) — Удаление Marzban
- [up](#up) — Запуск сервисов
- [down](#down) — Остановка сервисов
- [restart](#restart) — Перезапуск сервисов
- [status](#status) — Проверка статуса
- [logs](#logs) — Просмотр логов
- [cli](#cli) — Marzban CLI
- [backup](#backup) — Ручной бэкап
- [backup-service](#backup-service) — Автобэкап в Telegram
- [core-update](#core-update) — Обновление Xray-core
- [gomemlimit](#gomemlimit) — Лимит памяти Go у ядра Xray (GOMEMLIMIT)
- [migrate](#migrate) — Миграция между источниками (image / build)
- [tblocker](#tblocker) — Установка Xray Torrent Blocker
- [tblocker-config](#tblocker-config) — Управление конфигурацией tblocker
- [log-clean](#log-clean) — Очистка access-лога по расписанию
- [update-html](#update-html) — Обновление кастомных HTML-шаблонов
- [fix-acme](#fix-acme) — Исправление volume acme.sh в docker-compose
- [fix-xray-json](#fix-xray-json) — Лишние скобки в xray_config.json и перезапуск
- [fix-limiter](#fix-limiter) — Выдать контейнеру NET_ADMIN для лимитов канала
- [fix-setuptools](#fix-setuptools) — Убрать из лога предупреждение о pkg_resources
- [edit](#edit) — Редактирование docker-compose.yml
- [edit-env](#edit-env) — Редактирование .env
- [install-script](#install-script) — Установка скрипта marzban

---

## install

Установка Marzban с нуля. Автоматически установит Docker, зависимости, создаст конфигурацию и запустит контейнеры.

**Базовая установка (SQLite, latest):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- install
```

**Установка с MariaDB:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- install --database mariadb
```

**Установка с MySQL и заданным паролем БД:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- install --database mysql --db-password MySecurePass123
```

**Установка с указанием версии:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- install --version v0.5.2
```

**Установка dev-версии:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- install --dev
```

**Полностью автоматическая установка (для автоматизации):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- install \
  --database mariadb \
  --db-password MySecurePass123 \
  --sudo-username admin \
  --sudo-password AdminPass456
```

| Опция | Описание |
|---|---|
| `--database <sqlite\|mariadb\|mysql>` | Тип базы данных (по умолчанию: `sqlite`) |
| `--db-password <пароль>` | Пароль для пользователя БД (если не указан — сгенерируется автоматически) |
| `--sudo-username <имя>` | Имя суперпользователя Marzban |
| `--sudo-password <пароль>` | Пароль суперпользователя Marzban |
| `--version <vX.Y.Z>` | Конкретная версия для установки |
| `--dev` | Установить dev-версию (нельзя использовать вместе с `--version`) |

---

## update

Обновление Marzban до последней версии. Автоматически подтянет новый образ или пересоберёт из исходников (в зависимости от типа установки), затем перезапустит контейнеры.

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- update
```

Или через локальный скрипт:

```bash
marzban update
```

---

## uninstall

Удаление Marzban. Скрипт спросит подтверждение и предложит удалить данные.

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- uninstall
```

> **Внимание:** Команда интерактивная — потребует подтверждения (y/n).

---

## up

Запуск остановленных контейнеров Marzban. После запуска по умолчанию показывает логи.

```bash
marzban up
```

**Запустить без вывода логов:**

```bash
marzban up -n
```

| Опция | Описание |
|---|---|
| `-n`, `--no-logs` | Не показывать логи после запуска |

---

## down

Остановка всех контейнеров Marzban.

```bash
marzban down
```

---

## restart

Перезапуск контейнеров (down + up). По умолчанию показывает логи после перезапуска.

```bash
marzban restart
```

**Перезапустить без вывода логов:**

```bash
marzban restart -n
```

| Опция | Описание |
|---|---|
| `-n`, `--no-logs` | Не показывать логи после перезапуска |

---

## status

Показать текущее состояние всех сервисов Marzban (запущены / остановлены).

```bash
marzban status
```

---

## logs

Просмотр логов контейнеров Marzban. По умолчанию работает в режиме follow (как `tail -f`).

```bash
marzban logs
```

**Показать логи без follow (только текущие):**

```bash
marzban logs -n
```

| Опция | Описание |
|---|---|
| `-n`, `--no-follow` | Показать логи однократно, без отслеживания |

---

## cli

Вызов встроенного Marzban CLI внутри контейнера. Все аргументы передаются как есть.

```bash
marzban cli admin create --sudo
```

---

## backup

Ручной запуск бэкапа. Создаёт архив с БД, `.env`, `docker-compose.yml` и данными. Если настроен backup-service — отправит в Telegram.

```bash
marzban backup
```

---

## backup-service

Интерактивная настройка автоматического бэкапа в Telegram. Создаёт cron-задачу для периодической отправки бэкапов.

```bash
marzban backup-service
```

Скрипт запросит:
1. **Telegram Bot API Key** — токен бота
2. **Telegram Chat ID** — ID чата для отправки
3. **Интервал** — частота бэкапов (1–24 часа)

Если сервис уже настроен, предложит перенастроить или удалить.

---

## core-update

Обновление или смена версии Xray-core. Без аргументов показывает интерактивное меню. С аргументами — работает полностью без интерактива.

**Интерактивный режим (меню выбора версии):**

```bash
marzban core-update
```

**Установить конкретную версию (без интерактива):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- core-update --version v24.12.18
```

**Установить последнюю версию автоматически (без интерактива):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- core-update --latest
```

| Опция | Описание |
|---|---|
| `--version <vX.Y.Z>` | Установить конкретную версию Xray-core |
| `--latest` | Автоматически определить и установить последнюю версию |
| без опций | Интерактивное меню выбора версии |

---

## gomemlimit

Ограничивает память, которую разрешено занимать Go-рантайму внутри ядра Xray (`GOMEMLIMIT`), или снимает ограничение. Перезапускается **только процесс Xray внутри контейнера**: панель, планировщик, база и открытые сессии в дашборде не трогаются.

Зачем это нужно: ядро Xray написано на Go, а Go растит хип до срабатывания сборщика и отдаёт память системе неохотно. На панели с большим числом пользователей RSS процесса xray уезжает в гигабайты, и при нехватке памяти OOM-killer выбирает самый крупный процесс — обычно это сам xray или база. С `GOMEMLIMIT` сборщик начинает работать тем активнее, чем ближе процесс к границе, и держится в заданном объёме.

**Посмотреть текущее состояние (подкоманда по умолчанию):**

```bash
marzban gomemlimit
```

```
Xray memory limit (GOMEMLIMIT)
  configured: 1GiB  (/var/lib/marzban/xray_go_env)
  running:    pid 1234, limit 1GiB, RSS 412 MiB
```

**Выставить лимит:**

```bash
marzban gomemlimit set 1G
marzban gomemlimit set 800MiB
marzban gomemlimit set 1073741824
```

**Снять лимит:**

```bash
marzban gomemlimit off
```

**Разово с GitHub, без установленного скрипта:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- gomemlimit set 1G
```

| Подкоманда | Описание |
|---|---|
| `show` (по умолчанию) | Что записано в файле, с каким лимитом реально работает процесс xray и сколько памяти он занимает |
| `set <размер>` | Выставить лимит и дождаться, пока ядро на нём заработает |
| `off` (`unset`, `remove`) | Убрать лимит совсем |

| Опция | Описание |
|---|---|
| `--force` | Разрешить лимит меньше 64MiB |
| `-h`, `--help` | Справка по команде |

**Размеры двоичные:** `1G` = `1GiB` = 1073741824 байта, `512M` = `512MiB`. Значение приводится к канонической форме (`1GiB`), потому что сам Go-рантайм принимает только суффиксы `B`/`KiB`/`MiB`/`GiB`/`TiB` — на `1G` или `1GB` он падает при старте. Писать можно в любом виде, команда пересчитает.

**Что происходит при `set` / `off`:**

1. Значение пишется в `/var/lib/marzban/xray_go_env` одной строкой `GOMEMLIMIT=...` (`off` — файл удаляется)
2. Панель читает этот файл каждый раз, когда запускает ядро, а её health-check (`JOB_CORE_HEALTH_CHECK_INTERVAL`, по умолчанию 10 с) перезапускает Xray, как только файл разошёлся с запущенным процессом
3. Команда ждёт, пока нужное значение не появится в окружении живого процесса xray (`/proc/<pid>/environ` внутри контейнера), и ещё несколько секунд проверяет, что это тот же процесс, а не перезапуск по кругу
4. Если применить не удалось — файл возвращается к прежнему значению, команда дожидается возврата ядра и завершается с кодом 1. Тихого «вроде выполнилось» не бывает: либо лимит подтверждён на живом процессе, либо ошибка

**Ограничения:**

- Лимит **мягкий**. Go выйдет за него, если столько памяти действительно занято живыми объектами — иначе рантайму осталось бы только падать. Жёсткая граница — это `mem_limit` контейнера, но она убивает процесс, а не заставляет его подчищать за собой.
- Меньше 64MiB без `--force` нельзя: на таком лимите сборщик жжёт CPU вместо освобождения памяти.
- **Удалённые ноды не затрагиваются** — там свой процесс Xray под управлением marzban-node, до него эта команда не достаёт.
- Нужен запущенный контейнер панели (`marzban up`). Если панель старее самой фичи, команда сразу скажет, что `XRAY_GO_ENV_FILE` в её конфиге нет, и посоветует `marzban update`.
- Файл лежит в `/var/lib/marzban`, поэтому лимит переживает `restart`, `down`/`up` и `update`.

Значение видно и через API панели: `GET /api/core` отдаёт поле `memory_limit` — это `GOMEMLIMIT` работающего ядра (`null`, если лимита нет).

---

## migrate

Миграция Marzban между разными источниками (Docker Hub образ или сборка из исходников). Данные и база данных сохраняются.

**Миграция на образ Sauceban:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- migrate --image v2as/sauceban:latest -y
```

**Миграция на оригинальный Marzban:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- migrate --image gozargah/marzban:latest -y
```

**Миграция на конкретную версию:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- migrate --image gozargah/marzban:v0.5.2 -y
```

**Сборка из исходников Sauceban:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- migrate --build sauceban -y
```

**Сборка из исходников Gozargah (ветка dev):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- migrate --build gozargah --branch dev -y
```

| Опция | Описание |
|---|---|
| `--image <image:tag>` | Использовать готовый Docker-образ |
| `--build <sauceban\|gozargah>` | Собрать из исходников |
| `--branch <имя>` | Ветка для сборки (по умолчанию: `master`) |
| `-y`, `--yes` | Пропустить подтверждение (для автоматизации) |

---

## tblocker

Установка и настройка Xray Torrent Blocker для Marzban. Автоматически настроит xray-конфиг, добавит правила маршрутизации, установит logrotate и запустит сервис.

**Базовая установка (iptables, 10 минут блокировки):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- tblocker
```

**С nftables и длительностью 30 минут:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- tblocker --firewall nft --duration 30
```

**Полная установка с вебхуком (для автоматизации):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- tblocker \
  --firewall iptables \
  --duration 10 \
  --webhook-url "https://your-webhook-url.com/endpoint" \
  --webhook-token "your-secret-token"
```

| Опция | Описание |
|---|---|
| `--firewall <iptables\|nft>` | Какой файрвол использовать (по умолчанию: `iptables`) |
| `--duration <минуты>` | Длительность блокировки IP в минутах (по умолчанию: `10`) |
| `--webhook-url <URL>` | URL вебхука (автоматически включает `SendWebhook: true`) |
| `--webhook-token <TOKEN>` | Bearer-токен для заголовка Authorization |

При указании `--webhook-url` в `/opt/tblocker/config.yaml` запишется:

```yaml
SendWebhook: true
WebhookURL: "https://your-webhook-url.com/endpoint"
WebhookTemplate: '{"username":"%s","ip":"%s","server":"%s","action":"%s","duration":%d,"timestamp":"%s"}'
WebhookHeaders:
  Authorization: "Bearer your-secret-token"
  Content-Type: "application/json"
```

---

## tblocker-config

Полное управление конфигурацией tblocker (`/opt/tblocker/config.yaml`) без ручного редактирования файла. Все параметры можно менять через CLI.

### Основные параметры

**Установить длительность блокировки (в минутах):**

```bash
marzban tblocker-config set-duration 30
```

**Установить режим фаервола:**

```bash
marzban tblocker-config set-firewall nft
```

**Изменить путь к лог-файлу:**

```bash
marzban tblocker-config set-log-file "/var/lib/marzban/logs/access.log"
```

**Изменить тег торрента:**

```bash
marzban tblocker-config set-torrent-tag "TORRENT"
```

**Установить директорию хранения:**

```bash
marzban tblocker-config set-storage-dir "/opt/tblocker"
```

**Установить имя хоста (для вебхука):**

```bash
marzban tblocker-config set-hostname "my-server"
```

**Установить regex обработки имени пользователя:**

```bash
# Убрать числовой ID из Marzban: "12345.username" -> "username"
marzban tblocker-config set-username-regex '^\\d+\\.(.+)$'

# Извлечь Telegram ID: "user_tgid-12345" -> "12345"
marzban tblocker-config set-username-regex '_tgid-(\\d+)'

# Оставить как есть (по умолчанию)
marzban tblocker-config set-username-regex '^(.+)$'
```

### Bypass IPs

**Добавить IP в белый список:**

```bash
marzban tblocker-config add-bypass-ip 192.168.1.100
```

**Удалить IP из белого списка:**

```bash
marzban tblocker-config remove-bypass-ip 192.168.1.100
```

**Показать все IP в белом списке:**

```bash
marzban tblocker-config list-bypass-ips
```

### Webhook

**Установить URL вебхука (автоматически включает SendWebhook):**

```bash
marzban tblocker-config set-webhook-url "https://your-webhook-url.com/endpoint"
```

**Установить Bearer-токен:**

```bash
marzban tblocker-config set-webhook-token "your-secret-token"
```

**Установить шаблон вебхука:**

```bash
marzban tblocker-config set-webhook-template '{"user":"%s","ip":"%s","server":"%s","action":"%s","duration":%d,"ts":"%s"}'
```

**Включить / выключить вебхук:**

```bash
marzban tblocker-config enable-webhook
marzban tblocker-config disable-webhook
```

### Общие команды

**Посмотреть текущий конфиг + статус сервиса:**

```bash
marzban tblocker-config show
```

**Получить значение конкретного параметра:**

```bash
marzban tblocker-config get BlockDuration
marzban tblocker-config get WebhookURL
```

**Перезапустить tblocker (применить изменения):**

```bash
marzban tblocker-config restart
```

### Все подкоманды

| Подкоманда | Описание |
|---|---|
| `set-duration <мин>` | Установить `BlockDuration` — время блокировки в минутах |
| `set-firewall <iptables\|nft>` | Установить `BlockMode` — режим фаервола |
| `set-log-file <путь>` | Установить `LogFile` — путь к access-логу |
| `set-torrent-tag <тег>` | Установить `TorrentTag` — тег для обнаружения торрентов |
| `set-storage-dir <путь>` | Установить `StorageDir` — директория хранения данных |
| `set-hostname <имя>` | Установить `Hostname` — имя сервера |
| `set-username-regex <regex>` | Установить `UsernameRegex` — regex для обработки имени |
| `add-bypass-ip <IP>` | Добавить IP в `BypassIPS` (белый список) |
| `remove-bypass-ip <IP>` | Удалить IP из `BypassIPS` |
| `list-bypass-ips` | Показать все IP в `BypassIPS` |
| `set-webhook-url <URL>` | Установить `WebhookURL` и включить `SendWebhook` |
| `set-webhook-token <TOKEN>` | Установить Bearer-токен в `WebhookHeaders` |
| `set-webhook-template <TPL>` | Установить `WebhookTemplate` |
| `enable-webhook` | Включить вебхук (`SendWebhook: true`) |
| `disable-webhook` | Выключить вебхук (`SendWebhook: false`) |
| `show` | Вывести полный конфиг + статус сервиса |
| `get <KEY>` | Получить значение конкретного ключа |
| `restart` | Перезапустить сервис tblocker |

> **Совет:** После любых изменений выполните `marzban tblocker-config restart` чтобы применить их.

---

## log-clean

Управление очисткой логов xray (`access.log` и `error.log` в `/var/lib/marzban/logs/`). Позволяет настроить автоматическую очистку по cron, чтобы логи не переполняли диск.

**Настроить очистку каждые 6 часов:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- log-clean --interval 6
```

**Очистка раз в сутки (в полночь):**

```bash
marzban log-clean --interval 24
```

**Очистить логи прямо сейчас (разовая операция):**

```bash
marzban log-clean --now
```

**Посмотреть текущее расписание и размер логов:**

```bash
marzban log-clean --status
```

**Изменить интервал (просто вызвать с новым значением — старый cron заменится):**

```bash
marzban log-clean --interval 12
```

**Отключить автоматическую очистку:**

```bash
marzban log-clean --disable
```

| Опция | Описание |
|---|---|
| `--interval <часы>` | Настроить очистку каждые N часов (1–24). Повторный вызов заменяет предыдущее расписание |
| `--now` | Очистить оба лога немедленно (одноразово, без cron) |
| `--status` | Показать текущее расписание очистки и размер каждого лога |
| `--disable` | Удалить cron-задачу очистки |

Очищаемые файлы:
- `/var/lib/marzban/logs/access.log` — лог доступа (используется tblocker)
- `/var/lib/marzban/logs/error.log` — лог ошибок xray

> **Примечание:** Используется `truncate -s 0` — обнуляет файлы без удаления, безопасно для процессов, которые держат дескриптор открытым (tblocker, xray).

---

## update-html

Обновить кастомные HTML-шаблоны для маскировки панели. Скачивает шаблоны из GitHub-репозитория и размещает их в `/var/lib/marzban/templates/`. Автоматически добавляет `CUSTOM_TEMPLATES_DIRECTORY` в `.env` и перезапускает Marzban.

**Шаблоны:**

| Файл в репозитории | Назначение | Путь на сервере |
|---|---|---|
| `home.html` | Главная страница (вариант 1) — маскировка под интернет-магазин | `/var/lib/marzban/templates/home/index.html` |
| `home2.html` | Главная страница (вариант 2) — футуристический редирект на cheapchat.net | `/var/lib/marzban/templates/home/index.html` |
| `home3.html` | Главная страница (вариант 3) — запасной снимок зеркала cheapchat.net | `/var/lib/marzban/templates/home/index.html` |
| `sub.html` | Страница подписки (`/sub/<token>`) — редирект в `blacktemple://import/` | `/var/lib/marzban/templates/subscription/index.html` |

**Обновить оба шаблона (по умолчанию, вариант 1 главной страницы):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- update-html
```

**Обновить только главную страницу (вариант 1 — GloMart):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- update-html --home
```

**Обновить только главную страницу (вариант 2 — редирект на cheapchat.net):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- update-html --home --home-variant 2
```

**Обновить только главную страницу (вариант 3 — зеркало cheapchat.net):**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- update-html --home --home-variant 3
```

**Обновить все шаблоны с вариантом 2 главной страницы:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- update-html --home-variant 2
```

**Обновить только страницу подписки:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- update-html --sub
```

**Посмотреть статус шаблонов:**

```bash
marzban update-html --status
```

| Опция | Описание |
|---|---|
| `--home` | Обновить только шаблон главной страницы |
| `--home-variant <1\|2\|3>` | Выбор варианта главной страницы (по умолчанию: `1`) |
| `--home-origin <url>` | Какой сайт зеркалит вариант 3 (по умолчанию: `https://cheapchat.net`) |
| `--no-mirror-refresh` | Не ставить ежедневный cron обновления зеркала (только для варианта 3) |
| `--no-header-disguise` | Не подменять заголовки ответа (оставить `server: uvicorn`) |
| `--sub` | Обновить только шаблон подписки |
| `--all` | Обновить все шаблоны (по умолчанию) |
| `--status` | Показать текущий статус шаблонов |

**Варианты главной страницы:**

| Вариант | Файл | Описание |
|---|---|---|
| `1` (по умолчанию) | `home.html` | Маскировка под интернет-магазин «GloMart». При попытке нажать на товар показывается форма регистрации, при нажатии «Зарегистрироваться» выводится сообщение «Доступ запрещён по вашему IP» |
| `2` | `home2.html` | Футуристическая страница с надписью «Перенаправляю вас с API на главную сайта» и автоматическим редиректом на https://cheapchat.net через 4 секунды |
| `3` | строится на сервере | Зеркало cheapchat.net: корень панели отдаёт разметку самого сайта, а в браузере открывается рабочий сайт |

**Как работают шаблоны:**

- **home.html (вариант 1)** — при заходе на корневой URL панели (без `/dashboard`) посетитель видит страницу интернет-магазина «GloMart». При попытке нажать на товар показывается форма регистрации, при нажатии «Зарегистрироваться» выводится сообщение «Доступ запрещён по вашему IP».
- **home2.html (вариант 2)** — при заходе на корневой URL панели посетитель видит футуристическую анимированную страницу с прогресс-баром и надписью «Перенаправляю вас с API на главную сайта», после чего через 4 секунды происходит автоматический редирект на https://cheapchat.net.
- **вариант 3** — корень панели отдаёт разметку cheapchat.net: шаблон не пишется вручную, а строится на сервере из живого сайта, поэтому зонду приходит документ оригинала, а не похожая на него страница. Корневые ссылки и ассеты в нём сделаны абсолютными; `<base>` не используется, потому что он ломает ссылки на фрагменты (`<use href="#...">` в SVG оригинала).
- **вариант 3, что видит браузер** — в конец документа добавлен фрейм на оригинал, и посетитель получает полностью рабочий сайт: своей копией разметки это недостижимо, так как оригинал отдаёт приложение как `<script type="module" crossorigin>` без CORS-заголовков и браузер откажется его выполнять с чужого домена. Если фрейм не загрузился, он убирается, и остаётся та разметка, которую оригинал сам отдаёт клиентам без JS.
- **вариант 3, обновление** — cron раз в сутки пересобирает шаблон из оригинала (`# marzban-home-mirror`). Без этого снимок устаревает: при редеплое оригинала меняются имена файлов ассетов. Перезапуск при обновлении не нужен — Jinja2 перечитывает шаблон по mtime. Переключение на вариант 1 или 2 снимает cron.
- **вариант 3, заголовки** — шаблон управляет только телом ответа, а зонд видит конверт раньше разметки. Поэтому вариант 3 заодно ставит рантайм-патч панели: `Server` берётся тот, который объявляет сам оригинал (у cheapchat.net — `Caddy`), и `HEAD /` начинает отвечать `200` вместо `405`. Значение хранится в `.env` как `SAUCE_SERVER_HEADER`, патч — в `/var/lib/marzban/sauce/py/parts/20-http.py`, отключается через `--no-header-disguise` и снимается при переключении на вариант 1 или 2. HEAD правится только для `/`: на остальных маршрутах поведение панели не меняется.
- **sub.html** — при открытии ссылки `/sub/<token>` из браузера происходит автоматический редирект на `blacktemple://import/<полный URL>`, что открывает ссылку напрямую в приложении.

> **Что всё ещё отличает панель от оригинала:** версия протокола (панель отвечает по HTTP/1.1, оригинал — по HTTP/2) и отсутствие `etag` / `last-modified` / `accept-ranges`. Это свойства самого сервера, шаблоном и шимом они не закрываются — нужен настоящий reverse-proxy перед панелью.

---

## fix-acme

Исправить volume `acme.sh` в `docker-compose.yml`. На ранних версиях dd.sh в docker-compose монтировалась конкретная поддиректория сертификатов (`/root/.acme.sh/<домен>_ecc`), что ломалось при смене домена или обновлении сертификатов. Эта команда заменяет старый volume на монтирование всей директории `/root/.acme.sh:/root/.acme.sh` и перезапускает Marzban.

**Запуск:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- fix-acme
```

Или через локальный скрипт:

```bash
marzban fix-acme
```

**Что делает команда:**

1. Находит в `docker-compose.yml` старые volume вида `/root/.acme.sh/<поддиректория>:/root/.acme.sh/<поддиректория>` и удаляет их
2. Добавляет `/root/.acme.sh:/root/.acme.sh` (если ещё не добавлен)
3. Перезапускает Marzban для применения изменений

> **Примечание:** Команда безопасна для повторного запуска — если volume уже исправлен, она просто перезапустит Marzban.

---

## fix-xray-json

Исправляет типичную порчу файла `/var/lib/marzban/xray_config.json`: после корректного JSON остаётся «хвост» (часто лишняя `}`), из‑за чего панель падает с ошибками вроде `JSONDecodeError: Extra data` или `jq: Unmatched '}'`. Перед правкой создаётся резервная копия `xray_config.json.bak`, затем по умолчанию выполняется перезапуск Marzban.

**Одноразовый запуск с GitHub (raw.githubusercontent.com), без установки скрипта:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- fix-xray-json
```

**Только исправить файл, без перезапуска контейнеров:**

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- fix-xray-json --no-restart
```

**Через уже установленный `marzban` (после `install-script`):**

```bash
sudo marzban fix-xray-json
sudo marzban fix-xray-json --no-restart
```

| Опция | Описание |
|---|---|
| `--no-restart` | Не вызывать `down`/`up` compose после исправления файла |

> **Ограничение:** автоматически обрабатывается только ошибка вида «лишние данные после первого JSON-объекта». Остальные синтаксические ошибки нужно править вручную или восстанавливать из `.bak`.

---

## fix-limiter

Готовит `docker-compose.yml` к работе лимитов канала («Лимиты канала» в меню панели). Лимиты ставятся правилами `tc` и `nft` на интерфейсе хоста, а контейнер не может их трогать без capability `NET_ADMIN`. Пока её нет, панель показывает:

```
Лимит не применяется
nft is not allowed to change the ruleset: the container needs NET_ADMIN ...
```

**Запуск:**

```bash
marzban fix-limiter
```

Или разово с GitHub, без установленного скрипта:

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- fix-limiter
```

| Опция | Описание |
|---|---|
| `--no-restart` | Только дописать `cap_add` в `docker-compose.yml`, контейнер не трогать |

**Что делает команда:**

1. Добавляет `cap_add: [NET_ADMIN]` сервису `marzban`, если его там нет
2. Предупреждает, если сервис не в `network_mode: host` — в bridge-сети лимиты не увидят клиентский трафик
3. Смотрит capability у *работающего* контейнера и пересоздаёт только его (база продолжает работать)
4. Проверяет, что пересозданный контейнер действительно получил `NET_ADMIN`, и говорит об этом

> **Когда нужна, если `up` и так всё делает:** проверка при старте появилась не сразу, и панель со старым `/usr/local/bin/marzban` её не выполняет. Второй случай — запись в compose уже есть, а контейнер создан раньше неё: тогда обычный `up -d` ничего не пересоздаёт, потому что конфиг не менялся, и панель продолжает жаловаться. Команду безопасно запускать повторно.

---

## fix-setuptools

Убирает из лога панели предупреждение, которое печатается по два раза на каждый старт — один раз для `alembic upgrade head`, один для `python main.py`:

```
/usr/local/lib/python3.12/site-packages/apscheduler/__init__.py:1: UserWarning: pkg_resources
is deprecated as an API. ... Refrain from using this package or pin to Setuptools<81.
  from pkg_resources import get_distribution, DistributionNotFound
```

Это шум, а не сбой: APScheduler 3.9 узнаёт свою версию через `pkg_resources`, а setuptools этот API объявил устаревшим. Панель работает, ничего не падает.

**Запуск:**

```bash
marzban fix-setuptools
```

Или разово с GitHub, без установленного скрипта:

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- fix-setuptools
```

| Опция | Описание |
|---|---|
| `--no-restart` | Только дописать `PYTHONWARNINGS` в `.env`, контейнер не трогать |

**Что делает команда:**

1. Спрашивает у панели версии `setuptools` и `APScheduler` и *проверяет импортом*, печатается ли предупреждение вообще
2. Дописывает фильтр в `PYTHONWARNINGS` в `.env` — свои значения оператора в этой переменной сохраняются, она список через запятую
3. Пересоздаёт только контейнер панели (база продолжает работать)
4. Читает свежий лог и подтверждает, что предупреждения в нём больше нет
5. Если образ уже несёт APScheduler, который не обращается к `pkg_resources`, — наоборот, **убирает** свой фильтр из `.env`

> **Почему не «понизить setuptools»:** предупреждение есть во всех версиях setuptools, которые ещё содержат `pkg_resources` (как минимум с 67.x), а версии от 82 удалили его совсем — на них APScheduler 3.9 просто не импортируется. Поэтому в `requirements.txt` стоит пин `setuptools<82`, а настоящее исправление в образе — APScheduler 3.11, который читает версию через `importlib.metadata`.

> **Зачем команда, если образ исправлен:** панель запускает готовый образ, и до его пересборки и `marzban update` единственное, что можно изменить с хоста, — окружение контейнера. Запись в `.env` переживает `restart`, `update` и смену образа. Команду безопасно запускать повторно.

---

## edit

Открыть `docker-compose.yml` в текстовом редакторе (nano или vi).

```bash
marzban edit
```

---

## edit-env

Открыть файл `.env` в текстовом редакторе (nano или vi).

```bash
marzban edit-env
```

---

## install-script

Установить скрипт `marzban` в `/usr/local/bin/`, чтобы можно было вызывать команды напрямую через `marzban <команда>` вместо полной строки с `curl`.

```bash
curl -sL https://raw.githubusercontent.com/V2as/Sauceban/master/sauceme.sh | sudo bash -s -- install-script
```

После этого все команды доступны в коротком формате:

```bash
marzban status
marzban restart -n
marzban tblocker --firewall nft --duration 15
```

---

## help

Вывести справку по всем доступным командам.

```bash
marzban help
```

---

## Директории

| Путь | Описание |
|---|---|
| `/opt/marzban/` | Директория приложения (docker-compose.yml, .env) |
| `/var/lib/marzban/` | Данные Marzban (БД, конфиги xray, логи) |
| `/opt/tblocker/config.yaml` | Конфигурация Torrent Blocker |
| `/var/lib/marzban/logs/` | Логи xray (access.log, error.log) |
| `/var/lib/marzban/xray_go_env` | Лимит памяти ядра Xray (`gomemlimit`), одна строка `GOMEMLIMIT=` |
| `/var/lib/marzban/templates/` | Кастомные HTML-шаблоны (home, subscription) |

## Полезные команды для диагностики

```bash
# Статус tblocker
systemctl status tblocker

# Логи tblocker в реальном времени
journalctl -u tblocker -f

# Логи Marzban в реальном времени
marzban logs

# Перезапуск tblocker после изменения конфига
systemctl restart tblocker
```
