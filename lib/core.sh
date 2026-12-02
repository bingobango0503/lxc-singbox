#!/bin/sh
# lxc-singbox - core.sh
# Global constants, UI formatting, CJK alignment, validation, and locking.
# Strictly POSIX sh compatible (Debian dash & Alpine BusyBox ash).

LSB_VERSION="1.1.0"
LSB_REPO="${LSB_REPO:-bingobango0503/lxc-singbox}"
LSB_BRANCH="${LSB_BRANCH:-main}"
LSB_RAW_BASE="${LSB_RAW_BASE:-https://raw.githubusercontent.com/${LSB_REPO}/${LSB_BRANCH}}"

# Runtime paths (overridable for testing via env vars)
LSB_ETC_DIR="${LSB_ETC_DIR:-/etc/lxc-singbox}"
LSB_LIB_DIR="${LSB_LIB_DIR:-/usr/local/lib/lxc-singbox}"
LSB_BIN_PATH="${LSB_BIN_PATH:-/usr/local/bin/lsb}"
LSB_LOG_DIR="${LSB_LOG_DIR:-/var/log/lxc-singbox}"
LSB_RUN_DIR="${LSB_RUN_DIR:-/run/lxc-singbox}"

LSB_DB_FILE="${LSB_ETC_DIR}/db.json"
LSB_CFG_FILE="${LSB_ETC_DIR}/config.json"
LSB_CERT_DIR="${LSB_ETC_DIR}/cert"
LSB_GEO_DIR="${LSB_ETC_DIR}/geo"
LSB_NFT_DIR="${LSB_ETC_DIR}/nft"
LSB_BACKUP_DIR="${LSB_ETC_DIR}/backups"
LSB_PKG_LOG="${LSB_ETC_DIR}/.installed_pkgs"
LSB_CAP_CACHE="${LSB_ETC_DIR}/.fw_caps"
LSB_SINGBOX_BIN="${LSB_LIB_DIR}/sing-box"
LSB_SINGBOX_LOG="${LSB_LOG_DIR}/sing-box.log"
LSB_LOCK_DIR="${LSB_RUN_DIR}/lock"
LSB_SVC_NAME="lxc-singbox"
LSB_SVC_USER="lsb"
LSB_NFT_TABLE="lsb"

# Colors (disabled automatically when NO_COLOR is set or stdout is not a tty)
lsb_init_colors() {
    if [ -n "${NO_COLOR:-}" ] || [ ! -t 1 ]; then
        C_RESET=""
        C_RED=""
        C_GREEN=""
        C_YELLOW=""
        C_BLUE=""
        C_CYAN=""
        C_GRAY=""
        C_BOLD=""
    else
        C_RESET="$(printf '\033[0m')"
        C_RED="$(printf '\033[31m')"
        C_GREEN="$(printf '\033[32m')"
        C_YELLOW="$(printf '\033[33m')"
        C_BLUE="$(printf '\033[34m')"
        C_CYAN="$(printf '\033[36m')"
        # Avoid \033[90m (bright-black) which is nearly invisible on dark themes;
        # use high-contrast cyan for secondary notes and dividers.
        C_GRAY="$(printf '\033[36m')"
        C_BOLD="$(printf '\033[1m')"
    fi
}
lsb_init_colors

