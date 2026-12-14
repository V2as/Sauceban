#!/usr/bin/env bash
set -euo pipefail

DD_VERSION="2.9.0-20261213"

# ============================================================================
#  Marzban deploy helper — nginx + haproxy + acme.sh + sysctl tuning
#  Supports wildcard certificates via Cloudflare DNS-01 challenge
#  Designed for non-interactive (automation-friendly) execution
#
#  Without a subcommand the script runs the full deploy, as it always has.
#  With one it runs a single anti-censorship task on an already deployed host:
#  hide-docs, camouflage, camouflage-paths, camouflage-status.
# ============================================================================

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1

# ─── Defaults ───────────────────────────────────────────────────────────────

ACME_EMAIL=""
MARZBAN_DIR="/opt/marzban"
MARZBAN_ENV="${MARZBAN_DIR}/.env"
MARZBAN_COMPOSE="${MARZBAN_DIR}/docker-compose.yml"
CERT_DIR="/var/lib/marzban/certs"
RESOLVED_CONF="/etc/systemd/resolved.conf"
HAPROXY_CFG="/etc/haproxy/haproxy.cfg"
NGINX_CFG="/etc/nginx/nginx.conf"
ACME_HOME="/root/.acme.sh"
UVICORN_PORT="10000"
REALITY_PORT="12000"

CF_TOKEN=""
CF_KEY=""
CF_EMAIL=""
CF_ACCOUNT_ID=""
CF_ZONE_ID=""
DASH_DOMAIN=""
SELF_STEAL_DOMAIN=""
CF_AUTH_MODE=""
WILDCARD=false
WILDCARD_BASE_DOMAIN=""
# WARP is opt-in. It used to be installed unconditionally, which cost every
# panel ~172 packages and about a gigabyte: on noble the cloudflare-warp deb
# hard-Depends on the GTK/WebKit/Mesa/LLVM stack, so --no-install-recommends
# does not help. Panels never used it — their xray configs (xray_routes) have
# no outbound on 127.0.0.1:9091; only PROXY-role servers do, and those are
# provisioned separately. The install window it added is what let a provider
# reboot land in the middle of a deploy.
WITH_WARP=false
SKIP_CRON=false
# Панельная миграция переносит /root/.acme.sh с прежнего сервера, и сертификаты
# там уже валидные. Обычный прогон это учитывает (cert_is_valid перед --issue),
# но только как оптимизацию: стоит съехать раскладке каталогов — и скрипт молча
# уйдёт выписывать заново, тратя недельный лимит Let's Encrypt на домен. С
# --no-issue до CA дело не доходит вообще: нет валидного сертификата на диске —
# падаем с понятной ошибкой, а не жжём лимит.
NO_ISSUE=false
LOG_FILE="/root/dd.log"
# Basic-auth credentials for the self-steal site; generated when absent.
HTPASSWD_FILE="/etc/nginx/.htpasswd"
SELF_STEAL_ROOT="/var/mysite"

# ─── Camouflage (anti-probing) ─────────────────────────────────────────────
#
# What the self-steal vhost answers is a deploy-time decision that has to
# survive a re-run of dd.sh, so it lives in a state file instead of being
# baked into the generated nginx.conf. Absent file == the historical
# basic-auth behaviour, so an old host keeps working until someone opts in.
CAMO_STATE_FILE="/etc/nginx/.sauce-camouflage"
CAMO_MODE="auth"            # auth | site | mirror
CAMO_PROFILE=""             # cheapchat | status | cdn | custom mirror label
CAMO_ORIGIN=""              # upstream host for mirror mode
CAMO_PATHS=""               # space-separated paths taken from the xray config
CAMO_WS_PATH=""             # ws+tls endpoint on this vhost (empty == disabled)
CAMO_WS_PORT="2096"         # loopback port of the plaintext ws inbound

# Defaults for `dd.sh ws-tls`. The path is deliberately shaped like the rest
# of the mirrored origin's API: a prober who replays it without an Upgrade
# header gets the origin's own answer, so only the exact path *and* a
# WebSocket handshake tell the two apart.
WS_TLS_TAG="VLESS WS TLS 443"
WS_TLS_DEFAULT_PATH="/api/chat/stream"
PANEL_URL=""                # filled in by panel_login
PANEL_TOKEN=""              # empty == no admin, fall back to editing files

# Marzban data directory: mounted into the container as-is, which is what
# makes it the only place a host can drop a file the panel will read.
MARZBAN_DATA_DIR="/var/lib/marzban"
SAUCE_PY_DIR="${MARZBAN_DATA_DIR}/sauce/py"
XRAY_JSON="${MARZBAN_DATA_DIR}/xray_config.json"

# ─── Colored output ────────────────────────────────────────────────────────

log_info()  { printf '\e[92m[INFO]\e[0m  %s\n' "$*"; }
log_ok()    { printf '\e[92m[OK]\e[0m    %s\n' "$*"; }
log_warn()  { printf '\e[93m[WARN]\e[0m  %s\n' "$*"; }
log_error() { printf '\e[91m[ERROR]\e[0m %s\n' "$*" >&2; }
log_step()  { printf '\n\e[96m══ %s ══\e[0m\n' "$*"; }

# ─── File logging with timestamps ─────────────────────────────────────────

setup_logging() {
    : > "$LOG_FILE"
    exec 3>&1
    exec > >(
        tee >(
            sed -u $'s/\x1b\\[[0-9;]*m//g' |
            while IFS= read -r line; do
                printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$line"
            done >> "$LOG_FILE"
        ) >&3
    ) 2>&1
}

# ─── Usage / help ──────────────────────────────────────────────────────────

usage() {
    cat <<'USAGE'
Usage:
  dd.sh --dash-domain <domain> --ss-domain <domain> [OPTIONS]   full deploy
  dd.sh <command> [OPTIONS]                                     single task

Commands (run on an already deployed host, everything is auto-detected):
  hide-docs            Close /openapi.json, /docs and /redoc, and take the
                       panel off the public port. Panel-side only, no xray.
  camouflage [PROFILE] Replace the basic-auth prompt on the self-steal domain
                       with something a censor's prober sees as a real site.
                       Profiles: cheapchat (default), status, cdn, auth.
  camouflage-paths     Read every host+path pair out of the xray config and
                       make those paths answer plausibly on the self-steal
                       domain, so probing a known VPN path looks ordinary.
  camouflage-status    Show the current camouflage and probe it.
  ws-tls               Add a ws+tls transport on 443 next to tcp+reality and
                       grpc+reality, without taking the port from them: the
                       self-steal vhost upgrades one path to a plaintext ws
                       inbound. Requires a camouflage profile to blend in.

  Run 'dd.sh <command> --help' for the options of a single command.

Required:
  --dash-domain   <domain>   Dashboard / subscription domain (e.g. panel.example.com)
  --ss-domain     <domain>   Self-steal (camouflage) domain (e.g. cover.example.com)
  --acme-email    <email>    Real email for Let's Encrypt registration

Cloudflare DNS-01 (required for wildcard certs):
  Method 1 — Global API Key (simpler):
    --cf-key        <key>      Global API Key (37 chars, from CF profile)
    --cf-email      <email>    Cloudflare account email

  Method 2 — Scoped API Token:
    --cf-token      <token>    API Token (40 chars, with DNS:Edit + Zone:Read)
    --cf-account-id <id>       Account ID (use this OR --cf-zone-id)
    --cf-zone-id    <id>       Zone ID (more reliable for scoped tokens)

  --wildcard                   Issue wildcard certificate (*.domain)

Optional:
  --marzban-dir   <path>     Marzban install directory (default: /opt/marzban)
  --uvicorn-port  <port>     Uvicorn listen port (default: 10000)
  --reality-port  <port>     Reality backend port (default: 12000)
  --with-warp                Install Cloudflare WARP (off by default: pulls the
                             whole GTK/WebKit stack and panels do not use it)
  --skip-warp                Accepted and ignored — WARP is already off
  --skip-cron                Skip crontab setup
  --no-issue                 Never ask a CA for a certificate: only verify the
                             ones already in /root/.acme.sh and fail if they are
                             missing or expiring. For migrations, where certs are
                             copied from the old server and CA limits matter.
  -h, --help                 Show this help

Examples:
  # Standalone certificate (HTTP-01)
  dd.sh --dash-domain panel.example.com --ss-domain cover.example.com \
        --acme-email "your@email.com"

  # Wildcard via Global API Key (simplest)
  dd.sh --dash-domain panel.example.com --ss-domain cover.example.com \
        --acme-email "your@email.com" \
        --cf-key "your_global_api_key" --cf-email "cf@email.com" --wildcard

  # Wildcard via Scoped API Token + Zone ID
  dd.sh --dash-domain panel.example.com --ss-domain cover.example.com \
        --acme-email "your@email.com" \
        --cf-token "your_api_token" --cf-zone-id "your_zone_id" --wildcard

  # Migration: certificates already copied to /root/.acme.sh, never touch the CA
  dd.sh --dash-domain panel.example.com --ss-domain cover.example.com \
        --acme-email "your@email.com" --skip-cron --no-issue
USAGE
    # Вызов из-за плохих аргументов обязан быть ненулевым: иначе установщик,
    # передавший флаг, которого эта версия скрипта не знает, получит exit 0 и
    # сочтёт деплой удавшимся, хотя не сделано ровно ничего.
    exit "${1:-0}"
}

# ─── Argument parsing ──────────────────────────────────────────────────────

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dash-domain)    DASH_DOMAIN="$2";      shift 2 ;;
            --ss-domain)      SELF_STEAL_DOMAIN="$2"; shift 2 ;;
            --cf-token)       CF_TOKEN="$2";          shift 2 ;;
            --cf-key)         CF_KEY="$2";            shift 2 ;;
            --cf-email)       CF_EMAIL="$2";          shift 2 ;;
            --cf-account-id)  CF_ACCOUNT_ID="$2";     shift 2 ;;
            --cf-zone-id)     CF_ZONE_ID="$2";        shift 2 ;;
            --acme-email)     ACME_EMAIL="$2";        shift 2 ;;
            --marzban-dir)    MARZBAN_DIR="$2";       shift 2 ;;
            --uvicorn-port)   UVICORN_PORT="$2";      shift 2 ;;
            --reality-port)   REALITY_PORT="$2";      shift 2 ;;
            --wildcard)       WILDCARD=true;           shift   ;;
            --with-warp)      WITH_WARP=true;          shift   ;;
            --skip-warp)      WITH_WARP=false;         shift   ;;
            --skip-cron)      SKIP_CRON=true;          shift   ;;
            --no-issue)       NO_ISSUE=true;           shift   ;;
            -h|--help)        usage ;;
            *)
                log_error "Unknown argument: $1"
                usage 1
                ;;
        esac
    done

    if [[ -z "$DASH_DOMAIN" || -z "$SELF_STEAL_DOMAIN" ]]; then
        log_error "--dash-domain and --ss-domain are required."
        usage 1
    fi

    if [[ -z "$ACME_EMAIL" ]]; then
        log_error "--acme-email is required (a real email for Let's Encrypt registration)."
        exit 1
    fi

    # Cloudflare нужен только чтобы пройти DNS-01. С --no-issue мы к CA не идём,
    # а --wildcard остаётся лишь указанием на раскладку каталогов acme.sh, поэтому
    # требовать креды не за что.
    if [[ "$WILDCARD" == true && "$NO_ISSUE" == true ]]; then
        log_info "--no-issue: wildcard задаёт только пути к сертификатам, Cloudflare не нужен"
    elif [[ "$WILDCARD" == true ]]; then
        if [[ -n "$CF_KEY" && -n "$CF_EMAIL" ]]; then
            CF_AUTH_MODE="global_key"
            log_info "Using Cloudflare Global API Key"
        elif [[ -n "$CF_TOKEN" ]]; then
            CF_AUTH_MODE="api_token"
            if [[ -z "$CF_ACCOUNT_ID" && -z "$CF_ZONE_ID" ]]; then
                log_error "--cf-account-id or --cf-zone-id is required with --cf-token."
                exit 1
            fi
            log_info "Using Cloudflare API Token"
        else
            log_error "Wildcard requires Cloudflare auth. Use either:"
            log_error "  --cf-key <global_key> --cf-email <email>  (Global API Key)"
            log_error "  --cf-token <token> --cf-zone-id <id>      (Scoped API Token)"
            exit 1
        fi
    fi

    MARZBAN_ENV="${MARZBAN_DIR}/.env"
    MARZBAN_COMPOSE="${MARZBAN_DIR}/docker-compose.yml"

    ACME_DASH_DIR="${ACME_HOME}/${DASH_DOMAIN}_ecc"
    ACME_SS_DIR="${ACME_HOME}/${SELF_STEAL_DOMAIN}_ecc"
    ACME_DM_FC="${ACME_DASH_DIR}/fullchain.cer"
    ACME_DM_KEY="${ACME_DASH_DIR}/${DASH_DOMAIN}.key"
    ACME_SS_FC="${ACME_SS_DIR}/fullchain.cer"
    ACME_SS_KEY="${ACME_SS_DIR}/${SELF_STEAL_DOMAIN}.key"

    if [[ "$WILDCARD" == true ]]; then
        local base_domain
        base_domain=$(echo "$DASH_DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')
        ACME_DASH_DIR="${ACME_HOME}/${base_domain}_ecc"
        ACME_DM_FC="${ACME_DASH_DIR}/fullchain.cer"
        ACME_DM_KEY="${ACME_DASH_DIR}/${base_domain}.key"
        ACME_SS_DIR="$ACME_DASH_DIR"
        ACME_SS_FC="$ACME_DM_FC"
        ACME_SS_KEY="$ACME_DM_KEY"
        WILDCARD_BASE_DOMAIN="$base_domain"
    fi
}

# ─── Root check ─────────────────────────────────────────────────────────────

require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        log_error "This script must be run as root."
        exit 1
    fi
}

# ─── Helpers ────────────────────────────────────────────────────────────────

