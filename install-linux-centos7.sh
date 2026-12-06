#!/usr/bin/env bash
# install-linux-centos7.sh — installer + manager for the Zcode Gateway on
# CentOS 7 / RHEL 7 VPSes (glibc 2.17). Fork of install-linux.sh, adapted to
# the CentOS 7 build published by this repository.
#
#   curl -fsSL https://github.com/filshek/AutoZcoder/releases/download/v3.0.1/install-linux-centos7.sh | sudo bash
#
# First run INSTALLS the gateway and registers the `autozcoder` command.
# Afterwards just type `autozcoder` for the manager menu:
#
#   autozcoder                 interactive menu
#   autozcoder status          service / certificate / URL at a glance
#   autozcoder start|stop|restart
#   autozcoder logs            follow the gateway log (Ctrl+C returns)
#   autozcoder info            dashboard URL + admin/client keys
#   autozcoder update          newer release (SHA-256 verified), config kept
#   autozcoder cert            re-issue / switch the TLS certificate
#   autozcoder install         (re)run the full install (config is kept)
#   autozcoder uninstall       delete service, manager and files
#
# The gateway serves HTTPS ITSELF (built-in TLS) — no nginx / reverse proxy is
# installed. Port 80 is only used for ~10 seconds while Let's Encrypt validates.
#
# Differences vs the upstream install-linux.sh (this is the CentOS 7 fork):
#   * Downloads the CentOS 7 release asset (ZcodeGateway-centos7.tar.gz,
#     glibc >= 2.17) instead of the modern build that needs glibc >= 2.35.
#   * CentOS 7 is EOL: when yum mirrors are unreachable the installer switches
#     /etc/yum.repos.d to vault.centos.org (original repo files are backed up
#     as *.repo.autozcoder-bak).
#   * No Python on the host: config.yaml is read/written by a small awk editor
#     that understands the plain two-level YAML this installer writes; it
#     refuses to edit a config it cannot parse.
#   * The account generator (Playwright + Chromium) and the mail-worker
#     tooling (Node.js >= 22) cannot run on glibc 2.17 — they are skipped.
#     The gateway and dashboard work fine; generate accounts on another host
#     and copy the accounts/ directory over if you need them here.
#   * systemd 219-compatible unit (no ProtectSystem=strict / ReadWritePaths /
#     AmbientCapabilities): ports < 1024 require ZGW_RUN_AS_ROOT=1.
#   * Certificate reuse checks work with OpenSSL 1.0.2 (no `x509 -checkhost`).
#
# The install, in order (each step verified before the next):
#   1. root + OS + arch + glibc check
#   2. prerequisites from yum (curl, openssl, socat, tar) — vault fallback
#   3. binary: GitHub release, SHA-256 verified before activation
#   4. config.yaml with random admin/client keys (an existing one is kept)
#   5. firewall check, then TLS: Let's Encrypt IP/domain, self-signed or none
#   6. systemd service `zcodegateway` + certificate renewal timer
#   7. health checks of the gateway AND the public https URL
#   8. `autozcoder` manager + final report (also <install dir>/install-report.txt)
#
# Package-manager output is hidden: the screen shows what is being done and
# everything is written to /var/log/autozcoder-install.log.
#
# Environment overrides (non-interactive use):
#   ZGW_VERSION=v3.0.1        pin a release tag (default: latest release)
#   ZGW_REPO=filshek/AutoZcoder
#   ZGW_PORT=8443             public HTTPS port
#   ZGW_SSL_MODE=ip|domain|self|none      (default ip)
#   ZGW_DOMAIN=example.com    (for mode=domain)
#   ZGW_SERVER_IP=1.2.3.4     (for mode=ip / display)
#   ZGW_INSTALL_DIR=/opt/zcodegateway
#   ZGW_SKIP_SYSTEMD=1        do not create/start the service (manual runs)
#   ZGW_NONINTERACTIVE=1      never prompt (also implied without a terminal)
#   ZGW_OPEN_FIREWALL=1       open 80 + the HTTPS port in firewalld
#   ZGW_RUN_AS_ROOT=1         run the service as root instead of 'autozcoder'
#   ZGW_PAUSE_UNITS="a b"     systemd units that hold port 80; stopped briefly
#                             during Let's Encrypt validation and renewals
#   PLAYWRIGHT_DOWNLOAD_HOST is not used here (no generator on CentOS 7)

set -Eeuo pipefail
umask 077

red='\033[0;31m'; green='\033[0;32m'; blue='\033[0;34m'
yellow='\033[0;33m'; bold='\033[1m'; dim='\033[2m'; plain='\033[0m'

ZGW_REPO="filshek/AutoZcoder"
# acme.sh is pinned to a release tarball with a known SHA-256 (never `curl | sh`
# of whatever the host serves today); bump both together after reviewing a release
ACME_VERSION="3.1.6"
ACME_SHA256="0d3f9000ac44a6331314742a88c475f79134e24fc991997883652adc59efc486"
SVC_USER="autozcoder"
INSTALL_MARKER=".autozcoder-install"
ENV_FILE="/etc/autozcoder.env"
MANAGER_BIN="/usr/local/bin/autozcoder"
SERVICE="zcodegateway"
RENEW_UNIT="autozcoder-renew"
UNIT_FILE="/etc/systemd/system/${SERVICE}.service"
RENEW_SERVICE_FILE="/etc/systemd/system/${RENEW_UNIT}.service"
RENEW_TIMER_FILE="/etc/systemd/system/${RENEW_UNIT}.timer"
UPDATE_LOCK="/run/autozcoder-update.lock"
LOG_FILE="/var/log/autozcoder-install.log"
ACME_HOME="/root/.acme.sh"
SUMS_NAME="SHA256SUMS-centos7.txt"
BIN_ASSET="ZcodeGateway-centos7.tar.gz"
SELF_ASSET="install-linux-centos7.sh"
# absolute path of this file (empty under `curl | bash`), captured before any cd
SELF="$(readlink -f "${BASH_SOURCE[0]:-}" 2>/dev/null || true)"

RELEASE_TAG=""      # resolved from ZGW_VERSION or the latest release
RELEASE_BASE=""
STAGED_INSTALLER="" # path of a download-verified installer inside a stage dir
MANAGER_STAGE=""    # stage dir kept until the manager step consumed it
BIN_SOURCE=""
STEP=""
REPOS_OK=""

ok()   { echo -e "${green}[✓]${plain} $*"; }
warn() { echo -e "${yellow}[!]${plain} $*"; }
bad()  { echo -e "${red}[✗]${plain} $*" >&2; }
fail() { bad "$*"; exit 1; }
step() { STEP="$1"; echo -e "\n${blue}${bold}==>${plain}${bold} [$1] $2${plain}"; }
say()  { echo -e "  ${dim}•${plain} $*"; }

# Run a noisy command with its output going to the log file; the screen only
# shows what is being done (spinner on a terminal) and the result.
run_quiet() { # run_quiet "what we are doing" cmd args...
    local what="$1"; shift
    local t0=$SECONDS rc=0 pid i=0 spin='|/-' tty=0
    [[ -t 1 ]] && tty=1
    { echo; echo "=== $(date -u '+%F %T') ${what}: $*"; } >>"$LOG_FILE"
    ( trap - ERR; "$@" ) >>"$LOG_FILE" 2>&1 &
    pid=$!
    if [[ "$tty" == "0" ]]; then echo -e "  ${dim}…${plain} ${what}"; fi
    while kill -0 "$pid" 2>/dev/null; do
        if [[ "$tty" == "1" ]]; then
            printf '\r  %s %s (%ss)\033[K' "${spin:i++%4:1}" "$what" "$((SECONDS - t0))"
        fi
        sleep 0.3
    done
    wait "$pid" || rc=$?
    [[ "$tty" == "1" ]] && printf '\r\033[K'
    if [[ $rc -eq 0 ]]; then
        echo -e "  ${green}✓${plain} ${what} ${dim}($((SECONDS - t0))s)${plain}"
        return 0
    fi
    echo -e "  ${red}✗${plain} ${what} ${dim}(exit ${rc})${plain}" >&2
    echo -e "${dim}    last lines of ${LOG_FILE}:${plain}" >&2
    tail -n 12 "$LOG_FILE" | sed 's/^/      /' >&2
    return "$rc"
}