log_info()  { printf '%s[信息]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
log_ok()    { printf '%s[成功]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
log_warn()  { printf '%s[警告]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
log_err()   { printf '%s[错误]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }

# Ensure root privileges (skippable in unit tests via LSB_SKIP_ROOT=1)
require_root() {
    if [ "${LSB_SKIP_ROOT:-0}" = "1" ]; then
        return 0
    fi
    if [ "$(id -u)" -ne 0 ]; then
        log_err "请使用 root 权限运行本脚本。"
        exit 1
    fi
}

# Portable mkdir-based atomic lock with stale-PID recovery.
# Avoids BusyBox flock --close FD inheritance bugs across all distros.
LSB_LOCK_HELD=0

lsb_lock_acquire() {
    local waited=0
    local max_wait="${1:-15}"
    local holder_pid=""

    mkdir -p "$LSB_RUN_DIR" 2>/dev/null || LSB_LOCK_DIR="/tmp/lxc-singbox.lock"
    while ! mkdir "$LSB_LOCK_DIR" 2>/dev/null; do
        if [ -f "${LSB_LOCK_DIR}/pid" ]; then
            holder_pid="$(cat "${LSB_LOCK_DIR}/pid" 2>/dev/null || true)"
            if [ -n "$holder_pid" ] && ! kill -0 "$holder_pid" 2>/dev/null; then
                rm -rf "$LSB_LOCK_DIR" 2>/dev/null || true
                continue
            fi
        fi
        waited=$((waited + 1))
        if [ "$waited" -ge "$max_wait" ]; then
            log_err "获取操作锁超时 (PID: ${holder_pid:-未知})，请稍后重试。"
            return 1
        fi
        sleep 1
    done
    printf '%s\n' "$$" > "${LSB_LOCK_DIR}/pid" 2>/dev/null || true
    LSB_LOCK_HELD=1
    return 0
}

lsb_lock_release() {
    if [ "${LSB_LOCK_HELD:-0}" -eq 1 ]; then
        rm -rf "$LSB_LOCK_DIR" 2>/dev/null || true
        LSB_LOCK_HELD=0
    fi
}

# Atomic file write: write stdin to temp file in same directory, set mode, mv -f
atomic_write_file() {
    local target="$1"
    local mode="${2:-600}"
    local dir tmp
    dir="$(dirname "$target")"
    mkdir -p "$dir"
    tmp="$(mktemp "${dir}/.tmp.XXXXXX")" || return 1
    if ! cat > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    chmod "$mode" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$target"
}

# Print horizontal divider
hr() {
    printf '%s────────────────────────────────────────────────────────────────────%s\n' "$C_GRAY" "$C_RESET"
}

# Pause prompt in interactive menu
press_any_key() {
    printf '\n%s按回车键继续...%s' "$C_GRAY" "$C_RESET"
    IFS= read -r _dummy || true
}

# Safe interactive prompt with default value: prompt_input VAR "提示" "默认值"
prompt_input() {
    local _var="$1"
    local _msg="$2"
    local _def="${3:-}"
    local _val=""

    if [ -n "$_def" ]; then
        printf '%s [默认: %s]: ' "$_msg" "$_def"
    else
        printf '%s: ' "$_msg"
    fi
    IFS= read -r _val || _val=""
    if [ -z "$_val" ]; then
        _val="$_def"
    fi
    eval "$_var=\"\$_val\""
}

# Yes/No prompt: confirm_yn "提示" "n" -> returns 0 for yes, 1 for no
confirm_yn() {
    local _msg="$1"
    local _def="${2:-n}"
    local _ans=""
    if [ "$_def" = "y" ] || [ "$_def" = "Y" ]; then
        printf '%s [Y/n]: ' "$_msg"
    else
        printf '%s [y/N]: ' "$_msg"
    fi
    IFS= read -r _ans || _ans=""
    [ -z "$_ans" ] && _ans="$_def"
    case "$_ans" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

# Display-width-aware padding (handles CJK 2-column characters in UTF-8)
pad_right() {
    local text="$1"
    local width="$2"
    awk -v s="$text" -v w="$width" 'BEGIN {
        # Estimate UTF-8 display width: ASCII=1, multibyte CJK>=3 bytes=2
        n = length(s)
        disp = 0
        i = 1
        out = ""
        while (i <= n) {
            c = substr(s, i, 1)
            # Detect UTF-8 multi-byte lead byte by checking outside printable ASCII
            if (c ~ /[ -~]/) {
                step = 1
                cw = 1
            } else {
                # In BusyBox/mawk where length() counts bytes, check UTF-8 sequence
                b1 = substr(s, i, 1)
                # Count continuation bytes (in non-ASCII range)
                if (i + 2 <= n && substr(s, i+1, 1) !~ /[ -~]/ && substr(s, i+2, 1) !~ /[ -~]/) {
                    step = 3
                    cw = 2
                } else {
                    step = 1
                    cw = 1
                }
            }
            if (disp + cw > w) {
                break
            }
            out = out substr(s, i, step)
            disp += cw
            i += step
        }
        pad = w - disp
        if (pad < 0) pad = 0
        printf "%s", out
        for (k = 0; k < pad; k++) printf " "
    }'
}

# Human-readable byte formatter (IEC binary GiB/MiB/KiB)
format_bytes() {
    local bytes="${1:-0}"
    awk -v b="$bytes" 'BEGIN {
        if (b < 0 || b == "") b = 0
        if (b >= 1099511627776)      printf "%.2f TB", b / 1099511627776
        else if (b >= 1073741824)    printf "%.2f GB", b / 1073741824
        else if (b >= 1048576)       printf "%.2f MB", b / 1048576
        else if (b >= 1024)          printf "%.1f KB", b / 1024
        else                         printf "%d B", b
    }'
}

# Parse GB string (e.g. "100", "0.5", "0") to integer bytes
gb_to_bytes() {
    local gb="${1:-0}"
    awk -v g="$gb" 'BEGIN {
        if (g <= 0 || g == "") { print 0; exit }
        printf "%.0f\n", g * 1073741824
    }'
}

# ASCII progress bar: progress_bar used total width
progress_bar() {
    local used="${1:-0}"
    local total="${2:-0}"
    local width="${3:-14}"
    awk -v u="$used" -v t="$total" -v w="$width" 'BEGIN {
        if (t <= 0) {
            printf "[不限]"
            exit
        }
        pct = (u * 100.0) / t
        if (pct > 100) fill = w
        else fill = int((pct * w) / 100 + 0.5)
        printf "["
        for (i = 0; i < w; i++) printf "%s", (i < fill ? "#" : "-")
        printf "] %.1f%%", pct
    }'
}

# Pure POSIX semver compare: version_ge "1.14.7" "1.12.0" -> 0 if >= else 1
version_ge() {
    local v1="${1#v}"
    local v2="${2#v}"
    awk -v a="$v1" -v b="$v2" 'BEGIN {
        gsub(/-.*/, "", a); gsub(/-.*/, "", b)
        na = split(a, aa, "."); nb = split(b, bb, ".")
        m = (na > nb ? na : nb)
        for (i = 1; i <= m; i++) {
            va = (i <= na ? aa[i] + 0 : 0)
            vb = (i <= nb ? bb[i] + 0 : 0)
            if (va > vb) exit 0
            if (va < vb) exit 1
        }
        exit 0
    }'
}