# Deploys start seconds after the VM finishes booting, while cloud-init,
# apt-news, esm-cache and unattended-upgrades are still holding the dpkg lock.
# Without this, the first apt-get dies with "Could not get lock" and set -e
# aborts the whole deploy before nginx is ever installed.
wait_for_apt() {
    local deadline=$((SECONDS + 300)) announced=false
    while fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock \
                /var/cache/apt/archives/lock >/dev/null 2>&1; do
        if [[ $SECONDS -ge $deadline ]]; then
            log_warn "apt lock still held after 300s — proceeding anyway"
            return 0
        fi
        if [[ "$announced" == false ]]; then
            announced=true
            log_info "Waiting for another apt/dpkg process to finish…"
        fi
        sleep 3
    done
}

# Ребут посреди apt (провайдер применяет заказанный IPv4 перезагрузкой через
# 3-4 минуты после создания ВМ) обрывает dpkg на полуслове, и дальше любой
# apt-get отказывается работать с "dpkg was interrupted". Состояние чинится
# ровно одной командой, поэтому чиним сами, а не падаем и просим оператора.
repair_dpkg() {
    # Прерванную транзакцию dpkg отмечает файлами в /var/lib/dpkg/updates;
    # --audit ловит остальные полусобранные состояния.
    local interrupted=false
    compgen -G "/var/lib/dpkg/updates/*" >/dev/null 2>&1 && interrupted=true
    [[ -n "$(dpkg --audit 2>/dev/null)" ]] && interrupted=true
    [[ "$interrupted" == true ]] || return 0

    log_warn "dpkg is in an interrupted state — running 'dpkg --configure -a'"
    wait_for_apt
    if DEBIAN_FRONTEND=noninteractive dpkg --configure -a \
         --force-confold --force-confdef >/dev/null 2>&1; then
        log_ok "dpkg state repaired"
    else
        log_warn "dpkg --configure -a failed — apt may still refuse to run"
    fi
}

apt_update() {
    wait_for_apt
    repair_dpkg
    apt-get update -qq
}

apt_install() {
    wait_for_apt
    repair_dpkg
    apt-get install -y -o Dpkg::Options::="--force-confold" \
                       -o Dpkg::Options::="--force-confdef" "$@"
}

sysctl_set() {
    local key="$1" value="$2"
    if grep -qE "^\s*${key}\s*=" /etc/sysctl.conf 2>/dev/null; then
        sed -i "s|^\s*${key}\s*=.*|${key} = ${value}|" /etc/sysctl.conf
    else
        echo "${key} = ${value}" >> /etc/sysctl.conf
    fi
}

# A key that is simply absent is a normal answer, not a failure: without the
# trailing `|| true` grep's exit status travels through pipefail and set -e
# kills the whole run the first time a command asks about an unset variable.
env_get() {
    local key="$1" file="${2:-$MARZBAN_ENV}"
    grep -E "^\s*${key}\s*=" "$file" 2>/dev/null \
        | head -1 \
        | sed "s/^\s*${key}\s*=\s*//" \
        | sed 's/^"\(.*\)"$/\1/' \
        | sed "s/^'\(.*\)'$/\1/" \
        | xargs || true
}

env_set() {
    local key="$1" value="$2" file="${3:-$MARZBAN_ENV}"
    if grep -qE "^\s*${key}\s*=" "$file" 2>/dev/null; then
        sed -i "s|^\s*${key}\s*=.*|${key} = ${value}|" "$file"
    else
        echo "${key} = ${value}" >> "$file"
    fi
}

# ─── Install base packages ─────────────────────────────────────────────────

install_base_packages() {
    log_step "Installing base packages"
    apt_update
    apt_install curl gnupg2 ca-certificates lsb-release ubuntu-keyring \
                cron socat jq
}

# ─── Install & configure acme.sh ───────────────────────────────────────────

install_acme() {
    log_step "Installing acme.sh"
    if [[ ! -d "$ACME_HOME" ]]; then
        curl -fsSL https://get.acme.sh | sh -s email="$ACME_EMAIL"
    else
        log_info "acme.sh already installed, upgrading..."
        # Апгрейд тянет тарболл с github, и под set -e любой сетевой сбой там
        # ронял весь деплой — хотя уже установленный acme.sh полностью работает.
        "$ACME_HOME/acme.sh" --upgrade \
            || log_warn "acme.sh --upgrade не удался — продолжаем с установленной версией"
    fi

    local acme_conf="${ACME_HOME}/account.conf"
    if [[ -f "$acme_conf" ]]; then
        sed -i "/^ACCOUNT_EMAIL=/d" "$acme_conf"
        echo "ACCOUNT_EMAIL='${ACME_EMAIL}'" >> "$acme_conf"
        log_info "Forced email in account.conf: ${ACME_EMAIL}"
    fi

    "$ACME_HOME/acme.sh" --set-default-ca --server letsencrypt

    # Регистрация аккаунта — единственный сетевой вызов к CA на этом шаге. Если
    # выписывать мы всё равно не собираемся, ходить туда не за чем: аккаунт уже
    # приехал вместе с перенесённым /root/.acme.sh.
    if [[ "$NO_ISSUE" == true ]]; then
        log_info "--no-issue: регистрацию ACME-аккаунта пропускаем"
        return 0
    fi

    "$ACME_HOME/acme.sh" --register-account -m "$ACME_EMAIL" || true
    log_info "ACME account registered with email: ${ACME_EMAIL}"
}

# ─── Issue certificates ────────────────────────────────────────────────────

# CA fallback chain, shared by both issue paths (standalone and DNS-01).
# An empty entry means "acme.sh default CA", set to Let's Encrypt in
# install_acme. Names must exist in CA_NAMES inside acme.sh.
ACME_CA_SERVERS=("" "zerossl")
ACME_CA_LABELS=("Let's Encrypt" "ZeroSSL")

# An unknown --server value is NOT rejected by acme.sh: _selectServer falls back
# to using the string itself as the ACME directory URL, so curl cannot resolve
# such a "host" and fails with error 6. acme.sh treats that as a temporary
# outage and retries — _initAPI 10 times every 10s, plus up to 20 nonce attempts
# with backoff up to 20s — so a dead CA costs tens of minutes per domain and
# floods the log with "Could not get nonce" instead of reporting the problem.
#
# This is exactly what happened with Buypass: the free service was shut down and
# the CA was removed from acme.sh, while this script kept asking for it. Skip any
# CA the installed acme.sh does not know, so dropping a CA upstream degrades into
# one clear warning instead of a silent stall.
acme_supports_ca() {
    local name="$1"
    [[ -z "$name" ]] && return 0

    local known
    known=$(sed -n '/^CA_NAMES=/,/^"/p' "${ACME_HOME}/acme.sh" 2>/dev/null || true)
    # Unparseable list — assume supported rather than skipping every fallback.
    [[ -z "$known" ]] && return 0

    grep -qiwF -- "$name" <<<"$known"
}

cert_is_valid() {
    local cert_file="$1"
    [[ -f "$cert_file" && -s "$cert_file" ]] || return 1
    # -checkend prints "Certificate will not expire" on stdout; only the exit
    # status matters here and the message just clutters the deploy log.
    openssl x509 -checkend 86400 -noout -in "$cert_file" >/dev/null 2>&1
}