# ------------------------------------------------------------ state / config
# precedence: environment override > saved state (/etc/autozcoder.env) > default
resolve_config() {
    SAVED_INSTALL_DIR=""; SAVED_PORT=""; SAVED_DOMAIN=""; SAVED_SERVER_IP=""
    SAVED_SCHEME=""; SAVED_SSL_MODE=""; SAVED_ACME_HOST="__legacy__"
    SAVED_PAUSE_UNITS=""; SAVED_RUN_AS_ROOT=""; SAVED_SKIP_SYSTEMD=""
    # shellcheck disable=SC1090
    [[ -f "$ENV_FILE" ]] && . "$ENV_FILE"
    # the service runs as an unprivileged user unless the operator opts out
    ZGW_RUN_AS_ROOT="${ZGW_RUN_AS_ROOT:-${SAVED_RUN_AS_ROOT:-0}}"
    ZGW_SKIP_SYSTEMD="${ZGW_SKIP_SYSTEMD:-${SAVED_SKIP_SYSTEMD:-0}}"
    ZGW_INSTALL_DIR="${ZGW_INSTALL_DIR:-${SAVED_INSTALL_DIR:-/opt/zcodegateway}}"
    ZGW_PORT="${ZGW_PORT:-${SAVED_PORT:-8443}}"
    ZGW_DOMAIN="${ZGW_DOMAIN:-${SAVED_DOMAIN:-}}"
    ZGW_SERVER_IP="${ZGW_SERVER_IP:-${SAVED_SERVER_IP:-}}"
    # Older state recorded only scheme/domain. In particular, HTTP must not
    # become public IP TLS merely because an operator runs install again.
    if [[ -z "$SAVED_SSL_MODE" && -n "$SAVED_SCHEME" ]]; then
        if [[ "$SAVED_SCHEME" == http ]]; then SAVED_SSL_MODE=none
        elif [[ -n "$SAVED_DOMAIN" ]]; then SAVED_SSL_MODE=domain
        else SAVED_SSL_MODE=ip; fi
    fi
    # an explicit ZGW_SSL_MODE skips the TLS prompt; a saved one is only its default
    ZGW_SSL_MODE_ENV="${ZGW_SSL_MODE:-}"
    ZGW_SSL_MODE="${ZGW_SSL_MODE:-${SAVED_SSL_MODE}}"
    if [[ "$SAVED_ACME_HOST" == __legacy__ ]]; then
        SAVED_ACME_HOST=""
        case "$SAVED_SSL_MODE" in
            domain) SAVED_ACME_HOST="$SAVED_DOMAIN" ;;
            ip) SAVED_ACME_HOST="$SAVED_SERVER_IP" ;;
        esac
    fi
    if [[ ! "$ZGW_PORT" =~ ^[0-9]{1,5}$ ]] || (( 10#$ZGW_PORT < 1 || 10#$ZGW_PORT > 65535 )); then
        fail "ZGW_PORT must be a TCP port number 1-65535 (got '${ZGW_PORT}')"
    fi
    ZGW_PORT="$((10#$ZGW_PORT))"
    PAUSE_UNITS="${ZGW_PAUSE_UNITS-${SAVED_PAUSE_UNITS}}"
    CERT_DIR="${ZGW_INSTALL_DIR}/certs"
    CFG="${ZGW_INSTALL_DIR}/config.yaml"
}

save_state() {
    local tmp
    tmp="$(mktemp "${ENV_FILE}.XXXXXXXX")" || return 1
    {
        printf 'SAVED_INSTALL_DIR=%q\n' "$ZGW_INSTALL_DIR"
        printf 'SAVED_PORT=%q\n' "$ZGW_PORT"
        printf 'SAVED_DOMAIN=%q\n' "$ZGW_DOMAIN"
        printf 'SAVED_SERVER_IP=%q\n' "${SERVER_IP:-${ZGW_SERVER_IP}}"
        printf 'SAVED_SCHEME=%q\n' "${SSL_SCHEME:-https}"
        printf 'SAVED_SSL_MODE=%q\n' "${TLS_MODE_CHOICE:-${ZGW_SSL_MODE:-${SAVED_SSL_MODE:-ip}}}"
        printf 'SAVED_ACME_HOST=%q\n' "${CURRENT_ACME_HOST:-}"
        printf 'SAVED_PAUSE_UNITS=%q\n' "${PAUSE_UNITS:-}"
        printf 'SAVED_RUN_AS_ROOT=%q\n' "${ZGW_RUN_AS_ROOT:-0}"
        printf 'SAVED_SKIP_SYSTEMD=%q\n' "${ZGW_SKIP_SYSTEMD:-0}"
    } > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$ENV_FILE" \
        || { rm -f -- "$tmp"; return 1; }
}

need_root() { [[ $EUID -eq 0 ]] || fail "run this as root (sudo autozcoder ...)"; }

acquire_mutation_lock() {
    exec {MUTATION_LOCK_FD}>"$UPDATE_LOCK"
    flock -n "$MUTATION_LOCK_FD" || fail "another update is in progress (install/cert/update/uninstall share this lock)"
}

# ------------------------------------------------------- service account
# The gateway is internet-facing and its admin key is code execution, so it must
# not also be root. Everything under the install dir belongs to ${SVC_USER};
# root (installer, acme.sh renewal) only writes and then hands ownership over.
service_user() {
    if [[ "${ZGW_RUN_AS_ROOT:-0}" == "1" || "${ZGW_SKIP_SYSTEMD:-0}" == "1" ]]; then
        echo root
    else
        echo "$SVC_USER"
    fi
}
ensure_service_user() {
    local u="${1:-$(service_user)}"
    [[ "$u" == root ]] && return 0
    id -u "$u" >/dev/null 2>&1 && return 0
    local shell; shell="$(command -v nologin 2>/dev/null || echo /sbin/nologin)"
    useradd --system --no-create-home --home-dir "${ZGW_INSTALL_DIR}/home" \
            --shell "$shell" "$u" >>"$LOG_FILE" 2>&1 \
        || fail "could not create the '${u}' service user (no useradd?) — rerun with ZGW_RUN_AS_ROOT=1 to run as root"
}
fix_ownership() {
    local u; u="$(service_user)"
    ensure_service_user
    [[ ! -L "$ZGW_INSTALL_DIR" ]] || fail "install directory must not be a symlink"
    chown "root:${u}" "$ZGW_INSTALL_DIR" && chmod 1770 "$ZGW_INSTALL_DIR"
    if [[ -e "$ZGW_INSTALL_DIR/ZcodeGateway" ]]; then
        chown root:root "$ZGW_INSTALL_DIR/ZcodeGateway" && chmod 755 "$ZGW_INSTALL_DIR/ZcodeGateway"
    fi
    local d
    for d in home accounts logs; do
        [[ -d "$ZGW_INSTALL_DIR/$d" ]] && chown -hR "${u}:${u}" "$ZGW_INSTALL_DIR/$d"
    done
    if [[ -d "$CERT_DIR" ]]; then
        chown "root:${u}" "$CERT_DIR" && chmod 750 "$CERT_DIR"
        local f
        for f in privkey.pem fullchain.pem; do
            if [[ -e "$CERT_DIR/$f" ]]; then
                chown "root:${u}" "$CERT_DIR/$f" && chmod 640 "$CERT_DIR/$f"
            fi
        done
    fi
    [[ -f "$CFG" ]] && chown root:root "$CFG" && chmod 600 "$CFG"
    return 0
}
is_installed() { [[ -x "${ZGW_INSTALL_DIR}/ZcodeGateway" ]]; }

# a real terminal for prompts, even under `curl | bash` (stdin is the pipe)
TTY_OK=0
if [[ "${ZGW_NONINTERACTIVE:-0}" != "1" ]] && ( : </dev/tty ) 2>/dev/null; then TTY_OK=1; fi
ask() { # ask "prompt" default  -> echoes the answer
    local reply=""
    if [[ "$TTY_OK" == "1" ]]; then
        read -rp "$1" reply </dev/tty || true
    fi
    echo "${reply:-$2}"
}
confirm() { # confirm "question" default(y|n)
    local d="${2:-y}" a
    a="$(ask "$1 [$([[ $d == y ]] && echo Y/n || echo y/N)] " "$d")"
    [[ "$a" =~ ^[Yy] ]]
}

server_resources() {
    # CPU affinity and container quotas can be lower than host capacity.
    local cpus memory limit quota period
    cpus="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 0)"
    memory="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)"
    if [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
        limit="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)"
        if [[ "$limit" =~ ^[0-9]+$ ]]; then
            memory="$(awk -v host="${memory:-0}" -v bytes="$limit" 'BEGIN {limit=int(bytes/1024); print (host>0 && host<limit)?host:limit}')"
        fi
    fi
    if [[ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us && -r /sys/fs/cgroup/cpu/cpu.cfs_period_us ]]; then
        quota="$(cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us)"
        period="$(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us)"
        if [[ "$quota" =~ ^[0-9]+$ && "$period" =~ ^[0-9]+$ ]] && (( period > 0 )); then
            cpus="$(awk -v host="$cpus" -v q="$quota" -v p="$period" 'BEGIN {limit=q/p; print (host>0 && host<limit)?host:limit}')"
        fi
    fi
    printf '%s %s\n' "${cpus:-0}" "${memory:-0}"
}

check_first_install_resources() {
    is_installed && return 0
    local cpus memory gib
    read -r cpus memory < <(server_resources)
    gib="$(awk -v kb="$memory" 'BEGIN {printf "%.1f",kb/1048576}')"
    say "Server capacity: ${cpus} CPU(s), ${gib} GiB RAM (detected limit)"
    if awk -v cpu="$cpus" -v kb="$memory" 'BEGIN {exit !((cpu>0 && cpu<=1) || (kb>0 && kb<=2097152))}'; then
        warn "Low resources: ${cpus} CPU(s), ${gib} GiB RAM. Gateway-only use is fine;"
        say "account generation cannot run on CentOS 7 anyway (see the header notes)."
    fi
}

run_action() { # run a menu action so a failure returns to the menu instead of exiting
    set +e; ( set -e; "$@" ); local rc=$?; set -e
    [[ $rc -ne 0 ]] && warn "action ended with exit code ${rc}"
    return 0
}

# ------------------------------------------------------------------ helpers
detect_server_ip() {
    [[ -n "${ZGW_SERVER_IP}" ]] && { echo "$ZGW_SERVER_IP"; return; }
    local u r
    for u in https://api4.ipify.org https://ipv4.icanhazip.com https://4.ident.me; do
        r="$(curl -fsS --max-time 4 "$u" 2>/dev/null || true)"
        r="${r//$'\r\n'/}"
        r="${r//[$'\r\n ']/}"
        if [[ "$r" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then echo "$r"; return; fi
    done
    echo ""
}

is_domain() { [[ "$1" =~ ^([A-Za-z0-9](-*[A-Za-z0-9])*\.)+[A-Za-z]{2,}$ ]]; }

# ------------------------------------------------------- yum (EOL-aware)
# CentOS 7 reached EOL on 2024-06-30; mirrorlist.centos.org is gone. The first
# yum failure switches /etc/yum.repos.d to vault.centos.org (final 7.9.2009).
ensure_yum_repos() {
    [[ "$REPOS_OK" == 1 ]] && return 0
    [[ -f "$LOG_FILE" ]] || : > "$LOG_FILE"
    if timeout 60 yum -q makecache fast >>"$LOG_FILE" 2>&1; then
        REPOS_OK=1
        return 0
    fi
    warn "yum repositories unreachable — CentOS 7 is EOL; switching to vault.centos.org"
    local f
    for f in /etc/yum.repos.d/*.repo; do
        [[ -e "$f" ]] || break
        [[ -e "${f}.autozcoder-bak" ]] || mv -f "$f" "${f}.autozcoder-bak"
    done
    cat > /etc/yum.repos.d/CentOS-Vault-autozcoder.repo <<'REPO'
[base]
name=CentOS-7 - Base (vault, installed by autozcoder)
baseurl=http://vault.centos.org/7.9.2009/os/x86_64/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
enabled=1

[updates]
name=CentOS-7 - Updates (vault, installed by autozcoder)
baseurl=http://vault.centos.org/7.9.2009/updates/x86_64/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
enabled=1

[extras]
name=CentOS-7 - Extras (vault, installed by autozcoder)
baseurl=http://vault.centos.org/7.9.2009/extras/x86_64/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
enabled=1
REPO
    yum clean all >>"$LOG_FILE" 2>&1 || true
    timeout 90 yum -q makecache fast >>"$LOG_FILE" 2>&1 \
        || fail "yum could not reach vault.centos.org — fix the repositories by hand (details: ${LOG_FILE})"
    REPOS_OK=1
}

install_pkgs() {
    ensure_yum_repos
    run_quiet "yum install: $*" yum install -y -q "$@"
}

# ------------------------------------------------ config.yaml (awk editor)
# The host may have no Python at all (CentOS 7), so the upstream python+PyYAML
# editor is replaced by an awk one that understands the plain two-level YAML
# this installer writes. It refuses to touch a config it cannot parse.
cfg_validate() {
    awk '
        /^server:/ { s = 1 }
        s && /^  admin_key:/ { v = $0; sub(/^  admin_key:[[:space:]]*/, "", v); gsub(/"/, "", v); if (length(v) > 0) admin = 1 }
        s && /^  client_keys:/ { ck = 1 }
        ck && /^    - key:/ { client = 1 }
        s && /^  port:/ { v = $0; sub(/^  port:[[:space:]]*/, "", v); if (v !~ /^[0-9]+$/) bad = 1 }
        END { exit (s && admin && ck && client && !bad) ? 0 : 1 }
    ' "$CFG"
}

cfg_get() { # cfg_get <key> — value of server.<key> (quotes stripped); exit 2 if absent
    awk -v key="$1" '
        BEGIN { rx = "^  " key ":([[:space:]]|$)" }
        /^[A-Za-z_][A-Za-z0-9_-]*:/ { inserver = ($0 == "server:") }
        inserver && $0 ~ rx {
            sub(/^  [A-Za-z_][A-Za-z0-9_-]*:[[:space:]]*/, "")
            gsub(/^"|"$ coordin/, "")
            print
            found = 1
            exit
        }
        END { if (!found) exit 2 }
    ' "$CFG"
}

cfg_set_server() { # cfg_set_server <key> <value>
    local tmp
    cfg_validate || fail "config.yaml is invalid — refusing to edit; inspect ${CFG} by hand"
    tmp="$(mktemp "${CFG}.XXXXXX")" || return 1
    awk -v key="$1" -v val="$2" '
        BEGIN { rx = "^  " key ":([[:space:]]|$)" }
        /^[A-Za-z_][A-Za-z0-9_-]*:/ { inserver = ($0 == "server:") }
        inserver && $0 ~ rx { print "  " key ": " val; done = 1; next }
        { print }
        END { if (!done) exit 3 }
    ' "$CFG" > "$tmp" || { rm -f "$tmp"; fail "config key 'server.$1' not found — edit ${CFG} by hand"; }
    chmod 600 "$tmp" && mv -f "$tmp" "$CFG"
}

cfg_admin_key() { cfg_get admin_key; }
cfg_client_key() {
    awk '
        /^  client_keys:/ { inc = 1 }
        inc && /^    - key:/ { sub(/^    - key:[[:space:]]*/, ""); gsub(/^"|"$/, ""); print; exit }
    ' "$CFG"
}

cfg_health_url() {
    awk '
        /^[A-Za-z_][A-Za-z0-9_-]*:/ { inserver = ($0 == "server:") }
        inserver && /^  host:/     { v = $0; sub(/^  host:[[:space:]]*/, "", v); gsub(/^"|"$/, "", v); host = v }
        inserver && /^  port:/     { v = $0; sub(/^  port:[[:space:]]*/, "", v); gsub(/^"|"$/, "", v); port = v }
        inserver && /^  tls_cert:/ { v = $0; sub(/^  tls_cert:[[:space:]]*/, "", v); gsub(/^"|"$/, "", v); tls = v }
        END {
            if (port !~ /^[0-9]+$/) port = 8788
            h = (host == "::" || host == "::1") ? "[::1]" : "127.0.0.1"
            print ((tls != "") ? "https" : "http") "://" h ":" port "/health"
        }
    ' "$CFG"
}

# point the gateway at the TLS decision: public https listener, or loopback http
bind_config() {
    if [[ "${SSL_SCHEME}" == "https" ]]; then
        cfg_set_server host "0.0.0.0"
        cfg_set_server port "${ZGW_PORT}"
        cfg_set_server tls_cert "\"${CERT_DIR}/fullchain.pem\""
        cfg_set_server tls_key  "\"${CERT_DIR}/privkey.pem\""
    else
        cfg_set_server host "127.0.0.1"
        cfg_set_server port "8788"
        cfg_set_server tls_cert '""'
        cfg_set_server tls_key '""'
    fi
}

cert_end_date() {
    openssl x509 -noout -enddate -in "${CERT_DIR}/fullchain.pem" 2>/dev/null | sed 's/^notAfter=//' || true
}
cert_is_selfsigned() {
    local f="${CERT_DIR}/fullchain.pem" i s
    [[ -s "$f" ]] || return 1
    i="$(openssl x509 -noout -issuer  -in "$f" 2>/dev/null | sed 's/^issuer=//')"
    s="$(openssl x509 -noout -subject -in "$f" 2>/dev/null | sed 's/^subject=//')"
    [[ -n "$i" && "$i" == "$s" ]]
}

# does the certificate match <host>? (OpenSSL 1.0.2 has no `x509 -checkhost`)
cert_matches_host() {
    local h="$1" text cn
    text="$(openssl x509 -in "${CERT_DIR}/fullchain.pem" -noout -text 2>/dev/null)" || return 1
    if [[ "$h" =~ ^[0-9.]+$ ]]; then
        echo "$text" | grep -Eq "IP Address:${h//./\\.}([^0-9.]|$)" && return 0
    else
        echo "$text" | grep -Eq "DNS:${h}([^A-Za-z0-9.-]|$)" && return 0
    fi
    cn="$(echo "$text" | sed -n 's/^ *Subject:.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -1)"
    [[ "$cn" == "$h" ]]
}

# a certificate already in CERT_DIR is reused only if it matches the requested
# host AND is not a self-signed leftover from a failed Let's Encrypt attempt
cert_usable() { # cert_usable <mode>
    local mode="$1" f="${CERT_DIR}/fullchain.pem"
    [[ -s "$f" && -s "${CERT_DIR}/privkey.pem" ]] || return 1
    openssl x509 -noout -checkend 86400 -in "$f" >/dev/null 2>&1 || return 1
    case "$mode" in
        none) return 1 ;;
        self) cert_is_selfsigned ;;
        ip)   [[ -n "$SERVER_IP" ]] && ! cert_is_selfsigned && cert_matches_host "$SERVER_IP" ;;
        domain) [[ -n "$ZGW_DOMAIN" ]] && ! cert_is_selfsigned && cert_matches_host "$ZGW_DOMAIN" ;;
        *) return 1 ;;
    esac
}

