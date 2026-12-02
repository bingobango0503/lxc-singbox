#!/bin/sh
# lxc-singbox - quota.sh
# Periodic traffic sync, monthly billing reset, hard quota & expiry enforcement,
# online IP limit patrol, and boot-time recovery. Runs cleanly in <200ms with 0MB resident RAM.

# Sync current kernel nftables/iptables byte counters into db.json without losing or double-counting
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

# Perform monthly traffic reset for nodes whose reset_day (1-28) has arrived in the current YYYY-MM
quota_process_monthly_resets() {
    [ ! -f "$LSB_DB_FILE" ] && return 0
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

# Evaluate expiry dates and traffic quotas; mark status & return 0 if any state changed
quota_evaluate_states() {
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
    '

    # Kill existing conntrack flows on newly blocked ports
    local port st
    while IFS='	' read -r port st; do
        [ -z "$port" ] && continue
        if [ "$st" != "active" ]; then
            fw_kill_port_conns "$port"
        fi
    done <<EOF
$changed_ports
EOF
    return 0
}

# Real-time IP slot limiting is enforced directly in kernel nftables (`size N` dynamic sets).
# Keep this hook as a safe no-op for backward compatibility.
quota_patrol_online_ips() {
    return 0
}

# Entrypoint for periodic 5-minute cron task (`lsb __cron`)
quota_run_cron() {
    [ ! -f "$LSB_DB_FILE" ] && return 0
    lsb_lock_acquire 10 || return 0
    trap 'lsb_lock_release' EXIT INT TERM

    os_detect
    engine_trim_log
    quota_sync_counters || true

    local need_apply=0
    if quota_process_monthly_resets; then
        need_apply=1
    fi
    if quota_evaluate_states; then
        need_apply=1
    fi

    # Weekly CN IP auto-refresh (if enabled and > 7 days old)
    local cn_mode cn_auto cn_ts now
    cn_mode="$(db_get '.security.cn_block_mode // "off"')"
    cn_auto="$(db_get '.security.cn_auto_update // true')"
    cn_ts="$(db_get '.security.cn_updated_at // 0')"
    now="$(date +%s)"
    if [ "$cn_mode" = "blacklist" ] && [ "$cn_auto" = "true" ] && [ $((now - cn_ts)) -gt 604800 ]; then
        if fw_update_cn_lists >/dev/null 2>&1; then
            need_apply=1
        fi
    fi

    if [ "$need_apply" -eq 1 ]; then
        engine_apply_all >/dev/null 2>&1 || true
    fi

    quota_patrol_online_ips || true
    lsb_lock_release
    trap - EXIT INT TERM
}

# Entrypoint for boot-time restore (`lsb __boot`)
quota_run_boot() {
    [ ! -f "$LSB_DB_FILE" ] && return 0
    lsb_lock_acquire 15 || return 0
    trap 'lsb_lock_release' EXIT INT TERM

    os_detect
    if [ "$(db_get '.meta.lxc_tcp_tune // false' 2>/dev/null || echo "false")" = "true" ]; then
        os_apply_lxc_safe_tuning 1 || true
    fi
    fw_probe_caps 1
    # After reboot, kernel counters start at 0 while db.json holds persisted totals
    db_mutate '.nodes = [.nodes[] | .last_kernel_up = 0 | .last_kernel_down = 0]' >/dev/null 2>&1 || true
    quota_process_monthly_resets || true
    quota_evaluate_states || true
    engine_render_config >/dev/null 2>&1 || true
    fw_apply >/dev/null 2>&1 || true

    lsb_lock_release
    trap - EXIT INT TERM
}