issue_certificates() {
    log_step "Issuing SSL certificates"
    mkdir -p "$CERT_DIR"

    if [[ "$NO_ISSUE" == true ]]; then
        log_info "--no-issue: проверяем только то, что уже лежит в ${ACME_HOME}"
    elif [[ "$WILDCARD" == true ]]; then
        issue_wildcard_cert || true
    else
        issue_standalone_certs || true
    fi

    # Both certificates matter, and until now only the dashboard one was
    # checked. The self-steal cert goes straight into nginx.conf, so an empty
    # or missing fullchain.cer (acme.sh interrupted mid-write) produced a
    # config nginx refuses to load — "PEM_read_bio_X509_AUX() failed … no
    # start line" — while dd.sh reported success and moved on.
    local bad=()
    cert_is_valid "$ACME_DM_FC" || bad+=("dashboard ${DASH_DOMAIN}: ${ACME_DM_FC}")
    cert_is_valid "$ACME_SS_FC" || bad+=("self-steal ${SELF_STEAL_DOMAIN}: ${ACME_SS_FC}")

    if [[ ${#bad[@]} -gt 0 ]]; then
        if [[ "$NO_ISSUE" == true ]]; then
            log_error "--no-issue: на диске нет годного сертификата, а к CA мы не идём:"
        else
            log_error "No valid certificate after issuance attempt:"
        fi
        local entry
        for entry in "${bad[@]}"; do
            log_error "  ${entry}"
        done
        if [[ "$NO_ISSUE" == true ]]; then
            log_error "Лимит CA не тронут. Проверьте, что ${ACME_HOME} перенесён целиком"
            log_error "и что домены совпадают с именами каталогов *_ecc; либо снимите --no-issue."
        else
            log_error "If rate-limited, wait until the retry time shown above."
            log_error "Check acme.sh log: ${ACME_HOME}/acme.sh.log"
        fi
        exit 1
    fi

    log_info "Certificates OK:"
    log_info "  Dashboard : ${ACME_DM_FC}"
    log_info "  Self-steal: ${ACME_SS_FC}"
}

issue_cert_with_fallback() {
    local domain="$1"
    local acme_dir="${ACME_HOME}/${domain}_ecc"
    local cert_file="${acme_dir}/fullchain.cer"

    if cert_is_valid "$cert_file"; then
        log_info "Certificate for ${domain} already valid, skipping"
        return 0
    fi

    local prev_label=""

    for i in "${!ACME_CA_SERVERS[@]}"; do
        local server="${ACME_CA_SERVERS[$i]}"
        local label="${ACME_CA_LABELS[$i]}"
        local args=(--issue --standalone -d "$domain" --log)

        if ! acme_supports_ca "$server"; then
            log_warn "acme.sh does not know CA '${server}' — skipping ${label}"
            continue
        fi

        if [[ -n "$server" ]]; then
            log_warn "${prev_label} failed for ${domain} — trying ${label}"
            "$ACME_HOME/acme.sh" --register-account --server "$server" -m "$ACME_EMAIL" 2>&1 || true
            args+=(--server "$server" --force)
        else
            log_info "Issuing certificate for ${domain} via ${label}"
        fi

        local rc=0
        "$ACME_HOME/acme.sh" "${args[@]}" 2>&1 || rc=$?

        if [[ $rc -eq 0 ]] || cert_is_valid "$cert_file"; then
            [[ $rc -ne 0 ]] && log_warn "acme.sh exit ${rc}, but valid cert exists — OK"
            log_ok "Certificate for ${domain} issued via ${label}"
            return 0
        fi

        prev_label="$label"
    done

    log_error "All CAs failed for ${domain}. Check: ${ACME_HOME}/acme.sh.log"
    return 1
}

issue_standalone_certs() {
    issue_cert_with_fallback "$DASH_DOMAIN"
    issue_cert_with_fallback "$SELF_STEAL_DOMAIN"
}

cf_curl() {
    if [[ "$CF_AUTH_MODE" == "global_key" ]]; then
        curl -s "$@" -H "X-Auth-Key: ${CF_KEY}" -H "X-Auth-Email: ${CF_EMAIL}" -H "Content-Type: application/json"
    else
        curl -s "$@" -H "Authorization: Bearer ${CF_TOKEN}" -H "Content-Type: application/json"
    fi
}

verify_cloudflare_api() {
    log_info "Verifying Cloudflare API access (mode: ${CF_AUTH_MODE})..."

    local verify_check
    if [[ "$CF_AUTH_MODE" == "global_key" ]]; then
        verify_check=$(cf_curl -X GET "https://api.cloudflare.com/client/v4/user")
    else
        verify_check=$(cf_curl -X GET "https://api.cloudflare.com/client/v4/user/tokens/verify")
    fi

    local verify_ok
    verify_ok=$(echo "$verify_check" | jq -r '.success // false')

    if [[ "$verify_ok" != "true" ]]; then
        log_error "Cloudflare authentication FAILED."
        log_error "API response: $(echo "$verify_check" | jq -r '.errors[0].message // .errors // "unknown"')"
        if [[ "$CF_AUTH_MODE" == "api_token" ]]; then
            log_error "Token length: ${#CF_TOKEN} chars (expected: 40)"
        fi
        return 1
    fi

    if [[ "$CF_AUTH_MODE" == "global_key" ]]; then
        log_ok "Global API Key is valid (user: ${CF_EMAIL})"
    else
        log_ok "API Token is valid: $(echo "$verify_check" | jq -r '.result.status')"
    fi

    local zone_id="${CF_ZONE_ID}"
    if [[ -z "$zone_id" ]]; then
        log_info "No Zone ID provided, looking up zone for ${1}..."
        local zones
        zones=$(cf_curl -X GET "https://api.cloudflare.com/client/v4/zones?name=${1}")
        zone_id=$(echo "$zones" | jq -r '.result[0].id // empty')
        if [[ -z "$zone_id" ]]; then
            log_error "Cannot find zone '${1}' via API. Provide --cf-zone-id explicitly."
            return 1
        fi
        CF_ZONE_ID="$zone_id"
        log_ok "Found zone: ${1} (${zone_id})"
    else
        local zone_check
        zone_check=$(cf_curl -X GET "https://api.cloudflare.com/client/v4/zones/${zone_id}")
        local zone_ok
        zone_ok=$(echo "$zone_check" | jq -r '.success // false')
        if [[ "$zone_ok" != "true" ]]; then
            log_error "Cannot access Zone ID ${zone_id}"
            log_error "API response: $(echo "$zone_check" | jq -r '.errors[0].message // .errors // "unknown"')"
            return 1
        fi
        log_ok "Zone access confirmed: $(echo "$zone_check" | jq -r '.result.name') (${zone_id})"
    fi

    local dns_test
    dns_test=$(cf_curl -X GET "https://api.cloudflare.com/client/v4/zones/${zone_id}/dns_records?type=TXT&per_page=1")
    local dns_ok
    dns_ok=$(echo "$dns_test" | jq -r '.success // false')
    if [[ "$dns_ok" == "true" ]]; then
        log_ok "DNS read access confirmed"
    else
        log_error "Cannot read DNS records."
        log_error "API response: $(echo "$dns_test" | jq -r '.errors[0].message // .errors // "unknown"')"
        return 1
    fi

    return 0
}

setup_cf_credentials() {
    local acme_conf="${ACME_HOME}/account.conf"
    [[ ! -f "$acme_conf" ]] && return

    sed -i '/^SAVED_CF_Token=/d; /^SAVED_CF_Account_ID=/d; /^SAVED_CF_Zone_ID=/d; /^SAVED_CF_Key=/d; /^SAVED_CF_Email=/d' "$acme_conf"

    if [[ "$CF_AUTH_MODE" == "global_key" ]]; then
        echo "SAVED_CF_Key='${CF_KEY}'" >> "$acme_conf"
        echo "SAVED_CF_Email='${CF_EMAIL}'" >> "$acme_conf"
        export CF_Key="$CF_KEY"
        export CF_Email="$CF_EMAIL"
        log_info "Set Cloudflare Global API Key credentials"
    else
        echo "SAVED_CF_Token='${CF_TOKEN}'" >> "$acme_conf"
        [[ -n "$CF_ACCOUNT_ID" ]] && echo "SAVED_CF_Account_ID='${CF_ACCOUNT_ID}'" >> "$acme_conf"
        [[ -n "$CF_ZONE_ID" ]]    && echo "SAVED_CF_Zone_ID='${CF_ZONE_ID}'" >> "$acme_conf"
        export CF_Token="$CF_TOKEN"
        [[ -n "$CF_ACCOUNT_ID" ]] && export CF_Account_ID="$CF_ACCOUNT_ID"
        [[ -n "$CF_ZONE_ID" ]]    && export CF_Zone_ID="$CF_ZONE_ID"
        log_info "Set Cloudflare API Token credentials"
    fi
}

issue_wildcard_cert() {
    local base_domain
    base_domain=$(echo "$DASH_DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')

    log_info "Issuing wildcard certificate for *.${base_domain} via Cloudflare DNS-01"

    if ! verify_cloudflare_api "$base_domain"; then
        log_error "Cloudflare API verification failed. Cannot issue wildcard certificate."
        exit 1
    fi

    setup_cf_credentials

    local wild_cert="${ACME_HOME}/${base_domain}_ecc/fullchain.cer"
    if cert_is_valid "$wild_cert"; then
        log_info "Wildcard cert already valid (not expired), skipping issue"
        log_info "Wildcard cert covers both ${DASH_DOMAIN} and ${SELF_STEAL_DOMAIN}"
        return 0
    fi

    local prev_label=""

    for i in "${!ACME_CA_SERVERS[@]}"; do
        local server="${ACME_CA_SERVERS[$i]}"
        local label="${ACME_CA_LABELS[$i]}"
        local args=(--issue --dns dns_cf -d "${base_domain}" -d "*.${base_domain}" --log)

        if ! acme_supports_ca "$server"; then
            log_warn "acme.sh does not know CA '${server}' — skipping ${label}"
            continue
        fi

        if [[ -n "$server" ]]; then
            log_warn "${prev_label} failed — trying ${label}"
            "$ACME_HOME/acme.sh" --register-account --server "$server" -m "$ACME_EMAIL" 2>&1 || true
            args+=(--server "$server" --force)
        else
            log_info "Trying ${label}..."
        fi

        local rc=0
        "$ACME_HOME/acme.sh" "${args[@]}" 2>&1 || rc=$?

        if [[ $rc -eq 0 ]] || cert_is_valid "$wild_cert"; then
            [[ $rc -ne 0 ]] && log_warn "acme.sh exit ${rc}, but valid cert exists — OK"
            log_info "Wildcard cert covers both ${DASH_DOMAIN} and ${SELF_STEAL_DOMAIN}"
            return 0
        fi

        prev_label="$label"
    done

    log_error "Failed to issue wildcard cert with all CAs."
    log_error "See log: ${ACME_HOME}/acme.sh.log"
    return 1
}

# ─── Install nginx from official repo ──────────────────────────────────────

install_nginx() {
    log_step "Installing nginx (official repo)"

    curl -fsSL https://nginx.org/keys/nginx_signing.key \
        | gpg --yes --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg

    local codename
    codename=$(lsb_release -cs 2>/dev/null || (. /etc/os-release && echo "${VERSION_CODENAME:-${UBUNTU_CODENAME:-noble}}"))

    cat > /etc/apt/sources.list.d/nginx.list <<EOF
deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] http://nginx.org/packages/ubuntu ${codename} nginx
EOF

    cat > /etc/apt/preferences.d/99-nginx <<EOF
Package: nginx*
Pin: origin nginx.org
Pin-Priority: 900
EOF

    apt_update
    apt_install nginx
}

# ─── Self-steal site content ──────────────────────────────────────────────
#
# nginx.conf below points the camouflage vhost at $SELF_STEAL_ROOT and guards
# it with $HTPASSWD_FILE, but nothing ever created either. nginx starts anyway
# (auth_basic_user_file is opened lazily, per request), so the breakage only
# showed up as 500s on the self-steal domain — exactly the domain that is
# supposed to look like an ordinary site to a censor.

prepare_self_steal_site() {
    log_step "Preparing self-steal site"

    mkdir -p "$SELF_STEAL_ROOT"
    if [[ ! -s "${SELF_STEAL_ROOT}/index.html" ]]; then
        cat > "${SELF_STEAL_ROOT}/index.html" <<'HTMLEOF'
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>It works</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>body{font-family:system-ui,sans-serif;margin:8vh auto;max-width:40rem;padding:0 1rem;color:#222}</style>
</head>
<body><h1>It works</h1><p>This site is under construction.</p></body>
</html>
HTMLEOF
        log_info "Created ${SELF_STEAL_ROOT}/index.html"
    else
        log_info "${SELF_STEAL_ROOT}/index.html already present, keeping it"
    fi
    chown -R www-data:www-data "$SELF_STEAL_ROOT" 2>/dev/null || true

    if [[ -s "$HTPASSWD_FILE" ]]; then
        log_info "${HTPASSWD_FILE} already present, keeping it"
        return 0
    fi

    # openssl is already a dependency of the acme.sh step, so generate the
    # hash with it rather than pulling in apache2-utils for htpasswd(1).
    local user="site" pass hash
    pass=$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)
    hash=$(openssl passwd -apr1 "$pass")
    printf '%s:%s\n' "$user" "$hash" > "$HTPASSWD_FILE"
    chmod 640 "$HTPASSWD_FILE"
    chown root:www-data "$HTPASSWD_FILE" 2>/dev/null || true
    log_info "Created ${HTPASSWD_FILE} (user: ${user}, password: ${pass})"
}

# ─── Configure nginx ───────────────────────────────────────────────────────

configure_nginx() {
    log_step "Configuring nginx"

    # The self-steal vhost is whatever the camouflage state says it is, so a
    # re-run of the deploy does not quietly put the basic-auth prompt back on
    # a host where someone replaced it.
    camo_load_state
    write_nginx_conf
    log_info "nginx config written to ${NGINX_CFG}"
    log_info "Self-steal vhost: $(camo_describe)"
}

write_nginx_conf() {
    cat > "$NGINX_CFG" <<NGINXEOF
user www-data;
worker_processes auto;
pid /run/nginx.pid;

error_log /var/log/nginx/error.log;

events {
    worker_connections 1024;
}

http {
    sendfile on;
    tcp_nopush on;
    types_hash_max_size 2048;

    # A default install announcing "nginx/1.30.4" on a domain that is supposed
    # to be somebody's ordinary site is a free hint for a prober.
    server_tokens off;

    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384";
    ssl_prefer_server_ciphers on;

    log_format proxlog '\$status (\$proxy_protocol_addr) \$remote_user [\$time_local]';
    access_log /var/log/nginx/access.log proxlog;

    gzip on;

    server {
        access_log off;
        listen 127.0.0.1:8081;
        return 204;
    }

    server {
        listen 127.0.0.1:8001 ssl default_server proxy_protocol;
        http2 on;
        server_name _;

        set_real_ip_from 127.0.0.1;
        real_ip_header proxy_protocol;

        ssl_reject_handshake on;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_session_timeout 3m;
        ssl_session_cache shared:SSL:3m;

        access_log /var/log/nginx/access.log proxlog;
    }

    server {
        listen 127.0.0.1:8001 ssl proxy_protocol;
        http2 on;
        server_name ${SELF_STEAL_DOMAIN};

        set_real_ip_from 127.0.0.1;
        real_ip_header proxy_protocol;

        ssl_certificate ${ACME_SS_FC};
        ssl_certificate_key ${ACME_SS_KEY};

        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_ciphers "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384";
        ssl_prefer_server_ciphers on;

        # No ssl_stapling: Let's Encrypt dropped OCSP, their certificates carry
        # no responder URL, and nginx warns about it on every config test.
        resolver 1.1.1.1 1.0.0.1 valid=300s;
        resolver_timeout 5s;

$(camo_render_vhost_body)
    }
}
NGINXEOF
}

# ─── Camouflage state ──────────────────────────────────────────────────────

camo_load_state() {
    CAMO_MODE="auth"
    CAMO_PROFILE=""
    CAMO_ORIGIN=""
    CAMO_PATHS=""
    CAMO_WS_PATH=""
    CAMO_WS_PORT="2096"
    [[ -f "$CAMO_STATE_FILE" ]] || return 0
    # shellcheck disable=SC1090
    source "$CAMO_STATE_FILE" 2>/dev/null || true
}

camo_save_state() {
    cat > "$CAMO_STATE_FILE" <<EOF
# Written by dd.sh — what the self-steal vhost answers. Read back by
# configure_nginx, so a full dd.sh re-run keeps the camouflage.
CAMO_MODE="${CAMO_MODE}"
CAMO_PROFILE="${CAMO_PROFILE}"
CAMO_ORIGIN="${CAMO_ORIGIN}"
CAMO_PATHS="${CAMO_PATHS}"
CAMO_WS_PATH="${CAMO_WS_PATH}"
CAMO_WS_PORT="${CAMO_WS_PORT}"
EOF
    chmod 600 "$CAMO_STATE_FILE"
}

camo_describe() {
    case "$CAMO_MODE" in
        mirror) printf 'mirror of %s' "$CAMO_ORIGIN" ;;
        site)   printf 'local site (%s)' "${CAMO_PROFILE:-unknown}" ;;
        *)      printf 'basic-auth prompt (no camouflage)' ;;
    esac
}

# ─── Camouflage: the self-steal vhost body ─────────────────────────────────

camo_render_vhost_body() {
    case "$CAMO_MODE" in
        mirror) camo_body_mirror ;;
        site)   camo_body_site ;;
        *)      camo_body_auth ;;
    esac
    camo_body_ws
}

camo_body_auth() {
    cat <<EOF
        auth_basic "Access restricted, enter login & password";
        auth_basic_user_file ${HTPASSWD_FILE};

        root ${SELF_STEAL_ROOT};
        index index.html;
EOF
}

# The strongest answer to active probing is not a convincing imitation, it is
# the real thing: every request the prober makes is answered by the origin
# itself, headers included (proxy_pass_header Server/Date keeps nginx from
# stamping its own). Nothing to compare against the real site, because this
# *is* the real site's bytes.
camo_body_mirror() {
    cat <<EOF
        set \$camo_origin "${CAMO_ORIGIN}";

        location / {
            proxy_pass https://\$camo_origin\$request_uri;
            proxy_set_header Host ${CAMO_ORIGIN};
            proxy_ssl_name ${CAMO_ORIGIN};
            proxy_ssl_server_name on;
            proxy_ssl_protocols TLSv1.2 TLSv1.3;
            proxy_http_version 1.1;
            proxy_pass_header Server;
            proxy_pass_header Date;
            proxy_hide_header Alt-Svc;
            proxy_connect_timeout 5s;
            proxy_read_timeout 60s;
            proxy_send_timeout 60s;
            proxy_buffering off;
            error_page 502 503 504 = @camo_origin_down;
        }

        # An upstream hiccup must not turn into an nginx error page, which is
        # exactly the thing a prober would notice.
        location @camo_origin_down {
            default_type text/html;
            return 503 "<!doctype html><title>Service Unavailable</title><h1>503 Service Unavailable</h1>";
        }
EOF
}

camo_body_site() {
    cat <<EOF
        root ${SELF_STEAL_ROOT};
        index index.html;
EOF
    cat <<'EOF'
        charset utf-8;

        error_page 403 404 /404.html;
        location = /404.html {
            internal;
        }

        location / {
            try_files $uri $uri/ =404;
        }

        location = /robots.txt {
            access_log off;
        }
        location = /favicon.ico {
            access_log off;
            log_not_found off;
        }
        location ~* \.(?:css|js|svg|png|jpg|webp|woff2)$ {
            expires 7d;
            add_header Cache-Control "public, max-age=604800" always;
        }
EOF
    camo_body_paths
}

# Paths lifted out of the xray config (see cmd_camouflage_paths). A prober who
# learned a real VPN path and replays it over plain TLS must not fall through
# to a static-file 404 — a site that serves /api/tts/makeVoice as a missing
# file is a site that does not own that endpoint.
camo_body_paths() {
    local path
    for path in $CAMO_PATHS; do
        # The ws endpoint is one of these paths, but it needs a location of
        # its own (see camo_body_ws) and nginx refuses duplicates.
        [[ -n "$CAMO_WS_PATH" && "$path" == "$CAMO_WS_PATH" ]] && continue
        cat <<EOF

        location = ${path} {
            default_type application/json;
            add_header Cache-Control "no-store" always;
            add_header Vary "Authorization" always;
            return 401 '{"error":{"code":"unauthorized","message":"Authorization required."}}';
        }
EOF
    done
}

