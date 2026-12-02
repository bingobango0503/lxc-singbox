#!/bin/sh
# lxc-singbox - os.sh
# Debian (systemd/apt) + Alpine (OpenRC/apk/BusyBox/musl) abstraction,
# LXC cgroup RAM/PID probing, safe dependency tracking, symlink-safe tar extraction, and sysctl tuning.

LSB_OS="unknown"
LSB_PKG_MGR=""
LSB_INIT="none"
LSB_ARCH=""
LSB_IS_MUSL=0
LSB_IS_LXC=0
LSB_APT_UPDATED=0

os_detect() {
    if [ -f /etc/alpine-release ]; then
        LSB_OS="alpine"
    elif [ -f /etc/os-release ]; then
        LSB_OS="$(awk -F= '/^ID=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)"
    fi

    if command -v apk >/dev/null 2>&1; then
        LSB_PKG_MGR="apk"
    elif command -v apt-get >/dev/null 2>&1; then
        LSB_PKG_MGR="apt"
    else
        LSB_PKG_MGR=""
    fi

    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        LSB_INIT="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
        LSB_INIT="openrc"
    else
        LSB_INIT="none"
    fi

    case "$(uname -m)" in
        x86_64|amd64)   LSB_ARCH="amd64" ;;
        aarch64|arm64)  LSB_ARCH="arm64" ;;
        armv7l|armv7)   LSB_ARCH="armv7" ;;
        i386|i686)      LSB_ARCH="386" ;;
        *)              LSB_ARCH="$(uname -m)" ;;
    esac

    LSB_IS_MUSL=0
    for _m in /lib/ld-musl-*.so.1; do
        if [ -e "$_m" ]; then
            LSB_IS_MUSL=1
            break
        fi
    done

    LSB_IS_LXC=0
    if [ -f /.dockerenv ] || [ -f /proc/user_beancounters ]; then
        LSB_IS_LXC=1
    elif [ -r /proc/1/environ ] && tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -qiE '^container=(lxc|lxc-libvirt|docker|podman|openvz)'; then
        LSB_IS_LXC=1
    elif command -v systemd-detect-virt >/dev/null 2>&1; then
        if systemd-detect-virt -c >/dev/null 2>&1; then
            LSB_IS_LXC=1
        fi
    fi
}

# Read real container RAM in MiB (cgroup v2 -> cgroup v1 -> /proc/meminfo; 32-bit shell safe via awk)
os_detect_ram_mb() {
    local mem_total_kb cg_bytes cg_mb host_mb
    mem_total_kb="$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 131072)"
    host_mb="$(LC_ALL=C awk -v k="$mem_total_kb" 'BEGIN { m = int(k / 1024); if (m < 32) m = 64; print m }')"

    cg_bytes=""
    if [ -r /sys/fs/cgroup/memory.max ]; then
        cg_bytes="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)"
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        cg_bytes="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)"
    fi

    if is_uint "$cg_bytes"; then
        cg_mb="$(LC_ALL=C awk -v b="$cg_bytes" -v hm="$host_mb" 'BEGIN {
            if (b > 0 && b < 1099511627776) {
                m = int(b / 1048576)
                if (m >= 32 && m < hm) { print m; exit 0 }
            }
            print hm
        }')"
        echo "$cg_mb"
        return 0
    fi
    echo "$host_mb"
}

os_current_ram_used_mb() {
    local cur=""
    if [ -r /sys/fs/cgroup/memory.current ]; then
        cur="$(cat /sys/fs/cgroup/memory.current 2>/dev/null || true)"
    elif [ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]; then
        cur="$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null || true)"
    fi
    if is_uint "$cur" && num_gt "$cur" 0; then
        LC_ALL=C awk -v b="$cur" 'BEGIN { printf "%.1f\n", b / 1048576 }'
        return 0
    fi
    LC_ALL=C awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END {
        if (t > 0) printf "%.1f\n", (t - a) / 1024
        else print "0.0"
    }' /proc/meminfo 2>/dev/null
}

os_pid_rss_mb() {
    local pid="${1:-}"
    [ -z "$pid" ] && echo "0.0" && return 0
    if [ -r "/proc/${pid}/status" ]; then
        LC_ALL=C awk '/^VmRSS:/{printf "%.1f\n", $2 / 1024; found=1; exit} END{if(!found) print "0.0"}' "/proc/${pid}/status" 2>/dev/null
    else
        echo "0.0"
    fi
}

