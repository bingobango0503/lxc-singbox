#!/bin/sh
# lxc-singbox (lsb) - Ultra-Lightweight Hardened One-Click Installer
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

PKG_MGR=""
if command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
elif command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
else
    err "暂仅支持 Debian/Ubuntu (apt) 与 Alpine Linux (apk)。"
    exit 1
fi

# Preserve the service user's access to an existing installation on early exit.
(umask 077 && mkdir -p "$LSB_ETC_DIR") || exit 1
mkdir -p "$LSB_LIB_DIR" "$(dirname "$LSB_BIN_PATH")" || exit 1

pkg_is_present() {
    if [ "$PKG_MGR" = "apk" ]; then
        apk info -e "$1" >/dev/null 2>&1
    else
        dpkg-query -W -f='${Status}\n' "$1" 2>/dev/null | grep -Eq '^(install|hold) ok installed$'
    fi
}

record_pkg() {
    # Never record ca-certificates so uninstalling never breaks host TLS verification
    case "$1" in ca-certificates) return 0 ;; esac
    touch "$LSB_PKG_LOG"
    chmod 600 "$LSB_PKG_LOG" 2>/dev/null || true
    grep -Fxq "$1" "$LSB_PKG_LOG" 2>/dev/null || printf '%s\n' "$1" >> "$LSB_PKG_LOG"
}

# Always ensure verified HTTPS downloader (curl + ca-certificates); never rely on unverified BusyBox wget!
ensure_verified_downloader() {
    local apt_rc=0 p
    set --
    pkg_is_present ca-certificates || set -- "$@" ca-certificates
    if ! curl --version >/dev/null 2>&1; then
        if pkg_is_present curl; then
            err "curl 已安装但无法运行，请检查 PATH 和依赖库。"
            return 1
        fi
        set -- "$@" curl
    fi
    [ "$#" -gt 0 ] || return 0
    say "安装安全 HTTPS 下载依赖 ($*)..."
    if [ "$PKG_MGR" = "apk" ]; then
        apk add --no-cache "$@" >/dev/null 2>&1 || apk add --no-cache "$@" || return 1
    else
        DEBIAN_FRONTEND=noninteractive apt-get update -qq </dev/null >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y --no-install-recommends "$@" </dev/null || apt_rc=$?
    fi
    for p do
        if pkg_is_present "$p"; then record_pkg "$p"; fi
    done
    pkg_is_present ca-certificates || return 1
    curl --version >/dev/null 2>&1 || return 1
    if [ "$apt_rc" -ne 0 ]; then
        say "警告，APT 返回 ${apt_rc}，但 HTTPS 下载依赖已可用。请运行 dpkg --audit 检查系统软件包。" >&2
    fi
}

dl_file() {
    curl -fsSL --connect-timeout 15 --max-time 60 -o "$2" "$1"
}

# Prevent CWD hijacking when invoked via `curl | sh`:
# ONLY use local files when explicitly invoked as a local script file or via `--local`.
LOCAL_SRC=""
if [ "${1:-}" = "--local" ] && [ -f "./lib/core.sh" ] && [ -f "./bin/lsb" ]; then
    LOCAL_SRC="."
elif [ -f "$0" ]; then
    _script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || true)"
    if [ -n "$_script_dir" ] && [ -f "${_script_dir}/lib/core.sh" ] && [ -f "${_script_dir}/bin/lsb" ]; then
        LOCAL_SRC="$_script_dir"
    fi
fi

say "开始安装 lxc-singbox (快捷命令: lsb)..."

TMP_STAGE="$(mktemp -d "${LSB_LIB_DIR}/.stage.XXXXXX")" || { err "创建临时目录失败。"; exit 1; }
trap 'rm -rf "$TMP_STAGE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "${TMP_STAGE}/lib"

if [ -n "$LOCAL_SRC" ]; then
    say "检测到本地安装模式 (${LOCAL_SRC})，正在校验并部署模块..."
    for m in $MODULES; do
        cp "${LOCAL_SRC}/lib/${m}" "${TMP_STAGE}/lib/${m}" || { err "复制 ${m} 失败"; exit 1; }
        sh -n "${TMP_STAGE}/lib/${m}" || { err "模块 ${m} 语法校验失败"; exit 1; }
    done
    cp "${LOCAL_SRC}/bin/lsb" "${TMP_STAGE}/lsb" || { err "复制 bin/lsb 失败"; exit 1; }
    sh -n "${TMP_STAGE}/lsb" || { err "主入口 lsb 语法校验失败"; exit 1; }
else
    ensure_verified_downloader || { err "安装 curl/ca-certificates 失败。"; exit 1; }
    say "正在通过 HTTPS 校验拉取脚本模块 (${LSB_REPO}@${LSB_BRANCH})..."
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

