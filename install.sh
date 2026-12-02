#!/bin/sh
# lxc-singbox (lsb) - Ultra-Lightweight One-Click Installer
# Compatible with Debian/Ubuntu (systemd/apt) and Alpine Linux (OpenRC/apk/BusyBox/musl)
# Designed for 65MB–512MB LXC containers.

set -u

LSB_REPO="${LSB_REPO:-bingobango0503/lxc-singbox}"
LSB_BRANCH="${LSB_BRANCH:-main}"
LSB_RAW_BASE="${LSB_RAW_BASE:-https://raw.githubusercontent.com/${LSB_REPO}/${LSB_BRANCH}}"
LSB_ETC_DIR="${LSB_ETC_DIR:-/etc/lxc-singbox}"
LSB_LIB_DIR="${LSB_LIB_DIR:-/usr/local/lib/lxc-singbox}"
LSB_BIN_PATH="${LSB_BIN_PATH:-/usr/local/bin/lsb}"
LSB_PKG_LOG="${LSB_ETC_DIR}/.installed_pkgs"

MODULES="core.sh os.sh db.sh engine.sh firewall.sh protocol.sh quota.sh user_node.sh backup.sh menu.sh"

say()  { printf '[lxc-singbox] %s\n' "$*"; }
err()  { printf '[lxc-singbox][错误] %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
    err "请使用 root 权限运行安装脚本。"
    exit 1
fi

# Detect package manager
PKG_MGR=""
if command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
elif command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
else
    err "暂仅支持 Debian/Ubuntu (apt) 与 Alpine Linux (apk)。"
    exit 1
fi

# Minimal downloader bootstrap (curl or wget)
dl_file() {
    local url="$1"
    local dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 15 --max-time 60 -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1; then
        if wget --help 2>&1 | grep -q -- '--tries'; then
            wget -qO "$dest" --timeout=15 --tries=2 "$url"
        else
            wget -qO "$dest" -T 15 "$url"
        fi
    else
        return 1
    fi
}

mkdir -p "$LSB_ETC_DIR" "$LSB_LIB_DIR"
chmod 700 "$LSB_ETC_DIR" 2>/dev/null || true

# Track helper before os.sh is installed
pkg_is_present() {
    if [ "$PKG_MGR" = "apk" ]; then
        apk info -e "$1" >/dev/null 2>&1
    else
        dpkg-query -W -f='${Status}\n' "$1" 2>/dev/null | grep -q "install ok installed"
    fi
}

record_pkg() {
    touch "$LSB_PKG_LOG"
    chmod 600 "$LSB_PKG_LOG" 2>/dev/null || true
    grep -Fxq "$1" "$LSB_PKG_LOG" 2>/dev/null || printf '%s\n' "$1" >> "$LSB_PKG_LOG"
}

ensure_bootstrap_downloader() {
    if command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1; then
        return 0
    fi
    say "安装基础下载工具 curl 与 CA 证书..."
    if [ "$PKG_MGR" = "apk" ]; then
        for p in ca-certificates curl; do
            if ! pkg_is_present "$p"; then
                apk add --no-cache "$p" && record_pkg "$p"
            fi
        done
    else
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
        for p in ca-certificates curl; do
            if ! pkg_is_present "$p"; then
                DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y -qq --no-install-recommends "$p" && record_pkg "$p"
            fi
        done
    fi
}

# Detect whether running from local git clone or remote pipe
LOCAL_SRC=""
if [ -f "./lib/core.sh" ] && [ -f "./bin/lsb" ]; then
    LOCAL_SRC="."
else
    _script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || true)"
    if [ -n "$_script_dir" ] && [ -f "${_script_dir}/lib/core.sh" ] && [ -f "${_script_dir}/bin/lsb" ]; then
        LOCAL_SRC="$_script_dir"
    fi
fi

say "开始安装 lxc-singbox (快捷命令: lsb)..."

TMP_STAGE="$(mktemp -d)" || { err "创建临时目录失败。"; exit 1; }
trap 'rm -rf "$TMP_STAGE"' EXIT INT TERM
mkdir -p "${TMP_STAGE}/lib"

if [ -n "$LOCAL_SRC" ]; then
    say "检测到本地源码目录 (${LOCAL_SRC})，正在校验并部署模块..."
    for m in $MODULES; do
        cp "${LOCAL_SRC}/lib/${m}" "${TMP_STAGE}/lib/${m}" || { err "复制 ${m} 失败"; exit 1; }
        sh -n "${TMP_STAGE}/lib/${m}" || { err "模块 ${m} 语法校验失败"; exit 1; }
    done
    cp "${LOCAL_SRC}/bin/lsb" "${TMP_STAGE}/lsb" || { err "复制 bin/lsb 失败"; exit 1; }
    sh -n "${TMP_STAGE}/lsb" || { err "主入口 lsb 语法校验失败"; exit 1; }