os_ram_profile_params() {
    local ram_mb="${1:-128}"
    local limit_mb gogc procs tier
    if [ "$ram_mb" -le 96 ]; then
        tier="ultra"
        limit_mb=$((ram_mb * 55 / 100))
        [ "$limit_mb" -lt 32 ] && limit_mb=32
        [ "$limit_mb" -gt 48 ] && limit_mb=48
        gogc=20
        procs=1
    elif [ "$ram_mb" -le 256 ]; then
        tier="standard"
        limit_mb=$((ram_mb * 58 / 100))
        gogc=30
        procs=2
    else
        tier="comfort"
        limit_mb=$((ram_mb * 65 / 100))
        [ "$limit_mb" -gt 384 ] && limit_mb=384
        gogc=50
        procs=0
    fi
    printf '%s %sMiB %s %s\n' "$tier" "$limit_mb" "$gogc" "$procs"
}

# Safe file-descriptor limit capped by container hard limit (prevents unprivileged LXC ulimit failure)
os_safe_nofile_limit() {
    local hard
    hard="$(ulimit -Hn 2>/dev/null || echo 65535)"
    if is_uint "$hard" && [ "$hard" -gt 0 ] && [ "$hard" -lt 65535 ]; then
        echo "$hard"
    else
        echo "65535"
    fi
}

pkg_is_installed() {
    local pkg="$1"
    if [ "$LSB_PKG_MGR" = "apk" ]; then
        apk info -e "$pkg" >/dev/null 2>&1
    elif [ "$LSB_PKG_MGR" = "apt" ]; then
        dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -q "install ok installed"
    else
        return 1
    fi
}

pkg_map_name() {
    local logical="$1"
    if [ "$LSB_PKG_MGR" = "apk" ]; then
        case "$logical" in
            jq)           echo "jq" ;;
            curl)         echo "curl" ;;
            ca-certs)     echo "ca-certificates" ;;
            nftables)     echo "nftables" ;;
            iptables)     echo "iptables" ;;
            ipset)        echo "ipset" ;;
            conntrack)    echo "conntrack-tools" ;;
            qrencode)     echo "libqrencode-tools" ;;
            tar)          echo "tar" ;;
            cron)         echo "dcron" ;;
            iproute2)     echo "iproute2-ss" ;;
            *)            echo "$logical" ;;
        esac
    else
        case "$logical" in
            jq)           echo "jq" ;;
            curl)         echo "curl" ;;
            ca-certs)     echo "ca-certificates" ;;
            nftables)     echo "nftables" ;;
            iptables)     echo "iptables" ;;
            ipset)        echo "ipset" ;;
            conntrack)    echo "conntrack" ;;
            qrencode)     echo "qrencode" ;;
            tar)          echo "tar" ;;
            cron)         echo "cron" ;;
            iproute2)     echo "iproute2" ;;
            *)            echo "$logical" ;;
        esac
    fi
}

# Record auto-installed package (excludes core system TLS root package ca-certificates to never break host HTTPS)
pkg_record_installed() {
    local pkg="$1"
    case "$pkg" in
        ca-certificates) return 0 ;;
    esac
    mkdir -p "$LSB_ETC_DIR"
    touch "$LSB_PKG_LOG"
    chmod 600 "$LSB_PKG_LOG" 2>/dev/null || true
    if ! grep -Fxq "$pkg" "$LSB_PKG_LOG" 2>/dev/null; then
        printf '%s\n' "$pkg" >> "$LSB_PKG_LOG"
    fi
}

