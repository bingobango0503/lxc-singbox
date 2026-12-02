#!/bin/sh
# lxc-singbox - os.sh
# Debian (systemd/apt) + Alpine (OpenRC/apk/BusyBox/musl) abstraction,
# LXC cgroup RAM/PID probing, tracked dependency management, and safe I/O.

LSB_OS="unknown"
LSB_PKG_MGR=""
LSB_INIT="none"
LSB_ARCH=""
LSB_IS_MUSL=0
LSB_IS_LXC=0
LSB_APT_UPDATED=0

os_detect() {
    # OS detection
    if [ -f /etc/alpine-release ]; then
        LSB_OS="alpine"
    elif [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        LSB_OS="$(awk -F= '/^ID=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)"
    fi

    # Package manager
    if command -v apk >/dev/null 2>&1; then
        LSB_PKG_MGR="apk"
    elif command -v apt-get >/dev/null 2>&1; then
        LSB_PKG_MGR="apt"
    else
        LSB_PKG_MGR=""
    fi

    # Live Init system detection (systemd vs OpenRC)
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        LSB_INIT="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
        LSB_INIT="openrc"
    else
        LSB_INIT="none"
    fi

    # CPU architecture mapped to sing-box release naming
    case "$(uname -m)" in
        x86_64|amd64)   LSB_ARCH="amd64" ;;
        aarch64|arm64)  LSB_ARCH="arm64" ;;
        armv7l|armv7)   LSB_ARCH="armv7" ;;
        i386|i686)      LSB_ARCH="386" ;;
        *)              LSB_ARCH="$(uname -m)" ;;
    esac

    # Musl detection (Alpine)
    LSB_IS_MUSL=0
    for _m in /lib/ld-musl-*.so.1; do
        if [ -e "$_m" ]; then
            LSB_IS_MUSL=1
            break
        fi
    done

    # Container / LXC detection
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

# Read real container RAM in MiB (cgroup v2 -> cgroup v1 -> /proc/meminfo)
os_detect_ram_mb() {
    local mem_total_kb cg_bytes cg_mb host_mb
    mem_total_kb="$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 131072)"
    host_mb=$((mem_total_kb / 1024))
    [ "$host_mb" -lt 32 ] && host_mb=64

    cg_bytes=""
    if [ -r /sys/fs/cgroup/memory.max ]; then
        cg_bytes="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)"
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        cg_bytes="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)"
    fi

    if is_uint "$cg_bytes" && [ "$cg_bytes" -gt 0 ]; then
        # Ignore unrealistically huge "unlimited" cgroup values (> 1 TiB)
        if awk -v b="$cg_bytes" 'BEGIN { exit (b < 1099511627776 ? 0 : 1) }'; then
            cg_mb="$(awk -v b="$cg_bytes" 'BEGIN { printf "%d\n", b / 1048576 }')"
            if [ "$cg_mb" -ge 32 ] && [ "$cg_mb" -lt "$host_mb" ]; then
                echo "$cg_mb"
                return 0
            fi
        fi
    fi
    echo "$host_mb"
}

# Read current container memory usage in MiB
os_current_ram_used_mb() {
    local cur=""
    if [ -r /sys/fs/cgroup/memory.current ]; then
        cur="$(cat /sys/fs/cgroup/memory.current 2>/dev/null || true)"
    elif [ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]; then
        cur="$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null || true)"
    fi
    if is_uint "$cur" && [ "$cur" -gt 0 ]; then
        awk -v b="$cur" 'BEGIN { printf "%.1f\n", b / 1048576 }'
        return 0
    fi
    awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END {
        if (t > 0) printf "%.1f\n", (t - a) / 1024
        else print "0.0"
    }' /proc/meminfo 2>/dev/null
}