# ─── Camouflage: the ws+tls endpoint ───────────────────────────────────────

# 443 is taken by reality, and that is exactly what makes room for ws+tls:
# a client that fails reality's authentication is relayed verbatim to `dest`,
# which is this vhost with its real certificate. So the VPN gets a second
# transport on the same port and the same domain, and reality keeps the port
# to itself — the two never compete for a listener.
#
# TLS is terminated by nginx rather than by a second xray inbound holding the
# same certificate. An xray inbound would answer probes with Go's TLS
# fingerprint instead of nginx's, which would weaken the camouflage for
# *every* request to this domain, not just for the ws path.
#
# Only an Upgrade request belongs to the VPN. Everything else on this path
# has to answer exactly like the rest of the site, otherwise the host grows
# the one URL that distinguishes it from the thing it is mirroring — so the
# non-Upgrade branch is whatever the current camouflage mode would have said.
camo_body_ws() {
    [[ -n "$CAMO_WS_PATH" ]] || return 0

    cat <<EOF

        location = ${CAMO_WS_PATH} {
            error_page 418 = @sauce_ws;
            if (\$http_upgrade ~* "^websocket\$") { return 418; }

$(camo_ws_passthrough)
        }

        location @sauce_ws {
            # A ws client cannot answer a basic-auth challenge, and in auth
            # mode the vhost challenges everything. Reaching this location
            # already required the exact path and a real handshake.
            auth_basic off;
            proxy_pass http://127.0.0.1:${CAMO_WS_PORT};
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_connect_timeout 5s;
            # xray opens one ws connection per proxied connection and closes
            # idle ones itself; this only bounds the sockets nginx holds for a
            # peer that went away without a FIN.
            proxy_read_timeout 600s;
            proxy_send_timeout 600s;
            proxy_buffering off;
        }
EOF
}

# What the ws path answers when it is not a WebSocket handshake: the same
# thing the surrounding camouflage answers for every other path.
camo_ws_passthrough() {
    case "$CAMO_MODE" in
        mirror)
            cat <<EOF
            proxy_pass https://\$camo_origin\$request_uri;
            proxy_set_header Host ${CAMO_ORIGIN};
            proxy_ssl_name ${CAMO_ORIGIN};
            proxy_ssl_server_name on;
            proxy_ssl_protocols TLSv1.2 TLSv1.3;
            proxy_http_version 1.1;
            proxy_pass_header Server;
            proxy_pass_header Date;
            proxy_hide_header Alt-Svc;
            proxy_connect_timeout 5s;
            proxy_read_timeout 60s;
            proxy_send_timeout 60s;
            proxy_buffering off;
            error_page 502 503 504 = @camo_origin_down;
EOF
            ;;
        site)
            cat <<'EOF'
            default_type application/json;
            add_header Cache-Control "no-store" always;
            add_header Vary "Authorization" always;
            return 401 '{"error":{"code":"unauthorized","message":"Authorization required."}}';
EOF
            ;;
        *)
            # auth mode: no location-level body, so the server-level
            # auth_basic and root apply and this path looks like any other.
            printf '            # inherits the vhost default (basic-auth)\n'
            ;;
    esac
}

# ─── Camouflage: static site profiles ──────────────────────────────────────

camo_profile_known() {
    case "$1" in
        cheapchat|status|cdn|auth) return 0 ;;
        *) return 1 ;;
    esac
}

camo_list_profiles() {
    cat <<'EOF'
Profiles for 'dd.sh camouflage <profile>':

  cheapchat  (default) Mirror of https://cheapchat.net — the self-steal vhost
             reverse-proxies the real site, so active probing gets the real
             site's own bytes and headers. CheapChat is an AI chat: streaming
             replies, generated images and voice messages mean one user
             hammering one host all day is exactly what it should look like.
             Needs outbound HTTPS from the server to cheapchat.net.

  status     Local "platform status" page for a monitored API, refreshing
             itself every 30s. Status pages are polled by monitors around the
             clock, so constant traffic from the same client is what they
             look like. No outbound dependency.

  cdn        Local static edge node: landing page, cache headers, and the kind
             of 404 an asset host returns. An app pulling images and bundles
             makes hundreds of requests per session. No outbound dependency.

  auth       Back to the historical basic-auth prompt (undo the camouflage).

  mirror --origin <host>   Like cheapchat, against a host you choose.
EOF
}

camo_write_site() {
    local profile="$1"
    mkdir -p "$SELF_STEAL_ROOT"

    if [[ -s "${SELF_STEAL_ROOT}/index.html" && ! -f "${SELF_STEAL_ROOT}/.dd-camouflage" ]]; then
        cp -a "${SELF_STEAL_ROOT}/index.html" "${SELF_STEAL_ROOT}/index.html.pre-camouflage" 2>/dev/null || true
        log_info "Kept previous page as ${SELF_STEAL_ROOT}/index.html.pre-camouflage"
    fi

    case "$profile" in
        status) camo_site_status ;;
        cdn)    camo_site_cdn ;;
        *)      camo_site_status ;;
    esac

    printf '%s\n' "$profile" > "${SELF_STEAL_ROOT}/.dd-camouflage"
    chown -R www-data:www-data "$SELF_STEAL_ROOT" 2>/dev/null || true
}