pkg_install_tracked() {
    local missing="" logical real_pkg

    [ -z "$LSB_PKG_MGR" ] && os_detect
    if [ -z "$LSB_PKG_MGR" ]; then
        log_err "不支持的包管理器（仅支持 Debian apt 与 Alpine apk）。"
        return 1
    fi

    for logical in "$@"; do
        real_pkg="$(pkg_map_name "$logical")"
        if ! pkg_is_installed "$real_pkg"; then
            missing="${missing} ${real_pkg}"
        fi
    done

    missing="$(printf '%s' "$missing" | sed 's/^ *//')"
    [ -z "$missing" ] && return 0

    log_info "正在安装缺失依赖: ${missing}"
    if [ "$LSB_PKG_MGR" = "apk" ]; then
        # shellcheck disable=SC2086
        if ! apk add --no-cache $missing >/dev/null 2>&1; then
            # shellcheck disable=SC2086
            apk add --no-cache $missing || return 1
        fi
    elif [ "$LSB_PKG_MGR" = "apt" ]; then
        if [ "$LSB_APT_UPDATED" -eq 0 ]; then
            DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
            LSB_APT_UPDATED=1
        fi
        # shellcheck disable=SC2086
        if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y -qq --no-install-recommends $missing >/dev/null 2>&1; then
            # shellcheck disable=SC2086
            DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y --no-install-recommends $missing || return 1
        fi
    fi

    for real_pkg in $missing; do
        if pkg_is_installed "$real_pkg"; then
            pkg_record_installed "$real_pkg"
        fi
    done
    return 0
}

pkg_list_tracked_present() {
    [ ! -f "$LSB_PKG_LOG" ] && return 0
    local p
    while IFS= read -r p || [ -n "$p" ]; do
        [ -z "$p" ] && continue
        case "$p" in ca-certificates) continue ;; esac
        if pkg_is_installed "$p"; then
            printf '%s\n' "$p"
        fi
    done < "$LSB_PKG_LOG"
}

# Safe removal: checks reverse dependencies so unrelated host packages are NEVER cascade-deleted
pkg_remove_tracked() {
    local safe_pkgs="" skipped="" p rdeps
    [ -z "$LSB_PKG_MGR" ] && os_detect
    for p in $(pkg_list_tracked_present); do
        if [ "$LSB_PKG_MGR" = "apt" ] && command -v apt-cache >/dev/null 2>&1; then
            rdeps="$(apt-cache rdepends --installed --no-recommends --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances "$p" 2>/dev/null | awk 'NR>2 && $1 !~ /^\|?'"$p"'$/ {print $1}' | head -n 1)"
            if [ -n "$rdeps" ]; then
                skipped="${skipped} ${p}(被${rdeps}依赖)"
                continue
            fi
        elif [ "$LSB_PKG_MGR" = "apk" ]; then
            rdeps="$(apk info -r "$p" 2>/dev/null | awk 'NR>1 && NF>0 {print $1}' | head -n 1)"
            if [ -n "$rdeps" ]; then
                skipped="${skipped} ${p}(被${rdeps}依赖)"
                continue
            fi
        fi
        safe_pkgs="${safe_pkgs} ${p}"
    done

    skipped="$(printf '%s' "$skipped" | sed 's/^ *//')"
    [ -n "$skipped" ] && log_warn "以下依赖包已被系统其他软件依赖，为避免误删已保留: ${skipped}"

    safe_pkgs="$(printf '%s' "$safe_pkgs" | sed 's/^ *//')"
    [ -z "$safe_pkgs" ] && return 0

    log_info "正在安全卸载脚本自动安装的依赖包: ${safe_pkgs}"
    if [ "$LSB_PKG_MGR" = "apk" ]; then
        # shellcheck disable=SC2086
        apk del $safe_pkgs || log_warn "部分依赖包卸载时出现警告，请按需手动检查。"
    elif [ "$LSB_PKG_MGR" = "apt" ]; then
        # Never pass --auto-remove to avoid cascade removal of unrelated host packages
        # shellcheck disable=SC2086
        DEBIAN_FRONTEND=noninteractive apt-get remove -y $safe_pkgs || log_warn "部分依赖包卸载时出现警告，请按需手动检查。"
    fi
}

# Verified HTTPS GET to stdout (curl preferred; GNU wget fallback; warns/avoids unverified BusyBox wget)
http_get() {
    local url="$1"
    local timeout="${2:-15}"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout "$timeout" --max-time "$((timeout * 2))" "$url"
    elif command -v wget >/dev/null 2>&1 && wget --help 2>&1 | grep -q -- '--tries'; then
        wget -qO- --timeout="$timeout" --tries=2 "$url"
    elif command -v wget >/dev/null 2>&1; then
        log_warn "未检测到 curl，当前 BusyBox wget 不校验 TLS 证书，建议安装 curl。"
        wget -qO- -T "$timeout" "$url"
    else
        log_err "未找到 curl 或 wget，无法下载资源。"
        return 1
    fi
}

