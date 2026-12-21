#!/bin/sh
# lxc-singbox - core.sh
# Global constants, UI formatting, safe UTF-8 alignment, strict validators, and re-entrant locking.
# Strictly POSIX sh compatible (Debian dash+mawk & Alpine BusyBox ash+awk).

LSB_VERSION="1.7.0"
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
# In a checkout lib/ sits one level below the project root. Installed scripts live
# directly in the project directory. Cron must never depend on the caller's cwd.
LSB_PROJECT_DIR="${LSB_LIB_DIR}"
if [ "${LSB_LIB_DIR##*/}" = lib ] && [ -f "${LSB_LIB_DIR%/lib}/bin/lsb" ]; then
    LSB_PROJECT_DIR="${LSB_LIB_DIR%/lib}"
fi
LSB_ACCESS_LOG_DIR="${LSB_ACCESS_LOG_DIR:-${LSB_PROJECT_DIR}/logs}"
LSB_ACCESS_CURSOR="${LSB_ETC_DIR}/.access-cursor"
LSB_LOCK_DIR="${LSB_RUN_DIR}/lock"
LSB_SVC_NAME="lxc-singbox"
LSB_SVC_USER="lsb"
LSB_NFT_TABLE="lsb"

# Colors (high-contrast on both dark and light terminals; never uses dark/black ANSI codes)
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
        C_GRAY="$(printf '\033[36m')"
        C_BOLD="$(printf '\033[1m')"
    fi
}
lsb_init_colors