# Pages a prober can read end to end without hitting a single missing file:
# every asset the markup references is written here too, because a 404 on the
# site's own favicon is the sort of detail that says "this is not a site".
camo_site_common() {
    cat > "${SELF_STEAL_ROOT}/robots.txt" <<'EOF'
User-agent: *
Disallow: /api/
Disallow: /internal/
EOF

    cat > "${SELF_STEAL_ROOT}/favicon.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="7" fill="#1f2937"/><path d="M9 20.5 15 10l6 10.5z" fill="#38bdf8"/></svg>
EOF

    cat > "${SELF_STEAL_ROOT}/404.html" <<'EOF'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>404 Not Found</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#f6f7f9;color:#111827;font:15px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Arial,sans-serif}
.b{text-align:center}.b h1{font-size:44px;margin:0;font-weight:600}.b p{color:#6b7280;margin:6px 0 0}</style>
</head><body><div class="b"><h1>404</h1><p>The requested resource was not found on this server.</p></div></body></html>
EOF
}

camo_site_status() {
    camo_site_common
    cat > "${SELF_STEAL_ROOT}/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<meta http-equiv="refresh" content="30">
<title>Platform Status</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<style>
:root{--ok:#16a34a;--bg:#f6f7f9;--card:#fff;--line:#e5e7eb;--muted:#6b7280}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:#111827;font:15px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Arial,sans-serif}
.wrap{max-width:720px;margin:0 auto;padding:48px 20px 64px}
h1{font-size:20px;margin:0 0 2px}
.sub{color:var(--muted);font-size:13px;margin-bottom:26px}
.banner{background:var(--card);border:1px solid var(--line);border-left:4px solid var(--ok);border-radius:8px;padding:15px 18px;margin-bottom:22px;font-weight:600}
.card{background:var(--card);border:1px solid var(--line);border-radius:8px;overflow:hidden}
.row{display:flex;justify-content:space-between;align-items:center;padding:13px 18px;border-top:1px solid var(--line)}
.row:first-child{border-top:0}
.ok{color:var(--ok);font-size:13px;font-weight:600}
.dot{display:inline-block;width:7px;height:7px;border-radius:50%;background:var(--ok);margin-right:7px;vertical-align:1px}
footer{color:var(--muted);font-size:12px;margin-top:22px}
</style>
</head>
<body>
<div class="wrap">
<h1>Platform Status</h1>
<div class="sub">Live availability of the public API and delivery edges. This page refreshes automatically.</div>
<div class="banner"><span class="dot"></span>All systems operational</div>
<div class="card">
<div class="row"><span>Public API</span><span class="ok">Operational</span></div>
<div class="row"><span>Media delivery</span><span class="ok">Operational</span></div>
<div class="row"><span>Realtime channel</span><span class="ok">Operational</span></div>
<div class="row"><span>Background jobs</span><span class="ok">Operational</span></div>
</div>
<footer>Checks run every 30 seconds from three regions. Incident history is kept for 90 days.</footer>
</div>
</body>
</html>
EOF
}

camo_site_cdn() {
    camo_site_common
    cat > "${SELF_STEAL_ROOT}/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Edge Node</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<style>
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0f172a;color:#e2e8f0;font:15px/1.7 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
.b{max-width:520px;padding:0 24px}
h1{font-size:17px;font-weight:600;margin:0 0 10px;color:#38bdf8}
p{margin:0 0 10px;color:#94a3b8}
code{color:#e2e8f0}
</style>
</head>
<body>
<div class="b">
<h1>Static edge node</h1>
<p>This host serves cached static assets for application clients. It does not accept browsing traffic.</p>
<p>Objects are addressed directly, for example <code>/a/3f9c/app.2b41d7.js</code>.</p>
<p>Requests without a valid object key are rejected.</p>
</div>
</body>
</html>
EOF
}

# ─── Reading an already deployed host ──────────────────────────────────────

# The subcommands are meant to be run long after the deploy, from a one-liner
# with no arguments, so every value they need is read back off the box — the
# same sources dd-fix.sh uses.
detect_installed_setup() {
    MARZBAN_ENV="${MARZBAN_DIR}/.env"
    MARZBAN_COMPOSE="${MARZBAN_DIR}/docker-compose.yml"

    local value
    if [[ -z "$DASH_DOMAIN" ]]; then
        value=$(env_get XRAY_SUBSCRIPTION_URL_PREFIX)
        [[ -n "$value" ]] && DASH_DOMAIN=$(sed -e 's|https\?://||' -e 's|/.*||' <<<"$value")
    fi
    if [[ -z "$DASH_DOMAIN" && -f "$HAPROXY_CFG" ]]; then
        DASH_DOMAIN=$(grep -oP 'req\.ssl_sni\s+-i\s+end\s+\K\S+' "$HAPROXY_CFG" 2>/dev/null | head -1 || true)
    fi

    # The self-steal host is whatever reality presents to the world; the nginx
    # vhost only has to agree with it.
    if [[ -z "$SELF_STEAL_DOMAIN" && -s "$XRAY_JSON" ]] && command -v jq &>/dev/null; then
        SELF_STEAL_DOMAIN=$(jq -r '[.inbounds[]?.streamSettings?.realitySettings?.serverNames[]?] | first // empty' \
            "$XRAY_JSON" 2>/dev/null || true)
    fi
    if [[ -z "$SELF_STEAL_DOMAIN" && -f "$NGINX_CFG" ]]; then
        SELF_STEAL_DOMAIN=$(grep -oP '^\s*server_name\s+\K[^;_\s]+' "$NGINX_CFG" 2>/dev/null \
            | grep -v '^_$' | head -1 || true)
    fi

    if [[ -f "$NGINX_CFG" ]]; then
        [[ -z "${ACME_SS_FC:-}" ]] && ACME_SS_FC=$(grep -oP '^\s*ssl_certificate\s+\K[^;]+' "$NGINX_CFG" | head -1 || true)
        [[ -z "${ACME_SS_KEY:-}" ]] && ACME_SS_KEY=$(grep -oP '^\s*ssl_certificate_key\s+\K[^;]+' "$NGINX_CFG" | head -1 || true)
        value=$(grep -oP '^\s*root\s+\K[^;]+' "$NGINX_CFG" | head -1 || true)
        [[ -n "$value" ]] && SELF_STEAL_ROOT="$value"
    fi
    if [[ -z "${ACME_SS_FC:-}" && -n "$SELF_STEAL_DOMAIN" ]]; then
        ACME_SS_FC="${ACME_HOME}/${SELF_STEAL_DOMAIN}_ecc/fullchain.cer"
        ACME_SS_KEY="${ACME_HOME}/${SELF_STEAL_DOMAIN}_ecc/${SELF_STEAL_DOMAIN}.key"
    fi

    value=$(env_get UVICORN_PORT);  [[ -n "$value" ]] && UVICORN_PORT="$value"
    value=$(env_get XRAY_JSON);     [[ -n "$value" ]] && XRAY_JSON="$value"
    MARZBAN_DATA_DIR=$(dirname "$XRAY_JSON")
    SAUCE_PY_DIR="${MARZBAN_DATA_DIR}/sauce/py"

    if [[ -z "$SELF_STEAL_DOMAIN" ]]; then
        log_error "Could not work out the self-steal domain."
        log_error "Pass it with --ss-domain, or check ${NGINX_CFG} and ${XRAY_JSON}."
        return 1
    fi
    return 0
}

# Where a given host is actually answered from. This is what decides whether a
# path can be camouflaged in nginx at all: the self-steal host reaches nginx
# through reality's fallback, the panel host is terminated by uvicorn and is
# none of nginx's business.
host_backend() {
    local host="$1"
    if [[ -n "$SELF_STEAL_DOMAIN" && "$host" == "$SELF_STEAL_DOMAIN" ]]; then
        echo "nginx self-steal vhost"
    elif [[ -n "$DASH_DOMAIN" && "$host" == "$DASH_DOMAIN" ]]; then
        echo "marzban panel (uvicorn)"
    else
        echo "unknown"
    fi
}

# Probe the way a censor would: straight at :443 with the right SNI, so the
# answer travels the whole haproxy -> reality -> nginx path. --resolve keeps
# it independent of what public DNS currently says.
probe_code() {
    local host="$1" path="$2"
    curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
        --resolve "${host}:443:127.0.0.1" "https://${host}${path}" 2>/dev/null || echo "000"
}

# A generated config that does not parse is a bug in this script, but on a
# live host it would also be a dead self-steal domain, so never leave one
# behind: validate first, put the old file back if the new one is broken.
nginx_apply() {
    local backup="${NGINX_CFG}.dd-bak"

    [[ -f "$NGINX_CFG" ]] && cp -a "$NGINX_CFG" "$backup"
    write_nginx_conf

    if ! nginx -t 2>&1 | sed 's/^/      /'; then
        log_error "Generated nginx config does not parse — restoring the previous one"
        [[ -f "$backup" ]] && cp -a "$backup" "$NGINX_CFG"
        nginx -t >/dev/null 2>&1 \
            || log_error "The previous config does not parse either — fix ${NGINX_CFG} by hand"
        return 1
    fi

    if systemctl reload nginx 2>/dev/null || systemctl restart nginx; then
        # A reload is graceful: the old workers keep serving until they drain,
        # so probing right now would measure the config we just replaced.
        sleep 2
        log_ok "nginx reloaded"
    else
        log_error "nginx refused to reload — restoring the previous config"
        [[ -f "$backup" ]] && cp -a "$backup" "$NGINX_CFG"
        systemctl restart nginx || true
        return 1
    fi
    log_info "Previous config kept at ${backup}"
}

# ─── Reading host+path pairs out of the xray config ────────────────────────

# Every transport keeps its path in its own settings block, and the host it is
# served under can come from reality, from TLS, or from a Host header. One jq
# pass over all of them, emitting a row per host/path combination.
collect_xray_host_paths() {
    local file="$1"
    jq -r '
      .inbounds[]? as $ib
      | ($ib.streamSettings // {}) as $ss
      | ([ $ss.realitySettings.serverNames[]?,
           $ss.tlsSettings.serverName?,
           $ss.wsSettings.headers.Host?,
           $ss.wsSettings.host?,
           $ss.httpupgradeSettings.host?,
           $ss.xhttpSettings.host?,
           $ss.httpSettings.host[]?
         ] | map(select(type == "string" and . != "")) | unique) as $hosts
      | ([ $ss.wsSettings.path?,
           $ss.xhttpSettings.path?,
           $ss.httpupgradeSettings.path?,
           $ss.splithttpSettings.path?,
           $ss.httpSettings.path?,
           (if (($ss.grpcSettings.serviceName? // "") | tostring) != ""
            then "/" + $ss.grpcSettings.serviceName else empty end)
         ] | map(select(type == "string" and . != "")) | unique) as $paths
      | $hosts[] as $h
      | $paths[] as $p
      | [$h, $p, ($ib.tag // "-"), ($ss.network // "-"), ($ss.security // "none")] | @tsv
    ' "$file" 2>/dev/null | sort -u || true
}

# Paths go into a generated nginx config, so anything that is not a plain
# location target is dropped rather than quoted and hoped for.
path_is_safe() {
    [[ "$1" =~ ^/[A-Za-z0-9._~%!$\&\'\(\)*+,\;=:@/-]*$ ]] && [[ "$1" != "/" ]]
}

# ─── Command: hide-docs ────────────────────────────────────────────────────

# /openapi.json is served by FastAPI whether or not /docs is, so a panel with
# DOCS off still hands a prober the full MarzbanAPI schema — the single most
# conclusive "this is Marzban" answer the host can give. The fix belongs in
# app/__init__.py (openapi_url=None when DOCS is off) but the panel runs a
# pulled image, and an image is exactly what a host cannot change. What a host
# *can* change is the container's environment, which is also what survives
# restart, update and a new image — the same reasoning as fix-setuptools.
#
# So: DOCS stays the single switch, and PYTHONPATH points at a one-file shim
# in the already-mounted data directory. Python imports sitecustomize before
# anything else, the shim reads DOCS, and a panel whose image predates the
# app fix behaves as if it did not.
# Python imports one sitecustomize and no more, so this file cannot belong to
# a single command: sauceme.sh patches the panel's runtime too. Both write this
# same loader and then own only their own file under parts/.
#
# Kept byte-identical with the copy in sauceme.sh. The marker is what tells
# either script that the loader already on disk understands parts/.
write_shim_loader() {
    mkdir -p "${SAUCE_PY_DIR}/parts"

    if grep -q "SAUCE_SHIM_LOADER_V1" "${SAUCE_PY_DIR}/sitecustomize.py" 2>/dev/null; then
        return 0
    fi

    cat > "${SAUCE_PY_DIR}/sitecustomize.py" <<'PYEOF'
"""Entry point for the panel's runtime patches. SAUCE_SHIM_LOADER_V1

Written by dd.sh (hide-docs) and by sauceme.sh (update-html --home-variant 3).
Python imports one sitecustomize and no more, so neither command can own this
file; each writes this loader and drops its own file into parts/ beside it.

Everything here runs on every interpreter start inside the container, so it
must never raise: a sitecustomize that throws is a panel that will not start.
"""

import os
import runpy

_parts_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "parts")

try:
    _parts = sorted(n for n in os.listdir(_parts_dir) if n.endswith(".py"))
except OSError:
    _parts = []

for _part in _parts:
    try:
        runpy.run_path(os.path.join(_parts_dir, _part))
    except Exception:
        pass
PYEOF
    chmod 644 "${SAUCE_PY_DIR}/sitecustomize.py"
}

write_docs_shim() {
    write_shim_loader
    cat > "${SAUCE_PY_DIR}/parts/10-docs.py" <<'PYEOF'
"""Keep FastAPI's docs endpoints closed unless DOCS says otherwise.

Written by dd.sh (hide-docs). Marzban images built before openapi_url was
gated on DOCS serve /openapi.json regardless of DOCS; this puts those images
back under the .env switch without rebuilding them.
"""

import os


def _enabled(value):
    return str(value).strip().strip('"').strip("'").lower() in ("1", "true", "yes", "on")


if not _enabled(os.environ.get("DOCS", "")):
    import fastapi

    _original_init = fastapi.FastAPI.__init__

    def _init(self, *args, **kwargs):
        kwargs["openapi_url"] = None
        kwargs["docs_url"] = None
        kwargs["redoc_url"] = None
        return _original_init(self, *args, **kwargs)

    fastapi.FastAPI.__init__ = _init
PYEOF
    chmod 644 "${SAUCE_PY_DIR}/parts/10-docs.py"
}

cmd_hide_docs() {
    local do_restart=true keep_public_port=false revert=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --marzban-dir)      MARZBAN_DIR="$2"; shift 2 ;;
            --no-restart)       do_restart=false; shift ;;
            --keep-public-port) keep_public_port=true; shift ;;
            --revert)           revert=true; shift ;;
            -h|--help)
                cat <<'EOF'
Usage: dd.sh hide-docs [OPTIONS]

Closes /openapi.json, /docs and /redoc on the panel, and takes the panel off
the public port so the same paths cannot be reached by IP either.

  --keep-public-port   Leave UVICORN_HOST alone (panel stays on 0.0.0.0)
  --no-restart         Only edit .env and write the shim, do not restart
  --revert             Put the panel back the way it was
  --marzban-dir <path> Marzban directory (default: /opt/marzban)
EOF
                return 0 ;;
            *) log_error "hide-docs: unknown argument: $1"; return 1 ;;
        esac
    done

    require_root
    log_step "Hiding the panel's API documentation"
    detect_installed_setup || true

    if [[ ! -f "$MARZBAN_ENV" ]]; then
        log_error "${MARZBAN_ENV} not found — is Marzban installed in ${MARZBAN_DIR}?"
        return 1
    fi

    if [[ "$revert" == true ]]; then
        env_set "DOCS" "\"True\""
        rm -f "${SAUCE_PY_DIR}/parts/10-docs.py"

        # Only this command's part goes; sauceme.sh may have left one of its
        # own here, and dropping PYTHONPATH would silently switch that off too.
        if [[ -z "$(ls -A "${SAUCE_PY_DIR}/parts" 2>/dev/null)" ]]; then
            rm -f "${SAUCE_PY_DIR}/sitecustomize.py"
            local current_pp
            current_pp=$(env_get PYTHONPATH)
            if [[ "$current_pp" == "$SAUCE_PY_DIR" ]]; then
                sed -i '/^\s*PYTHONPATH\s*=/d' "$MARZBAN_ENV"
            elif [[ -n "$current_pp" ]]; then
                env_set "PYTHONPATH" "\"${current_pp//:$SAUCE_PY_DIR/}\""
            fi
        else
            log_info "Other runtime patches are still installed — PYTHONPATH kept"
        fi

        env_set "UVICORN_HOST" "\"0.0.0.0\""
        log_info "Reverted: DOCS=True, docs patch removed, panel back on 0.0.0.0"
        [[ "$do_restart" == true ]] && restart_panel
        return 0
    fi

    write_docs_shim
    log_info "Shim written to ${SAUCE_PY_DIR}/sitecustomize.py"

    env_set "DOCS" "\"False\""
    log_info "DOCS = False  (docs_url, redoc_url and openapi_url all become None)"

    local current_pp
    current_pp=$(env_get PYTHONPATH)
    if [[ -z "$current_pp" ]]; then
        env_set "PYTHONPATH" "\"${SAUCE_PY_DIR}\""
    elif [[ ":${current_pp}:" != *":${SAUCE_PY_DIR}:"* ]]; then
        env_set "PYTHONPATH" "\"${current_pp}:${SAUCE_PY_DIR}\""
    fi
    log_info "PYTHONPATH = $(env_get PYTHONPATH)"

    # Closing the documented paths is pointless while the whole panel answers
    # on a public port: a scan of the address finds uvicorn, /dashboard/ and
    # the login API without ever asking the domain. haproxy reaches the panel
    # over loopback, so binding there costs nothing — but only say that when
    # haproxy really is the thing in front.
    if [[ "$keep_public_port" == true ]]; then
        log_warn "Leaving UVICORN_HOST as is (--keep-public-port): :${UVICORN_PORT} stays reachable from outside"
    elif grep -qF "127.0.0.1:${UVICORN_PORT}" "$HAPROXY_CFG" 2>/dev/null; then
        env_set "UVICORN_HOST" "\"127.0.0.1\""
        log_info "UVICORN_HOST = 127.0.0.1  (haproxy keeps reaching the panel over loopback)"
    else
        log_warn "haproxy does not forward to 127.0.0.1:${UVICORN_PORT} — leaving UVICORN_HOST alone"
        log_warn "Without a local front proxy, binding the panel to loopback would cut it off."
    fi

    if [[ "$do_restart" != true ]]; then
        log_warn "Skipped restart (--no-restart). Changes apply once the container is recreated."
        return 0
    fi

    restart_panel || return 1
    verify_docs_hidden
}

restart_panel() {
    log_info "Recreating the panel so the new environment is picked up…"
    if command -v marzban &>/dev/null; then
        marzban restart -n >/dev/null 2>&1 || { log_error "marzban restart failed"; return 1; }
    elif [[ -f "$MARZBAN_COMPOSE" ]]; then
        (cd "$MARZBAN_DIR" && docker compose up -d) >/dev/null 2>&1 \
            || { log_error "docker compose up -d failed"; return 1; }
    else
        log_error "Neither the marzban CLI nor ${MARZBAN_COMPOSE} is available"
        return 1
    fi
    log_ok "Panel restarted"
}

verify_docs_hidden() {
    log_step "Checking from outside"

    [[ -z "$DASH_DOMAIN" ]] && { log_warn "Dashboard domain unknown — skipping checks"; return 0; }

    # uvicorn binds a few seconds after compose returns.
    local deadline=$((SECONDS + 90)) dash_code=000
    while [[ $SECONDS -lt $deadline ]]; do
        dash_code=$(probe_code "$DASH_DOMAIN" "/dashboard/")
        [[ "$dash_code" == "200" ]] && break
        sleep 3
    done

    local openapi_code docs_code redoc_code
    openapi_code=$(probe_code "$DASH_DOMAIN" "/openapi.json")
    docs_code=$(probe_code "$DASH_DOMAIN" "/docs")
    redoc_code=$(probe_code "$DASH_DOMAIN" "/redoc")

    log_info "https://${DASH_DOMAIN}/dashboard/   -> ${dash_code}"
    log_info "https://${DASH_DOMAIN}/openapi.json -> ${openapi_code}"
    log_info "https://${DASH_DOMAIN}/docs         -> ${docs_code}"
    log_info "https://${DASH_DOMAIN}/redoc        -> ${redoc_code}"

    local problems=()
    [[ "$dash_code" == "200" ]]    || problems+=("the panel itself stopped answering (/dashboard/ -> ${dash_code})")
    [[ "$openapi_code" == "404" ]] || problems+=("/openapi.json is still served (${openapi_code})")
    [[ "$docs_code" == "404" ]]    || problems+=("/docs is still served (${docs_code})")
    [[ "$redoc_code" == "404" ]]   || problems+=("/redoc is still served (${redoc_code})")

    if ss -tln 2>/dev/null | grep -qE "0\.0\.0\.0:${UVICORN_PORT}\s"; then
        log_warn "The panel still listens on 0.0.0.0:${UVICORN_PORT} — reachable by bare IP"
    else
        log_ok "Nothing public on :${UVICORN_PORT} any more"
    fi

    if [[ ${#problems[@]} -gt 0 ]]; then
        log_error "Not done:"
        local entry
        for entry in "${problems[@]}"; do log_error "  ${entry}"; done
        return 1
    fi
    log_ok "Documentation endpoints are closed and the panel still works"
}

# ─── Command: camouflage ───────────────────────────────────────────────────

cmd_camouflage() {
    local profile="" origin="" do_reload=true

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --origin)      origin="$2"; shift 2 ;;
            --ss-domain)   SELF_STEAL_DOMAIN="$2"; shift 2 ;;
            --list)        camo_list_profiles; return 0 ;;
            --no-reload)   do_reload=false; shift ;;
            -h|--help)
                cat <<'EOF'
Usage: dd.sh camouflage [PROFILE] [OPTIONS]

Replaces the basic-auth prompt on the self-steal domain with something that
survives being probed. Run with --list to see the profiles.

  --origin <host>   Host to mirror (implied by the cheapchat profile)
  --ss-domain <d>   Self-steal domain, if it cannot be detected
  --no-reload       Write the config but do not reload nginx
EOF
                return 0 ;;
            -*) log_error "camouflage: unknown option: $1"; return 1 ;;
            *)  profile="$1"; shift ;;
        esac
    done

    profile="${profile:-cheapchat}"
    if ! camo_profile_known "$profile" && [[ "$profile" != "mirror" ]]; then
        log_error "Unknown profile: ${profile}"
        camo_list_profiles
        return 1
    fi

    require_root
    log_step "Setting the self-steal camouflage: ${profile}"
    detect_installed_setup || return 1
    camo_load_state

    case "$profile" in
        cheapchat)
            CAMO_MODE="mirror"; CAMO_PROFILE="cheapchat"
            CAMO_ORIGIN="${origin:-cheapchat.net}"
            ;;
        mirror)
            [[ -z "$origin" ]] && { log_error "mirror needs --origin <host>"; return 1; }
            CAMO_MODE="mirror"; CAMO_PROFILE="mirror"; CAMO_ORIGIN="$origin"
            ;;
        status|cdn)
            CAMO_MODE="site"; CAMO_PROFILE="$profile"; CAMO_ORIGIN=""
            camo_write_site "$profile"
            log_info "Wrote the ${profile} pages to ${SELF_STEAL_ROOT}"
            ;;
        auth)
            CAMO_MODE="auth"; CAMO_PROFILE=""; CAMO_ORIGIN=""
            log_warn "Going back to the basic-auth prompt — a prober sees a bare 401"
            ;;
    esac

    if [[ "$CAMO_MODE" == "mirror" ]]; then
        if curl -s -o /dev/null --max-time 15 "https://${CAMO_ORIGIN}/"; then
            log_ok "${CAMO_ORIGIN} answers from this server"
        else
            log_warn "${CAMO_ORIGIN} did not answer from this server."
            log_warn "The mirror is only as reachable as its origin; probers would get 503."
        fi
    fi

    camo_save_state
    log_info "Self-steal domain: ${SELF_STEAL_DOMAIN}"
    log_info "Camouflage       : $(camo_describe)"

    [[ "$do_reload" != true ]] && { log_warn "Skipped reload (--no-reload)"; return 0; }

    nginx_apply || return 1
    camo_probe_report
}