http_download() {
    local url="$1"
    local dest="$2"
    local timeout="${3:-20}"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout "$timeout" --max-time "$((timeout * 6))" -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1 && wget --help 2>&1 | grep -q -- '--tries'; then
        wget -qO "$dest" --timeout="$timeout" --tries=2 "$url"
    elif command -v wget >/dev/null 2>&1; then
        log_warn "未检测到 curl，当前 BusyBox wget 不校验 TLS 证书，建议安装 curl。"
        wget -qO "$dest" -T "$timeout" "$url"
    else
        log_err "未找到 curl 或 wget，无法下载文件。"
        return 1
    fi
}

# Hardened tar.gz extraction: rejects path traversal, symlinks, hardlinks, device nodes, FIFOs; uses -o (no chown)
safe_tar_extract() {
    local archive="$1"
    local dest="$2"
    local list_tmp verb_tmp entry line mode

    mkdir -p "$dest"
    list_tmp="$(mktemp)" || return 1
    verb_tmp="$(mktemp)" || { rm -f "$list_tmp"; return 1; }

    if ! tar -tzf "$archive" > "$list_tmp" 2>/dev/null || ! tar -tvzf "$archive" > "$verb_tmp" 2>/dev/null; then
        rm -f "$list_tmp" "$verb_tmp"
        log_err "无法读取压缩包内容，文件可能已损坏。"
        return 1
    fi

    # 1. Verify no path traversal or absolute paths
    while IFS= read -r entry; do
        case "$entry" in
            /*|../*|*/../*|*/..|..)
                rm -f "$list_tmp" "$verb_tmp"
                log_err "压缩包包含不安全路径，已拒绝解压: $entry"
                return 1
                ;;
        esac
    done < "$list_tmp"

    # 2. Verify only regular files (-) and directories (d): reject symlinks (l), hardlinks (h), devices (b/c), FIFOs (p)
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        mode="$(printf '%s' "$line" | cut -c1)"
        case "$mode" in
            -|d) ;;
            *)
                rm -f "$list_tmp" "$verb_tmp"
                log_err "压缩包包含非普通文件/目录（疑似符号链接或设备文件），已拒绝解压。"
                return 1
                ;;
        esac
        case "$line" in
            *" -> "*|*" link to "*)
                rm -f "$list_tmp" "$verb_tmp"
                log_err "压缩包包含链接项，已拒绝解压。"
                return 1
                ;;
        esac
    done < "$verb_tmp"

    rm -f "$list_tmp" "$verb_tmp"
    tar -oxzf "$archive" -C "$dest" || return 1

    # 3. Post-extraction symlink assertion
    if [ -n "$(find "$dest" -type l 2>/dev/null | head -n 1)" ]; then
        rm -rf "$dest"
        log_err "解压后检测到非法符号链接，已清理并中止。"
        return 1
    fi
    return 0
}

# Reject RFC1918 / loopback / CGNAT / link-local IPv4
os_is_public_ipv4() {
    is_valid_ipv4_or_cidr "$1" || return 1
    case "$1" in */*) return 1 ;; esac
    LC_ALL=C awk -v ip="$1" 'BEGIN {
        split(ip, o, ".")
        a=o[1]+0; b=o[2]+0
        if (a==0 || a==10 || a==127 || a>=224) exit 1
        if (a==100 && b>=64 && b<=127) exit 1
        if (a==169 && b==254) exit 1
        if (a==172 && b>=16 && b<=31) exit 1
        if (a==192 && b==168) exit 1
        exit 0
    }'
}

# Reject loopback / link-local / ULA / NAT64 IPv6
os_is_public_ipv6() {
    is_valid_ipv6_or_cidr "$1" || return 1
    case "$1" in */*) return 1 ;; esac
    local lo
    lo="$(printf '%s' "$1" | tr 'A-F' 'a-f')"
    case "$lo" in
        ::|::1|fe80:*|fc*|fd*|64:ff9b:*|::ffff:*) return 1 ;;
    esac
    return 0
}

os_detect_ipv4() {
    local ip="" url
    for url in "https://api4.ipify.org" "https://ipv4.icanhazip.com" "https://v4.ident.me"; do
        if command -v curl >/dev/null 2>&1; then
            ip="$(curl -4 -fsSL --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d ' \r\n')"
        else
            ip="$(http_get "$url" 5 2>/dev/null | tr -d ' \r\n')"
        fi
        if os_is_public_ipv4 "$ip"; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    ip="$(http_get "https://1.1.1.1/cdn-cgi/trace" 5 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d ' \r\n')"
    if os_is_public_ipv4 "$ip"; then
        printf '%s\n' "$ip"
        return 0
    fi
    return 1
}