log_info()  { printf '%s[信息]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
log_ok()    { printf '%s[成功]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
log_warn()  { printf '%s[警告]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
log_err()   { printf '%s[错误]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }

require_root() {
    if [ "${LSB_SKIP_ROOT:-0}" = "1" ]; then
        return 0
    fi
    if [ "$(id -u)" -ne 0 ]; then
        log_err "请使用 root 权限运行本脚本。"
        exit 1
    fi
}

# Re-entrant mkdir-based atomic lock (never uses world-writable /tmp, recovers stale dead/orphaned locks)
LSB_LOCK_DEPTH=0

lsb_lock_acquire() {
    local waited=0
    local max_wait="${1:-15}"
    local holder_pid="" lock_dir

    if [ "${LSB_LOCK_DEPTH:-0}" -gt 0 ]; then
        LSB_LOCK_DEPTH=$((LSB_LOCK_DEPTH + 1))
        return 0
    fi

    if mkdir -p "$LSB_RUN_DIR" 2>/dev/null; then
        lock_dir="$LSB_LOCK_DIR"
    else
        mkdir -p "$LSB_ETC_DIR" 2>/dev/null || return 1
        lock_dir="${LSB_ETC_DIR}/.lock"
        LSB_LOCK_DIR="$lock_dir"
    fi

    while ! mkdir "$lock_dir" 2>/dev/null; do
        if [ -f "${lock_dir}/pid" ]; then
            holder_pid="$(cat "${lock_dir}/pid" 2>/dev/null || true)"
            if is_uint "$holder_pid" && [ "$holder_pid" -gt 1 ]; then
                if ! kill -0 "$holder_pid" 2>/dev/null; then
                    # Only remove if PID matches what we just checked
                    if [ "$(cat "${lock_dir}/pid" 2>/dev/null || true)" = "$holder_pid" ]; then
                        rm -rf "$lock_dir" 2>/dev/null || true
                        continue
                    fi
                fi
            else
                rm -rf "$lock_dir" 2>/dev/null || true
                continue
            fi
        elif [ "$waited" -ge 3 ]; then
            # Lock dir without pid file after 3s indicates crash mid-acquire
            rm -rf "$lock_dir" 2>/dev/null || true
            continue
        fi
        waited=$((waited + 1))
        if [ "$waited" -ge "$max_wait" ]; then
            log_err "获取操作锁超时 (PID: ${holder_pid:-未知})，请稍后重试。"
            return 1
        fi
        sleep 1
    done

    printf '%s\n' "$$" > "${lock_dir}/pid" 2>/dev/null || true
    LSB_LOCK_DEPTH=1
    return 0
}

lsb_lock_release() {
    if [ "${LSB_LOCK_DEPTH:-0}" -gt 1 ]; then
        LSB_LOCK_DEPTH=$((LSB_LOCK_DEPTH - 1))
        return 0
    fi
    if [ "${LSB_LOCK_DEPTH:-0}" -eq 1 ]; then
        if [ "$(cat "${LSB_LOCK_DIR}/pid" 2>/dev/null || true)" = "$$" ]; then
            rm -rf "$LSB_LOCK_DIR" 2>/dev/null || true
        fi
        LSB_LOCK_DEPTH=0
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

hr() {
    printf '%s────────────────────────────────────────────────────────────────────%s\n' "$C_CYAN" "$C_RESET"
}

press_any_key() {
    printf '\n%s按回车键继续...%s' "$C_CYAN" "$C_RESET"
    IFS= read -r _dummy || true
}

# Safe interactive prompt with default value: prompt_input VAR "提示" "默认值"
# Uses unique __pi_* locals to prevent POSIX dynamic-scoping collisions with caller locals.
# Returns 1 on EOF (Ctrl+D) so callers can abort cleanly instead of accepting defaults blindly.
prompt_input() {
    local __pi_var="$1"
    local __pi_msg="$2"
    local __pi_def="${3:-}"
    local __pi_val=""

    case "$__pi_var" in
        ''|[0-9]*|*[!A-Za-z0-9_]*)
            log_err "内部错误：非法变量名 $__pi_var"
            return 1
            ;;
    esac

    if [ -n "$__pi_def" ]; then
        printf '%s [默认: %s]: ' "$__pi_msg" "$__pi_def"
    else
        printf '%s: ' "$__pi_msg"
    fi
    if ! IFS= read -r __pi_val; then
        printf '\n'
        return 1
    fi
    if [ -z "$__pi_val" ]; then
        __pi_val="$__pi_def"
    fi
    eval "${__pi_var}=\"\$__pi_val\""
    return 0
}

# Yes/No prompt: confirm_yn "提示" "n" -> returns 0 for yes, 1 for no (EOF defaults to no)
confirm_yn() {
    local __cy_msg="$1"
    local __cy_def="${2:-n}"
    local __cy_ans=""
    if [ "$__cy_def" = "y" ] || [ "$__cy_def" = "Y" ]; then
        printf '%s [Y/n]: ' "$__cy_msg"
    else
        printf '%s [y/N]: ' "$__cy_msg"
    fi
    if ! IFS= read -r __cy_ans; then
        printf '\n'
        return 1
    fi
    [ -z "$__cy_ans" ] && __cy_ans="$__cy_def"
    case "$__cy_ans" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

# UTF-8 display-width-aware padding (passes input via ENVIRON to prevent awk -v backslash/ANSI unescaping;
# decodes 1/2/3/4-byte UTF-8 sequences properly without splitting multi-byte chars; no %*s for mawk/BusyBox 1.37).
pad_right() {
    local text="$1"
    local width="$2"
    LSB_PAD_STR="$text" LC_ALL=C awk -v w="$width" 'BEGIN {
        for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i
        s = ENVIRON["LSB_PAD_STR"]
        # Strip ANSI CSI escape sequences and control bytes (no \000 in regex: BusyBox awk C-string terminates on \000)
        gsub(/\033\[[0-9;?]*[A-Za-z]/, "", s)
        gsub(/[\001-\037\177]/, " ", s)
        n = length(s)
        disp = 0
        i = 1
        out = ""
        while (i <= n) {
            b = ord[substr(s, i, 1)]
            if (b < 128) {
                step = 1; cw = 1
            } else if (b >= 240 && i + 3 <= n) {
                step = 4; cw = 2
            } else if (b >= 224 && i + 2 <= n) {
                step = 3; cw = 2
            } else if (b >= 192 && i + 1 <= n) {
                step = 2; cw = 1
            } else {
                step = 1; cw = 1
            }
            if (disp + cw > w) break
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
    LC_ALL=C awk -v b="$bytes" 'BEGIN {
        if (b < 0 || b == "") b = 0
        if (b >= 1099511627776)      printf "%.2f TB", b / 1099511627776
        else if (b >= 1073741824)    printf "%.2f GB", b / 1073741824
        else if (b >= 1048576)       printf "%.2f MB", b / 1048576
        else if (b >= 1024)          printf "%.1f KB", b / 1024
        else                         printf "%.0f B", b
    }'
}

# Parse GB string (e.g. "100", "0.5", "0") to integer bytes (64-bit float safe via awk)
gb_to_bytes() {
    local gb="${1:-0}"
    LC_ALL=C awk -v g="$gb" 'BEGIN {
        if (g <= 0 || g == "") { print 0; exit }
        printf "%.0f\n", g * 1073741824
    }'
}

# Safe large-number comparison for 32-bit shells & multi-TB byte values: num_gt A B
num_gt() { LC_ALL=C awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { exit ((a + 0) > (b + 0) ? 0 : 1) }'; }
num_le() { LC_ALL=C awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { exit ((a + 0) <= (b + 0) ? 0 : 1) }'; }
num_sub() { LC_ALL=C awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { v = (a + 0) - (b + 0); if (v < 0) v = 0; printf "%.0f\n", v }'; }

progress_bar() {
    local used="${1:-0}"
    local total="${2:-0}"
    local width="${3:-14}"
    LC_ALL=C awk -v u="$used" -v t="$total" -v w="$width" 'BEGIN {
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

version_ge() {
    local v1="${1#v}"
    local v2="${2#v}"
    LC_ALL=C awk -v a="$v1" -v b="$v2" 'BEGIN {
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

# RFC 3986 URL-encode (uses ENVIRON + LC_ALL=C so backslashes, spaces, and UTF-8 work identically on mawk/gawk/BusyBox)
url_encode() {
    LSB_URL_STR="$1" LC_ALL=C awk 'BEGIN {
        for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i
        str = ENVIRON["LSB_URL_STR"]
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

b64_encode() {
    printf '%s' "$1" | base64 | tr -d '\r\n'
}

# Normalize unsigned integer (strips leading zeros to prevent octal parsing in printf / arithmetic / JSON)
norm_uint() {
    local s="${1:-}"
    case "$s" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$s" | sed 's/^0*\([0-9]\)/\1/'
}

# Normalize non-negative float for valid JSON (e.g. "01.5" -> "1.5", "00" -> "0")
norm_float() {
    local s="${1:-}"
    LC_ALL=C awk -v v="$s" 'BEGIN {
        if (v !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
        while (length(v) > 1 && substr(v, 1, 1) == "0" && substr(v, 2, 1) != ".") {
            v = substr(v, 2)
        }
        print v
        exit 0
    }'
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

is_positive_float() {
    LC_ALL=C awk -v v="${1:-}" 'BEGIN {
        if (v ~ /^[0-9]+(\.[0-9]+)?$/ && (v + 0) > 0) exit 0
        exit 1
    }'
}

is_nonneg_float() {
    LC_ALL=C awk -v v="${1:-}" 'BEGIN {
        if (v ~ /^[0-9]+(\.[0-9]+)?$/ && (v + 0) >= 0) exit 0
        exit 1
    }'
}

is_valid_port() {
    local p
    p="$(norm_uint "${1:-}")" || return 1
    [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

is_valid_hostname() {
    local h="${1:-}"
    [ -n "$h" ] || return 1
    [ "${#h}" -le 253 ] || return 1
    LC_ALL=C awk -v s="$h" 'BEGIN {
        if (s ~ /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$/) exit 0
        exit 1
    }'
}

is_valid_date() {
    local d="${1:-}"
    case "$d" in
        [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]) ;;
        *) return 1 ;;
    esac
    local y m day
    y="$(printf '%s' "$d" | cut -d- -f1)"
    m="$(printf '%s' "$d" | cut -d- -f2)"
    day="$(printf '%s' "$d" | cut -d- -f3)"
    LC_ALL=C awk -v y="$y" -v m="$m" -v d="$day" 'BEGIN {
        y += 0; m += 0; d += 0
        if (y < 2020 || y > 2099 || m < 1 || m > 12 || d < 1) exit 1
        md[1]=31; md[2]=28; md[3]=31; md[4]=30; md[5]=31; md[6]=30
        md[7]=31; md[8]=31; md[9]=30; md[10]=31; md[11]=30; md[12]=31
        if ((y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)) md[2]=29
        if (d > md[m]) exit 1
        exit 0
    }'
}

# Portable date +N days -> YYYY-MM-DD in LOCAL time (consistent with today_ymd!)
date_add_days() {
    local days
    days="$(norm_uint "${1:-30}")" || return 1
    local now_ts target_ts
    now_ts="$(date +%s)"
    target_ts=$((now_ts + days * 86400))
    date -d "@${target_ts}" '+%Y-%m-%d' 2>/dev/null \
        || date -D '%s' -d "$target_ts" '+%Y-%m-%d' 2>/dev/null \
        || LC_ALL=C awk -v t="$target_ts" 'BEGIN {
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

today_ymd() { date '+%Y-%m-%d'; }
today_ym()  { date '+%Y-%m'; }
today_dom() { date '+%d' | sed 's/^0*//'; }

date_is_expired() {
    local exp="${1:-}"
    local now
    [ -z "$exp" ] && return 1
    now="$(today_ymd)"
    LC_ALL=C awk -v e="$exp" -v n="$now" 'BEGIN { exit (e < n ? 0 : 1) }'
}

rand_int() {
    local min="$1"
    local max="$2"
    local span=$((max - min + 1))
    local raw
    raw="$(od -An -N4 -tu4 /dev/urandom 2>/dev/null | tr -d ' \n')"
    if [ -z "$raw" ]; then
        raw="$(date +%s)$$"
    fi
    LC_ALL=C awk -v r="$raw" -v s="$span" -v m="$min" 'BEGIN { printf "%.0f\n", (r % s) + m }'
}

rand_hex() {
    local bytes="${1:-8}"
    od -An -tx1 -N "$bytes" /dev/urandom 2>/dev/null | tr -d ' \n'
}

rand_alnum() {
    local len="${1:-20}"
    LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$len"
}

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

# Strict IPv4 / IPv4 CIDR validation
is_valid_ipv4_or_cidr() {
    LC_ALL=C awk -v s="${1:-}" 'BEGIN {
        n = split(s, p, "/")
        if (n > 2) exit 1
        if (n == 2 && (p[2] !~ /^[0-9]+$/ || p[2]+0 < 0 || p[2]+0 > 32)) exit 1
        m = split(p[1], o, ".")
        if (m != 4) exit 1
        for (i = 1; i <= 4; i++) {
            if (o[i] !~ /^[0-9]+$/ || length(o[i]) > 3 || o[i]+0 < 0 || o[i]+0 > 255) exit 1
        }
        exit 0
    }'
}

# Strict IPv6 / IPv6 CIDR validation (checks 1-4 hex digits per group, <=8 groups, <=1 "::", prefix 0..128)
is_valid_ipv6_or_cidr() {
    LC_ALL=C awk -v s="${1:-}" 'BEGIN {
        n = split(s, p, "/")
        if (n > 2) exit 1
        if (n == 2 && (p[2] !~ /^[0-9]+$/ || p[2]+0 < 0 || p[2]+0 > 128)) exit 1
        addr = p[1]
        if (addr == "" || index(addr, ":") == 0) exit 1
        if (addr ~ /:::/ || addr ~ /^:[^:]/ || addr ~ /[^:]:$/) exit 1
        # At most one "::"
        tmp = addr
        cc = gsub(/::/, "::", tmp)
        if (cc > 1) exit 1
        # Split groups around "::"
        if (cc == 1) {
            split(addr, halves, "::")
            left = halves[1]; right = halves[2]
            nl = (left == "" ? 0 : split(left, lg, ":"))
            nr = (right == "" ? 0 : split(right, rg, ":"))
            if (nl + nr > 7) exit 1
            for (i = 1; i <= nl; i++) if (length(lg[i]) < 1 || length(lg[i]) > 4 || lg[i] !~ /^[0-9A-Fa-f]+$/) exit 1
            for (i = 1; i <= nr; i++) if (length(rg[i]) < 1 || length(rg[i]) > 4 || rg[i] !~ /^[0-9A-Fa-f]+$/) exit 1
            exit 0
        } else {
            ng = split(addr, g, ":")
            if (ng != 8) exit 1
            for (i = 1; i <= ng; i++) if (length(g[i]) < 1 || length(g[i]) > 4 || g[i] !~ /^[0-9A-Fa-f]+$/) exit 1
            exit 0
        }
    }'
}

is_valid_ip_or_cidr() {
    is_valid_ipv4_or_cidr "${1:-}" || is_valid_ipv6_or_cidr "${1:-}"
}
