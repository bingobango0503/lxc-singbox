#!/bin/sh
# lxc-singbox - quota.sh
# Periodic traffic sync, monthly billing reset, hard quota & expiry enforcement,
# and boot-time recovery. Runs cleanly in <200ms with 0MB resident RAM.

LSB_NEWLY_BLOCKED_PORTS=""

quota_sync_counters() {
    [ ! -f "$LSB_DB_FILE" ] && return 0
    local cjson
    cjson="$(fw_read_counters_json)"
    [ -z "$cjson" ] && cjson="{}"
    [ "$cjson" = "{}" ] && return 0

    db_mutate --argjson c "$cjson" '
        .nodes = [
            .nodes[] |
            ($c[.id] // null) as $cur |
            if $cur != null then
                ($cur.in // 0) as $kin |
                ($cur.out // 0) as $kout |
                (.last_kernel_up // 0) as $prev_in |
                (.last_kernel_down // 0) as $prev_out |
                (if $kin >= $prev_in then ($kin - $prev_in) else $kin end) as $din |
                (if $kout >= $prev_out then ($kout - $prev_out) else $kout end) as $dout |
                .used_up_bytes = ((.used_up_bytes // 0) + $din) |
                .used_down_bytes = ((.used_down_bytes // 0) + $dout) |
                .last_kernel_up = $kin |
                .last_kernel_down = $kout
            else . end
        ]
    '
}

quota_process_monthly_resets() {
    [ ! -f "$LSB_DB_FILE" ] && return 1
    local ym dom changed
    ym="$(today_ym)"
    dom="$(today_dom)"

    changed="$(jq -r --arg ym "$ym" --argjson dom "$dom" '
        [.nodes[]? | select((.reset_day // 0) > 0 and (.reset_day // 0) <= $dom and (.last_reset_ym // "") != $ym)] | length
    ' "$LSB_DB_FILE")"

    [ "${changed:-0}" -eq 0 ] && return 1

    db_mutate --arg ym "$ym" --argjson dom "$dom" '
        .nodes = [
            .nodes[] |
            if (.reset_day // 0) > 0 and (.reset_day // 0) <= $dom and (.last_reset_ym // "") != $ym then
                .used_up_bytes = 0 |
                .used_down_bytes = 0 |
                .last_reset_ym = $ym |
                (if (.status // "active") == "quota_exceeded" then
                    .status = "active" | .status_reason = ""
                 else . end)
            else . end
        ]
    '
    return 0
}

# Evaluate expiry dates & traffic quotas. Records newly blocked ports in LSB_NEWLY_BLOCKED_PORTS
# so callers kill stale conntrack sessions AFTER engine_apply_all closes the port!
quota_evaluate_states() {
    LSB_NEWLY_BLOCKED_PORTS=""
    [ ! -f "$LSB_DB_FILE" ] && return 1
    local today changed_ports
    today="$(today_ymd)"

    changed_ports="$(jq -r --arg today "$today" '
        .nodes[]? |
        ((if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0)
          else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end) * (.rate_multiplier // 1.0)) as $billed |
        ((.expire_date // "") != "" and (.expire_date < $today)) as $is_exp |
        ((.quota_bytes // 0) > 0 and ($billed >= .quota_bytes)) as $is_over |
        (.status // "active") as $old |
        (if $is_exp then "expired"
         elif $is_over then "quota_exceeded"
         else "active" end) as $new |
        select($old != $new) |
        "\(.listen_port)\t\($new)"
    ' "$LSB_DB_FILE")"

    [ -z "$changed_ports" ] && return 1

    db_mutate --arg today "$today" '
        .nodes = [
            .nodes[] |
            ((if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0)
              else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end) * (.rate_multiplier // 1.0)) as $billed |
            ((.expire_date // "") != "" and (.expire_date < $today)) as $is_exp |
            ((.quota_bytes // 0) > 0 and ($billed >= .quota_bytes)) as $is_over |
            if $is_exp then
                .status = "expired" | .status_reason = "已到期 (" + .expire_date + ")"
            elif $is_over then
                .status = "quota_exceeded" | .status_reason = "流量已达上限"
            elif (.status // "active") != "active" then
                .status = "active" | .status_reason = ""
            else . end
        ]
    ' || return 1

    local port st
    while IFS='	' read -r port st; do
        [ -z "$port" ] && continue
        if [ "$st" != "active" ]; then
            LSB_NEWLY_BLOCKED_PORTS="${LSB_NEWLY_BLOCKED_PORTS} ${port}"
        fi
    done <<EOF
$changed_ports
EOF
    return 0
}

quota_kill_blocked_ports() {
    local p
    for p in $LSB_NEWLY_BLOCKED_PORTS; do
        fw_kill_port_conns "$p"
    done
    LSB_NEWLY_BLOCKED_PORTS=""
}

quota_patrol_online_ips() {
    return 0
}

quota_run_cron() {
    [ ! -f "$LSB_DB_FILE" ] && return 0
    lsb_lock_acquire 10 || return 0
    trap 'lsb_lock_release' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    os_detect
    engine_manage_logs || true
    quota_sync_counters || true

    local need_apply=0
    if quota_process_monthly_resets; then
        need_apply=1
    fi
    if quota_evaluate_states; then
        need_apply=1
    fi

    # A list refresh alone must not restart sing-box or disconnect unrelated tenants.
    local cn_mode blk_cn_out cn_auto cn_ts now refresh_rules=0
    cn_mode="$(db_get '.security.cn_block_mode // "off"')"
    blk_cn_out="$(db_get 'if .security.block_cn_outbound == null then false else .security.block_cn_outbound end')"
    cn_auto="$(db_get 'if .security.cn_auto_update == null then true else .security.cn_auto_update end')"
    cn_ts="$(db_get '.security.cn_updated_at // 0')"
    cn_ts="$(norm_uint "$cn_ts" 2>/dev/null || echo 0)"
    now="$(date +%s)"
    if [ "$cn_auto" = "true" ] && { [ "$cn_mode" = "blacklist" ] || [ "$blk_cn_out" = "true" ]; }; then
        if [ $((now - cn_ts)) -gt 604800 ]; then
            if fw_update_cn_lists >/dev/null 2>&1 && [ "$need_apply" -eq 0 ]; then
                fw_apply >/dev/null 2>&1 || log_warn "大陆地址库已更新，防火墙应用失败。"
            fi
        fi
    fi

    if [ "$need_apply" -eq 1 ]; then
        engine_apply_all >/dev/null 2>&1 || true
        quota_kill_blocked_ports
    fi

    # Shared local rule-sets reload in place. Retry a failed weekly refresh at most hourly.
    if [ "$cn_auto" = "true" ] && jq -e --argjson now "$now" '
        any(.nodes[]?; .block_cn_outbound == true) and
        ($now - (.security.cn_rules_updated_at // 0) >= 604800) and
        ($now - (.security.cn_rules_attempt_at // 0) >= 3600)
    ' "$LSB_DB_FILE" >/dev/null; then
        db_mutate --argjson now "$now" '.security.cn_rules_attempt_at = $now' && refresh_rules=1
    fi

    lsb_lock_release
    trap - EXIT INT TERM
    # Do not keep a shared database lock across the two network downloads.
    if [ "$refresh_rules" -eq 1 ]; then
        engine_update_cn_rules >/dev/null || log_warn "节点出站规则刷新失败，稍后重试。"
    fi
}

quota_run_boot() {
    [ ! -f "$LSB_DB_FILE" ] && return 0
    lsb_lock_acquire 15 || return 0
    trap 'lsb_lock_release' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    os_detect
    if [ "$(db_get 'if .meta.lxc_tcp_tune == null then false else .meta.lxc_tcp_tune end' 2>/dev/null || echo "false")" = "true" ]; then
        os_apply_lxc_safe_tuning 1 || true
    fi
    fw_probe_caps 1

    # Only zero kernel counter baselines if table inet lsb does NOT already exist
    # (prevents double-counting if __boot is invoked while table is already loaded!)
    local table_exists=0
    if [ "$FW_BACKEND" = "nftables" ] && nft list table inet "$LSB_NFT_TABLE" >/dev/null 2>&1; then
        table_exists=1
    fi
    if [ "$table_exists" -eq 0 ]; then
        db_mutate '.nodes = [.nodes[] | .last_kernel_up = 0 | .last_kernel_down = 0]' >/dev/null 2>&1 || true
    fi

    quota_process_monthly_resets || true
    quota_evaluate_states || true
    engine_render_config >/dev/null 2>&1 || true
    fw_apply >/dev/null 2>&1 || true

    lsb_lock_release
    trap - EXIT INT TERM
}