# Read process VmRSS in MiB by PID
os_pid_rss_mb() {
    local pid="${1:-}"
    [ -z "$pid" ] && echo "0.0" && return 0
    if [ -r "/proc/${pid}/status" ]; then
        awk '/^VmRSS:/{printf "%.1f\n", $2 / 1024; found=1; exit} END{if(!found) print "0.0"}' "/proc/${pid}/status" 2>/dev/null
    else
        echo "0.0"
    fi
}

# Compute Go runtime tuning variables for given RAM (MiB)
# Outputs: "TIER GOMEMLIMIT GOGC GOMAXPROCS"
os_ram_profile_params() {
    local ram_mb="${1:-128}"
    local limit_mb gogc procs tier
    if [ "$ram_mb" -le 96 ]; then
        tier="ultra"
        # Keep tight ceiling on 64-96MB LXC: ~55% of RAM, floor 32MiB, cap 48MiB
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

# Check if a distro package is currently installed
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

# Map logical capability name to distro package name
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

# Record a newly auto-installed package into .installed_pkgs (deduplicated)
pkg_record_installed() {
    local pkg="$1"
    mkdir -p "$LSB_ETC_DIR"
    touch "$LSB_PKG_LOG"
    chmod 600 "$LSB_PKG_LOG" 2>/dev/null || true
    if ! grep -Fxq "$pkg" "$LSB_PKG_LOG" 2>/dev/null; then
        printf '%s\n' "$pkg" >> "$LSB_PKG_LOG"
    fi
}

# Install one or more logical packages ONLY if missing; record newly installed ones
pkg_install_tracked() {
    local missing=""
    local logical real_pkg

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
            # Retry once with output visible for troubleshooting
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

# List tracked auto-installed packages that are still present on the system
pkg_list_tracked_present() {
    [ ! -f "$LSB_PKG_LOG" ] && return 0
    local p
    while IFS= read -r p || [ -n "$p" ]; do
        [ -z "$p" ] && continue
        if pkg_is_installed "$p"; then
            printf '%s\n' "$p"
        fi
    done < "$LSB_PKG_LOG"
}

# Remove all tracked auto-installed packages
pkg_remove_tracked() {
    local pkgs="" p
    [ -z "$LSB_PKG_MGR" ] && os_detect
    for p in $(pkg_list_tracked_present); do
        pkgs="${pkgs} ${p}"
    done
    pkgs="$(printf '%s' "$pkgs" | sed 's/^ *//')"
    [ -z "$pkgs" ] && return 0

    log_info "正在卸载脚本自动安装的依赖包: ${pkgs}"
    if [ "$LSB_PKG_MGR" = "apk" ]; then
        # shellcheck disable=SC2086
        apk del $pkgs || log_warn "部分依赖包卸载时出现警告，请按需手动检查。"
    elif [ "$LSB_PKG_MGR" = "apt" ]; then
        # shellcheck disable=SC2086
        DEBIAN_FRONTEND=noninteractive apt-get purge -y --auto-remove $pkgs || log_warn "部分依赖包卸载时出现警告，请按需手动检查。"
    fi
}

# Portable HTTPS GET to stdout (curl preferred, fallback to wget; never skips TLS verify)
http_get() {
    local url="$1"
    local timeout="${2:-15}"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout "$timeout" --max-time "$((timeout * 2))" "$url"
    elif command -v wget >/dev/null 2>&1; then
        if wget --help 2>&1 | grep -q -- '--tries'; then
            wget -qO- --timeout="$timeout" --tries=2 "$url"
        else
            wget -qO- -T "$timeout" "$url"
        fi
    else
        log_err "未找到 curl 或 wget，无法下载资源。"
        return 1
    fi
}

# Portable HTTPS download to file
http_download() {
    local url="$1"
    local dest="$2"
    local timeout="${3:-20}"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout "$timeout" --max-time "$((timeout * 6))" -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1; then
        if wget --help 2>&1 | grep -q -- '--tries'; then
            wget -qO "$dest" --timeout="$timeout" --tries=2 "$url"
        else
            wget -qO "$dest" -T "$timeout" "$url"
        fi
    else
        log_err "未找到 curl 或 wget，无法下载文件。"
        return 1
    fi
}

# Safe tar.gz extraction: checks path traversal and uses -o (no chown) for unprivileged LXC
safe_tar_extract() {
    local archive="$1"
    local dest="$2"
    local list_tmp entry

    mkdir -p "$dest"
    list_tmp="$(mktemp)" || return 1
    if ! tar -tzf "$archive" > "$list_tmp" 2>/dev/null; then
        rm -f "$list_tmp"
        log_err "无法读取压缩包内容，文件可能已损坏。"
        return 1
    fi

    # Verify archive paths do not escape target directory
    while IFS= read -r entry; do
        case "$entry" in
            /*|../*|*/../*|*/..|..)
                rm -f "$list_tmp"
                log_err "压缩包包含不安全路径，已拒绝解压: $entry"
                return 1
                ;;
        esac
    done < "$list_tmp"
    rm -f "$list_tmp"

    tar -oxzf "$archive" -C "$dest"
}

# Detect public IPv4 (rejecting private/invalid output)
os_detect_ipv4() {
    local ip="" url
    for url in "https://api4.ipify.org" "https://ipv4.icanhazip.com" "https://v4.ident.me"; do
        if command -v curl >/dev/null 2>&1; then
            ip="$(curl -4 -fsSL --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d ' \r\n')"
        else
            ip="$(http_get "$url" 5 2>/dev/null | tr -d ' \r\n')"
        fi
        if is_valid_ipv4_or_cidr "$ip" && ! printf '%s' "$ip" | grep -q '/'; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    # Fallback to Cloudflare trace
    ip="$(http_get "https://1.1.1.1/cdn-cgi/trace" 5 2>/dev/null | awk -F= '/^ip=/{print $2; exit}' | tr -d ' \r\n')"
    if is_valid_ipv4_or_cidr "$ip" && ! printf '%s' "$ip" | grep -q '/'; then
        printf '%s\n' "$ip"
        return 0
    fi
    return 1
}

# Detect public IPv6 (rejecting NAT64 IPv4-mapped ::ffff: / 64:ff9b::)
os_detect_ipv6() {
    local ip="" url
    for url in "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://v6.ident.me"; do
        if command -v curl >/dev/null 2>&1; then
            ip="$(curl -6 -fsSL --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d ' \r\n')"
        else
            ip="$(http_get "$url" 5 2>/dev/null | tr -d ' \r\n')"
        fi
        case "$ip" in
            *:*:*)
                case "$ip" in
                    64:ff9b:*|::ffff:*) continue ;;
                esac
                if is_valid_ipv6_or_cidr "$ip" && ! printf '%s' "$ip" | grep -q '/'; then
                    printf '%s\n' "$ip"
                    return 0
                fi
                ;;
        esac
    done
    return 1
}