# ─── Command: camouflage-paths ─────────────────────────────────────────────

# A path from the xray config is a path some client hits constantly. If the
# same path answers "404, no such file" to anyone who replays it over plain
# TLS, the host is claiming it does not own an endpoint its own users depend
# on. These are the pairs a prober can learn, so these are the pairs that have
# to answer like the rest of the site.
cmd_camouflage_paths() {
    local do_reload=true xray_file=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --xray-json)  xray_file="$2"; shift 2 ;;
            --ss-domain)  SELF_STEAL_DOMAIN="$2"; shift 2 ;;
            --no-reload)  do_reload=false; shift ;;
            -h|--help)
                cat <<'EOF'
Usage: dd.sh camouflage-paths [OPTIONS]

Collects every host+path pair out of the xray config, works out where each
host is answered from, and makes the self-steal host's paths answer like a
real endpoint instead of a missing file.

  --xray-json <path>  xray config (default: the panel's XRAY_JSON)
  --ss-domain <d>     Self-steal domain, if it cannot be detected
  --no-reload         Write the config but do not reload nginx
EOF
                return 0 ;;
            *) log_error "camouflage-paths: unknown argument: $1"; return 1 ;;
        esac
    done

    require_root
    log_step "Collecting host+path pairs from the xray config"

    command -v jq &>/dev/null || { log_error "jq is required for this command"; return 1; }
    detect_installed_setup || return 1
    [[ -n "$xray_file" ]] && XRAY_JSON="$xray_file"

    if [[ ! -s "$XRAY_JSON" ]]; then
        log_error "xray config not found: ${XRAY_JSON}"
        return 1
    fi
    if ! jq empty "$XRAY_JSON" 2>/dev/null; then
        log_error "${XRAY_JSON} is not valid JSON — fix it first (marzban fix-xray-json)"
        return 1
    fi

    camo_load_state

    local rows
    rows=$(collect_xray_host_paths "$XRAY_JSON")
    if [[ -z "$rows" ]]; then
        log_warn "No host+path pairs in ${XRAY_JSON} — nothing to camouflage"
        log_warn "(Transports like plain tcp/reality carry no path.)"
        return 0
    fi

    printf '\n  %-34s %-26s %-20s %s\n' "HOST" "PATH" "INBOUND" "ANSWERED BY"
    printf '  %-34s %-26s %-20s %s\n' "----" "----" "-------" "-----------"

    local selected=() host path tag network security backend
    while IFS=$'\t' read -r host path tag network security; do
        [[ -z "$host" ]] && continue
        backend=$(host_backend "$host")
        printf '  %-34s %-26s %-20s %s\n' "$host" "$path" "${tag} (${network}/${security})" "$backend"
        if [[ "$backend" == "nginx self-steal vhost" ]]; then
            if path_is_safe "$path"; then
                selected+=("$path")
            else
                log_warn "Skipping path that cannot go into a location block: ${path}"
            fi
        fi
    done <<<"$rows"
    echo

    local dest
    dest=$(jq -r '[.inbounds[]?.streamSettings?.realitySettings?.dest?] | map(select(. != null)) | first // empty' \
        "$XRAY_JSON" 2>/dev/null || true)
    [[ -n "$dest" ]] && log_info "reality falls back to ${dest} — that is the nginx self-steal vhost"

    if [[ ${#selected[@]} -eq 0 ]]; then
        log_warn "No paths belong to ${SELF_STEAL_DOMAIN}; nothing for nginx to answer."
        log_warn "Paths on the panel host are served by Marzban itself and are left alone."
        return 0
    fi

    CAMO_PATHS=$(printf '%s\n' "${selected[@]}" | sort -u | tr '\n' ' ')
    CAMO_PATHS="${CAMO_PATHS% }"
    camo_save_state
    log_info "Camouflaging on ${SELF_STEAL_DOMAIN}: ${CAMO_PATHS}"

    if [[ "$CAMO_MODE" == "mirror" ]]; then
        log_info "Mirror of ${CAMO_ORIGIN} is active, so these paths are already answered"
        log_info "by the origin itself — the strongest answer there is. Saved for the"
        log_info "day someone switches to a local profile."
    elif [[ "$CAMO_MODE" == "auth" ]]; then
        log_warn "The self-steal vhost is still the basic-auth prompt, so every path"
        log_warn "answers 401. Run 'dd.sh camouflage' first, then this command again."
    fi

    [[ "$do_reload" != true ]] && { log_warn "Skipped reload (--no-reload)"; return 0; }

    nginx_apply || return 1
    camo_probe_report
}

# ─── Command: ws-tls ───────────────────────────────────────────────────────

# The panel listens on loopback only, and whether it speaks TLS there depends
# on UVICORN_SSL_CERTFILE, so both are tried instead of guessed.
panel_base_url() {
    local port="${UVICORN_PORT:-10000}" url
    for url in "https://127.0.0.1:${port}" "http://127.0.0.1:${port}"; do
        if curl -sk -o /dev/null --max-time 5 "${url}/api/admin/token" 2>/dev/null; then
            printf '%s' "$url"
            return 0
        fi
    done
    return 1
}

# Sets PANEL_URL and PANEL_TOKEN rather than echoing the token: a command
# substitution would run this in a subshell and lose PANEL_URL. An empty token
# is a normal outcome — the host part of the work needs no admin.
panel_login() {
    local user="$1" pass="$2"
    PANEL_URL=""
    PANEL_TOKEN=""
    [[ -n "$user" && -n "$pass" ]] || return 0
    PANEL_URL=$(panel_base_url) || return 0
    PANEL_TOKEN=$(curl -sk --max-time 20 -X POST "${PANEL_URL}/api/admin/token" \
        --data-urlencode "username=${user}" \
        --data-urlencode "password=${pass}" 2>/dev/null \
        | jq -r '.access_token // empty' 2>/dev/null || true)
}

panel_api() {
    local method="$1" path="$2" body="${3:-}"
    if [[ -n "$body" ]]; then
        curl -sk --max-time 180 -X "$method" "${PANEL_URL}${path}" \
            -H "Authorization: Bearer ${PANEL_TOKEN}" \
            -H 'Content-Type: application/json' \
            --data-binary "$body" 2>/dev/null
    else
        curl -sk --max-time 180 -X "$method" "${PANEL_URL}${path}" \
            -H "Authorization: Bearer ${PANEL_TOKEN}" 2>/dev/null
    fi
}

# security is "none" on purpose: nginx already terminated TLS by the time the
# connection gets here. The client still sees ws+tls because the panel host
# entry forces it (see ws_host_json) — the inbound itself must stay plaintext.
ws_inbound_json() {
    jq -n --arg tag "$WS_TLS_TAG" --arg path "$CAMO_WS_PATH" \
          --argjson port "$CAMO_WS_PORT" '
        {
          tag: $tag,
          listen: "127.0.0.1",
          port: $port,
          protocol: "vless",
          settings: { clients: [], decryption: "none" },
          streamSettings: {
            network: "ws",
            security: "none",
            wsSettings: { path: $path }
          },
          sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
        }'
}

# Marzban builds the link from the inbound, so a plaintext inbound would be
# advertised as security=none and no client would wrap it in TLS. The host
# entry is the only place that can override it.
#
# alpn is not cosmetic here: this vhost has http2 on, and HTTP/2 has no
# Upgrade header at all, so a client that negotiates h2 can never complete the
# WebSocket handshake. Pinning http/1.1 is what keeps the upgrade reachable.
ws_host_json() {
    jq -n --arg remark "$1" --arg domain "$SELF_STEAL_DOMAIN" \
          --arg path "$CAMO_WS_PATH" '
        {
          remark: $remark,
          address: $domain,
          port: 443,
          sni: $domain,
          host: $domain,
          path: $path,
          security: "tls",
          alpn: "http/1.1",
          fingerprint: "chrome"
        }'
}

# An already-deployed host may carry a hand-made ws inbound. Adopting it is
# better than adding a second one on a different port: two inbounds answering
# the same purpose is how the reality pair ended up fighting over one port.
ws_detect_inbound() {
    jq -r --arg tag "$WS_TLS_TAG" '
        [ .inbounds[]?
          | select((.streamSettings.network? // "") == "ws")
          | select((.streamSettings.security? // "none") == "none")
          | { path: (.streamSettings.wsSettings.path? // ""),
              port: (.port? // 0),
              tag:  (.tag? // "") } ]
        | map(select(.path != "" and .port != 0))
        | (map(select(.tag == $tag)) + .)
        | first // empty
        | "\(.path)\t\(.port)"
    ' "$XRAY_JSON" 2>/dev/null || true
}

# Writing the core config through the panel restarts xray alone; without an
# admin we fall back to the file plus a panel restart, which also works but
# takes the whole panel down for a few seconds.
ws_push_core_config() {
    local cfg="$1"

    # Pushing an unchanged config would restart xray and drop every live
    # connection for nothing, and this command is meant to be re-runnable.
    if diff -q <(jq -S . <<<"$cfg") <(jq -S . "$XRAY_JSON") >/dev/null 2>&1; then
        log_info "Core config already matches — not restarting anything"
        return 0
    fi

    if [[ -n "$PANEL_TOKEN" ]]; then
        if panel_api PUT /api/core/config "$cfg" | jq -e '.inbounds' >/dev/null 2>&1; then
            log_ok "Core config updated through the panel API (xray restarted)"
            return 0
        fi
        log_warn "Panel API refused the core config — falling back to the file"
    fi

    cp -a "$XRAY_JSON" "${XRAY_JSON}.ws-bak"
    printf '%s\n' "$cfg" > "$XRAY_JSON"
    log_info "Wrote ${XRAY_JSON} (previous kept as ${XRAY_JSON}.ws-bak)"
    restart_panel
}

ws_ensure_inbound() {
    local cfg
    if jq -e --arg tag "$WS_TLS_TAG" \
            '[.inbounds[]? | select(.tag == $tag)] | length > 0' \
            "$XRAY_JSON" >/dev/null 2>&1; then
        cfg=$(jq --arg tag "$WS_TLS_TAG" --arg path "$CAMO_WS_PATH" \
                 --argjson port "$CAMO_WS_PORT" '
            .inbounds |= map(
              if .tag == $tag then
                  .listen = "127.0.0.1"
                | .port = $port
                | .streamSettings.network = "ws"
                | .streamSettings.security = "none"
                | .streamSettings.wsSettings.path = $path
              else . end)' "$XRAY_JSON") || return 1
        log_info "Inbound '${WS_TLS_TAG}' already present — path/port reconciled"
    else
        cfg=$(jq --argjson inb "$(ws_inbound_json)" '.inbounds += [$inb]' "$XRAY_JSON") || return 1
        log_info "Adding inbound '${WS_TLS_TAG}' on 127.0.0.1:${CAMO_WS_PORT}"
    fi
    ws_push_core_config "$cfg"
}

# PUT /api/hosts only replaces the tags present in the payload, so sending one
# tag leaves every other inbound's hosts alone.
ws_ensure_host() {
    local remark="$1" payload

    if [[ -z "$PANEL_TOKEN" ]]; then
        log_warn "No panel admin credentials, so the subscription entry was not created."
        log_warn "Add a host on inbound '${WS_TLS_TAG}' in the dashboard with:"
        log_warn "  address ${SELF_STEAL_DOMAIN}, port 443, sni ${SELF_STEAL_DOMAIN},"
        log_warn "  host ${SELF_STEAL_DOMAIN}, path ${CAMO_WS_PATH}, security tls,"
        log_warn "  alpn http/1.1, fingerprint chrome"
        log_warn "Without security=tls the generated link says security=none and will not connect."
        return 0
    fi

    if panel_api GET /api/hosts \
        | jq -e --arg tag "$WS_TLS_TAG" --arg path "$CAMO_WS_PATH" \
              '[.[$tag][]? | select(.path == $path and .port == 443)] | length > 0' \
              >/dev/null 2>&1; then
        log_info "Subscription entry for '${WS_TLS_TAG}' already exists"
        return 0
    fi

    payload=$(jq -n --arg tag "$WS_TLS_TAG" --argjson host "$(ws_host_json "$remark")" \
                 '{ ($tag): [$host] }')
    if panel_api PUT /api/hosts "$payload" | jq -e --arg tag "$WS_TLS_TAG" '.[$tag]' >/dev/null 2>&1; then
        log_ok "Subscription entry created on '${WS_TLS_TAG}'"
    else
        log_error "Panel API refused the host — create it by hand in the dashboard"
        return 1
    fi
}

# Measured, not assumed: the same two requests a censor would make.
ws_probe_report() {
    local host="$SELF_STEAL_DOMAIN" code
    [[ -n "$CAMO_WS_PATH" ]] || return 0
    log_step "What a prober sees on the ws path"

    code=$(probe_code "$host" "$CAMO_WS_PATH")
    log_info "GET ${CAMO_WS_PATH} without Upgrade -> ${code}"
    case "$code" in
        404) log_warn "  404 on a path this host's own clients use — still a tell" ;;
        000) log_warn "  no answer — check haproxy and nginx" ;;
    esac

    # xray answers 101 to any well-formed handshake, long before it finds out
    # whether the client knows a VLESS user, so this says the path is wired up.
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
        --resolve "${host}:443:127.0.0.1" \
        -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
        -H 'Sec-WebSocket-Version: 13' \
        -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
        "https://${host}${CAMO_WS_PATH}" 2>/dev/null || echo "000")
    log_info "GET ${CAMO_WS_PATH} with Upgrade: websocket -> ${code}"
    case "$code" in
        101)     log_ok "ws+tls is live on 443" ;;
        502|503) log_error "nginx cannot reach the inbound on 127.0.0.1:${CAMO_WS_PORT}" ;;
        *)       log_warn "Expected 101 — is the core running with the new inbound?" ;;
    esac
}

cmd_ws_tls() {
    local path="" port="" remark="" user="" pass="" do_reload=true revert=false
    local detected

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --path)        path="$2";              shift 2 ;;
            --port)        port="$2";              shift 2 ;;
            --remark)      remark="$2";            shift 2 ;;
            --panel-user)  user="$2";              shift 2 ;;
            --panel-pass)  pass="$2";              shift 2 ;;
            --ss-domain)   SELF_STEAL_DOMAIN="$2"; shift 2 ;;
            --no-reload)   do_reload=false;        shift   ;;
            --revert)      revert=true;            shift   ;;
            -h|--help)
                cat <<'EOF'