# URL-encode string (RFC 3986, pure awk, works identically on Debian & Alpine)
url_encode() {
    awk -v str="$1" 'BEGIN {
        for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i
        out = ""
        n = length(str)
        for (i = 1; i <= n; i++) {
            c = substr(str, i, 1)
            if (c ~ /^[A-Za-z0-9._~-]$/) out = out c
            else out = out sprintf("%%%02X", ord[c])
        }
        printf "%s", out
    }'
}

# Base64 encode without line wraps (BusyBox + GNU compatible)
b64_encode() {
    printf '%s' "$1" | base64 | tr -d '\r\n'
}

# Validation helpers
is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

is_positive_float() {
    awk -v v="${1:-}" 'BEGIN {
        if (v ~ /^[0-9]+(\.[0-9]+)?$/ && (v + 0) > 0) exit 0
        exit 1
    }'
}

is_nonneg_float() {
    awk -v v="${1:-}" 'BEGIN {
        if (v ~ /^[0-9]+(\.[0-9]+)?$/ && (v + 0) >= 0) exit 0
        exit 1
    }'
}

is_valid_port() {
    is_uint "${1:-}" || return 1
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

is_valid_date() {
    # YYYY-MM-DD strict check
    local d="${1:-}"
    case "$d" in
        [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]) ;;
        *) return 1 ;;
    esac
    local y m day
    y="$(printf '%s' "$d" | cut -d- -f1)"
    m="$(printf '%s' "$d" | cut -d- -f2)"
    day="$(printf '%s' "$d" | cut -d- -f3)"
    awk -v y="$y" -v m="$m" -v d="$day" 'BEGIN {
        y += 0; m += 0; d += 0
        if (y < 2020 || y > 2099 || m < 1 || m > 12 || d < 1) exit 1
        md[1]=31; md[2]=28; md[3]=31; md[4]=30; md[5]=31; md[6]=30
        md[7]=31; md[8]=31; md[9]=30; md[10]=31; md[11]=30; md[12]=31
        if ((y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)) md[2]=29
        if (d > md[m]) exit 1
        exit 0
    }'
}