else
    ensure_bootstrap_downloader
    say "正在从 GitHub (${LSB_REPO}@${LSB_BRANCH}) 拉取脚本模块..."
    for m in $MODULES; do
        if ! dl_file "${LSB_RAW_BASE}/lib/${m}" "${TMP_STAGE}/lib/${m}"; then
            err "下载模块 ${m} 失败，请检查网络或仓库地址。"
            exit 1
        fi
        sh -n "${TMP_STAGE}/lib/${m}" || { err "模块 ${m} 语法校验失败"; exit 1; }
    done
    if ! dl_file "${LSB_RAW_BASE}/bin/lsb" "${TMP_STAGE}/lsb"; then
        err "下载主入口 lsb 失败。"
        exit 1
    fi
    sh -n "${TMP_STAGE}/lsb" || { err "主入口 lsb 语法校验失败"; exit 1; }
fi

for m in $MODULES; do
    chmod 644 "${TMP_STAGE}/lib/${m}"
    mv -f "${TMP_STAGE}/lib/${m}" "${LSB_LIB_DIR}/${m}"
done
chmod 755 "${TMP_STAGE}/lsb"
mv -f "${TMP_STAGE}/lsb" "$LSB_BIN_PATH"

# Load installed modules to complete environment initialization
# shellcheck source=lib/core.sh
. "${LSB_LIB_DIR}/core.sh"
# shellcheck source=lib/os.sh
. "${LSB_LIB_DIR}/os.sh"
# shellcheck source=lib/db.sh
. "${LSB_LIB_DIR}/db.sh"
# shellcheck source=lib/firewall.sh
. "${LSB_LIB_DIR}/firewall.sh"
# shellcheck source=lib/engine.sh
. "${LSB_LIB_DIR}/engine.sh"
# shellcheck source=lib/quota.sh
. "${LSB_LIB_DIR}/quota.sh"

os_detect
RAM_MB="$(os_detect_ram_mb)"
PROFILE="$(os_ram_profile_params "$RAM_MB")"
log_info "检测到系统: ${LSB_OS} (${LSB_ARCH} / ${LSB_INIT}) | 容器可用内存: ${RAM_MB}MB | 自动档位: ${PROFILE}"

# Install minimal core dependencies (strictly tracked in .installed_pkgs for clean uninstall)
pkg_install_tracked ca-certs jq || {
    log_err "基础依赖 (ca-certificates / jq) 安装失败。"
    exit 1
}

# Install nftables if neither nft nor iptables exists (soft-fail on restricted containers)
if ! command -v nft >/dev/null 2>&1 && ! command -v iptables >/dev/null 2>&1; then
    pkg_install_tracked nftables || log_warn "nftables 安装失败，将在无防火墙权限降级模式下继续。"
fi

EXISTING_DB=0
[ -f "$LSB_DB_FILE" ] && EXISTING_DB=1
db_init

if [ "$EXISTING_DB" -eq 1 ]; then
    OLD_USERS="$(db_get '.users | length' 2>/dev/null || echo 0)"
    OLD_NODES="$(db_get '.nodes | length' 2>/dev/null || echo 0)"
    if [ "${OLD_USERS:-0}" -gt 0 ] || [ "${OLD_NODES:-0}" -gt 0 ]; then
        log_warn "检测到本机已有历史数据（${OLD_USERS} 位用户，${OLD_NODES} 条节点），重跑安装脚本已自动保留原配置；如需彻底清空请进 lsb -> 7 -> 9 卸载。"
    fi
fi

# Probe public IPv4 / IPv6 once during initial setup
log_info "正在探测本机公网地址..."
PUB_V4="$(os_detect_ipv4 2>/dev/null || true)"
PUB_V6="$(os_detect_ipv6 2>/dev/null || true)"
db_mutate --arg v4 "$PUB_V4" --arg v6 "$PUB_V6" '.meta.ipv4 = $v4 | .meta.ipv6 = $v6' >/dev/null 2>&1 || true

# Install sing-box binary if missing
if [ ! -x "$LSB_SINGBOX_BIN" ]; then
    engine_install_binary || {
        log_err "sing-box 内核安装失败，安装已中止。"
        exit 1
    }
else
    log_info "检测到已安装 sing-box $(engine_current_version 2>/dev/null || true)，跳过重复下载。"
fi

fw_probe_caps 1
log_info "容器防火墙能力探测: $(fw_cap_summary)"

engine_install_service
os_install_cron_jobs
engine_render_config || true
fw_apply || true
engine_start >/dev/null 2>&1 || true

printf '\n%s====================================================================%s\n' "$C_GREEN" "$C_RESET"
printf '%s  lxc-singbox 安装完成！%s\n' "$C_BOLD" "$C_RESET"
printf '  • 快捷管理命令  : %slsb%s\n' "$C_GREEN" "$C_RESET"
printf '  • 内核版本      : sing-box %s\n' "$(engine_current_version 2>/dev/null || echo "未知")"
printf '  • 探测公网地址  : IPv4=%s  IPv6=%s\n' "${PUB_V4:-无}" "${PUB_V6:-无}"
printf '  • 防火墙能力    : %s\n' "$(fw_cap_summary)"
printf '  • 卸载提示      : 进入 lsb -> 7. 内核与脚本维护 -> 9. 彻底卸载（含自动安装依赖二次确认清理）\n'
printf '%s====================================================================%s\n\n' "$C_GREEN" "$C_RESET"
printf '现在可直接输入 %slsb%s 呼出交互管理菜单！\n' "$C_CYAN" "$C_RESET"