# Detect SSH listening ports (sshd_config + current SSH_CONNECTION) to prevent lockout
os_detect_ssh_ports() {
    local ports="" f p
    if [ -n "${SSH_CONNECTION:-}" ]; then
        p="$(printf '%s' "$SSH_CONNECTION" | awk '{print $4}')"
        is_valid_port "$p" && ports="${ports} ${p}"
    fi
    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [ -r "$f" ] || continue
        for p in $(awk 'tolower($1)=="port"{print $2}' "$f" 2>/dev/null); do
            is_valid_port "$p" && ports="${ports} ${p}"
        done
    done
    if [ -z "$ports" ]; then
        ports="22"
    fi
    printf '%s\n' $ports | sort -u | tr '\n' ' ' | sed 's/ *$//'
}

# Check if TCP or UDP port is currently bound on the system
os_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -lntu 2>/dev/null | awk '{print $5}' | grep -qE "[:.]${port}$" && return 0
        return 1
    fi
    # Pure /proc/net fallback (works even on bare Alpine without iproute2)
    local hex_port
    hex_port="$(printf '%04X' "$port")"
    for _f in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
        [ -r "$_f" ] || continue
        if awk -v hp="$hex_port" 'NR>1 { split($2, a, ":"); if (toupper(a[2]) == hp) { found=1; exit } } END { exit !found }' "$_f" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