os_detect_ipv6() {
    local ip="" url
    for url in "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://v6.ident.me"; do
        if command -v curl >/dev/null 2>&1; then
            ip="$(curl -6 -fsSL --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d ' \r\n')"
        else
            ip="$(http_get "$url" 5 2>/dev/null | tr -d ' \r\n')"
        fi
        if os_is_public_ipv6 "$ip"; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    return 1
}

# Detect SSH listening ports (sshd_config, Port=NNNN, Dropbear /etc/conf.d/dropbear, and live $SSH_CONNECTION)
os_detect_ssh_ports() {
    local ports="" f p
    if [ -n "${SSH_CONNECTION:-}" ]; then
        p="$(printf '%s' "$SSH_CONNECTION" | awk '{print $4}')"
        is_valid_port "$p" && ports="${ports} $(norm_uint "$p")"
    fi
    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [ -r "$f" ] || continue
        for p in $(awk '/^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]=]+[0-9]+/{ sub(/^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]=]+/, ""); print $1 }' "$f" 2>/dev/null); do
            is_valid_port "$p" && ports="${ports} $(norm_uint "$p")"
        done
    done
    if [ -r /etc/conf.d/dropbear ]; then
        for p in $(grep -oE -- '-p[[:space:]]*[0-9]+' /etc/conf.d/dropbear 2>/dev/null | sed 's/[^0-9]//g'); do
            is_valid_port "$p" && ports="${ports} $(norm_uint "$p")"
        done
    fi
    if [ -z "$ports" ]; then
        ports="22"
    fi
    printf '%s\n' $ports | sort -un | tr '\n' ' ' | sed 's/ *$//'
}

os_port_in_use() {
    local port
    port="$(norm_uint "$1")" || return 1
    if command -v ss >/dev/null 2>&1; then
        ss -H -lntu 2>/dev/null | awk '{print $5}' | grep -qE "[:.]${port}$" && return 0
        return 1
    fi
    local hex_port _f
    hex_port="$(printf '%04X' "$port")"
    for _f in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
        [ -r "$_f" ] || continue
        if awk -v hp="$hex_port" 'NR>1 { split($2, a, ":"); if (toupper(a[2]) == hp) { found=1; exit } } END { exit !found }' "$_f" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

os_pick_high_port() {
    local attempt=0 p
    while [ "$attempt" -lt 80 ]; do
        p="$(rand_int 20000 59999)"
        attempt=$((attempt + 1))
        if [ -f "$LSB_DB_FILE" ] && command -v jq >/dev/null 2>&1; then
            if jq -e --argjson p "$p" '.nodes[]? | select(.listen_port == $p)' "$LSB_DB_FILE" >/dev/null 2>&1; then
                continue
            fi
            if jq -e --argjson p "$p" '.security.ssh_ports[]? | select(. == $p)' "$LSB_DB_FILE" >/dev/null 2>&1; then
                continue
            fi
        fi
        if ! os_port_in_use "$p"; then
            echo "$p"
            return 0
        fi
    done
    echo "34567"
}

os_listen_addr() {
    if [ -r /proc/sys/net/ipv6/bindv6only ]; then
        local b6
        b6="$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 1)"
        if [ "$b6" = "0" ]; then
            echo "::"
            return 0
        fi
    fi
    echo "0.0.0.0"
}

# Create dedicated unprivileged system user (explicit parentheses fix Alpine + shadow precedence bug)
os_ensure_service_user() {
    if id "$LSB_SVC_USER" >/dev/null 2>&1; then
        return 0
    fi
    local nologin="/sbin/nologin"
    [ -x /usr/sbin/nologin ] && nologin="/usr/sbin/nologin"
    if [ "$LSB_OS" = "alpine" ] || (command -v adduser >/dev/null 2>&1 && ! command -v useradd >/dev/null 2>&1); then
        addgroup -S "$LSB_SVC_USER" >/dev/null 2>&1 || true
        adduser -S -D -H -s "$nologin" -G "$LSB_SVC_USER" "$LSB_SVC_USER" >/dev/null 2>&1 || true
    elif command -v useradd >/dev/null 2>&1; then
        useradd -r -M -s "$nologin" "$LSB_SVC_USER" >/dev/null 2>&1 || true
    fi
    id "$LSB_SVC_USER" >/dev/null 2>&1
}

os_remove_service_user() {
    if ! id "$LSB_SVC_USER" >/dev/null 2>&1; then
        return 0
    fi
    if command -v userdel >/dev/null 2>&1; then
        userdel "$LSB_SVC_USER" >/dev/null 2>&1 || true
    elif command -v deluser >/dev/null 2>&1; then
        deluser "$LSB_SVC_USER" >/dev/null 2>&1 || true
        delgroup "$LSB_SVC_USER" >/dev/null 2>&1 || true
    fi
}

os_find_singbox_pid() {
    local d pid
    for d in /proc/[0-9]*; do
        [ -r "${d}/cmdline" ] || continue
        if tr '\0' ' ' < "${d}/cmdline" 2>/dev/null | grep -q "${LSB_SINGBOX_BIN}.*${LSB_CFG_FILE}"; then
            if [ -r "${d}/comm" ]; then
                case "$(cat "${d}/comm" 2>/dev/null || true)" in
                    *supervise*|sh|ash|dash|bash) continue ;;
                esac
            fi
            pid="${d#/proc/}"
            echo "$pid"
            return 0
        fi
    done

    if [ "$LSB_INIT" = "systemd" ]; then
        local p
        p="$(systemctl show -p MainPID --value "$LSB_SVC_NAME" 2>/dev/null || true)"
        if is_uint "$p" && [ "$p" -gt 0 ] && kill -0 "$p" 2>/dev/null; then
            echo "$p"
            return 0
        fi
    fi
    return 1
}