# ------------------------------------------------- TLS (acme.sh, built-in TLS)
acme() { "${ACME_HOME}/acme.sh" "$@"; }

install_acme() {
    [[ -x "${ACME_HOME}/acme.sh" ]] && return 0
    # Pinned release tarball, SHA-256 checked before anything in it runs.
    # --nocron: renewal runs from our own systemd timer.
    local d act; d="$(mktemp -d)"
    curl -fsSL --retry 3 -o "$d/acme.tgz" \
        "https://github.com/acmesh-official/acme.sh/archive/refs/tags/v${ACME_VERSION}.tar.gz" \
        || { rm -rf "$d"; return 1; }
    act="$(sha256sum "$d/acme.tgz" | awk '{print $1}')"
    if [[ "$act" != "$ACME_SHA256" ]]; then
        rm -rf "$d"
        echo "acme.sh v${ACME_VERSION} SHA-256 mismatch (expected ${ACME_SHA256}, got ${act}) — refusing to run it" >&2
        return 1
    fi
    tar -xzf "$d/acme.tgz" -C "$d" || { rm -rf "$d"; return 1; }
    ( cd "$d/acme.sh-${ACME_VERSION}" && ./acme.sh --install --nocron ) || { rm -rf "$d"; return 1; }
    rm -rf "$d"
    [[ -x "${ACME_HOME}/acme.sh" ]]
}

# who listens on a TCP port?  -> "pid comm" (empty when free)
port_listener() {
    local line pid
    line="$(ss -ltnp 2>/dev/null | awk -v p=":$1\$" 'NR>1 && $4 ~ p {print; exit}')"
    [[ -n "$line" ]] || return 0
    pid="$(sed -n 's/.*pid=\([0-9]*\).*/\1/p' <<<"$line" | head -1)"
    echo "${pid:-?} $( [[ -n "$pid" ]] && ps -o comm= -p "$pid" 2>/dev/null || echo unknown)"
}
# the systemd unit a pid belongs to (empty if none)
pid_unit() { grep -o '[^/]*\.service' "/proc/$1/cgroup" 2>/dev/null | tail -1 || true; }

# acme.sh standalone needs port 80 free: pause only the units the operator
# allowed us to pause, and bring them back no matter what happened
with_port80_free() {
    local rc=0
    # shellcheck disable=SC2086
    [[ -n "${PAUSE_UNITS:-}" ]] && { systemctl stop ${PAUSE_UNITS} >/dev/null 2>&1 || true; }
    "$@" || rc=$?
    # shellcheck disable=SC2086
    [[ -n "${PAUSE_UNITS:-}" ]] && { systemctl start ${PAUSE_UNITS} >/dev/null 2>&1 || true; }
    return $rc
}

# Port 80 must be free for the Let's Encrypt validation. Another service may
# own it (we never stop one silently): decide here whether LE is possible.
PORT80_BLOCKED=0
plan_port80() {
    PORT80_BLOCKED=0
    local who pid comm unit
    who="$(port_listener 80)"
    [[ -z "$who" ]] && { ok "port 80 is free for the certificate validation"; return 0; }
    pid="${who%% *}"; comm="${who#* }"
    unit="$(pid_unit "$pid")"
    if [[ -n "${PAUSE_UNITS:-}" ]]; then
        ok "port 80 is held by ${unit:-$comm}; it will be paused briefly for validation (ZGW_PAUSE_UNITS=${PAUSE_UNITS})"
        return 0
    fi
    warn "port 80 is in use by ${comm}${unit:+ (${unit})} — Let's Encrypt needs it for ~10 seconds"
    if [[ "$TTY_OK" == "1" && -n "$unit" ]]; then
        echo -e "  ${green}1.${plain} Pause ${unit} briefly now and during each renewal (every few days) — trusted certificate"
        echo -e "  ${green}2.${plain} Do not touch it — use a self-signed certificate (browser warning, no downtime)"
        if [[ "$(ask "Choose [2]: " 2)" == "1" ]]; then
            PAUSE_UNITS="$unit"
            ok "will pause ${unit} during certificate validation"
            return 0
        fi
    fi
    PORT80_BLOCKED=1
    warn "keeping ${unit:-$comm} running: using a self-signed certificate. For a trusted IP certificate later: free port 80, or run  ZGW_PAUSE_UNITS=${unit:-<unit>} autozcoder cert"
}