# Pick a random high port (20000-59999) unused by OS and db.json
os_pick_high_port() {
    local attempt=0 p
    while [ "$attempt" -lt 80 ]; do
        p="$(rand_int 20000 59999)"
        attempt=$((attempt + 1))
        if [ -f "$LSB_DB_FILE" ] && command -v jq >/dev/null 2>&1; then
            if jq -e --argjson p "$p" '.nodes[]? | select(.listen_port == $p)' "$LSB_DB_FILE" >/dev/null 2>&1; then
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

# Check if dual-stack "::" listening works cleanly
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

# Create dedicated unprivileged system user for sing-box (enables nft meta skuid anti-abuse)
os_ensure_service_user() {
    if id "$LSB_SVC_USER" >/dev/null 2>&1; then
        return 0
    fi
    if [ "$LSB_OS" = "alpine" ] || command -v adduser >/dev/null 2>&1 && ! command -v useradd >/dev/null 2>&1; then
        addgroup -S "$LSB_SVC_USER" >/dev/null 2>&1 || true
        adduser -S -D -H -s /sbin/nologin -G "$LSB_SVC_USER" "$LSB_SVC_USER" >/dev/null 2>&1 || true
    elif command -v useradd >/dev/null 2>&1; then
        useradd -r -M -s /usr/sbin/nologin "$LSB_SVC_USER" >/dev/null 2>&1 || true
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

# Find running sing-box PID (scans /proc first so OpenRC supervise-daemon PID is never confused with sing-box)
os_find_singbox_pid() {
    local d pid
    for d in /proc/[0-9]*; do
        [ -r "${d}/cmdline" ] || continue
        if tr '\0' ' ' < "${d}/cmdline" 2>/dev/null | grep -q "${LSB_SINGBOX_BIN}.*${LSB_CFG_FILE}"; then
            # Skip wrapper/supervisor processes like OpenRC supervise-daemon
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

# LXC-safe mild TCP tuning: probes writability, explains each parameter clearly,
# never touches swap/kernel, and caps buffers proportionally for small LXC RAM.
# Pass quiet=1 for silent boot-time restore.
os_apply_lxc_safe_tuning() {
    local quiet="${1:-0}"
    local ram_mb rmem_max
    ram_mb="$(os_detect_ram_mb)"
    # Proportional modest buffer cap (512KB on 65MB LXC, 1MB on 128MB, 2MB on 256MB+)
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
        if [ -w "$path" ] && sysctl -qw "${key}=${val}" 2>/dev/null; then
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

# Setup periodic cron job (5-minute quota/expiry sync) & boot restore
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

    # OpenRC / Alpine cron + local.d boot hook
    if [ -d /etc/periodic ]; then
        mkdir -p /etc/crontabs
        tmp="$(mktemp)"
        if [ -f /etc/crontabs/root ]; then
            grep -v "$marker" /etc/crontabs/root > "$tmp" 2>/dev/null || true
        fi
        printf '%s %s\n' "$cron_line" "$marker" >> "$tmp"
        mv -f "$tmp" /etc/crontabs/root
        chmod 600 /etc/crontabs/root 2>/dev/null || true
        # Ensure crond is enabled if available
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

    # OpenRC boot restore hook
    if [ -d /etc/local.d ]; then
        cat > "/etc/local.d/${LSB_SVC_NAME}-boot.start" <<EOF
#!/bin/sh
${LSB_BIN_PATH} __boot >/dev/null 2>&1
EOF
        chmod +x "/etc/local.d/${LSB_SVC_NAME}-boot.start"
        rc-update add local default >/dev/null 2>&1 || true
    fi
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
