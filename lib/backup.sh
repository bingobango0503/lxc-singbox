#!/bin/sh
# lxc-singbox - backup.sh
# One-click backup and migration across Debian/Alpine LXC containers.

backup_create() {
    if [ ! -f "$LSB_DB_FILE" ]; then
        log_err "尚未初始化数据库，无法备份。"
        return 1
    fi

    # Flush latest kernel traffic counters into db.json before archiving
    quota_sync_counters >/dev/null 2>&1 || true

    mkdir -p "$LSB_BACKUP_DIR"
    chmod 700 "$LSB_BACKUP_DIR" 2>/dev/null || true

    local ts out_file items=""
    ts="$(date '+%Y%m%d-%H%M%S')"
    out_file="${LSB_BACKUP_DIR}/lsb-backup-${ts}.tar.gz"

    items="db.json"
    [ -d "$LSB_CERT_DIR" ] && items="${items} cert"
    [ -d "$LSB_GEO_DIR" ] && items="${items} geo"

    # shellcheck disable=SC2086
    if tar -czf "$out_file" -C "$LSB_ETC_DIR" $items 2>/dev/null; then
        chmod 600 "$out_file"
        local sz
        sz="$(wc -c < "$out_file" | tr -d ' ')"
        log_ok "备份成功：${out_file} ($(format_bytes "$sz"))"
        printf '提示：将此文件复制到新 LXC 机器后，在「备份与迁移 -> 从备份恢复」输入路径即可无缝迁移。\n'
        return 0
    else
        rm -f "$out_file"
        log_err "创建备份压缩包失败。"
        return 1
    fi
}

backup_list() {
    printf '\n%s=== 本地备份列表 (%s) ===%s\n' "$C_BOLD" "$LSB_BACKUP_DIR" "$C_RESET"
    local found=0 f sz
    for f in "${LSB_BACKUP_DIR}"/lsb-backup-*.tar.gz; do
        [ -f "$f" ] || continue
        found=1
        sz="$(wc -c < "$f" | tr -d ' ')"
        printf '  • %s  (%s)\n' "$f" "$(format_bytes "$sz")"
    done
    if [ "$found" -eq 0 ]; then
        printf '  (暂无本地备份文件)\n'
    fi
}

backup_restore() {
    local src_file="${1:-}"
    if [ -z "$src_file" ]; then
        backup_list
        printf '\n'
        prompt_input src_file "请输入要恢复的备份文件完整路径" ""
    fi

    if [ -z "$src_file" ] || [ ! -f "$src_file" ]; then
        log_err "备份文件不存在: ${src_file:-<空>}"
        return 1
    fi

    local stage
    stage="$(mktemp -d)" || return 1
    if ! safe_tar_extract "$src_file" "$stage"; then
        rm -rf "$stage"
        return 1
    fi

    if [ ! -f "${stage}/db.json" ] || ! jq -e '.schema_version and (.users | type == "array") and (.nodes | type == "array")' "${stage}/db.json" >/dev/null 2>&1; then
        rm -rf "$stage"
        log_err "备份文件内缺少有效的 db.json，已中止恢复。"
        return 1
    fi

    if ! confirm_yn "恢复将覆盖当前的用户列表、节点配置与证书，确定继续吗？" "n"; then
        rm -rf "$stage"
        log_info "已取消恢复。"
        return 0
    fi

    mkdir -p "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_GEO_DIR"
    cp -f "${stage}/db.json" "$LSB_DB_FILE"
    chmod 600 "$LSB_DB_FILE"

    if [ -d "${stage}/cert" ]; then
        cp -rf "${stage}/cert/." "$LSB_CERT_DIR/" 2>/dev/null || true
    fi
    if [ -d "${stage}/geo" ]; then
        cp -rf "${stage}/geo/." "$LSB_GEO_DIR/" 2>/dev/null || true
    fi
    rm -rf "$stage"

    # Reset kernel counter baselines (keeps all historical used_up/down_bytes intact)
    db_mutate '.nodes = [.nodes[] | .last_kernel_up = 0 | .last_kernel_down = 0]' >/dev/null 2>&1 || true

    # Refresh SSH ports of current host so migration never locks out SSH
    local cur_ssh_json
    cur_ssh_json="$(printf '%s\n' $(os_detect_ssh_ports) | jq -R 'tonumber' | jq -s '.')"
    [ -n "$cur_ssh_json" ] && db_mutate --argjson sp "$cur_ssh_json" '.security.ssh_ports = $sp' >/dev/null 2>&1 || true

    if confirm_yn "是否自动探测并更新为当前机器的新公网 IP？" "y"; then
        local v4 v6
        v4="$(os_detect_ipv4 2>/dev/null || true)"
        v6="$(os_detect_ipv6 2>/dev/null || true)"
        db_mutate --arg v4 "$v4" --arg v6 "$v6" '.meta.ipv4 = $v4 | .meta.ipv6 = $v6' >/dev/null 2>&1 || true
        log_info "已更新公网地址：IPv4=${v4:-无}  IPv6=${v6:-无}"
    fi

    fw_probe_caps 1
    quota_evaluate_states || true
    engine_install_service >/dev/null 2>&1 || true
    if engine_apply_all; then
        log_ok "备份恢复完成，所有节点与防火墙规则已重新生效！"
        return 0
    else
        log_warn "数据已恢复，但服务启动存在异常，请进入「查看内核状态」排查。"
        return 1
    fi
}
