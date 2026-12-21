#!/bin/sh
# lxc-singbox - backup.sh
# Hardened one-click backup and cross-LXC restore/migration (symlink-safe + strict input re-validation).

backup_create() {
    if [ ! -f "$LSB_DB_FILE" ]; then
        log_err "尚未初始化数据库，无法备份。"
        return 1
    fi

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
        prompt_input src_file "请输入要恢复的备份文件完整路径" "" || return 0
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

    # Strict validation of staged db.json & whitelist IPs (prevents nft injection via tampered backup!)
    if [ ! -f "${stage}/db.json" ] || [ -L "${stage}/db.json" ] || ! db_validate_file "${stage}/db.json"; then
        rm -rf "$stage"
        log_err "备份文件内缺少合法的 db.json（或包含非法节点/端口字段），已中止恢复。"
        return 1
    fi

    local wip restore_rules=0
    if jq -e 'any(.nodes[]?; .block_cn_outbound == true)' "${stage}/db.json" >/dev/null; then
        if ! engine_cn_rules_valid "${stage}/geo"; then
            log_err "备份中的节点需要大陆域名和 IP 规则，但规则缺失或无法校验。当前配置未更改。"
            rm -rf "$stage"
            return 1
        fi
        restore_rules=1
    fi
    for wip in $(jq -r '.security.whitelist_ips[]?' "${stage}/db.json" 2>/dev/null); do
        if ! is_valid_ip_or_cidr "$wip"; then
            rm -rf "$stage"
            log_err "备份文件白名单包含非法 IP/CIDR (${wip})，已拒绝恢复。"
            return 1
        fi
    done

    if ! confirm_yn "恢复将覆盖当前的节点数据与证书，确定继续吗？" "n"; then
        rm -rf "$stage"
        log_info "已取消恢复。"
        return 0
    fi

    lsb_lock_acquire 15 || { rm -rf "$stage"; return 1; }
    mkdir -p "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_GEO_DIR"

    # Access history belongs to this machine. Never import earlier traffic from
    # the destination host when a restored database enables daily logging.
    if jq -e '.meta.access_log_enabled == true' "${stage}/db.json" >/dev/null; then
        if ! engine_access_dir || ! engine_access_mark; then
            rm -rf "$stage"
            lsb_lock_release
            log_err "无法初始化本机访问记录目录，已中止恢复。"
            return 1
        fi
    fi

    if [ "$restore_rules" -eq 1 ]; then
        local kind
        for kind in geosite geoip; do
            atomic_write_file "${LSB_GEO_DIR}/${kind}-cn.srs" 644 < "${stage}/geo/${kind}-cn.srs" || {
                rm -rf "$stage"
                lsb_lock_release
                log_err "写入节点出站规则失败，未替换数据库。"
                return 1
            }
        done
    fi

    # Atomic copy of explicit regular files ONLY (never recursive cp of untrusted directory trees)
    atomic_write_file "$LSB_DB_FILE" 600 < "${stage}/db.json" || {
        rm -rf "$stage"
        lsb_lock_release
        log_err "写入 db.json 失败。"
        return 1
    }

    if [ -f "${stage}/cert/self.cer" ] && [ ! -L "${stage}/cert/self.cer" ]; then
        atomic_write_file "${LSB_CERT_DIR}/self.cer" 644 < "${stage}/cert/self.cer" || true
    fi
    if [ -f "${stage}/cert/self.key" ] && [ ! -L "${stage}/cert/self.key" ]; then
        atomic_write_file "${LSB_CERT_DIR}/self.key" 640 < "${stage}/cert/self.key" || true
    fi
    # Re-sanitize restored geo CIDR lists through strict IPv4/IPv6 CIDR filters (blocks nft -f injection!)
    if [ -f "${stage}/geo/cn_v4.txt" ] && [ ! -L "${stage}/geo/cn_v4.txt" ]; then
        fw_filter_valid_v4_cidrs < "${stage}/geo/cn_v4.txt" | atomic_write_file "${LSB_GEO_DIR}/cn_v4.txt" 644 || true
    fi
    if [ -f "${stage}/geo/cn_v6.txt" ] && [ ! -L "${stage}/geo/cn_v6.txt" ]; then
        fw_filter_valid_v6_cidrs < "${stage}/geo/cn_v6.txt" | atomic_write_file "${LSB_GEO_DIR}/cn_v6.txt" 644 || true
    fi
    rm -rf "$stage"

    # Run schema migration if restoring from an older v1 backup
    db_init

    # Reset kernel counter baselines (keeps historical used_up/down_bytes intact)
    db_mutate '.nodes = [.nodes[] | .last_kernel_up = 0 | .last_kernel_down = 0]' >/dev/null 2>&1 || true

    # Refresh SSH ports of current host so cross-host migration NEVER locks out SSH
    local cur_ssh_json
    cur_ssh_json="$(os_detect_ssh_ports | jq -R 'split(" ") | map(tonumber)')"
    [ -n "$cur_ssh_json" ] && db_mutate --argjson sp "$cur_ssh_json" '.security.ssh_ports = $sp' >/dev/null 2>&1 || true

    local old_pub
    old_pub="$(db_get '.meta.public_host // ""')"
    if [ -n "$old_pub" ]; then
        log_warn "备份中设置了固定对外地址/域名: ${old_pub}（若已换机且不再使用该地址，请确认是否清除）。"
        if confirm_yn "是否清除旧对外地址 (${old_pub}) 以改用新机器公网 IP？" "n"; then
            db_mutate '.meta.public_host = ""' >/dev/null 2>&1 || true
        fi
    fi

    if confirm_yn "是否自动探测并更新为当前机器的新公网 IP？" "y"; then
        local v4 v6
        v4="$(os_detect_ipv4 2>/dev/null || true)"
        v6="$(os_detect_ipv6 2>/dev/null || true)"
        [ -n "$v4" ] && db_mutate --arg v4 "$v4" '.meta.ipv4 = $v4' >/dev/null 2>&1 || true
        [ -n "$v6" ] && db_mutate --arg v6 "$v6" '.meta.ipv6 = $v6' >/dev/null 2>&1 || true
        log_info "公网地址已更新：IPv4=${v4:-无}  IPv6=${v6:-无}"
    fi

    fw_probe_caps 1
    quota_evaluate_states || true
    engine_install_service >/dev/null 2>&1 || true
    local ok_rc=0
    if engine_apply_all; then
        quota_kill_blocked_ports
        log_ok "备份恢复完成，所有节点与防火墙规则已重新生效！"
    else
        ok_rc=1
        log_warn "数据已恢复，但服务启动存在异常，请进入「查看内核状态」排查。"
    fi
    lsb_lock_release
    return "$ok_rc"
}