# LXC-safe mild TCP tuning: writes directly to /proc/sys/ (does not require procps/sysctl binary!)
os_apply_lxc_safe_tuning() {
    local quiet="${1:-0}"
    local ram_mb rmem_max
    ram_mb="$(os_detect_ram_mb)"
    if [ "$ram_mb" -le 96 ]; then
        rmem_max=524288
    elif [ "$ram_mb" -le 256 ]; then
        rmem_max=1048576
    else
        rmem_max=2097152
    fi

    if [ "$quiet" != "1" ]; then
        printf '\n%s=== LXC 温和网络参数优化 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '作用：针对 LXC 容器共享宿主机内核的特点，在不换内核、不爆内存的前提下，\n'
        printf '      温和优化跨境连接延迟与防空闲降速；宿主机锁定的只读参数会自动安全跳过。\n\n'
    fi

    local applied=0 skipped=0 kv key val desc path item
    for item in \
        "net.ipv4.tcp_slow_start_after_idle=0|空闲后不回落慢启动（恢复打开网页/代理更快）" \
        "net.ipv4.tcp_mtu_probing=1|开启路径 MTU 自动探测（减少跨境丢包/黑洞卡顿）" \
        "net.ipv4.tcp_fastopen=3|开启 TCP Fast Open（降低 TCP 握手延迟）" \
        "net.core.rmem_max=${rmem_max}|按容器内存(${ram_mb}MB)调优 TCP 接收缓冲上限" \
        "net.core.wmem_max=${rmem_max}|按容器内存(${ram_mb}MB)调优 TCP 发送缓冲上限"
    do
        kv="${item%%|*}"
        desc="${item#*|}"
        key="${kv%%=*}"
        val="${kv#*=}"
        path="/proc/sys/$(printf '%s' "$key" | tr '.' '/')"
        if [ -w "$path" ] && (printf '%s\n' "$val" > "$path") 2>/dev/null; then
            applied=$((applied + 1))
            [ "$quiet" != "1" ] && printf '  %s[已生效]%s   %s=%s  — %s\n' "$C_GREEN" "$C_RESET" "$key" "$val" "$desc"
        else
            skipped=$((skipped + 1))
            [ "$quiet" != "1" ] && printf '  %s[已跳过]%s   %s  — 宿主机只读锁定（属 LXC 正常现象）\n' "$C_YELLOW" "$C_RESET" "$key"
        fi
    done
    if [ "$quiet" != "1" ]; then
        printf '\n'
        log_ok "探测完成：已生效 ${applied} 项，宿主机只读跳过 ${skipped} 项（已记录，重启后自动生效）。"
        if [ -f "$LSB_DB_FILE" ] && command -v jq >/dev/null 2>&1; then
            db_mutate '.meta.lxc_tcp_tune = true' >/dev/null 2>&1 || true
        fi
    fi
}