Usage: dd.sh ws-tls [OPTIONS]

Adds a ws+tls transport on 443 next to reality, without competing with it for
the port. Reality relays every client that fails its authentication to the
self-steal vhost, so nginx terminates TLS with the real certificate and
upgrades one path to a plaintext ws inbound in xray. tcp+reality and
grpc+reality keep the listener to themselves and are not touched.

  --path <p>          WebSocket path (default: /api/chat/stream, or whatever a
                      ws inbound already on this host uses)
  --port <n>          Loopback port of the ws inbound (default: 2096)
  --remark <text>     Subscription entry name ({USERNAME} is expanded by Marzban)
  --panel-user <u>    Panel sudo admin; taken from SUDO_USERNAME in .env if unset
  --panel-pass <p>    Panel sudo password; taken from SUDO_PASSWORD in .env
  --ss-domain <d>     Self-steal domain, if it cannot be detected
  --no-reload         Write the config but do not reload nginx
  --revert            Remove the location, the inbound and the host entry

The path lives in /etc/nginx/.sauce-camouflage, so a later full dd.sh run or
'dd.sh camouflage' regenerates the location instead of dropping it.
EOF
                return 0 ;;
            *) log_error "ws-tls: unknown argument: $1"; return 1 ;;
        esac
    done

    require_root
    command -v jq &>/dev/null || { log_error "jq is required for this command"; return 1; }
    detect_installed_setup || return 1
    camo_load_state

    if [[ ! -s "$XRAY_JSON" ]] || ! jq empty "$XRAY_JSON" 2>/dev/null; then
        log_error "${XRAY_JSON} is missing or not valid JSON — fix it first (marzban fix-xray-json)"
        return 1
    fi

    panel_login "${user:-$(env_get SUDO_USERNAME)}" "${pass:-$(env_get SUDO_PASSWORD)}"
    if [[ -n "$PANEL_TOKEN" ]]; then
        log_info "Authenticated against the panel API at ${PANEL_URL}"
    else
        log_warn "No panel API access — the xray config will be edited on disk"
    fi

    if [[ "$revert" == true ]]; then
        cmd_ws_tls_revert "$do_reload"
        return $?
    fi

    log_step "ws+tls on 443 behind the self-steal vhost"

    # Precedence: what was asked for, then what this host already decided,
    # then what is already running, then the default.
    detected=$(ws_detect_inbound)
    if [[ -n "$CAMO_WS_PATH" ]]; then
        path="${path:-$CAMO_WS_PATH}"
        port="${port:-$CAMO_WS_PORT}"
    elif [[ -n "$detected" ]]; then
        path="${path:-$(cut -f1 <<<"$detected")}"
        port="${port:-$(cut -f2 <<<"$detected")}"
        log_info "Adopting the ws inbound already in the xray config"
    fi
    path="${path:-$WS_TLS_DEFAULT_PATH}"
    port="${port:-2096}"

    if ! path_is_safe "$path"; then
        log_error "Path cannot go into an nginx location block: ${path}"
        return 1
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        log_error "Not a port: ${port}"
        return 1
    fi
    # The panel accepts a config with two inbounds on one port and xray then
    # refuses to start, which looks like the panel breaking for no reason.
    if jq -e --arg tag "$WS_TLS_TAG" --argjson port "$port" \
            '[.inbounds[]? | select(.tag != $tag and .port == $port)] | length > 0' \
            "$XRAY_JSON" >/dev/null 2>&1; then
        log_error "Port ${port} is already taken by another inbound — pick another with --port"
        return 1
    fi

    CAMO_WS_PATH="$path"
    CAMO_WS_PORT="$port"
    camo_save_state

    log_info "Self-steal domain : ${SELF_STEAL_DOMAIN}"
    log_info "Camouflage        : $(camo_describe)"
    log_info "WebSocket path    : ${CAMO_WS_PATH}"
    log_info "ws inbound        : 127.0.0.1:${CAMO_WS_PORT} (vless/ws, plaintext)"

    if [[ "$CAMO_MODE" == "auth" ]]; then
        log_warn "The vhost is still the basic-auth prompt, so this path answers 401"
        log_warn "to anyone without an Upgrade header. Run 'dd.sh camouflage' first."
    fi

    ws_ensure_inbound || return 1
    ws_ensure_host "${remark:-ws+tls 443 ({USERNAME})}" || return 1

    [[ "$do_reload" != true ]] && { log_warn "Skipped reload (--no-reload)"; return 0; }

    nginx_apply || return 1
    ws_probe_report
}

cmd_ws_tls_revert() {
    local do_reload="$1" cfg

    log_step "Removing the ws+tls endpoint"

    if [[ -n "$PANEL_TOKEN" ]]; then
        panel_api PUT /api/hosts "$(jq -n --arg tag "$WS_TLS_TAG" '{ ($tag): [] }')" >/dev/null \
            && log_info "Subscription entry removed"
    else
        log_warn "No panel credentials — remove the host on '${WS_TLS_TAG}' by hand"
    fi

    if jq -e --arg tag "$WS_TLS_TAG" '[.inbounds[]? | select(.tag == $tag)] | length > 0' \
            "$XRAY_JSON" >/dev/null 2>&1; then
        cfg=$(jq --arg tag "$WS_TLS_TAG" '.inbounds |= map(select(.tag != $tag))' "$XRAY_JSON") || return 1
        ws_push_core_config "$cfg"
    fi

    CAMO_WS_PATH=""
    camo_save_state

    [[ "$do_reload" != true ]] && { log_warn "Skipped reload (--no-reload)"; return 0; }
    nginx_apply || return 1
    log_ok "ws+tls removed; reality is untouched"
}

# ─── Command: camouflage-status ────────────────────────────────────────────

cmd_camouflage_status() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ss-domain) SELF_STEAL_DOMAIN="$2"; shift 2 ;;
            -h|--help)   echo "Usage: dd.sh camouflage-status [--ss-domain <domain>]"; return 0 ;;
            *) log_error "camouflage-status: unknown argument: $1"; return 1 ;;
        esac
    done

    require_root
    log_step "Camouflage status"
    detect_installed_setup || return 1
    camo_load_state

    log_info "Self-steal domain : ${SELF_STEAL_DOMAIN}"
    log_info "Dashboard domain  : ${DASH_DOMAIN:-unknown}"
    log_info "Camouflage        : $(camo_describe)"
    log_info "Camouflaged paths : ${CAMO_PATHS:-none}"
    if [[ -n "$CAMO_WS_PATH" ]]; then
        log_info "ws+tls on 443     : ${CAMO_WS_PATH} -> 127.0.0.1:${CAMO_WS_PORT}"
    else
        log_info "ws+tls on 443     : off (see 'dd.sh ws-tls')"
    fi
    camo_probe_report
    ws_probe_report
}

# What a prober would get, measured rather than assumed. A 401 here is the
# failure the whole feature exists to remove.
camo_probe_report() {
    log_step "What a prober sees"

    local code
    code=$(probe_code "$SELF_STEAL_DOMAIN" "/")
    log_info "https://${SELF_STEAL_DOMAIN}/ -> ${code}"
    case "$code" in
        401) log_error "Still a basic-auth prompt: a censor sees a bare 401 and nothing else" ;;
        000) log_warn  "No answer — check that haproxy and nginx are up" ;;
        50*) log_warn  "Server error — the self-steal site is not serving anything usable" ;;
    esac

    local path
    for path in $CAMO_PATHS; do
        # ws_probe_report covers this one, and it has two requests to make.
        [[ -n "$CAMO_WS_PATH" && "$path" == "$CAMO_WS_PATH" ]] && continue
        code=$(probe_code "$SELF_STEAL_DOMAIN" "$path")
        log_info "https://${SELF_STEAL_DOMAIN}${path} -> ${code}"
        [[ "$code" == "404" ]] && log_warn "  404 on a path this host's own clients use — still a tell"
    done
}

# ─── Install & configure haproxy ───────────────────────────────────────────

install_haproxy() {
    log_step "Installing haproxy"
    apt_install haproxy
}

configure_haproxy() {
    log_step "Configuring haproxy"

    cat > "$HAPROXY_CFG" <<HAEOF
global
    log /dev/log local0
    log /dev/log local1 notice
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin
    stats timeout 30s
    user haproxy
    group haproxy
    daemon

    ca-base ${ACME_SS_DIR}
    crt-base ${ACME_SS_DIR}

    ssl-default-bind-ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384
    ssl-default-bind-ciphersuites TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256
    ssl-default-bind-options ssl-min-ver TLSv1.2 no-tls-tickets

defaults
    log     global
    mode    http
    option  httplog
    option  dontlognull
    timeout connect 5000
    timeout client  50000
    timeout server  50000
    errorfile 400 /etc/haproxy/errors/400.http
    errorfile 403 /etc/haproxy/errors/403.http
    errorfile 408 /etc/haproxy/errors/408.http
    errorfile 500 /etc/haproxy/errors/500.http
    errorfile 502 /etc/haproxy/errors/502.http
    errorfile 503 /etc/haproxy/errors/503.http
    errorfile 504 /etc/haproxy/errors/504.http

listen front
    mode tcp
    # defaults above are mode http; without this haproxy warns on every start
    # that 'option httplog' is unusable here and silently falls back to tcplog.
    option tcplog
    bind *:443

    tcp-request inspect-delay 5s
    tcp-request content accept if { req_ssl_hello_type 1 }
    acl is_dashboard req.ssl_sni -i end ${DASH_DOMAIN}

    tcp-request content accept if HTTP

    use_backend panel  if is_dashboard
    use_backend reality if !is_dashboard

backend reality
    mode tcp
    server srv1 127.0.0.1:${REALITY_PORT}

backend panel
    mode tcp
    server srv1 127.0.0.1:${UVICORN_PORT}
HAEOF

    log_info "haproxy config written to ${HAPROXY_CFG}"
}

# ─── Install Cloudflare WARP ───────────────────────────────────────────────

# WARP is an egress helper for PROXY-role servers, not for panels, so it is
# off unless --with-warp is passed. When it is requested, no step here may
# abort the deploy: the panel works fine without WARP, and this used to be the
# longest, most failure-prone part of the run. Every warp-cli call gets a
# timeout — the CLI blocks indefinitely when warp-svc is not up yet.
install_warp() {
    if [[ "$WITH_WARP" != true ]]; then
        log_info "Skipping WARP (not requested; pass --with-warp to install)"
        return 0
    fi

    log_step "Installing Cloudflare WARP"

    local codename
    codename=$(lsb_release -cs 2>/dev/null || (. /etc/os-release && echo "${VERSION_CODENAME:-${UBUNTU_CODENAME:-noble}}"))

    if ! curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
        | gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg; then
        log_warn "Cannot fetch Cloudflare signing key — skipping WARP"
        return 0
    fi

    cat > /etc/apt/sources.list.d/cloudflare-client.list <<EOF
deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ ${codename} main
EOF

    if ! apt_update || ! apt_install cloudflare-warp; then
        log_warn "cloudflare-warp did not install — continuing without WARP"
        rm -f /etc/apt/sources.list.d/cloudflare-client.list
        apt_update || true
        return 0
    fi

    # warp-svc must be accepting connections before warp-cli says anything
    # useful; without the wait the first call fails and the rest cascade.
    systemctl enable --now warp-svc 2>/dev/null || true
    local deadline=$((SECONDS + 60))
    while ! timeout 5 warp-cli --accept-tos status >/dev/null 2>&1; do
        if [[ $SECONDS -ge $deadline ]]; then
            log_warn "warp-svc did not become ready in 60s — continuing without WARP"
            return 0
        fi
        sleep 2
    done

    timeout 60 warp-cli --accept-tos registration new >/dev/null 2>&1 \
        || log_warn "WARP registration already exists or failed, continuing..."
    timeout 30 warp-cli --accept-tos mode proxy      || log_warn "warp-cli mode proxy failed"
    timeout 30 warp-cli --accept-tos proxy port 9091 || log_warn "warp-cli proxy port failed"
    timeout 60 warp-cli --accept-tos connect         || log_warn "warp-cli connect failed"

    log_info "WARP configured in proxy mode on port 9091"
}