# Check mandatory dependencies before replacing any installed entrypoints.
# shellcheck source=lib/core.sh
. "${TMP_STAGE}/lib/core.sh"
# shellcheck source=lib/os.sh
. "${TMP_STAGE}/lib/os.sh"

os_detect
RAM_MB="$(os_detect_ram_mb)"
PROFILE="$(os_ram_profile_params "$RAM_MB")"
log_info "检测到系统: ${LSB_OS} (${LSB_ARCH} / ${LSB_INIT}) | 容器可用内存: ${RAM_MB}MB | 自动档位: ${PROFILE}"

pkg_install_tracked ca-certs curl jq || {
    log_err "基础依赖 (ca-certificates / curl / jq) 检查失败，安装已中止。"
    exit 1
}

for m in $MODULES; do
    chmod 644 "${TMP_STAGE}/lib/${m}"
    mv -f "${TMP_STAGE}/lib/${m}" "${LSB_LIB_DIR}/${m}"
done
BIN_TMP="$(mktemp "$(dirname "$LSB_BIN_PATH")/.lsb.XXXXXX")"
cp "${TMP_STAGE}/lsb" "$BIN_TMP"
chmod 755 "$BIN_TMP"
mv -f "$BIN_TMP" "$LSB_BIN_PATH"

# shellcheck source=lib/db.sh
. "${LSB_LIB_DIR}/db.sh"
# shellcheck source=lib/firewall.sh
. "${LSB_LIB_DIR}/firewall.sh"
# shellcheck source=lib/engine.sh
. "${LSB_LIB_DIR}/engine.sh"
# shellcheck source=lib/quota.sh
. "${LSB_LIB_DIR}/quota.sh"

# Do not trigger a pending bootloader configuration for an optional package.
if [ "$LSB_PKG_MGR" = apt ] && dpkg-query -W -f='${Status}\n' grub-pc 2>/dev/null | grep -Eq ' (half-configured|half-installed|unpacked)$'; then
    log_warn "grub-pc 尚未配置完成。请运行 dpkg --audit 并核实引导设备，脚本不会修复 GRUB。"
    if ! pkg_dependency_ready nftables; then
        log_warn "跳过可选的 nftables 安装，将使用本机已有防火墙能力。部分风控和计费功能可能不可用。"
    fi
elif ! pkg_dependency_ready nftables; then
    pkg_install_tracked nftables || log_warn "nftables 安装失败，将尝试自动降级。"
fi

EXISTING_DB=0
[ -f "$LSB_DB_FILE" ] && EXISTING_DB=1
db_init

if [ "$EXISTING_DB" -eq 1 ]; then
    OLD_NODES="$(db_get '.nodes | length' 2>/dev/null || echo 0)"
    if [ "${OLD_NODES:-0}" -gt 0 ]; then
        log_warn "检测到本机已有历史节点数据（共 ${OLD_NODES} 条节点），重跑安装脚本已自动保留原配置；如需彻底清空请进 lsb -> 6 -> 9 彻底卸载。"
    fi
fi

# Probe public IPv4 / IPv6 without clobbering existing valid values on transient timeout
log_info "正在探测本机公网地址..."
PUB_V4="$(os_detect_ipv4 2>/dev/null || true)"
PUB_V6="$(os_detect_ipv6 2>/dev/null || true)"
[ -n "$PUB_V4" ] && db_mutate --arg v4 "$PUB_V4" '.meta.ipv4 = $v4' >/dev/null 2>&1 || true
[ -n "$PUB_V6" ] && db_mutate --arg v6 "$PUB_V6" '.meta.ipv6 = $v6' >/dev/null 2>&1 || true
PUB_V4="$(db_get '.meta.ipv4 // ""')"
PUB_V6="$(db_get '.meta.ipv6 // ""')"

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
printf '%s  lxc-singbox v%s 安装完成！%s\n' "$C_BOLD" "$LSB_VERSION" "$C_RESET"
printf '  • 快捷管理命令  : %slsb%s\n' "$C_GREEN" "$C_RESET"
printf '  • 运行环境      : %s (%s / %s / %sMB)\n' "$(os_virt_label)" "$LSB_OS" "$LSB_INIT" "$RAM_MB"
printf '  • 网络拥塞/队列 : %s\n' "$(os_tcp_net_summary)"
printf '  • 内核版本      : sing-box %s\n' "$(engine_current_version 2>/dev/null || echo "未知")"
printf '  • 探测公网地址  : IPv4=%s  IPv6=%s\n' "${PUB_V4:-无}" "${PUB_V6:-无}"
printf '  • 防火墙能力    : %s\n' "$(fw_cap_summary)"
printf '  • 卸载提示      : 进入 lsb -> 6. 内核与脚本维护 -> 9. 彻底卸载（含自动安装依赖二次确认清理）\n'
printf '%s====================================================================%s\n\n' "$C_GREEN" "$C_RESET"
printf '现在可直接输入 %slsb%s 呼出交互管理菜单！\n' "$C_CYAN" "$C_RESET"