os_install_cron_jobs() {
    local cron_line="*/5 * * * * ${LSB_BIN_PATH} __cron >/dev/null 2>&1"
    local marker="# lxc-singbox-cron"
    local tmp

    if [ "$LSB_INIT" = "systemd" ]; then
        cat > "/etc/systemd/system/${LSB_SVC_NAME}-quota.service" <<EOF
[Unit]
Description=lxc-singbox periodic traffic and expiry sync
After=network.target

[Service]
Type=oneshot
ExecStart=${LSB_BIN_PATH} __cron
EOF
        cat > "/etc/systemd/system/${LSB_SVC_NAME}-quota.timer" <<EOF
[Unit]
Description=Run lxc-singbox quota sync every 5 minutes

[Timer]
OnBootSec=45s
OnUnitActiveSec=5min
AccuracySec=15s
Persistent=true

[Install]
WantedBy=timers.target
EOF
        cat > "/etc/systemd/system/${LSB_SVC_NAME}-boot.service" <<EOF
[Unit]
Description=lxc-singbox boot firewall and quota restore
After=network-online.target
Before=${LSB_SVC_NAME}.service

[Service]
Type=oneshot
ExecStart=${LSB_BIN_PATH} __boot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable --now "${LSB_SVC_NAME}-quota.timer" >/dev/null 2>&1 || true
        systemctl enable "${LSB_SVC_NAME}-boot.service" >/dev/null 2>&1 || true
        return 0
    fi

    # OpenRC / Alpine cron (boot restore runs inside /etc/init.d/lxc-singbox start_pre BEFORE sing-box starts!)
    if [ -d /etc/periodic ]; then
        mkdir -p /etc/crontabs
        tmp="$(mktemp)"
        if [ -f /etc/crontabs/root ]; then
            grep -v "$marker" /etc/crontabs/root > "$tmp" 2>/dev/null || true
        fi
        printf '%s %s\n' "$cron_line" "$marker" >> "$tmp"
        mv -f "$tmp" /etc/crontabs/root
        chmod 600 /etc/crontabs/root 2>/dev/null || true
        if command -v rc-service >/dev/null 2>&1 && [ -x /etc/init.d/crond ]; then
            rc-update add crond default >/dev/null 2>&1 || true
            rc-service crond status >/dev/null 2>&1 || rc-service crond start >/dev/null 2>&1 || true
        fi
    elif command -v crontab >/dev/null 2>&1; then
        tmp="$(mktemp)"
        (crontab -l 2>/dev/null || true) | grep -v "$marker" > "$tmp" || true
        printf '%s %s\n' "$cron_line" "$marker" >> "$tmp"
        crontab "$tmp" 2>/dev/null || true
        rm -f "$tmp"
    fi

    # Clean up legacy local.d hook (boot restore now executes deterministically in init.d start_pre!)
    rm -f "/etc/local.d/${LSB_SVC_NAME}-boot.start"
}

os_remove_cron_jobs() {
    local marker="# lxc-singbox-cron"
    local tmp

    if [ "$LSB_INIT" = "systemd" ]; then
        systemctl disable --now "${LSB_SVC_NAME}-quota.timer" >/dev/null 2>&1 || true
        systemctl disable "${LSB_SVC_NAME}-boot.service" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${LSB_SVC_NAME}-quota.timer" \
              "/etc/systemd/system/${LSB_SVC_NAME}-quota.service" \
              "/etc/systemd/system/${LSB_SVC_NAME}-boot.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi

    if [ -f /etc/crontabs/root ]; then
        tmp="$(mktemp)"
        grep -v "$marker" /etc/crontabs/root > "$tmp" 2>/dev/null || true
        mv -f "$tmp" /etc/crontabs/root
        chmod 600 /etc/crontabs/root 2>/dev/null || true
    elif command -v crontab >/dev/null 2>&1; then
        tmp="$(mktemp)"
        (crontab -l 2>/dev/null || true) | grep -v "$marker" > "$tmp" || true
        crontab "$tmp" 2>/dev/null || true
        rm -f "$tmp"
    fi

    rm -f "/etc/local.d/${LSB_SVC_NAME}-boot.start"
}