# Portable date +N days -> YYYY-MM-DD (works on BusyBox ash AND GNU coreutils)
date_add_days() {
    local days="${1:-30}"
    local now_ts target_ts
    now_ts="$(date +%s)"
    target_ts=$((now_ts + days * 86400))
    # GNU date -d @ts vs BusyBox date -D %s -d ts
    date -u -d "@${target_ts}" '+%Y-%m-%d' 2>/dev/null \
        || date -u -D '%s' -d "$target_ts" '+%Y-%m-%d' 2>/dev/null \
        || awk -v t="$target_ts" 'BEGIN {
            # Pure POSIX fallback: civil date from unix epoch (Howard Hinnant algorithm)
            z = int(t / 86400) + 719468
            era = int((z >= 0 ? z : z - 146096) / 146097)
            doe = z - era * 146097
            yoe = int((doe - int(doe/1460) + int(doe/36524) - int(doe/146096)) / 365)
            y = yoe + era * 400
            doy = doe - (365*yoe + int(yoe/4) - int(yoe/100))
            mp = int((5*doy + 2) / 153)
            d = doy - int((153*mp + 2) / 5) + 1
            m = mp + (mp < 10 ? 3 : -9)
            y = y + (m <= 2 ? 1 : 0)
            printf "%04d-%02d-%02d\n", y, m, d
        }'
}

today_ymd() {
    date '+%Y-%m-%d'
}

today_ym() {
    date '+%Y-%m'
}

today_dom() {
    date '+%d' | sed 's/^0//'
}

# Compare YYYY-MM-DD: returns 0 if $1 < $2 (expired when expire_date < today)
date_is_expired() {
    local exp="${1:-}"
    local now
    [ -z "$exp" ] && return 1
    now="$(today_ymd)"
    # Lexicographical comparison works for ISO YYYY-MM-DD
    awk -v e="$exp" -v n="$now" 'BEGIN { exit (e < n ? 0 : 1) }'
}

# Portable random integer in [min, max] using /dev/urandom (avoids $RANDOM 32767 cap)
rand_int() {
    local min="$1"
    local max="$2"
    local span=$((max - min + 1))
    local raw
    raw="$(od -An -N4 -tu4 /dev/urandom 2>/dev/null | tr -d ' \n')"
    if [ -z "$raw" ]; then
        raw="$(date +%s)$$"
    fi
    echo $(( (raw % span) + min ))
}

# Portable random hex string of N bytes (2*N hex chars)
rand_hex() {
    local bytes="${1:-8}"
    od -An -tx1 -N "$bytes" /dev/urandom 2>/dev/null | tr -d ' \n'
}

# Portable random alphanumeric password of length N
rand_alnum() {
    local len="${1:-20}"
    LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$len"
}

# Portable UUID v4 generator (uses sing-box if installed, else /proc/sys/kernel/random/uuid, else /dev/urandom)
gen_uuid() {
    if [ -x "$LSB_SINGBOX_BIN" ]; then
        "$LSB_SINGBOX_BIN" generate uuid 2>/dev/null && return 0
    fi
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
        return 0
    fi
    local h
    h="$(rand_hex 16)"
    printf '%s-%s-4%s-a%s-%s\n' \
        "$(printf '%s' "$h" | cut -c1-8)" \
        "$(printf '%s' "$h" | cut -c9-12)" \
        "$(printf '%s' "$h" | cut -c14-16)" \
        "$(printf '%s' "$h" | cut -c18-20)" \
        "$(printf '%s' "$h" | cut -c21-32)"
}

# Check if IP is valid IPv4 or IPv4 CIDR
is_valid_ipv4_or_cidr() {
    awk -v s="${1:-}" 'BEGIN {
        n = split(s, p, "/")
        if (n > 2) exit 1
        if (n == 2 && (p[2] !~ /^[0-9]+$/ || p[2]+0 < 0 || p[2]+0 > 32)) exit 1
        m = split(p[1], o, ".")
        if (m != 4) exit 1
        for (i = 1; i <= 4; i++) {
            if (o[i] !~ /^[0-9]+$/ || o[i]+0 < 0 || o[i]+0 > 255) exit 1
        }
        exit 0
    }'
}

is_valid_ipv6_or_cidr() {
    case "${1:-}" in
        *:*)
            awk -v s="$1" 'BEGIN {
                n = split(s, p, "/")
                if (n > 2) exit 1
                if (n == 2 && (p[2] !~ /^[0-9]+$/ || p[2]+0 < 0 || p[2]+0 > 128)) exit 1
                if (p[1] !~ /^[0-9A-Fa-f:]+$/) exit 1
                exit 0
            }'
            ;;
        *) return 1 ;;
    esac
}

is_valid_ip_or_cidr() {
    is_valid_ipv4_or_cidr "${1:-}" || is_valid_ipv6_or_cidr "${1:-}"
}