install_cert_files() { # install_cert_files <host>
    acme --installcert --force -d "$1" \
        --key-file       "${CERT_DIR}/privkey.pem" \
        --fullchain-file "${CERT_DIR}/fullchain.pem" \
        --reloadcmd "" \
        >>"$LOG_FILE" 2>&1 || return 1
    cert_pair_valid
}

cert_pair_valid() {
    local cert_pub key_pub
    openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkend 0 >/dev/null 2>&1 || return 1
    cert_pub="$(openssl x509 -in "$CERT_DIR/fullchain.pem" -pubkey -noout)" || return 1
    key_pub="$(openssl pkey -in "$CERT_DIR/privkey.pem" -pubout)" || return 1
    [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]]
}

# what acme.sh runs after it (re)installs the certificate files
cert_reload_cmd() {
    local u cmd=""; u="$(service_user)"
    [[ "$u" != root ]] && cmd="chown root:${u} ${CERT_DIR}/privkey.pem ${CERT_DIR}/fullchain.pem; chmod 640 ${CERT_DIR}/privkey.pem ${CERT_DIR}/fullchain.pem; "
    echo "${cmd}systemctl restart ${SERVICE} 2>/dev/null || true"
}

activate_acme_registration() {
    if [[ "${TLS_TRUSTED:-0}" == 1 ]]; then
        acme --installcert --force -d "$CURRENT_ACME_HOST" \
            --key-file "$CERT_DIR/privkey.pem" --fullchain-file "$CERT_DIR/fullchain.pem" \
            --reloadcmd "$(cert_reload_cmd)" >>"$LOG_FILE" 2>&1 || return 1
    fi
}

retire_acme_registration() {
    # Only retire the previous entry after the new gateway has passed health.
    if [[ -n "${SAVED_ACME_HOST:-}" && "$SAVED_ACME_HOST" != "${CURRENT_ACME_HOST:-}" ]]; then
        acme --remove -d "$SAVED_ACME_HOST" >>"$LOG_FILE" 2>&1 \
            || warn "could not retire the old ACME entry; renewal is restricted to the active host"
    fi
}

issue_le() { # issue_le <host> <extra acme args...>
    local host="$1"; shift
    local hooks=()
    [[ -n "${PAUSE_UNITS:-}" ]] && hooks=(--pre-hook "systemctl stop ${PAUSE_UNITS}" \
                                          --post-hook "systemctl start ${PAUSE_UNITS}")
    run_quiet "Preparing the certificate tool (acme.sh)" install_acme || return 1
    acme --set-default-ca --server letsencrypt >>"$LOG_FILE" 2>&1 || true
    run_quiet "Requesting the Let's Encrypt certificate for ${host} (needs port 80, ~30 s)" \
        with_port80_free acme --issue -d "${host}" --standalone --httpport 80 \
        --server letsencrypt --force "$@" ${hooks[@]+"${hooks[@]}"} || return 1
    install_cert_files "${host}" || { bad "could not install the issued certificate"; return 1; }
    chmod 600 "${CERT_DIR}/privkey.pem"
}

issue_le_ip_cert() {
    say "Let's Encrypt IP certificate for ${SERVER_IP} (shortlived, renews automatically)"
    issue_le "${SERVER_IP}" --certificate-profile shortlived --days 3 || return 1
    TLS_NOTE="Let's Encrypt IP certificate (~6 days) — renewed automatically by ${RENEW_UNIT}.timer"
    TLS_TRUSTED=1
    ok "Let's Encrypt IP certificate installed"
}

issue_le_domain_cert() {
    say "Let's Encrypt certificate for ${ZGW_DOMAIN} (90 days; the A record must point here)"
    issue_le "${ZGW_DOMAIN}" || return 1
    TLS_NOTE="Let's Encrypt certificate (90 days) — renewed automatically by ${RENEW_UNIT}.timer"
    TLS_TRUSTED=1
    ok "Let's Encrypt domain certificate installed"
}

gen_self_signed() {
    say "Generating a self-signed certificate for ${SERVER_IP:-this server}"
    # Prompt-less config carries the subject instead of `-subj` (fragile across
    # OpenSSL builds and shell path-mangling); SAN via config works on OpenSSL
    # 1.0.2 (CentOS 7) through 3.x alike.
    local cnf; cnf="$(mktemp)" || return 1
    {
        echo "[req]"
        echo "prompt = no"
        echo "distinguished_name = dn"
        echo "[dn]"
        echo "CN = zcodegateway"
        echo "[v3_selfsigned]"
        echo "subjectAltName = IP:${SERVER_IP:-127.0.0.1}${ZGW_DOMAIN:+,DNS:${ZGW_DOMAIN}}"
        echo "basicConstraints = CA:FALSE"
        echo "keyUsage = digitalSignature, keyEncipherment"
    } > "$cnf"
    openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -keyout "${CERT_DIR}/privkey.pem" \
        -out "${CERT_DIR}/fullchain.pem" \
        -config "$cnf" -extensions v3_selfsigned \
        >>"$LOG_FILE" 2>&1 || { rm -f "$cnf"; return 1; }
    rm -f "$cnf"
    chmod 600 "${CERT_DIR}/privkey.pem"
    TLS_NOTE="self-signed certificate (10 years) — browsers show a warning once"
    TLS_TRUSTED=0
    ok "self-signed certificate generated"
}

le_with_selfsigned_fallback() { # <issuer-fn>
    if [[ "$PORT80_BLOCKED" == "1" ]]; then
        gen_self_signed || fail "self-signed certificate generation failed"
        return 0
    fi
    if "$1"; then return 0; fi
    warn "Let's Encrypt issuance failed — falling back to a self-signed certificate"
    warn "(open port 80 in your provider firewall / check DNS, then run: autozcoder cert)"
    gen_self_signed || fail "self-signed certificate generation failed"
}

_apply_tls() {
    SSL_SCHEME="https"
    case "$1" in
        ip)     [[ -n "${SERVER_IP}" ]] || fail "no public IP detected (set ZGW_SERVER_IP=1.2.3.4)"
                le_with_selfsigned_fallback issue_le_ip_cert ;;
        domain) is_domain "${ZGW_DOMAIN}" || fail "a valid domain is required (ZGW_DOMAIN)"
                le_with_selfsigned_fallback issue_le_domain_cert ;;
        self)   gen_self_signed || fail "self-signed certificate generation failed" ;;
        none)   SSL_SCHEME="http"; TLS_TRUSTED=-1
                TLS_NOTE="NO TLS — the gateway listens on 127.0.0.1:8788 only; put your own TLS proxy / SSH tunnel in front"
                warn "$TLS_NOTE" ;;
        *)      fail "unknown ssl mode '$1' (ip|domain|self|none)" ;;
    esac
}