# ─── Sysctl tuning ─────────────────────────────────────────────────────────

tune_sysctl() {
    log_step "Applying sysctl tuning (BBR, disable IPv6, conntrack)"

    sysctl_set "net.ipv6.conf.all.disable_ipv6" "1"
    sysctl_set "net.core.default_qdisc" "fq"
    sysctl_set "net.ipv4.tcp_congestion_control" "bbr"

    # The kernel sizes conntrack by RAM (65536 entries up to 4 GB) and keeps an
    # established entry for 5 days. net.netfilter.* exists only while the module
    # is loaded, so it is also loaded at boot: otherwise systemd-sysctl applies
    # sysctl.conf before the keys appear and the limits are lost on reboot.
    if modprobe nf_conntrack 2>/dev/null; then
        echo nf_conntrack > /etc/modules-load.d/nf_conntrack.conf
        sysctl_set "net.netfilter.nf_conntrack_max" "262144"
        sysctl_set "net.netfilter.nf_conntrack_tcp_timeout_established" "7200"
    else
        log_warn "nf_conntrack module is unavailable — conntrack limits left as is"
    fi

    sysctl -p
    log_info "sysctl applied"
}

# ─── Configure DNS (systemd-resolved) ──────────────────────────────────────

configure_dns() {
    log_step "Configuring DNS resolver"

    if [[ ! -f "$RESOLVED_CONF" ]]; then
        log_warn "${RESOLVED_CONF} not found, skipping DNS config"
        return 0
    fi

    cp -n "$RESOLVED_CONF" "${RESOLVED_CONF}.bak" 2>/dev/null || true

    sed -i '/^#\?DNS=/d; /^#\?FallbackDNS=/d' "$RESOLVED_CONF"
    {
        echo "DNS=1.1.1.1 1.0.0.1"
        echo "FallbackDNS=77.88.8.8 77.88.8.1"
    } >> "$RESOLVED_CONF"

    systemctl restart systemd-resolved || true
    log_info "DNS set to 1.1.1.1 / 1.0.0.1"
}

# ─── Marzban .env ──────────────────────────────────────────────────────────

configure_marzban_env() {
    log_step "Configuring Marzban .env"

    if [[ ! -f "$MARZBAN_ENV" ]]; then
        log_warn "${MARZBAN_ENV} not found — creating"
        mkdir -p "$(dirname "$MARZBAN_ENV")"
        touch "$MARZBAN_ENV"
    fi

    env_set "UVICORN_PORT"              "\"${UVICORN_PORT}\""
    env_set "SUB_PROFILE_TITLE"         "\"BLACKTEMPLE VPN BR\""
    env_set "SUB_UPDATE_INTERVAL"       "\"2\""
    env_set "XRAY_SUBSCRIPTION_URL_PREFIX" "\"https://${DASH_DOMAIN}\""
    env_set "UVICORN_SSL_KEYFILE"       "\"${ACME_DM_KEY}\""
    env_set "UVICORN_SSL_CERTFILE"      "\"${ACME_DM_FC}\""

    log_info "Marzban .env updated"
    log_info "  UVICORN_SSL_KEYFILE  = ${ACME_DM_KEY}"
    log_info "  UVICORN_SSL_CERTFILE = ${ACME_DM_FC}"
}

# ─── Add ACME volume to docker-compose ─────────────────────────────────────

add_acme_volume() {
    log_step "Adding ACME cert volume to docker-compose"

    if [[ ! -f "$MARZBAN_COMPOSE" ]]; then
        log_warn "docker-compose.yml not found at ${MARZBAN_COMPOSE}, skipping"
        return 0
    fi

    local volume_entry="${ACME_HOME}:${ACME_HOME}"
    if grep -qF "$volume_entry" "$MARZBAN_COMPOSE" 2>/dev/null; then
        log_info "Volume already present in docker-compose.yml"
        return 0
    fi

    if command -v yq &>/dev/null; then
        yq eval ".services.marzban.volumes += [\"${volume_entry}\"]" -i "$MARZBAN_COMPOSE"
    else
        sed -i "/volumes:/a\\      - ${volume_entry}" "$MARZBAN_COMPOSE"
    fi

    log_info "Added volume: ${volume_entry}"
}

# ─── Crontab for Marzban restart ───────────────────────────────────────────

setup_crontab() {
    if [[ "$SKIP_CRON" == true ]]; then
        log_warn "Skipping crontab setup (--skip-cron)"
        return 0
    fi

    log_step "Setting up crontab"

    local new_cmd='sudo bash -c "$(curl -sL https://raw.githubusercontent.com/V2as/SauceScripts/main/sauceban.sh)" @ restart'
    local current
    current=$(crontab -l 2>/dev/null || true)

    local plain_lines
    plain_lines=$(printf '%s\n' "$current" | awk '!/^[[:space:]]*#/ && !/^[[:space:]]*$/ {print}')
    local count
    count=$(printf '%s\n' "$plain_lines" | grep -c . || true)

    if [[ "$count" -gt 1 ]]; then
        log_warn "Crontab has ${count} active entries — not modifying"
        return 0
    fi
    if [[ "$count" -eq 0 ]]; then
        log_warn "Crontab is empty — nothing to base schedule on"
        return 0
    fi

    local first_line schedule
    first_line=$(printf '%s\n' "$plain_lines" | head -1)

    case "$first_line" in
        [[:space:]]*@*)
            schedule=$(printf '%s\n' "$first_line" | awk '{print $1}')
            ;;
        *)
            schedule=$(printf '%s\n' "$first_line" | awk '{printf "%s %s %s %s %s", $1,$2,$3,$4,$5}')
            ;;
    esac

    local new_line="${schedule} ${new_cmd}"

    if printf '%s\n' "$current" | grep -Fxq "$new_line"; then
        log_info "Crontab entry already exists"
        return 0
    fi

    local tmp
    tmp=$(mktemp /tmp/cron.XXXXXX)
    printf '%s\n\n%s\n' "$current" "$new_line" > "$tmp"

    if crontab "$tmp"; then
        log_info "Added crontab: ${new_line}"
    else
        log_error "Failed to install crontab"
    fi
    rm -f "$tmp"
}

# ─── Harden nginx.service (auto-restart) ──────────────────────────────────

harden_nginx_service() {
    log_step "Hardening nginx.service"

    local service_file=""
    local paths=(
        "/etc/systemd/system/nginx.service"
        "/lib/systemd/system/nginx.service"
        "/usr/lib/systemd/system/nginx.service"
    )

    for p in "${paths[@]}"; do
        if [[ -f "$p" ]]; then
            service_file="$p"
            break
        fi
    done

    if [[ -z "$service_file" ]]; then
        log_warn "nginx.service not found — skipping hardening"
        return 0
    fi

    log_info "Found unit file: ${service_file}"

    local -A params=(
        [Restart]="on-failure"
        [RestartSec]="5s"
        [StartLimitInterval]="60s"
        [StartLimitBurst]="3"
    )

    for key in "${!params[@]}"; do
        if grep -qE "^\s*${key}=" "$service_file"; then
            log_info "${key} already set — skipping"
        else
            sed -i "/^\[Service\]/a ${key}=${params[$key]}" "$service_file"
            log_info "Added ${key}=${params[$key]}"
        fi
    done

    systemctl daemon-reload
}

# ─── Restart services ──────────────────────────────────────────────────────

# Both configs are generated from templates above, so a broken one is a bug in
# this script rather than operator error — but it used to surface only as a
# dead service long after dd.sh reported success. Validate first and print the
# validator's own message, which names the offending directive and line.
restart_services() {
    log_step "Restarting services"

    local failed=()

    if nginx -t; then
        systemctl enable nginx >/dev/null 2>&1 || true
        if systemctl restart nginx; then
            log_ok "nginx restarted"
        else
            failed+=("nginx failed to start: $(systemctl is-active nginx)")
        fi
    else
        failed+=("nginx config is invalid (see 'nginx -t' output above)")
    fi

    if haproxy -c -f "$HAPROXY_CFG" >/dev/null; then
        systemctl enable haproxy >/dev/null 2>&1 || true
        if systemctl restart haproxy; then
            log_ok "haproxy restarted"
        else
            failed+=("haproxy failed to start: $(systemctl is-active haproxy)")
        fi
    else
        failed+=("haproxy config is invalid (see 'haproxy -c' output above)")
    fi

    if command -v marzban &>/dev/null; then
        if marzban restart -n; then
            log_ok "marzban restarted"
        else
            failed+=("marzban restart failed")
        fi
    else
        failed+=("marzban CLI not found — panel is not installed")
    fi

    if [[ ${#failed[@]} -gt 0 ]]; then
        log_error "Services did not come up cleanly:"
        local entry
        for entry in "${failed[@]}"; do
            log_error "  ${entry}"
        done
        return 1
    fi
}

# ─── Post-deploy verification ──────────────────────────────────────────────
#
# The caller (mass_installer) only sees dd.sh's exit code, so "finished" has to
# mean "the node can actually serve traffic". Checked here rather than trusted:
# haproxy owns :443, nginx answers the self-steal vhost, marzban listens on the
# uvicorn port and both certificates parse.

port_is_open() {
    ss -tln 2>/dev/null | grep -qE "[:.]${1}\s"
}

# marzban restart returns as soon as compose is done, but uvicorn only binds
# after mariadb passes its health check and xray starts — about 20s on a small
# VM. Polling instead of a fixed sleep keeps a healthy node from being reported
# as broken while still failing fast when it really is.
wait_for_ports() {
    local deadline=$((SECONDS + 120))
    while :; do
        if port_is_open 443 && port_is_open 8001 && port_is_open "$UVICORN_PORT"; then
            return 0
        fi
        [[ $SECONDS -ge $deadline ]] && return 1
        sleep 3
    done
}

verify_deployment() {
    log_step "Verifying deployment"

    local problems=()

    wait_for_ports || true

    port_is_open 443 \
        || problems+=("nothing is listening on :443 (haproxy down?)")
    port_is_open "$UVICORN_PORT" \
        || problems+=("nothing is listening on :${UVICORN_PORT} (marzban down?)")
    port_is_open 8001 \
        || problems+=("nothing is listening on :8001 (nginx self-steal vhost down?)")

    local svc
    for svc in nginx haproxy; do
        systemctl is-active --quiet "$svc" || problems+=("${svc} is not active")
    done

    cert_is_valid "$ACME_DM_FC" || problems+=("dashboard certificate invalid: ${ACME_DM_FC}")
    cert_is_valid "$ACME_SS_FC" || problems+=("self-steal certificate invalid: ${ACME_SS_FC}")

    [[ -s "$HTPASSWD_FILE" ]] || problems+=("${HTPASSWD_FILE} missing — self-steal site returns 500")
    [[ -s "${SELF_STEAL_ROOT}/index.html" ]] || problems+=("${SELF_STEAL_ROOT}/index.html missing")

    grep -qE "^\s*UVICORN_SSL_CERTFILE\s*=" "$MARZBAN_ENV" 2>/dev/null \
        || problems+=("UVICORN_SSL_CERTFILE not set in ${MARZBAN_ENV}")

    if [[ ${#problems[@]} -gt 0 ]]; then
        log_error "Deployment finished with problems:"
        local entry
        for entry in "${problems[@]}"; do
            log_error "  ${entry}"
        done
        return 1
    fi

    log_ok "All checks passed: haproxy :443, nginx :8001, marzban :${UVICORN_PORT}, certs valid"
}

# ─── Main ───────────────────────────────────────────────────────────────────

main() {
    # A subcommand runs one task on a host that is already deployed; anything
    # else is the full deploy, called exactly the way it always was.
    case "${1:-}" in
        # Each command calls require_root itself, once it knows the caller
        # wants to change something rather than read --help or --list.
        hide-docs)          shift; cmd_hide_docs "$@"; exit $? ;;
        camouflage)         shift; cmd_camouflage "$@"; exit $? ;;
        camouflage-paths)   shift; cmd_camouflage_paths "$@"; exit $? ;;
        camouflage-status)  shift; cmd_camouflage_status "$@"; exit $? ;;
        ws-tls)             shift; cmd_ws_tls "$@"; exit $? ;;
    esac

    parse_args "$@"
    require_root
    setup_logging
    trap 'sleep 0.5' EXIT

    log_step "Starting deployment (dd.sh v${DD_VERSION})"
    log_info "Dashboard domain : ${DASH_DOMAIN}"
    log_info "Self-steal domain: ${SELF_STEAL_DOMAIN}"
    log_info "Wildcard mode    : ${WILDCARD}"
    log_info "WARP             : $(if $WITH_WARP; then echo 'install'; else echo 'skip'; fi)"
    log_info "Certificates     : $(if $NO_ISSUE; then echo 'reuse only (--no-issue)'; else echo 'issue if missing'; fi)"

    install_base_packages
    install_acme
    issue_certificates
    install_nginx
    prepare_self_steal_site
    configure_nginx
    install_haproxy
    configure_haproxy
    install_warp
    tune_sysctl
    configure_dns
    configure_marzban_env
    add_acme_volume
    setup_crontab
    harden_nginx_service
    restart_services
    verify_deployment

    log_step "Deployment complete"
    log_info "Dashboard : https://${DASH_DOMAIN}"
    log_info "Certs     : ${CERT_DIR}/"
    log_info "Nginx cfg : ${NGINX_CFG}"
    log_info "HAProxy   : ${HAPROXY_CFG}"
    log_info "Install log: ${LOG_FILE}"
}

main "$@"