# Stage a complete certificate pair without deleting a working one: issue into
# a private directory, validate it, then swap. The service is stopped by the
# caller, so a plain rename swap is safe here (no readers in between).
apply_tls() {
    local mode="$1" stage rc=0 live_saved
    stage="$(mktemp -d "${ZGW_INSTALL_DIR}/.tls.XXXXXXXX")" || return 1
    ( CERT_DIR="$stage"; _apply_tls "$mode" ) || rc=$?
    if [[ "$rc" == 0 && "$mode" != "none" ]]; then
        ( CERT_DIR="$stage"; cert_pair_valid ) || rc=1
    fi
    if [[ "$rc" != 0 ]]; then
        rm -rf "$stage"
        return "$rc"
    fi
    if [[ "$mode" == "none" ]]; then
        rm -rf "$stage"
        SSL_SCHEME="http"; TLS_TRUSTED=-1; TLS_NOTE="NO TLS (loopback HTTP only)"
        return 0
    fi
    if ( CERT_DIR="$stage"; cert_is_selfsigned ); then
        TLS_TRUSTED=0; TLS_NOTE="self-signed certificate (browser warning)"; CURRENT_ACME_HOST=""
    else
        TLS_TRUSTED=1; TLS_NOTE="Let's Encrypt certificate (automatic renewal)"
        if [[ "$mode" == "domain" ]]; then CURRENT_ACME_HOST="$ZGW_DOMAIN"; else CURRENT_ACME_HOST="$SERVER_IP"; fi
    fi
    SSL_SCHEME="https"
    live_saved="${CERT_DIR}.old.$$"
    rm -rf "$live_saved"
    if [[ -e "$CERT_DIR" ]]; then
        mv "$CERT_DIR" "$live_saved" && mv "$stage" "$CERT_DIR" \
            || { mv "$live_saved" "$CERT_DIR" 2>/dev/null || true; rm -rf "$stage"; return 1; }
        rm -rf "$live_saved"
    else
        mkdir -p "$CERT_DIR"
        mv "$stage"/* "$CERT_DIR"/ || { rm -rf "$stage"; return 1; }
        rmdir "$stage"
    fi
}

# sets TLS_MODE_CHOICE (ip|domain|self|none); a global rather than command
# substitution so a domain typed at the prompt is kept. Asks only when no mode
# is set; the saved mode (if any) is the default answer.
choose_tls_mode() {
    TLS_MODE_CHOICE="${ZGW_SSL_MODE:-ip}"
    if [[ "$TTY_OK" != "1" || -n "${ZGW_SSL_MODE}" ]]; then return 0; fi
    local def=2
    case "${SAVED_SSL_MODE:-}" in domain) def=1 ;; self) def=3 ;; none) def=4 ;; esac
    echo
    echo -e "${bold}Choose the TLS certificate setup:${plain}"
    echo -e "${green} 1.${plain} Let's Encrypt — domain   (90 days; needs port 80 + a DNS A record)"
    echo -e "${green} 2.${plain} Let's Encrypt — this server's IP  ${bold}(recommended: https://<ip>, no warning)${plain}"
    echo -e "${green} 3.${plain} Self-signed             (any IP, no port 80 — one browser warning)"
    echo -e "${green} 4.${plain} No TLS                  (gateway stays on 127.0.0.1; bring your own proxy / tunnel)"
    local c; c="$(ask "Choose an option [${def}]: " "$def")"
    case "$c" in
        1) local typed
           typed="$(ask "Domain name${ZGW_DOMAIN:+ [${ZGW_DOMAIN}]}: " "${ZGW_DOMAIN:-}")"
           until is_domain "$typed"; do
               [[ -n "$typed" ]] || fail "a domain is required for option 1"
               warn "'${typed}' is not a domain name (example: gw.example.com)"
               typed="$(ask "Domain name: " "")"
           done
           ZGW_DOMAIN="$typed"
           TLS_MODE_CHOICE=domain ;;
        2) TLS_MODE_CHOICE=ip ;;
        3) TLS_MODE_CHOICE=self ;;
        4) TLS_MODE_CHOICE=none ;;
        *) fail "invalid choice" ;;
    esac
}

install_renew_timer() {
    [[ "${ZGW_SKIP_SYSTEMD:-0}" == "1" ]] && return 0
    if [[ "${TLS_TRUSTED:-0}" != "1" ]]; then
        systemctl disable --now "${RENEW_UNIT}.timer" >/dev/null 2>&1 || true
        rm -f "$RENEW_SERVICE_FILE" "$RENEW_TIMER_FILE"
        return 0
    fi
    cat > "$RENEW_SERVICE_FILE" <<EOF
[Unit]
Description=Renew the Zcode Gateway TLS certificate (acme.sh)

[Service]
Type=oneshot
UMask=0077
# acme.sh exits 2 when the certificate is not due yet ("Skipping"); that is the
# normal outcome of most timer runs and must not leave a failed unit behind
SuccessExitStatus=2
ExecStart=/usr/bin/flock -n ${UPDATE_LOCK} ${ACME_HOME}/acme.sh --renew --home ${ACME_HOME} --server letsencrypt -d ${CURRENT_ACME_HOST}
EOF
    cat > "$RENEW_TIMER_FILE" <<EOF
[Unit]
Description=Twice-daily certificate renewal check

[Timer]
OnCalendar=*-*-* 03,15:17:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now "${RENEW_UNIT}.timer" >/dev/null 2>&1 || warn "could not enable the renewal timer"
}

# ----------------------------------------------------------------- report
REPORT=()
chk() { # chk ok|warn|bad "text"
    case "$1" in
        ok)   echo -e "  ${green}✓${plain} $2";  REPORT+=("[ OK ] $2") ;;
        warn) echo -e "  ${yellow}!${plain} $2"; REPORT+=("[WARN] $2") ;;
        bad)  echo -e "  ${red}✗${plain} $2";    REPORT+=("[FAIL] $2") ;;
    esac
}

update_tmpdir() {
    # Ignore TMPDIR: it can point into service-controlled storage.
    mktemp -d /var/tmp/autozcoder-update.XXXXXXXX
}

# ------------------------------------------------- release download / verify
resolve_release() {
    if [[ -n "${ZGW_VERSION:-}" ]]; then
        [[ "${ZGW_VERSION}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
            || fail "ZGW_VERSION must look like a tag (e.g. v3.0.1), got '${ZGW_VERSION}'"
        RELEASE_TAG="${ZGW_VERSION}"
        RELEASE_BASE="https://github.com/${ZGW_REPO}/releases/download/${RELEASE_TAG}"
        return 0
    fi
    local url prefix="https://github.com/${ZGW_REPO}/releases/tag/" tag
    url="$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 30 --retry 2 \
        -o /dev/null -w '%{url_effective}' "https://github.com/${ZGW_REPO}/releases/latest" 2>>"$LOG_FILE")" || return 1
    [[ "$url" == "$prefix"* ]] || return 1
    tag="${url#"$prefix"}"
    [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    RELEASE_TAG="$tag"
    RELEASE_BASE="https://github.com/${ZGW_REPO}/releases/download/${RELEASE_TAG}"
}

verified_asset() { # <stage> <asset name>; sums already fetched
    local d="$1" name="$2" exp act
    exp="$(awk -v n="$name" '$2==n {print $1}' "$d/$SUMS_NAME")"
    [[ "$exp" =~ ^[0-9a-f]{64}$ ]] || { bad "missing, duplicate or malformed checksum for ${name}"; return 1; }
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 900 --retry 3 \
        -o "$d/$name" "${RELEASE_BASE}/${name}" 2>>"$LOG_FILE" || return 1
    act="$(sha256sum "$d/$name" | awk '{print $1}')"
    [[ "$act" == "$exp" ]] || { bad "SHA-256 mismatch for ${name}; refusing to continue"; return 1; }
}

# do not execute the downloaded server as root: verify the ELF header instead
validate_gateway() {
    local size hex
    size="$(stat -c %s "$1" 2>/dev/null || echo 0)"
    (( size >= 1000000 )) || { bad "downloaded binary is implausibly small"; return 1; }
    hex="$(od -An -tx1 -N20 "$1" | tr -d ' \n')"
    # 64-bit little-endian ELF v1, ET_EXEC(0200)/ET_DYN(0300), x86-64(3e00)
    [[ "$hex" == 7f454c4602010100* ]] || { bad "not a 64-bit Linux ELF executable"; return 1; }
    [[ "${hex:32:4}" == "0200" || "${hex:32:4}" == "0300" ]] || { bad "unexpected ELF type"; return 1; }
    [[ "${hex:36:4}" == "3e00" ]] || { bad "not an x86-64 binary"; return 1; }
}

# the CentOS 7 build runs on any glibc >= 2.17 — that is the point of it
release_runtime_compatible() {
    local libc major minor
    libc="$(getconf GNU_LIBC_VERSION 2>/dev/null)" || { bad "could not read the glibc version"; return 1; }
    [[ "$libc" =~ ^glibc\ ([0-9]+)\.([0-9]+)$ ]] || { bad "unrecognized glibc version"; return 1; }
    major="${BASH_REMATCH[1]}"; minor="${BASH_REMATCH[2]}"
    if (( major < 2 || (major == 2 && minor < 17) )); then
        bad "this build requires glibc 2.17 or newer (${libc} found)"
        return 1
    fi
}

stage_release() { # <private stage>; every artifact must belong to one tag
    local d="$1"
    STAGED_INSTALLER=""
    case "$(uname -m)" in x86_64|amd64|x64) ;; *) bad "release binaries support x86_64 only"; return 1 ;; esac
    release_runtime_compatible || return 1
    resolve_release || { bad "could not resolve the release (is it published? set ZGW_VERSION=v3.0.1)"; return 1; }
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 30 --retry 3 \
        -o "$d/$SUMS_NAME" "${RELEASE_BASE}/${SUMS_NAME}" 2>>"$LOG_FILE" || return 1
    verified_asset "$d" "$BIN_ASSET" || return 1
    tar -xzf "$d/$BIN_ASSET" -C "$d" || { bad "could not extract ${BIN_ASSET}"; return 1; }
    # the sums list both the tarball and the extracted binary — check both
    local exp act
    exp="$(awk '$2=="ZcodeGateway" {print $1}' "$d/$SUMS_NAME")"
    act="$(sha256sum "$d/ZcodeGateway" 2>/dev/null | awk '{print $1}')"
    [[ "$exp" == "$act" && "$exp" =~ ^[0-9a-f]{64}$ ]] \
        || { bad "extracted ZcodeGateway does not match ${SUMS_NAME}"; return 1; }
    validate_gateway "$d/ZcodeGateway" || return 1
    say "release: ${RELEASE_TAG} (SHA-256 verified)"
    # optional: the matching installer for manager self-updates
    if curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 --retry 2 \
            -o "$d/$SELF_ASSET" "${RELEASE_BASE}/${SELF_ASSET}" 2>>"$LOG_FILE"; then
        exp="$(awk -v n="$SELF_ASSET" '$2==n {print $1}' "$d/$SUMS_NAME")"
        act="$(sha256sum "$d/$SELF_ASSET" | awk '{print $1}')"
        if [[ "$exp" == "$act" && "$exp" =~ ^[0-9a-f]{64}$ ]] && bash -n "$d/$SELF_ASSET" 2>/dev/null; then
            STAGED_INSTALLER="$d/$SELF_ASSET"
        else
            warn "release installer failed verification — keeping the current manager"
            rm -f "$d/$SELF_ASSET"
        fi
    fi
}

atomic_install() { # <source> <destination> <mode>; destination parent is trusted
    local src="$1" dst="$2" mode="$3" tmp
    tmp="$(mktemp "${dst}.XXXXXXXX")" || return 1
    install -m "$mode" -- "$src" "$tmp" && mv -f "$tmp" "$dst" \
        || { rm -f -- "$tmp"; return 1; }
}

fetch_manager_verified() { # <destination> [already verified private stage]
    local d="${2:-}" own=0 rc=0
    if [[ -z "$d" ]]; then
        d="$(update_tmpdir)" || return 1
        own=1
        resolve_release || { rm -rf -- "$d"; return 1; }
        curl -fsSL --proto '=https' --proto-redir '=https' --max-time 30 --retry 3 \
            -o "$d/$SUMS_NAME" "${RELEASE_BASE}/${SUMS_NAME}" 2>>"$LOG_FILE" \
            || { rm -rf -- "$d"; return 1; }
        verified_asset "$d" "$SELF_ASSET" || { rm -rf -- "$d"; return 1; }
        bash -n "$d/$SELF_ASSET" || { rm -rf -- "$d"; return 1; }
    fi
    atomic_install "$d/$SELF_ASSET" "$1" 755 || rc=$?
    [[ "$own" == 0 ]] || rm -rf -- "$d"
    return "$rc"
}

install_manager() {
    if [[ -n "$SELF" && -f "$SELF" && "$SELF" != /dev/* && "$SELF" != /proc/* ]]; then
        atomic_install "$SELF" "$MANAGER_BIN" 755 2>/dev/null && return 0
    fi
    if [[ -n "$MANAGER_STAGE" && -f "$MANAGER_STAGE/$SELF_ASSET" ]]; then
        atomic_install "$MANAGER_STAGE/$SELF_ASSET" "$MANAGER_BIN" 755 && return 0
    fi
    # light path: fetch only the sums + installer (not the 100 MB tarball)
    fetch_manager_verified "$MANAGER_BIN"
}

download_binary() { # stage/verify before replacing any installed file
    local d
    d="$(update_tmpdir)" || return 1
    stage_release "$d" || { rm -rf -- "$d"; return 1; }
    MANAGER_STAGE="$d"   # consumed by install_manager, removed after install
    mkdir -p "${ZGW_INSTALL_DIR}"
    [[ ! -L "$ZGW_INSTALL_DIR" ]] || { rm -rf -- "$d"; MANAGER_STAGE=""; return 1; }
    ensure_service_user
    chown "root:$(service_user)" "$ZGW_INSTALL_DIR" && chmod 1770 "$ZGW_INSTALL_DIR" \
        && atomic_install "$d/ZcodeGateway" "$ZGW_INSTALL_DIR/ZcodeGateway" 755 \
        || { rm -rf -- "$d"; MANAGER_STAGE=""; return 1; }
    BIN_SOURCE="release ${RELEASE_TAG} (SHA-256 verified)"
}

write_unit() {
    # systemd 219: no ProtectSystem=strict / ReadWritePaths / AmbientCapabilities.
    # ProtectSystem=full keeps /usr, /boot, /etc read-only; the install dir and
    # its subdirectories stay writable. Ports < 1024 require ZGW_RUN_AS_ROOT=1.
    local u run_as=""; u="$(service_user)"
    if [[ "$u" != root ]]; then
        run_as="User=${u}"$'\n'"Group=${u}"
    fi
    local tmp; tmp="$(mktemp "${UNIT_FILE}.XXXXXXXX")" || return 1
    cat > "$tmp" <<EOF
[Unit]
Description=Zcode Gateway (CentOS 7 build)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
UMask=0077
${run_as}
WorkingDirectory=${ZGW_INSTALL_DIR}
Environment=HOME=${ZGW_INSTALL_DIR}/home
ExecStart=${ZGW_INSTALL_DIR}/ZcodeGateway --config ${ZGW_INSTALL_DIR}/config.yaml
Restart=on-failure
RestartSec=3
TimeoutStopSec=90

# hardening within systemd 219 limits (ProtectSystem values beyond "yes" are
# unknown to 219; accounts/, certs/, home/, gateway.db, config.yaml live in the
# working directory)
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$tmp" && mv -f "$tmp" "$UNIT_FILE" || { rm -f -- "$tmp"; return 1; }
    systemctl daemon-reload
}

write_install_marker() {
    {
        echo "installed=$(date -u '+%F %T')"
        echo "repo=${ZGW_REPO}"
        echo "tag=${RELEASE_TAG:-latest}"
        echo "installer=${SELF:-downloaded}"
    } > "${ZGW_INSTALL_DIR}/${INSTALL_MARKER}"
    chmod 600 "${ZGW_INSTALL_DIR}/${INSTALL_MARKER}"
}

# =========================================================== commands
banner() {
    echo
    echo -e "${blue}${bold}╔══════════════════════════════════════════════════════════╗${plain}"
    printf "${blue}${bold}║${plain}  %-56s${blue}${bold}║${plain}\n" "$1"
    echo -e "${blue}${bold}╚══════════════════════════════════════════════════════════╝${plain}"
}

# our two listening ports must not be held by something else
preflight_ports() {
    local who comm
    who="$(port_listener "${ZGW_PORT}")"
    if [[ -n "$who" ]]; then
        comm="${who#* }"
        [[ "$comm" == ZcodeGateway* ]] || fail "port ${ZGW_PORT} is already used by ${comm}. Pick another: ZGW_PORT=9443 ... (then re-run)"
    fi
    who="$(port_listener 8788)"
    if [[ -n "$who" ]]; then
        comm="${who#* }"
        [[ "$comm" == ZcodeGateway* ]] || fail "port 8788 is already used by ${comm}"
    fi
    ok "ports ${ZGW_PORT} and 8788 are available"
}

open_firewall() {
    local need="80/tcp and ${ZGW_PORT}/tcp"
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -q running; then
        if [[ "${ZGW_OPEN_FIREWALL:-0}" == "1" ]] || confirm "firewalld is running — open ${need} now?" y; then
            firewall-cmd --permanent --add-port=80/tcp --add-port="${ZGW_PORT}/tcp" >/dev/null \
                && firewall-cmd --reload >/dev/null && ok "firewalld: opened ${need}"
        else
            warn "firewalld is running — you must open ${need}"
        fi
    elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        if [[ "${ZGW_OPEN_FIREWALL:-0}" == "1" ]] || confirm "ufw is active — open ${need} now?" y; then
            ufw allow 80/tcp >/dev/null && ufw allow "${ZGW_PORT}/tcp" >/dev/null && ok "ufw: opened ${need}"
        else
            warn "ufw is active — you must run: ufw allow 80/tcp && ufw allow ${ZGW_PORT}/tcp"
        fi
    else
        ok "no active host firewall detected (also open ${need} in your cloud provider's firewall / security group)"
    fi
}

host_for_display() { echo "${ZGW_DOMAIN:-${SERVER_IP:-${ZGW_SERVER_IP:-<server-ip>}}}"; }
# the port the gateway itself listens on (https: public port; http: loopback only)
gw_port() { [[ "${SSL_SCHEME:-https}" == "https" ]] && echo "${ZGW_PORT}" || echo 8788; }

# ================================================================== install
cmd_install() (
    need_root
    acquire_mutation_lock
    local target recorded contents admin_key client_key mode i url pub okh asset
    [[ "$ZGW_INSTALL_DIR" == /* && ! -L "$ZGW_INSTALL_DIR" ]] \
        || fail "install directory must be an absolute, non-symlink path"
    target="$(readlink -m -- "$ZGW_INSTALL_DIR")" || fail "could not resolve the install directory"
    if [[ -n "${SAVED_INSTALL_DIR:-}" ]]; then
        recorded="$(readlink -m -- "$SAVED_INSTALL_DIR")" || fail "could not resolve the saved installation"
        [[ "$target" == "$recorded" ]] || fail "install directory differs from the recorded installation (${recorded})"
    elif [[ -e "$target" ]]; then
        [[ -d "$target" ]] || fail "install path is not a directory"
        contents="$(find "$target" -mindepth 1 -maxdepth 1 -print -quit)" \
            || fail "could not inspect the install directory"
        [[ -z "$contents" ]] || fail "an unowned install directory must be empty: ${target}"
    fi
    local TLS_NOTE="" TLS_TRUSTED=0 SSL_SCHEME="${SAVED_SCHEME:-https}" SERVER_IP="${SAVED_SERVER_IP:-}" CURRENT_ACME_HOST=""
    ( umask 077; : > "$LOG_FILE" )
    trap 'bad "Install failed at step ${STEP:-?} (line ${LINENO}). Details: ${LOG_FILE}"' ERR
    REPORT=()

    banner "Installing the Zcode Gateway (CentOS 7 build)"
    say "full details are written to ${LOG_FILE}"

    step "1/8" "Checking root, OS, architecture and glibc"
    local osid="" osname="unknown"
    [[ -f /etc/os-release ]] && { . /etc/os-release; osid="${ID:-}"; osname="${PRETTY_NAME:-unknown}"; }
    ok "OS: ${osname}"
    case "$osid" in
        centos) [[ "${VERSION_ID:-}" == 7* ]] || warn "this installer targets CentOS 7 — continuing; the yum fallback targets vault 7.9" ;;
        rhel|redhat) [[ "${VERSION_ID:-}" == 7* ]] || warn "not RHEL 7 — continuing without the vault-repo fallback" ;;
        *) warn "not a CentOS/RHEL 7 system — continuing; the binary needs glibc >= 2.17" ;;
    esac
    case "$(uname -m)" in
        x86_64|x64|amd64) ok "Arch: x86_64" ;;
        *) fail "unsupported architecture '$(uname -m)' — the CentOS 7 build is x86_64 only" ;;
    esac
    release_runtime_compatible
    if [[ "${ZGW_SKIP_SYSTEMD:-0}" != "1" ]] && ! command -v systemctl >/dev/null 2>&1; then
        warn "systemd not found — the service step will be skipped"
        ZGW_SKIP_SYSTEMD=1
    fi
    if [[ "$(getenforce 2>/dev/null || echo Disabled)" == "Enforcing" ]]; then
        say "SELinux is Enforcing — systemd services run unconfined by default on CentOS 7"
    fi
    check_first_install_resources

    step "2/8" "Installing prerequisites (curl, openssl, socat, tar)"
    install_pkgs curl openssl socat tar gzip ca-certificates
    local c
    for c in curl openssl socat tar sha256sum awk flock; do
        command -v "$c" >/dev/null 2>&1 || fail "$c did not install correctly"
    done

    step "3/8" "Downloading + verifying the release (runs on glibc 2.17)"
    download_binary
    chk ok "binary ready: ${BIN_SOURCE}"
    cd "${ZGW_INSTALL_DIR}"

    step "4/8" "Writing config.yaml (random keys; an existing config is kept)"
    if [[ -e config.yaml || -L config.yaml ]]; then
        cfg_validate || fail "existing config.yaml is invalid; left unchanged (no keys regenerated)"
        ok "config.yaml already exists — keeping it (keys unchanged)"
        admin_key="$(cfg_admin_key)"
        client_key="$(cfg_client_key)"
        [[ -n "$admin_key" && -n "$client_key" ]] || fail "existing config.yaml is missing keys; repair it by hand"
    else
        admin_key="$(openssl rand -hex 16)"
        client_key="$(openssl rand -hex 16)"
        # noclobber prevents an install racing another first-run config writer.
        ( set -o noclobber; cat > config.yaml <<EOF
server:
  host: 127.0.0.1
  port: 8788
  require_client_key: true
  admin_key: ${admin_key}
  allow_remote_admin: true
  expose_ops: false
  tls_cert: ""
  tls_key: ""
  client_keys:
    - key: ${client_key}
      name: vps
upstream:
  base_url: https://zcode.z.ai/api/v1
  chat_path: /zcode-plan/anthropic/v1/messages
pool:
  strategy: drain_first
  cooldown_seconds: 30
  max_in_flight_per_account: 4
  acquire_wait_seconds: 5
  balance_poll_seconds: 60
accounts:
  source: accounts_dir
  dir: ./accounts
  pool_file: ./pool.json
models:
  default: GLM-5.3-Flash
  default_anthropic: GLM-5.4
  default_max_tokens: 128000
  default_effort: high
logging:
  level: INFO
store:
  sqlite_path: ./gateway.db
update:
  enabled: true
  repo: ${ZGW_REPO}
generator:
  enabled: false
EOF
        ) || fail "config.yaml could not be created exclusively; existing file was not overwritten"
        ok "config.yaml written (random admin + client keys)"
    fi
    chmod 600 config.yaml
    mkdir -p accounts logs certs home
    chmod 700 accounts certs 2>/dev/null || true   # live bearer tokens + the TLS key
    chk ok "config.yaml ready (mode 600)"
    if [[ "${ZGW_SKIP_SYSTEMD:-0}" != "1" ]] && (( ZGW_PORT < 1024 )) && [[ "$(service_user)" != root ]]; then
        fail "ports < 1024 need root on CentOS 7 systemd — use a port >= 1024 or ZGW_RUN_AS_ROOT=1"
    fi

    step "5/8" "Firewall + TLS (the gateway serves HTTPS itself on :${ZGW_PORT})"
    SERVER_IP="$(detect_server_ip)"
    [[ -n "$SERVER_IP" ]] && ok "server IP: ${SERVER_IP}" \
        || warn "could not auto-detect the server IP (set ZGW_SERVER_IP to override)"
    preflight_ports
    open_firewall
    plan_port80
    choose_tls_mode
    mode="$TLS_MODE_CHOICE"
    if cert_usable "$mode"; then
        ok "existing certificate in ${CERT_DIR} is valid for this host — reusing it"
        SSL_SCHEME="https"
        if cert_is_selfsigned; then TLS_TRUSTED=0; TLS_NOTE="self-signed certificate — browsers show a warning once"
        else TLS_TRUSTED=1; TLS_NOTE="Let's Encrypt certificate — renewed by ${RENEW_UNIT}.timer"; fi
        CURRENT_ACME_HOST=""
        if [[ "$TLS_TRUSTED" == 1 ]]; then
            if [[ "$mode" == domain ]]; then CURRENT_ACME_HOST="$ZGW_DOMAIN"
            else CURRENT_ACME_HOST="$SERVER_IP"; fi
        fi
    else
        [[ "${ZGW_SKIP_SYSTEMD:-0}" == 1 ]] || systemctl stop "$SERVICE" || true
        apply_tls "$mode"
    fi
    if [[ "${ZGW_SKIP_SYSTEMD:-0}" == "1" && "$TLS_TRUSTED" == "1" ]]; then
        TLS_NOTE="Let's Encrypt certificate — automatic renewal NOT configured (no systemd)"
    fi
    bind_config
    case "${TLS_TRUSTED}" in
        1)  chk ok "TLS: ${TLS_NOTE}" ;;
        0)  chk warn "TLS: ${TLS_NOTE}" ;;
        *)  chk bad  "TLS: ${TLS_NOTE}" ;;
    esac

    step "6/8" "Installing + starting the systemd service"
    fix_ownership
    if [[ "${ZGW_SKIP_SYSTEMD:-0}" == "1" ]]; then
        warn "ZGW_SKIP_SYSTEMD=1 — run manually: ${ZGW_INSTALL_DIR}/ZcodeGateway --config ${ZGW_INSTALL_DIR}/config.yaml"
    else
        write_unit
        systemctl enable "${SERVICE}" >/dev/null 2>&1
        systemctl restart "${SERVICE}"
        ok "service ${SERVICE} enabled + started"
        install_renew_timer
        [[ "${TLS_TRUSTED}" == "1" ]] && chk ok "certificate auto-renewal: ${RENEW_UNIT}.timer (twice daily)"
    fi

    step "7/8" "Health-checking the install"
    if [[ "${ZGW_SKIP_SYSTEMD:-0}" == "1" ]]; then
        chk warn "gateway NOT STARTED (no systemd); running-service and public HTTPS checks skipped"
        if [[ "$TLS_TRUSTED" == "1" ]]; then
            chk warn "certificate renewal timer NOT installed; schedule acme.sh --renew -d ${CURRENT_ACME_HOST} yourself"
        fi
    else
        url="$(cfg_health_url)"
        okh=0
        for i in $(seq 1 30); do
            if curl -fkSs --max-time 2 "$url" >/dev/null 2>&1; then okh=1; break; fi
            sleep 1
        done
        if [[ "$okh" != "1" ]]; then
            chk bad "gateway did not answer on ${url}"
            journalctl -u "${SERVICE}" -n 15 --no-pager 2>/dev/null | sed 's/^/      /' >&2 || true
            fail "inspect: journalctl -u ${SERVICE} -e"
        fi
        chk ok "gateway healthy (${url} → 200)"
        curl -fkSs --max-time 8 "${url%/health}/dash" >/dev/null \
            || fail "dashboard shell is unavailable"
        chk ok "dashboard shell is bundled and reachable"
        for asset in js/boot.js css/tokens.css; do
            if ! curl -fkSs --max-time 8 "${url%/health}/dash/assets/${asset}" >/dev/null 2>&1; then
                chk warn "dashboard asset not answered: ${asset} (the dashboard may still work)"
                break
            fi
        done
        # the real test: the public URL with FULL certificate verification (no -k).
        if [[ "$SSL_SCHEME" == "https" ]]; then
            pub="$(host_for_display)"
            if curl -sS -o /dev/null --max-time 8 "https://${pub}:${ZGW_PORT}/dash" 2>/dev/null; then
                chk ok "https://${pub}:${ZGW_PORT}/dash opens with a TRUSTED certificate"
            elif [[ "$TLS_TRUSTED" == "1" ]]; then
                chk warn "could not confirm https://${pub}:${ZGW_PORT} from this host (NAT hairpin or closed port ${ZGW_PORT}) — test it from your browser"
            else
                chk warn "https://${pub}:${ZGW_PORT} works but the certificate is self-signed (browser warning)"
            fi
        fi
    fi

    step "8/8" "Registering the 'autozcoder' manager command"
    if install_manager; then
        chk ok "manager installed: type  autozcoder  for the menu"
    else
        chk warn "could not install ${MANAGER_BIN} — re-run this installer to get the menu"
    fi
    if [[ -n "$MANAGER_STAGE" && -d "$MANAGER_STAGE" ]]; then
        rm -rf "$MANAGER_STAGE"; MANAGER_STAGE=""
    fi

    activate_acme_registration
    if [[ "${ZGW_SKIP_SYSTEMD:-0}" != 1 && "$TLS_TRUSTED" == 1 ]]; then
        local activated_health=0
        for i in $(seq 1 30); do
            if curl -fkSs --max-time 2 "$(cfg_health_url)" >/dev/null 2>&1; then activated_health=1; break; fi
            sleep 1
        done
        [[ "$activated_health" == 1 ]] || fail "ACME activation health check failed"
    fi
    write_install_marker
    save_state || fail "could not save the installation state"
    retire_acme_registration
    trap - ERR
    final_report "$admin_key" "$client_key" "$TLS_NOTE"
)

final_report() { # final_report <admin> <client> <tls-note>
    local admin="$1" client="$2" tls_note="$3" host line out port
    host="$(host_for_display)"; port="$(gw_port)"
    line="══════════════════════════════════════════════════════════"
    out="${ZGW_INSTALL_DIR}/install-report.txt"
    {
        echo "Zcode Gateway — install report ($(date -u '+%Y-%m-%d %H:%M:%S UTC'))"
        printf '%s\n' ${REPORT[@]+"${REPORT[@]}"}
        echo
        echo "Dashboard : ${SSL_SCHEME}://${host}:${port}/dash"
        echo "API base  : ${SSL_SCHEME}://${host}:${port}/v1"
        echo "Admin key : ${admin}"
        echo "Client key: ${client}"
        echo "TLS       : ${tls_note}"
        echo "Generator : NOT installed (Chromium/Node cannot run on CentOS 7 glibc 2.17)"
        echo "Manager   : autozcoder"
        echo "Log       : ${LOG_FILE}"
    } > "$out"
    chmod 600 "$out"
    echo
    echo -e "${green}${line}${plain}"
    echo -e "${green}${bold}  ✔ Zcode Gateway installation finished${plain}"
    echo -e "${green}${line}${plain}"
    echo -e "  Dashboard : ${blue}${SSL_SCHEME}://${host}:${port}/dash${plain}"
    echo -e "  API base  : ${blue}${SSL_SCHEME}://${host}:${port}/v1${plain}"
    echo -e "  Admin key : ${blue}${admin}${plain}   ${dim}(enter it in the dashboard)${plain}"
    echo -e "  Client key: ${blue}${client}${plain}   ${dim}(use as the API key)${plain}"
    echo -e "  ${yellow}The admin key is code execution on this machine — do not share it.${plain}"
    echo
    echo -e "  ${yellow}Note: the account generator (Chromium) and mail-worker tooling (Node 22)${plain}"
    echo -e "  ${yellow}cannot run on CentOS 7 — generate accounts elsewhere and copy accounts/.${plain}"
    echo
    echo -e "  Manage    : ${bold}autozcoder${plain}  (menu)   |  autozcoder status | stop | start | uninstall"
    echo -e "  Logs      : journalctl -u ${SERVICE} -f      install log: ${LOG_FILE}"
    echo -e "  Files     : ${ZGW_INSTALL_DIR}"
    echo -e "  Report    : ${out}"
    echo -e "${green}${line}${plain}"
}

# ================================================================== update
cmd_update() (
    need_root; is_installed || fail "not installed — run: autozcoder install"
    acquire_mutation_lock
    local stage committed=0 stopped=0 managed=1 healthy=0 i health_url
    [[ "${ZGW_SKIP_SYSTEMD:-0}" == 1 ]] && managed=0
    stage="$(update_tmpdir)" || fail "cannot create the update staging directory"
    health_url="$(cfg_health_url 2>/dev/null || true)"
    update_cleanup() {
        local rc=$? restored=1 name target okh=0
        trap - EXIT INT TERM
        if [[ "$committed" == 0 ]]; then
            bad "update failed — restoring the previous installation"
            [[ "$managed" == 0 ]] || systemctl stop "$SERVICE" >/dev/null 2>&1 || true
            for name in binary manager unit state; do
                if [[ -f "$stage/old-$name" ]]; then
                    case "$name" in
                        binary)  atomic_install "$stage/old-$name" "${ZGW_INSTALL_DIR}/ZcodeGateway" 755 || restored=0 ;;
                        manager) atomic_install "$stage/old-$name" "$MANAGER_BIN" 755 || restored=0 ;;
                        unit)    cp -p "$stage/old-$name" "$UNIT_FILE" || restored=0 ;;
                        state)   cp -p "$stage/old-$name" "$ENV_FILE" || restored=0 ;;
                    esac
                elif [[ -f "$stage/absent-$name" ]]; then
                    case "$name" in
                        binary)  rm -f "${ZGW_INSTALL_DIR}/ZcodeGateway" ;;
                        manager) rm -f "$MANAGER_BIN" ;;
                        unit)    rm -f "$UNIT_FILE" ;;
                        state)   rm -f "$ENV_FILE" ;;
                    esac
                fi
            done
            if [[ "$managed" == 1 ]]; then
                systemctl daemon-reload || restored=0
                systemctl restart "$SERVICE" || restored=0
                for i in $(seq 1 30); do
                    if [[ -n "$health_url" ]] && curl -fkSs --max-time 2 "$health_url" >/dev/null 2>&1; then okh=1; break; fi
                    sleep 1
                done
                [[ "$okh" == 1 ]] || restored=0
            fi
            [[ "$restored" == 1 ]] && warn "previous binary, manager, unit and state restored" \
                || bad "ROLLBACK FAILED — inspect ${stage} and journalctl -u ${SERVICE}"
        fi
        rm -rf -- "$stage"
        exit "$rc"
    }
    trap update_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    say "Staging the update before stopping the service; running jobs are interrupted on restart."
    stage_release "$stage" || fail "release staging/verification failed; the installed binary is unchanged"
    [[ ! -L "$ZGW_INSTALL_DIR" ]] || fail "install directory must not be a symlink"
    ensure_service_user
    local u; u="$(service_user)"
    chown "root:${u}" "$ZGW_INSTALL_DIR" && chmod 1770 "$ZGW_INSTALL_DIR" \
        || fail "cannot secure the installation directory"
    if [[ "$managed" == 1 ]]; then
        [[ -n "$health_url" ]] || fail "cannot read the installed config to build the health URL"
        systemctl stop "$SERVICE" || fail "could not stop the service"
        stopped=1
    fi
    local name target
    for name in binary manager unit state; do
        case "$name" in
            binary)  target="${ZGW_INSTALL_DIR}/ZcodeGateway" ;;
            manager) target="$MANAGER_BIN" ;;
            unit)    target="$UNIT_FILE" ;;
            state)   target="$ENV_FILE" ;;
        esac
        [[ ! -L "$target" ]] || fail "refusing symlink deployment file: ${target}"
        if [[ -e "$target" ]]; then
            [[ -f "$target" ]] || fail "deployment file is not regular: ${target}"
            cp -p -- "$target" "$stage/old-$name" || fail "cannot back up ${name}"
        else
            : > "$stage/absent-$name"
        fi
    done
    atomic_install "$stage/ZcodeGateway" "${ZGW_INSTALL_DIR}/ZcodeGateway" 755 || fail "binary activation failed"
    fix_ownership || fail "ownership update failed"
    if [[ -f "$stage/${SELF_ASSET}" ]]; then
        atomic_install "$stage/${SELF_ASSET}" "$MANAGER_BIN" 755 || warn "manager update failed (binary updated)"
    fi
    if [[ "$managed" == 0 ]]; then
        committed=1
        ok "binary updated; manual service mode — restart the gateway yourself"
        return 0
    fi
    # keep the existing unit verbatim: custom edits must not silently change
    systemctl restart "${SERVICE}" || fail "the updated binary could not restart"
    for i in $(seq 1 30); do
        if curl -fkSs --max-time 2 "$health_url" >/dev/null 2>&1; then healthy=1; break; fi
        sleep 1
    done
    [[ "$healthy" == 1 ]] || fail "the updated gateway did not become healthy"
    committed=1
    ok "gateway updated and healthy; config and service unit preserved"
)

# ==================================================================== misc
svc() { # svc start|stop|restart
    need_root; is_installed || fail "not installed — run: autozcoder install"
    systemctl "$1" "${SERVICE}" || fail "systemctl $1 ${SERVICE} failed (journalctl -u ${SERVICE} -e)"
    case "$1" in
        start|restart)
            local i
            for i in 1 2 3 4 5 6 7 8; do
                curl -ksS --max-time 2 "$(cfg_health_url)" >/dev/null 2>&1 \
                    && { ok "gateway ${1}ed and healthy"; return 0; }
                sleep 1
            done
            warn "gateway ${1}ed but /health is not answering yet — check: autozcoder logs" ;;
        stop) ok "gateway stopped" ;;
    esac
}

dot() { [[ "$1" == "1" ]] && echo -e "${green}●${plain}" || echo -e "${red}●${plain}"; }

cmd_status() {
    is_installed || { warn "not installed"; return 0; }
    local svc_on=0 gw=0 days="" end host
    systemctl is-active --quiet "${SERVICE}" 2>/dev/null && svc_on=1
    curl -ksS --max-time 2 "$(cfg_health_url)" >/dev/null 2>&1 && gw=1
    host="$(host_for_display)"
    echo
    echo -e "  $(dot $svc_on) service ${SERVICE}   : $(systemctl is-active "${SERVICE}" 2>/dev/null || true)"
    echo -e "  $(dot $gw) gateway /health     : $([[ $gw == 1 ]] && echo answering || echo 'not answering')"
    if [[ -s "${CERT_DIR}/fullchain.pem" && "${SSL_SCHEME:-https}" == "https" ]]; then
        end="$(cert_end_date)"
        if [[ -n "$end" ]]; then
            days=$(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
        fi
        echo -e "  ${blue}●${plain} certificate        : $(cert_is_selfsigned && echo 'self-signed' || echo "Let's Encrypt") — expires ${end:-?}${days:+ (${days} days)}"
        systemctl is-active --quiet "${RENEW_UNIT}.timer" 2>/dev/null \
            && echo -e "  ${green}●${plain} auto-renewal       : ${RENEW_UNIT}.timer active"
    fi
    echo -e "  Dashboard URL      : ${blue}${SSL_SCHEME:-https}://${host}:$(gw_port)/dash${plain}"
    echo
}

cmd_info() {
    is_installed || fail "not installed"
    local host; host="$(host_for_display)"
    echo
    echo -e "  Dashboard : ${blue}${SSL_SCHEME:-https}://${host}:$(gw_port)/dash${plain}"
    echo -e "  API base  : ${blue}${SSL_SCHEME:-https}://${host}:$(gw_port)/v1${plain}"
    echo -e "  Admin key : ${blue}$(cfg_admin_key)${plain}"
    echo -e "  Client key: ${blue}$(cfg_client_key)${plain}"
    echo -e "  Install   : ${ZGW_INSTALL_DIR}"
    echo
}

cmd_logs() { journalctl -u "${SERVICE}" -n 100 -f --no-pager; }

# ==================================================================== cert
cmd_cert() (
    need_root; is_installed || fail "not installed — run: autozcoder install"
    acquire_mutation_lock
    local TLS_NOTE="" TLS_TRUSTED=0 CURRENT_ACME_HOST="" changed=0 i url okh=0 mode
    : >> "$LOG_FILE"
    SERVER_IP="$(detect_server_ip)"
    plan_port80
    # "re-issue / switch": on a terminal, ask again (saved mode is the default)
    # unless the operator passed ZGW_SSL_MODE explicitly
    if [[ "$TTY_OK" == 1 && -z "${ZGW_SSL_MODE_ENV:-}" ]]; then ZGW_SSL_MODE=""; fi
    choose_tls_mode
    mode="$TLS_MODE_CHOICE"
    if cert_usable "$mode"; then
        ok "the existing certificate is valid for this host — nothing to do"
        return 0
    fi
    [[ "${ZGW_SKIP_SYSTEMD:-0}" == 1 ]] || systemctl stop "$SERVICE" || true
    if apply_tls "$mode"; then
        bind_config
        changed=1
        chk ok "TLS: ${TLS_NOTE}"
    else
        chk warn "certificate setup failed — the previous certificate is still in place"
    fi
    if [[ "${ZGW_SKIP_SYSTEMD:-0}" != 1 ]]; then
        systemctl restart "$SERVICE" || true
        url="$(cfg_health_url)"
        for i in $(seq 1 30); do
            if curl -fkSs --max-time 2 "$url" >/dev/null 2>&1; then okh=1; break; fi
            sleep 1
        done
        [[ "$okh" == 1 ]] || warn "the gateway is not answering on ${url} — check: journalctl -u ${SERVICE} -e"
    fi
    if [[ "$changed" == 1 ]]; then
        activate_acme_registration
        install_renew_timer
        save_state || warn "could not save the installation state"
        retire_acme_registration
    fi
)

# =============================================================== uninstall
cmd_uninstall() (
    need_root
    acquire_mutation_lock
    [[ -d "$ZGW_INSTALL_DIR" || -f "$UNIT_FILE" ]] || fail "nothing to uninstall (no ${ZGW_INSTALL_DIR})"
    confirm "Remove the Zcode Gateway service AND all its files (config, keys, accounts, database)?" n \
        || fail "aborted"
    systemctl stop "$SERVICE" 2>/dev/null || true
    systemctl disable --now "${RENEW_UNIT}.timer" 2>/dev/null || true
    rm -f "$RENEW_SERVICE_FILE" "$RENEW_TIMER_FILE" "$UNIT_FILE"
    systemctl daemon-reload 2>/dev/null || true
    rm -f "$MANAGER_BIN"
    rm -rf "${ZGW_INSTALL_DIR:?}"
    rm -f "$ENV_FILE"
    ok "uninstalled. acme.sh (${ACME_HOME}) and any certificates it issued were left untouched."
    ok "yum repo backups (if any): /etc/yum.repos.d/*.repo.autozcoder-bak"
)

# ==================================================================== menu
cmd_menu() {
    local a
    while true; do
        banner "autozcoder — Zcode Gateway (CentOS 7)"
        echo -e "  ${green}1${plain}) status      ${green}2${plain}) start     ${green}3${plain}) stop      ${green}4${plain}) restart"
        echo -e "  ${green}5${plain}) logs        ${green}6${plain}) info      ${green}7${plain}) update    ${green}8${plain}) cert"
        echo -e "  ${green}9${plain}) install     ${green}10${plain}) uninstall  ${green}q${plain}) quit"
        if [[ "$TTY_OK" == 1 ]]; then
            read -rp "  Choose: " a </dev/tty || a=q
        else
            fail "no terminal for the interactive menu (use: autozcoder <command>)"
        fi
        case "$a" in
            1) run_action cmd_status ;;
            2) run_action svc start ;;
            3) run_action svc stop ;;
            4) run_action svc restart ;;
            5) run_action cmd_logs ;;
            6) run_action cmd_info ;;
            7) run_action cmd_update ;;
            8) run_action cmd_cert ;;
            9) run_action cmd_install ;;
            10) run_action cmd_uninstall ;;
            q|Q) exit 0 ;;
            *) warn "invalid choice" ;;
        esac
    done
}

usage() {
    echo "usage: autozcoder [status|start|stop|restart|logs|info|update|cert|install|uninstall]"
    echo "       bare 'autozcoder' opens the menu when installed, installs otherwise."
}

main() {
    resolve_config
    local action="${1:-}"
    if [[ -z "$action" ]]; then
        if is_installed && [[ "$TTY_OK" == 1 ]]; then action="menu"; else action="install"; fi
    fi
    case "$action" in
        install)   cmd_install ;;
        update)    cmd_update ;;
        cert)      cmd_cert ;;
        status)    cmd_status ;;
        info)      cmd_info ;;
        logs)      cmd_logs ;;
        start)     svc start ;;
        stop)      svc stop ;;
        restart)   svc restart ;;
        uninstall) cmd_uninstall ;;
        menu)      cmd_menu ;;
        help|-h|--help) usage ;;
        *) bad "unknown command: ${action}"; usage; exit 1 ;;
    esac
}

main "$@"
