#!/bin/sh
# lxc-singbox - user_node.sh
# Unified tenant/node lifecycle management (1 node = 1 tenant/rental slot, IDs n01/n02/...),
# 64-bit safe traffic & oversell dashboard, transactional edits with rollback, and on-demand QR.

LSB_PROMPT_RES=""

un_parse_expire_input() {
    local inp="$1"
    local d=""
    case "$inp" in
        ""|"0"|"none"|"永久")
            echo ""
            return 0
            ;;
        +*)
            d="$(norm_uint "${inp#+}" 2>/dev/null || true)"
            if [ -n "$d" ] && [ "$d" -ge 1 ] && [ "$d" -le 36500 ]; then
                date_add_days "$d"
                return 0
            fi
            return 1
            ;;
        *[!0-9]*)
            if is_valid_date "$inp"; then
                echo "$inp"
                return 0
            fi
            return 1
            ;;
        *)
            # Pure positive integer (e.g. "30") treated identically to "+30" (30 days from today)
            d="$(norm_uint "$inp" 2>/dev/null || true)"
            if [ -n "$d" ] && [ "$d" -ge 1 ] && [ "$d" -le 36500 ]; then
                date_add_days "$d"
                return 0
            fi
            return 1
            ;;
    esac
}

un_print_host_quota_hint() {
    local sj host_q alloc unlim
    sj="$(db_oversell_stats_json)"
    host_q="$(printf '%s' "$sj" | jq -r '.host_monthly_quota_bytes')"
    alloc="$(printf '%s' "$sj" | jq -r '.allocated_quota_bytes')"
    unlim="$(printf '%s' "$sj" | jq -r '.unlimited_nodes')"

    if num_gt "$host_q" 0; then
        if num_le "$alloc" "$host_q"; then
            local rem
            rem="$(num_sub "$host_q" "$alloc")"
            printf '%s[流量参考] 服务器总流量: %s | 已分配: %s | 剩余未分配: %s' \
                "$C_CYAN" "$(format_bytes "$host_q")" "$(format_bytes "$alloc")" "$(format_bytes "$rem")"
        else
            local over pct
            over="$(num_sub "$alloc" "$host_q")"
            pct="$(LC_ALL=C awk -v a="$alloc" -v h="$host_q" 'BEGIN{ printf "%.1f", (a * 100.0) / h }')"
            printf '%s[流量参考] 服务器总流量: %s | 已分配: %s | 已超售: %s (超售率 %s%%)' \
                "$C_YELLOW" "$(format_bytes "$host_q")" "$(format_bytes "$alloc")" "$(format_bytes "$over")" "$pct"
        fi
        [ "${unlim:-0}" -gt 0 ] && printf ' (另有 %s 条不限流量节点)' "$unlim"
        printf '%s\n' "$C_RESET"
    else
        printf '%s[流量参考] 本机总流量未设置 | 当前节点已分配配额合计: %s (另有 %s 条不限流量节点)%s\n' \
            "$C_CYAN" "$(format_bytes "$alloc")" "$unlim" "$C_RESET"
    fi
}

un_print_host_bw_hint() {
    local sj hbw abw
    sj="$(db_oversell_stats_json)"
    hbw="$(printf '%s' "$sj" | jq -r '.host_bandwidth_mbps')"
    abw="$(printf '%s' "$sj" | jq -r '.allocated_speed_mbps')"
    if [ "${hbw:-0}" -gt 0 ]; then
        printf '%s[带宽参考] 服务器总带宽: %s Mbps | 现有节点限速合计: %s Mbps%s\n' \
            "$C_CYAN" "$hbw" "$abw" "$C_RESET"
    fi
}

un_print_host_port_hint() {
    local sj max_p used_p
    sj="$(db_oversell_stats_json)"
    max_p="$(printf '%s' "$sj" | jq -r '.max_port_mappings')"
    used_p="$(printf '%s' "$sj" | jq -r '.node_total')"
    if [ "${max_p:-0}" -gt 0 ]; then
        local rem=$((max_p - used_p))
        if [ "$rem" -gt 0 ]; then
            printf '%s[端口参考] 可用端口映射: 已建 %s / %s 个（剩余 %s 个）%s\n' \
                "$C_CYAN" "$used_p" "$max_p" "$rem" "$C_RESET"
        else
            printf '%s[端口提醒] 节点数已达设定的可用端口映射上限 (%s / %s)，请确认面板仍有空余端口可映射！%s\n' \
                "$C_YELLOW" "$used_p" "$max_p" "$C_RESET"
        fi
    fi
}

# Check if port is safe to bind (not SSH port, not used by another node, not bound on host)
un_validate_new_listen_port() {
    local port="$1"
    local old_port="${2:-}"
    if ! is_valid_port "$port"; then
        log_err "端口必须在 1-65535 之间。"
        return 1
    fi
    local p
    p="$(norm_uint "$port")"
    if jq -e --argjson p "$p" '.security.ssh_ports[]? | select(. == $p)' "$LSB_DB_FILE" >/dev/null 2>&1; then
        log_err "端口 ${p} 是当前 SSH 管理端口，禁止用作代理端口（防误锁）！"
        return 1
    fi
    if [ "$p" != "$old_port" ]; then
        if jq -e --argjson p "$p" '.nodes[]? | select(.listen_port == $p)' "$LSB_DB_FILE" >/dev/null 2>&1; then
            log_err "端口 ${p} 已被现有节点占用，请更换。"
            return 1
        fi
        if os_port_in_use "$p"; then
            log_err "端口 ${p} 已被本机其他进程占用，请更换。"
            return 1
        fi
    fi
    return 0
}

un_prompt_max_conns() {
    local cur="${1:-0}"
    local in_val="" norm=""
    printf '\n%s[说明] 最大并发连接数 = 此节点同一时刻允许打开的连接总条数。%s\n' "$C_CYAN" "$C_RESET"
    printf '%s       注意：正常浏览一个网页或刷视频会同时开启 20~80 条连接，填 1 会导致打不开网页！%s\n' "$C_CYAN" "$C_RESET"
    printf '%s       个人日常建议 100~200，或填 0（不限制）；如只想限制“几个人同时用”，请看下一项。%s\n' "$C_CYAN" "$C_RESET"
    while true; do
        prompt_input in_val "最大并发连接数（0=不限制，推荐 0 或 100）" "$cur" || return 1
        norm="$(norm_uint "$in_val" 2>/dev/null || true)"
        if [ -z "$norm" ]; then
            log_err "请输入非负整数（如 0 或 100），请重新输入。"
            continue
        fi
        in_val="$norm"
        if [ "$in_val" -ge 1 ] && [ "$in_val" -le 15 ]; then
            printf '%s[提醒] 你输入了 %s 条并发连接，数值过小会导致网页/视频频繁断流打不开！%s\n' "$C_YELLOW" "$in_val" "$C_RESET"
            if confirm_yn "是否改为 0（不限制并发连接数，仅用下一项限制在线设备/IP数）？" "y"; then
                in_val="0"
            fi
        fi
        break
    done
    LSB_PROMPT_RES="$in_val"
    return 0
}

un_prompt_max_ips() {
    local cur="${1:-0}"
    local in_val="" norm=""
    printf '\n%s[说明] 同时在线独立 IP 数（仅针对「当前这一条节点」独立生效，绝不影响机主或其他租户的节点！）%s\n' "$C_CYAN" "$C_RESET"
    printf '%s       原理：仅统计通过认证并产生真实代理回包 (>128B) 的客户端 IP，完全免疫全网端口扫描与 ping.pe 测速占位；%s\n' "$C_CYAN" "$C_RESET"
    printf '%s             超出名额的第 N+1 个 IP 立即拦截回包；断开约 45 秒释放。注意：如用多出口中转/机场链式代理请放宽或填 0。%s\n' "$C_CYAN" "$C_RESET"
    while true; do
        prompt_input in_val "当前节点最多允许同时在线的独立 IP 数（0=不限制）" "$cur" || return 1
        norm="$(norm_uint "$in_val" 2>/dev/null || true)"
        if [ -z "$norm" ]; then
            log_err "请输入非负整数（如 0、1、3），请重新输入。"
            continue
        fi
        in_val="$norm"
        break
    done
    LSB_PROMPT_RES="$in_val"
    return 0
}

node_list_table() {
    quota_sync_counters >/dev/null 2>&1 || true
    local cnt
    cnt="$(db_get '.nodes | length')"
    printf '\n%s=== 节点 / 租户列表 (共 %s 条) ===%s\n' "$C_BOLD" "$cnt" "$C_RESET"
    if [ "${cnt:-0}" -eq 0 ]; then
        printf '  (暂无节点，请选择「1) 新增节点」创建第一条协议)\n'
        return 0
    fi

    printf '%s%s %s %s %s %s %s %s %s%s\n' "$C_CYAN" \
        "$(pad_right "ID" 5)" \
        "$(pad_right "协议" 13)" \
        "$(pad_right "端口" 11)" \
        "$(pad_right "状态" 6)" \
        "$(pad_right "计费流量 / 上限" 21)" \
        "$(pad_right "限速/并发/IP" 13)" \
        "$(pad_right "到期日" 11)" \
        "$(pad_right "仅本机备注" 20)" \
        "$C_RESET"
    hr

    local rows
    rows="$(jq -r '
        .nodes[]? |
        ((if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0)
          else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end) * (.rate_multiplier // 1.0) | floor) as $billed |
        (if (.enabled != true) then "停用"
         elif (.status // "active") == "expired" then "到期"
         elif (.status // "active") == "quota_exceeded" then "超量"
         else "正常" end) as $st |
        [
            .id,
            .protocol,
            (.listen_port | tostring),
            ((.public_port // .listen_port) | tostring),
            $st,
            ($billed | tostring),
            ((.quota_bytes // 0) | tostring),
            ((.speed_limit_mbps // 0) | tostring),
            ((.max_conns // 0) | tostring),
            ((.max_ips // 0) | tostring),
            (if (.expire_date // "") == "" then "永久" else .expire_date end),
            (if (.local_note // "") == "" then "-" else .local_note end)
        ] | join("\t")
    ' "$LSB_DB_FILE")"

    local nid proto lport pport st billed quota spd mconn mip exp note port_s traf_s lim_s
    while IFS='	' read -r nid proto lport pport st billed quota spd mconn mip exp note; do
        [ -z "$nid" ] && continue
        if [ "$lport" = "$pport" ]; then
            port_s="$lport"
        else
            port_s="${lport}->${pport}"
        fi
        if num_gt "$quota" 0; then
            traf_s="$(format_bytes "$billed")/$(format_bytes "$quota")"
        else
            traf_s="$(format_bytes "$billed")/不限"
        fi
        lim_s="$( [ "$spd" -gt 0 ] && echo "${spd}M" || echo "-" )/$( [ "$mconn" -gt 0 ] && echo "$mconn" || echo "-" )/$( [ "$mip" -gt 0 ] && echo "$mip" || echo "-" )"

        printf '%s %s %s %s %s %s %s %s\n' \
            "$(pad_right "$nid" 5)" \
            "$(pad_right "$(proto_label "$proto")" 13)" \
            "$(pad_right "$port_s" 11)" \
            "$(pad_right "$st" 6)" \
            "$(pad_right "$traf_s" 21)" \
            "$(pad_right "$lim_s" 13)" \
            "$(pad_right "$exp" 11)" \
            "$(pad_right "$note" 20)"
    done <<EOF
$rows
EOF
}

user_list_table() {
    node_list_table
}

node_add_interactive() {
    if [ ! -x "$LSB_SINGBOX_BIN" ]; then
        log_err "sing-box 内核尚未安装，请先在「内核与脚本维护」中安装内核。"
        return 1
    fi

    un_print_host_port_hint
    proto_print_choices

    local pchoice="" proto="" opt=""
    printf '\n'
    while true; do
        prompt_input pchoice "请输入协议编号 [1-7]（输入 0 取消）" "1" || return 0
        case "$pchoice" in
            0|q|Q) return 0 ;;
            1) proto="vless-reality"; break ;;
            2) proto="ss-2022"; break ;;
            3) proto="hysteria2"; break ;;
            4) proto="tuic"; break ;;
            5) proto="anytls"; break ;;
            6) proto="trojan"; break ;;
            7) proto="socks5"; break ;;
            *) log_err "无效协议编号，请输入 1-7（或输入 0 取消）。" ;;
        esac
    done

    if [ "$proto" = "vless-reality" ]; then
        proto_pick_reality_sni "www.microsoft.com" || return 0
        opt="$LSB_PICKED_SNI"
    elif [ "$proto" = "ss-2022" ]; then
        printf '\n%s请选择 Shadowsocks 加密方式：%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) aes-128-gcm                    %s— 经典 AEAD（老客户端兼容）%s\n' "$C_CYAN" "$C_RESET"
        printf '  2) aes-256-gcm                    %s— 经典 AEAD-256（兼容性极广）%s\n' "$C_CYAN" "$C_RESET"
        printf '  3) chacha20-ietf-poly1305         %s— 经典 ChaCha20（无 AES-NI 硬件加速适用）%s\n' "$C_CYAN" "$C_RESET"
        printf '  4) 2022-blake3-aes-128-gcm        %s— 新一代 SS-2022（16字节密钥，轻量高速）%s\n' "$C_CYAN" "$C_RESET"
        printf '  5) 2022-blake3-aes-256-gcm        %s— 新一代 SS-2022 256位强加密（32字节密钥，推荐）%s\n' "$C_GREEN" "$C_RESET"
        printf '  6) 2022-blake3-chacha20-poly1305  %s— 新一代 SS-2022 ChaCha20（32字节密钥，无 AES-NI 推荐）%s\n' "$C_CYAN" "$C_RESET"
        local mc=""
        while true; do
            prompt_input mc "请选择加密方式 [1-6]" "5" || return 0
            case "$mc" in
                1) opt="aes-128-gcm"; break ;;
                2) opt="aes-256-gcm"; break ;;
                3) opt="chacha20-ietf-poly1305"; break ;;
                4) opt="2022-blake3-aes-128-gcm"; break ;;
                5) opt="2022-blake3-aes-256-gcm"; break ;;
                6) opt="2022-blake3-chacha20-poly1305"; break ;;
                *) log_err "无效编号，请输入 1-6。" ;;
            esac
        done
    fi

    local def_port lport pport
    def_port="$(os_pick_high_port)"
    printf '\n%s[端口提示] %s%s\n' "$C_YELLOW" "$(proto_port_mapping_hint "$proto")" "$C_RESET"
    printf '%s           （若供应商面板的外网映射端口与监听端口不同，创建后可在「编辑节点」中单独修改外网端口）%s\n' "$C_CYAN" "$C_RESET"
    while true; do
        prompt_input lport "监听端口（自动随机高位端口，直接回车即可）" "$def_port" || return 0
        if un_validate_new_listen_port "$lport" ""; then
            lport="$(norm_uint "$lport")"
            break
        fi
    done
    pport="$lport"

    local local_note="" def_pub pub_name=""
    printf '\n'
    prompt_input local_note "租户 / 节点本机备注（仅管理员本机可见，如 老王-月付10元 / 自用，绝不写入链接）" "" || return 0
    def_pub="$(proto_default_prefix "$proto")-${pport}"
    prompt_input pub_name "对外节点名称（仅用于分享链接 #名称，回车使用默认）" "$def_pub" || return 0

    local quota_gb="0" quota_bytes=0 bmode_c="1" bmode="both" mult="1.0" def_rday reset_day="0" norm_tmp=""
    printf '\n'
    un_print_host_quota_hint
    while true; do
        prompt_input quota_gb "流量上限 GB（输入 0 表示不限制，例如 100）" "0" || return 0
        norm_tmp="$(norm_float "$quota_gb" 2>/dev/null || true)"
        if [ -n "$norm_tmp" ]; then
            quota_gb="$norm_tmp"
            break
        fi
        log_err "流量上限必须为非负数字（如 0、100、50.5），请重新输入。"
    done
    quota_bytes="$(gb_to_bytes "$quota_gb")"

    def_rday="$(db_get '.meta.host_reset_day // 0')"
    if num_gt "$quota_bytes" 0; then
        printf '计费方向：1) 双向计费(上行+下行)  2) 仅出站/下行计费\n'
        while true; do
            prompt_input bmode_c "请选择计费方向 [1-2]" "1" || return 0
            case "$bmode_c" in
                1) bmode="both"; break ;;
                2) bmode="out_only"; break ;;
                *) log_err "请输入 1 或 2。" ;;
            esac
        done

        while true; do
            prompt_input mult "计费倍率（默认 1.0，例如 0.5 / 1.5 / 2.0）" "1.0" || return 0
            norm_tmp="$(norm_float "$mult" 2>/dev/null || true)"
            if [ -n "$norm_tmp" ] && is_positive_float "$norm_tmp"; then
                mult="$norm_tmp"
                break
            fi
            log_err "计费倍率必须为大于 0 的数字（如 1.0 或 1.5），请重新输入。"
        done

        while true; do
            prompt_input reset_day "每月流量重置日（1-28，输入 0 表示不自动月结重置）" "$def_rday" || return 0
            norm_tmp="$(norm_uint "$reset_day" 2>/dev/null || true)"
            if [ -n "$norm_tmp" ] && [ "$norm_tmp" -le 28 ]; then
                reset_day="$norm_tmp"
                break
            fi
            log_err "重置日必须为 0-28 的整数，请重新输入。"
        done
    fi

    local speed_mbps="0" max_conns="0" max_ips="0"
    printf '\n'
    un_print_host_bw_hint
    while true; do
        prompt_input speed_mbps "速率上限 Mbps（0 表示不限速，例如 50）" "0" || return 0
        norm_tmp="$(norm_uint "$speed_mbps" 2>/dev/null || true)"
        if [ -n "$norm_tmp" ]; then
            speed_mbps="$norm_tmp"
            break
        fi
        log_err "速率上限必须为非负整数（如 0 或 50），请重新输入。"
    done

    un_prompt_max_conns "0" || return 0
    max_conns="$LSB_PROMPT_RES"

    un_prompt_max_ips "0" || return 0
    max_ips="$LSB_PROMPT_RES"

    local exp_in="" exp_date=""
    printf '\n'
    while true; do
        prompt_input exp_in "到期日（格式 YYYY-MM-DD 或天数如 30 / +30，直接回车=永久）" "" || return 0
        if exp_date="$(un_parse_expire_input "$exp_in")"; then
            break
        fi
        log_err "日期格式无效，请输入 YYYY-MM-DD、天数（如 30 或 +30），或直接回车设为永久。"
    done

    # If created before this month's reset_day, leave last_reset_ym empty so current month resets on schedule!
    local params_json nid now ym dom snap
    params_json="$(proto_gen_params_json "$proto" "$opt")" || return 1
    nid="$(db_next_id nodes n)"
    now="$(date +%s)"
    dom="$(today_dom)"
    if [ "$reset_day" -gt 0 ] && [ "$dom" -lt "$reset_day" ]; then
        ym=""
    else
        ym="$(today_ym)"
    fi

    lsb_lock_acquire 15 || return 1
    snap="$(db_snapshot_create)" || { lsb_lock_release; return 1; }
    if ! db_mutate \
        --arg id "$nid" \
        --arg proto "$proto" \
        --argjson lp "$lport" \
        --argjson pp "$pport" \
        --arg pname "$pub_name" \
        --arg lnote "$local_note" \
        --arg exp "$exp_date" \
        --argjson rday "$reset_day" \
        --arg rym "$ym" \
        --argjson qbytes "$quota_bytes" \
        --arg bmode "$bmode" \
        --argjson mult "$mult" \
        --argjson spd "$speed_mbps" \
        --argjson mconn "$max_conns" \
        --argjson mip "$max_ips" \
        --argjson now "$now" \
        --argjson params "$params_json" \
        '.nodes += [{
            id: $id,
            protocol: $proto,
            listen_port: $lp,
            public_port: $pp,
            public_name: $pname,
            local_note: $lnote,
            enabled: true,
            status: "active",
            status_reason: "",
            created_at: $now,
            expire_date: $exp,
            reset_day: $rday,
            last_reset_ym: $rym,
            quota_bytes: $qbytes,
            billing_mode: $bmode,
            rate_multiplier: $mult,
            used_up_bytes: 0,
            used_down_bytes: 0,
            last_kernel_up: 0,
            last_kernel_down: 0,
            speed_limit_mbps: $spd,
            max_conns: $mconn,
            max_ips: $mip,
            params: $params
        }]'; then
        db_snapshot_restore "$snap"
        lsb_lock_release
        return 1
    fi

    if ! engine_apply_all; then
        log_err "应用节点配置失败，正在回滚数据库..."
        db_snapshot_restore "$snap"
        engine_apply_all >/dev/null 2>&1 || true
        lsb_lock_release
        return 1
    fi
    db_snapshot_discard "$snap"
    lsb_lock_release

    local uri
    uri="$(proto_build_uri "$nid")"
    printf '\n%s[节点创建成功]%s ID: %s | 协议: %s | 端口: %s | 到期: %s\n' \
        "$C_GREEN" "$C_RESET" "$nid" "$(proto_label "$proto")" "$lport" "${exp_date:-永久}"
    [ -n "$local_note" ] && printf '%s仅本机备注: %s（绝不包含在下方链接中）%s\n' "$C_CYAN" "$local_note" "$C_RESET"
    printf '\n%s节点分享链接：%s\n%s\n\n' "$C_BOLD" "$C_RESET" "$uri"
    if [ "${LSB_IS_LXC:-1}" -eq 1 ]; then
        printf '%s[端口映射提醒] 端口 %s；%s%s\n' \
            "$C_YELLOW" "$lport" "$(proto_port_mapping_hint "$proto")" "$C_RESET"
    else
        printf '%s[端口放行提醒] 端口 %s；%s（独立公网 KVM 若有云安全组请同步放行）%s\n' \
            "$C_YELLOW" "$lport" "$(proto_port_mapping_hint "$proto")" "$C_RESET"
        local hfw=""
        hfw="$(os_detect_host_firewall 2>/dev/null || true)"
        if [ "$hfw" = "ufw" ]; then
            printf '%s[宿主防火墙提醒] 检测到 ufw 正在运行，如客户端连不上请执行: ufw allow %s%s\n' "$C_YELLOW" "$lport" "$C_RESET"
        elif [ "$hfw" = "firewalld" ]; then
            printf '%s[宿主防火墙提醒] 检测到 firewalld 正在运行，如客户端连不上请放行端口 %s%s\n' "$C_YELLOW" "$lport" "$C_RESET"
        fi
    fi
}

# Helper: transactional edit with auto-rollback if engine_apply_all fails
un_apply_or_rollback() {
    local snap="$1"
    local ok_msg="$2"
    if engine_apply_all; then
        quota_kill_blocked_ports
        db_snapshot_discard "$snap"
        log_ok "$ok_msg"
        return 0
    else
        log_err "应用配置失败，已自动回滚至修改前状态！"
        db_snapshot_restore "$snap"
        engine_apply_all >/dev/null 2>&1 || true
        return 1
    fi
}

un_parse_blocked_ports() {
    jq -cen --arg input "$1" '
        if $input == "0" then []
        else $input | split(",") | map(
            gsub("^\\s+|\\s+$"; "") |
            if test("^[0-9]{1,5}$") and (tonumber >= 1 and tonumber <= 65535)
            then tonumber else error("invalid port") end
        ) | unique | select(length > 0) end
    ' 2>/dev/null
}

# Stage outbound policy for the next normal start. Never restart the shared process
# or clear the firewall just to edit a tenant's sing-box routes.
node_save_access() {
    local nid="$1" key="$2" value="$3" snap rc=1
    case "$key" in
        allow_cn_inbound) ;;
        block_cn_outbound|blocked_ports)
            [ -x "$LSB_SINGBOX_BIN" ] || { log_err "请先安装 sing-box，以便预检节点策略。"; return 1; }
            ;;
        *) return 1 ;;
    esac
    if [ "$key" = "block_cn_outbound" ] && [ "$value" = "true" ] &&
        ! engine_cn_rules_valid "$LSB_GEO_DIR"; then
        engine_update_cn_rules || return 1
    fi

    lsb_lock_acquire 15 || return 1
    snap="$(db_snapshot_create)" || { lsb_lock_release; return 1; }
    if db_mutate --arg id "$nid" --arg k "$key" --argjson v "$value" '
        if ([.nodes[] | select(.id == $id)] | length) != 1 then error("unknown node")
        elif $k == "allow_cn_inbound" and $v and .security.cn_block_mode != "blacklist"
            then error("not in blacklist mode")
        else (.nodes[] | select(.id == $id))[$k] = $v end
    '; then
        if [ "$key" = "allow_cn_inbound" ]; then
            if [ "$(db_get '.security.cn_block_mode')" != "blacklist" ] || fw_apply_cn_exceptions; then
                log_ok "已更新 ${nid} 的大陆入站例外，全局入站模式未改变。"
                rc=0
            fi
        elif engine_render_config; then
            log_ok "${nid} 出站策略已通过预检并保存，下次启动 sing-box 生效。"
            log_info "本次未重启服务。如需手动生效，请在维护时段使用 6 → 2，重启会中断所有节点的连接。"
            rc=0
        fi
    fi
    if [ "$rc" -eq 0 ]; then
        db_snapshot_discard "$snap"
    else
        db_snapshot_restore "$snap"
        log_err "节点策略更新失败，已还原数据库。"
    fi
    lsb_lock_release
    return "$rc"
}

node_edit_access() {
    local nid="$1" mode allow block ports ch="" input="" value
    mode="$(db_get '.security.cn_block_mode // "off"')"
    allow="$(db_get --arg id "$nid" '.nodes[] | select(.id == $id) | .allow_cn_inbound == true')"
    block="$(db_get --arg id "$nid" '.nodes[] | select(.id == $id) | .block_cn_outbound == true')"
    ports="$(db_get --arg id "$nid" '.nodes[] | select(.id == $id) | (.blocked_ports // []) | join(",")')"
    printf '\n%s=== %s 访问控制（已保存配置）===%s\n' "$C_BOLD" "$nid" "$C_RESET"
    case "$mode" in
        off) printf '  入站地区限制已关闭，允许大陆客户端连入。\n' ;;
        whitelist) printf '  全局仅允许白名单中转，本节点的入站例外不生效。\n' ;;
        blacklist) printf '  全局已屏蔽大陆直连，选项 3 可单独放行本节点。\n' ;;
    esac
    if [ "$(db_get '.security.block_cn_outbound == true')" = "true" ]; then
        printf '  全局大陆 IP 出站限制已配置，关闭节点限制不会取消全局限制。\n'
    fi
    printf '  1) %s大陆网站及 IP 出站限制（IPv4 / IPv6）\n' "$( [ "$block" = true ] && echo 关闭 || echo 开启 )"
    printf '  2) 设置禁用的出站目标端口（TCP / UDP，当前 %s）\n' "${ports:-无}"
    printf '  3) %s本节点的大陆入站黑名单例外\n' "$( [ "$allow" = true ] && echo 取消 || echo 添加 )"
    printf '  0) 返回\n'
    printf '  选项 1、2 在 sing-box 下次启动时生效，不自动重启。\n'
    prompt_input ch "请选择" "0" || return 0
    case "$ch" in
        1)
            value=true
            if [ "$block" = true ]; then
                value=false
            else
                printf '  首次启用需下载 SagerNet 大陆域名和 IP 规则，仅按代理请求的目标匹配。\n'
            fi
            confirm_yn "确定修改 ${nid} 的大陆出站限制？" n || return 0
            node_save_access "$nid" block_cn_outbound "$value"
            ;;
        2)
            prompt_input input "用英文逗号分隔端口，如 25,465,587（0 清空）" "${ports:-0}" || return 0
            value="$(un_parse_blocked_ports "$input")" || { log_err "请输入 1–65535 的整数端口列表或 0。"; return 1; }
            confirm_yn "确定将 ${nid} 的禁用出站端口设为 ${value}？" n || return 0
            node_save_access "$nid" blocked_ports "$value"
            ;;
        3)
            value=true
            if [ "$allow" = true ]; then
                value=false
            elif [ "$mode" != "blacklist" ]; then
                log_warn "仅在全局入站黑名单模式下需要设置例外。"
                return 0
            fi
            if [ "$mode" = "blacklist" ]; then
                fw_probe_caps 0
                if [ "$FW_BACKEND" = none ]; then
                    log_warn "当前无防火墙权限，无法管理入站黑名单例外。"
                    return 1
                fi
                log_warn "入站例外立即生效。请先确认所需的出站限制已生效。"
                if [ "$(fw_cn_exception_method)" = rebuild ]; then
                    log_warn "当前规则需重建防火墙，临时 IP 槽和丢包统计将清零。"
                fi
            fi
            confirm_yn "确定修改 ${nid} 的大陆入站例外？" n || return 0
            node_save_access "$nid" allow_cn_inbound "$value"
            ;;
    esac
}

node_manage_single() {
    node_list_table
    local cnt
    cnt="$(db_get '.nodes | length')"
    [ "${cnt:-0}" -eq 0 ] && return 0

    local raw_in="" nid=""
    printf '\n'
    while true; do
        prompt_input raw_in "请输入要管理的节点 ID（如 n01 或直接输数字 1，回车返回）" "" || return 0
        [ -z "$raw_in" ] && return 0
        nid="$(db_resolve_node_id "$raw_in" 2>/dev/null || true)"
        if [ -n "$nid" ]; then
            break
        fi
        log_err "未找到节点: ${raw_in}，请重新输入（直接回车返回）。"
    done

    while true; do
        quota_sync_counters >/dev/null 2>&1 || true
        local nj proto lport pport pname lnote enabled status reason exp qbytes bmode mult up down billed spd mconn mip rday
        nj="$(jq -c --arg id "$nid" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE")"
        [ -z "$nj" ] && return 0

        proto="$(printf '%s' "$nj" | jq -r '.protocol')"
        lport="$(printf '%s' "$nj" | jq -r '.listen_port')"
        pport="$(printf '%s' "$nj" | jq -r '.public_port // .listen_port')"
        pname="$(printf '%s' "$nj" | jq -r '.public_name')"
        lnote="$(printf '%s' "$nj" | jq -r 'if (.local_note // "") == "" then "-" else .local_note end')"
        enabled="$(printf '%s' "$nj" | jq -r '.enabled')"
        status="$(printf '%s' "$nj" | jq -r '.status // "active"')"
        reason="$(printf '%s' "$nj" | jq -r '.status_reason // ""')"
        exp="$(printf '%s' "$nj" | jq -r '.expire_date // ""')"
        qbytes="$(printf '%s' "$nj" | jq -r '.quota_bytes // 0')"
        bmode="$(printf '%s' "$nj" | jq -r '.billing_mode // "both"')"
        mult="$(printf '%s' "$nj" | jq -r '.rate_multiplier // 1.0')"
        up="$(printf '%s' "$nj" | jq -r '.used_up_bytes // 0')"
        down="$(printf '%s' "$nj" | jq -r '.used_down_bytes // 0')"
        billed="$(printf '%s' "$nj" | jq -r '((if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0) else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end) * (.rate_multiplier // 1.0)) | floor')"
        spd="$(printf '%s' "$nj" | jq -r '.speed_limit_mbps // 0')"
        mconn="$(printf '%s' "$nj" | jq -r '.max_conns // 0')"
        mip="$(printf '%s' "$nj" | jq -r '.max_ips // 0')"
        rday="$(printf '%s' "$nj" | jq -r '.reset_day // 0')"

        printf '\n%s=== 节点 / 租户详情: %s (%s) ===%s\n' "$C_BOLD" "$nid" "$(proto_label "$proto")" "$C_RESET"
        printf '本机备注  : %s  (对外名称: %s)\n' "$lnote" "$pname"
        if [ "$lport" = "$pport" ]; then
            printf '监听端口  : %s   状态: %s %s\n' "$lport" "$( [ "$enabled" = "true" ] && echo "$status" || echo "手动停用" )" "${reason:+(${reason})}"
        else
            printf '端口映射  : 内网 %s -> 外网 %s   状态: %s %s\n' "$lport" "$pport" "$( [ "$enabled" = "true" ] && echo "$status" || echo "手动停用" )" "${reason:+(${reason})}"
        fi
        if [ "$proto" = "vless-reality" ]; then
            printf '伪装域名  : %s\n' "$(printf '%s' "$nj" | jq -r '.params.sni // "-"')"
        elif [ "$proto" = "ss-2022" ]; then
            printf '加密方式  : %s\n' "$(printf '%s' "$nj" | jq -r '.params.method // "-"')"
        fi
        printf '流量详情  : ↑%s / ↓%s | 计费(%s x%s): %s / %s  %s\n' \
            "$(format_bytes "$up")" "$(format_bytes "$down")" \
            "$( [ "$bmode" = "out_only" ] && echo "仅出站" || echo "双向" )" "$mult" \
            "$(format_bytes "$billed")" "$( num_gt "$qbytes" 0 && format_bytes "$qbytes" || echo "不限" )" \
            "$(progress_bar "$billed" "$qbytes" 12)"
        printf '限控策略  : 限速 %s | 并发连接 %s | 在线IP %s | 到期日 %s | 月重置日 %s\n' \
            "$( [ "$spd" -gt 0 ] && echo "${spd}Mbps" || echo "不限" )" \
            "$( [ "$mconn" -gt 0 ] && echo "$mconn" || echo "不限" )" \
            "$( [ "$mip" -gt 0 ] && echo "$mip" || echo "不限" )" \
            "${exp:-永久}" "$( [ "$rday" -gt 0 ] && echo "每月${rday}日" || echo "关闭" )"
        hr
        printf '  1) 查看分享链接               2) 修改本机备注 / 对外名称\n'
        printf '  3) 修改端口 / 外网NAT映射端口  4) 修改流量上限 / 倍率 / 重置日\n'
        printf '  5) 修改速率上限 (Mbps)        6) 修改并发连接数 / 最大在线 IP 数\n'
        printf '  7) 续期 / 修改到期日          8) %s本节点\n' "$( [ "$enabled" = "true" ] && echo "停用" || echo "启用" )"
        printf '  9) 重置已用流量              10) 重置密码 / UUID / 密钥\n'
        printf ' 11) 查看当前实时在线来源 IP    12) 删除本节点\n'
        [ "$proto" = "vless-reality" ] && printf ' 13) 更换 Reality 伪装域名 (自动测速 Top 10)\n'
        printf ' 14) 访问控制（禁止访问大陆网站 / 禁用目标端口 / 允许大陆连入）\n'
        printf '  0) 返回\n'

        local act="" snap=""
        prompt_input act "请选择" "0" || return 0
        case "$act" in
            1)
                printf '\n%s分享链接：%s\n%s\n' "$C_BOLD" "$C_RESET" "$(proto_build_uri "$nid")"
                press_any_key
                ;;
            2)
                local cur_ln="" new_ln="" new_pn=""
                [ "$lnote" != "-" ] && cur_ln="$lnote"
                prompt_input new_ln "新的仅本机可见备注（输入 clear 清空备注）" "$cur_ln" || continue
                [ "$new_ln" = "clear" ] && new_ln=""
                prompt_input new_pn "新的对外名称（用于分享链接 #名称）" "$pname" || continue
                if db_mutate --arg id "$nid" --arg ln "$new_ln" --arg pn "$new_pn" \
                    '(.nodes[] | select(.id == $id)) |= (.local_note = $ln | .public_name = $pn)'; then
                    log_ok "已更新备注与对外名称。"
                fi
                ;;
            3)
                local nlp="" npp="" _cancel=0
                while true; do
                    prompt_input nlp "新的监听端口（输入 q 取消）" "$lport" || { _cancel=1; break; }
                    case "$nlp" in q|Q) _cancel=1; break ;; esac
                    if un_validate_new_listen_port "$nlp" "$lport"; then
                        nlp="$(norm_uint "$nlp")"
                        break
                    fi
                done
                [ "$_cancel" -eq 1 ] && continue
                while true; do
                    prompt_input npp "外网 NAT 映射端口（与监听端口一致直接回车，输入 q 取消）" "$nlp" || { _cancel=1; break; }
                    case "$npp" in q|Q) _cancel=1; break ;; esac
                    if is_valid_port "$npp"; then
                        npp="$(norm_uint "$npp")"
                        break
                    fi
                    log_err "外网端口号无效（需为 1-65535），请重新输入。"
                done
                [ "$_cancel" -eq 1 ] && continue
                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg id "$nid" --argjson lp "$nlp" --argjson pp "$npp" \
                    '(.nodes[] | select(.id == $id)) |= (.listen_port = $lp | .public_port = $pp)'; then
                    un_apply_or_rollback "$snap" "端口已更新并生效。" && [ "$nlp" != "$lport" ] && fw_kill_port_conns "$lport"
                else
                    db_snapshot_discard "$snap"
                fi
                ;;
            4)
                local qgb="" qb bm_c="" bm nm="" nr="" _tmp="" _cancel=0
                un_print_host_quota_hint
                while true; do
                    prompt_input qgb "新的流量上限 GB（0=不限，输入 q 取消）" "$(LC_ALL=C awk -v b="$qbytes" 'BEGIN{printf "%.2f", b/1073741824}')" || { _cancel=1; break; }
                    case "$qgb" in q|Q) _cancel=1; break ;; esac
                    _tmp="$(norm_float "$qgb" 2>/dev/null || true)"
                    if [ -n "$_tmp" ]; then
                        qgb="$_tmp"
                        break
                    fi
                    log_err "流量上限必须为非负数字，请重新输入。"
                done
                [ "$_cancel" -eq 1 ] && continue
                qb="$(gb_to_bytes "$qgb")"
                printf '计费方向：1) 双向计费  2) 仅出站计费\n'
                while true; do
                    prompt_input bm_c "请选择 [1-2]" "$( [ "$bmode" = "out_only" ] && echo 2 || echo 1 )" || { _cancel=1; break; }
                    case "$bm_c" in
                        1) bm="both"; break ;;
                        2) bm="out_only"; break ;;
                        *) log_err "请输入 1 或 2。" ;;
                    esac
                done
                [ "$_cancel" -eq 1 ] && continue
                while true; do
                    prompt_input nm "计费倍率" "$mult" || { _cancel=1; break; }
                    _tmp="$(norm_float "$nm" 2>/dev/null || true)"
                    if [ -n "$_tmp" ] && is_positive_float "$_tmp"; then
                        nm="$_tmp"
                        break
                    fi
                    log_err "计费倍率必须为大于 0 的数字，请重新输入。"
                done
                [ "$_cancel" -eq 1 ] && continue
                while true; do
                    prompt_input nr "月结重置日 (1-28, 0=关闭)" "$rday" || { _cancel=1; break; }
                    _tmp="$(norm_uint "$nr" 2>/dev/null || true)"
                    if [ -n "$_tmp" ] && [ "$_tmp" -le 28 ]; then
                        nr="$_tmp"
                        break
                    fi
                    log_err "重置日必须为 0-28 的整数，请重新输入。"
                done
                [ "$_cancel" -eq 1 ] && continue

                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg id "$nid" --argjson qb "$qb" --arg bm "$bm" --argjson m "$nm" --argjson r "$nr" \
                    '(.nodes[] | select(.id == $id)) |= (.quota_bytes = $qb | .billing_mode = $bm | .rate_multiplier = $m | .reset_day = $r)'; then
                    quota_evaluate_states || true
                    un_apply_or_rollback "$snap" "流量策略已更新。"
                else
                    db_snapshot_discard "$snap"
                fi
                ;;
            5)
                local nspd="" _tmp="" _cancel=0
                un_print_host_bw_hint
                while true; do
                    prompt_input nspd "新的速率上限 Mbps（0=不限速，输入 q 取消）" "$spd" || { _cancel=1; break; }
                    case "$nspd" in q|Q) _cancel=1; break ;; esac
                    _tmp="$(norm_uint "$nspd" 2>/dev/null || true)"
                    if [ -n "$_tmp" ]; then
                        nspd="$_tmp"
                        break
                    fi
                    log_err "请输入非负整数（如 0 或 50），请重新输入。"
                done
                [ "$_cancel" -eq 1 ] && continue
                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg id "$nid" --argjson s "$nspd" '(.nodes[] | select(.id == $id)).speed_limit_mbps = $s'; then
                    un_apply_or_rollback "$snap" "速率上限已更新。"
                else
                    db_snapshot_discard "$snap"
                fi
                ;;
            6)
                local nmc nmi
                un_prompt_max_conns "$mconn" || continue
                nmc="$LSB_PROMPT_RES"
                un_prompt_max_ips "$mip" || continue
                nmi="$LSB_PROMPT_RES"
                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg id "$nid" --argjson c "$nmc" --argjson i "$nmi" \
                    '(.nodes[] | select(.id == $id)) |= (.max_conns = $c | .max_ips = $i)'; then
                    un_apply_or_rollback "$snap" "连接数与在线 IP 上限已更新。"
                else
                    db_snapshot_discard "$snap"
                fi
                ;;
            7)
                local nexp_in="" nexp="" _cancel=0
                while true; do
                    prompt_input nexp_in "新到期日（YYYY-MM-DD / 天数如 30 或 +30 / 输入 0 设为永久 / q 取消）" "$exp" || { _cancel=1; break; }
                    case "$nexp_in" in q|Q) _cancel=1; break ;; esac
                    if nexp="$(un_parse_expire_input "$nexp_in")"; then
                        break
                    fi
                    log_err "日期格式无效，请输入 YYYY-MM-DD、天数（如 30 或 +30）或 0（永久）。"
                done
                [ "$_cancel" -eq 1 ] && continue
                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg id "$nid" --arg e "$nexp" '(.nodes[] | select(.id == $id)).expire_date = $e'; then
                    quota_evaluate_states || true
                    un_apply_or_rollback "$snap" "到期日已更新为: ${nexp:-永久}。"
                else
                    db_snapshot_discard "$snap"
                fi
                ;;
            8)
                local next_en="true"
                [ "$enabled" = "true" ] && next_en="false"
                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg id "$nid" --argjson e "$next_en" '(.nodes[] | select(.id == $id)).enabled = $e'; then
                    if un_apply_or_rollback "$snap" "节点启停状态已更新。"; then
                        [ "$next_en" = "false" ] && fw_kill_port_conns "$lport"
                    fi
                else
                    db_snapshot_discard "$snap"
                fi
                ;;
            9)
                if confirm_yn "确定清零节点 ${nid} 的已用流量吗？" "n"; then
                    snap="$(db_snapshot_create)" || continue
                    if db_mutate --arg id "$nid" '(.nodes[] | select(.id == $id)) |= (.used_up_bytes = 0 | .used_down_bytes = 0)'; then
                        quota_evaluate_states || true
                        un_apply_or_rollback "$snap" "已清零流量并刷新限额。"
                    else
                        db_snapshot_discard "$snap"
                    fi
                fi
                ;;
            10)
                if confirm_yn "重置凭据后旧客户端链接将失效，确定重置吗？" "n"; then
                    local opt_keep="" np
                    [ "$proto" = "vless-reality" ] && opt_keep="$(printf '%s' "$nj" | jq -r '.params.sni')"
                    [ "$proto" = "ss-2022" ] && opt_keep="$(printf '%s' "$nj" | jq -r '.params.method')"
                    np="$(proto_gen_params_json "$proto" "$opt_keep")" || continue
                    snap="$(db_snapshot_create)" || continue
                    if db_mutate --arg id "$nid" --argjson p "$np" '(.nodes[] | select(.id == $id)).params = $p'; then
                        if un_apply_or_rollback "$snap" "凭据已重置，新链接如下："; then
                            proto_build_uri "$nid"
                            press_any_key
                        fi
                    else
                        db_snapshot_discard "$snap"
                    fi
                fi
                ;;
            11)
                printf '\n%s--- 节点 %s (端口 %s) 当前实时活跃来源 IP ---%s\n' "$C_CYAN" "$nid" "$lport" "$C_RESET"
                local ips ip_drops
                ips="$(fw_list_node_online_ips "$nid" "$lport")"
                if [ -z "$ips" ]; then
                    printf '  (当前未检测到活跃连接 IP)\n'
                else
                    printf '%s\n' "$ips" | awk '{ printf "  • %s\n", $1 }'
                fi
                if [ "${mip:-0}" -gt 0 ]; then
                    ip_drops="$(fw_get_counter_packets "cnt_${nid}_ipdrop" 2>/dev/null || echo 0)"
                    printf '%s  [统计] 最大IP数上限: %s | 累计超IP拦截包数: %s%s\n' "$C_CYAN" "$mip" "$ip_drops" "$C_RESET"
                fi
                press_any_key
                ;;
            12)
                if confirm_yn "确定删除节点 ${nid} (端口 ${lport}, 备注: ${lnote}) 吗？" "n"; then
                    snap="$(db_snapshot_create)" || continue
                    if db_mutate --arg id "$nid" '.nodes = [.nodes[] | select(.id != $id)]'; then
                        if un_apply_or_rollback "$snap" "节点 ${nid} 已删除。"; then
                            fw_kill_port_conns "$lport"
                            return 0
                        fi
                    else
                        db_snapshot_discard "$snap"
                    fi
                fi
                ;;
            13)
                if [ "$proto" = "vless-reality" ]; then
                    local cur_sni
                    cur_sni="$(printf '%s' "$nj" | jq -r '.params.sni // "www.microsoft.com"')"
                    proto_pick_reality_sni "$cur_sni" || continue
                    snap="$(db_snapshot_create)" || continue
                    if db_mutate --arg id "$nid" --arg sni "$LSB_PICKED_SNI" \
                        '(.nodes[] | select(.id == $id)).params.sni = $sni'; then
                        if un_apply_or_rollback "$snap" "已更换 Reality 伪装域名为 ${LSB_PICKED_SNI}，更新后链接："; then
                            proto_build_uri "$nid"
                            press_any_key
                        fi
                    else
                        db_snapshot_discard "$snap"
                    fi
                fi
                ;;
            14) node_edit_access "$nid"; press_any_key ;;
            0) return 0 ;;
        esac
    done
}

node_show_links_interactive() {
    node_list_table
    local cnt
    cnt="$(db_get '.nodes | length')"
    [ "${cnt:-0}" -eq 0 ] && return 0

    local pick="" nid=""
    printf '\n'
    prompt_input pick "输入节点 ID（如 n01 或数字 1）查看单条链接，或输入 all 导出全部（回车返回）" "" || return 0
    [ -z "$pick" ] && return 0

    printf '\n'
    if [ "$pick" = "all" ] || [ "$pick" = "ALL" ]; then
        for nid in $(db_get '.nodes[]?.id'); do
            local p ln
            p="$(jq -r --arg id "$nid" '.nodes[]? | select(.id == $id) | .protocol' "$LSB_DB_FILE")"
            ln="$(jq -r --arg id "$nid" '.nodes[]? | select(.id == $id) | if (.local_note // "") == "" then "-" else .local_note end' "$LSB_DB_FILE")"
            printf '%s# %s (%s) 本机备注: %s%s\n' "$C_CYAN" "$nid" "$(proto_label "$p")" "$ln" "$C_RESET"
            proto_build_uri "$nid"
            printf '\n'
        done
    else
        nid="$(db_resolve_node_id "$pick" 2>/dev/null || true)"
        if [ -n "$nid" ]; then
            proto_build_uri "$nid"
        else
            log_err "未找到节点: $pick"
        fi
    fi
}

node_qr_interactive() {
    node_list_table
    local cnt
    cnt="$(db_get '.nodes | length')"
    [ "${cnt:-0}" -eq 0 ] && return 0

    local pick="" nid="" uri=""
    printf '\n'
    prompt_input pick "请输入要生成二维码的节点 ID（如 n01 或数字 1，回车返回）" "" || return 0
    [ -z "$pick" ] && return 0

    nid="$(db_resolve_node_id "$pick" 2>/dev/null || true)"
    [ -n "$nid" ] && uri="$(proto_build_uri "$nid" 2>/dev/null || true)"
    if [ -z "$uri" ]; then
        log_err "未找到节点: $pick"
        return 1
    fi
    printf '\n%s节点链接：%s\n%s\n' "$C_BOLD" "$C_RESET" "$uri"
    proto_render_qr "$uri"
}

# Deliberately read-only. Usage comes from the existing quota sync. No logs or per-IP history.
dashboard_show_access() {
    printf '\n%s=== 租户监控与访问策略 ===%s\n' "$C_BOLD" "$C_RESET"
    printf '流量取最近同步值。TCP 为已建立连接数，拦截按包统计，防火墙重载后清零。\n'
    printf '策略显示已保存值。出站更改需等 sing-box 下次启动。横线表示不适用或暂无数据。\n'
    jq -r --arg today "$(today_ymd)" --arg soon "$(date_add_days 7)" \
        --argjson drops "$(fw_drop_packets_json)" --argjson tcp "$(fw_tcp_counts_json)" '
        def display: if . == null then "-" else tostring end;
        def usage:
            if (.quota_bytes // 0) <= 0 then null else
                ((((if .billing_mode == "out_only" then 0 else .used_up_bytes // 0 end)
                    + (.used_down_bytes // 0)) * (.rate_multiplier // 1) * 100 / .quota_bytes) | floor)
            end;
        .security as $s |
        "全局入站 \(if $s.cn_block_mode == "whitelist" then "仅白名单" elif $s.cn_block_mode == "blacklist" then "大陆黑名单" else "允许" end)  |  全局禁大陆 IP 出站 \(if $s.block_cn_outbound then "开" else "关" end)",
        "全局防火墙拦截  大陆入站 \($drops.cnt_cn_drop|display)  非白名单 \($drops.cnt_wl_drop|display)  大陆出站 \($drops.cnt_cn_out_drop|display)  SMTP \($drops.cnt_smtp_drop|display)",
        (if any(.nodes[]?; .block_cn_outbound == true) then
            "节点大陆规则上次更新  " + (if ($s.cn_rules_updated_at // 0) > 0 then
                ($s.cn_rules_updated_at | strflocaltime("%Y-%m-%d %H:%M")) else "未知" end) +
            (if now - ($s.cn_rules_updated_at // 0) >= 604800 then "  规则已超过一周，可用 3 → 7 更新" else "" end)
        else empty end),
        (if (.nodes | length) == 0 then "暂无节点" else empty end),
        (.nodes[] |
            usage as $pct |
            (.expire_date // "") as $exp |
            ($drops["cnt_" + .id + "_ipdrop"]) as $denied |
            (if .enabled != true or (.status // "active") != "active" or $tcp == null or
                .protocol == "hysteria2" or .protocol == "tuic" then null
             else ($tcp[.listen_port|tostring] // 0) end) as $connections |
            [
                (if .enabled != true then "手动停用" else empty end),
                (if $pct >= 100 then "配额用尽" elif $pct >= 80 then "配额将尽" else empty end),
                (if $exp == "" then empty elif $exp < $today then "已到期"
                 elif $exp <= $soon then "7 天内到期" else empty end),
                (if $denied > 0 then "有超 IP 拦截" else empty end),
                (if (.max_conns // 0) > 0 and $connections >= .max_conns then "TCP 已达上限" else empty end)
            ] as $alerts |
            (if $s.cn_block_mode == "whitelist" then "仅白名单"
             elif $s.cn_block_mode == "blacklist" and .allow_cn_inbound != true then "黑名单"
             else "允许" end) as $in |
            "\n[\(.id)]  TCP \($connections|display)  超 IP 拦截 \($denied|display)  配额 \(if $pct == null then "不限" else "\($pct)%" end)  到期 \(if $exp == "" then "永久" else $exp end)",
            "  大陆入站 \($in)  节点禁访大陆 \(if .block_cn_outbound then "开" else "关" end)  禁用目标端口 \(if (.blocked_ports // [] | length) > 0 then .blocked_ports | join(",") else "无" end)",
            (if ($alerts | length) > 0 then "  提醒  " + ($alerts | join(" / ")) else empty end)
        )
    ' "$LSB_DB_FILE"
}

dashboard_show_oversell() {
    quota_sync_counters >/dev/null 2>&1 || true
    local sj
    sj="$(db_oversell_stats_json)"

    local ntot nact ndis nexp nov unlim alloc host_q max_p hbw abw hrday tup tdown tbill
    ntot="$(printf '%s' "$sj" | jq -r '.node_total')"
    nact="$(printf '%s' "$sj" | jq -r '.node_active')"
    ndis="$(printf '%s' "$sj" | jq -r '.node_disabled')"
    nexp="$(printf '%s' "$sj" | jq -r '.node_expired')"
    nov="$(printf '%s' "$sj" | jq -r '.node_over_quota')"
    unlim="$(printf '%s' "$sj" | jq -r '.unlimited_nodes')"
    alloc="$(printf '%s' "$sj" | jq -r '.allocated_quota_bytes')"
    host_q="$(printf '%s' "$sj" | jq -r '.host_monthly_quota_bytes')"
    max_p="$(printf '%s' "$sj" | jq -r '.max_port_mappings')"
    hbw="$(printf '%s' "$sj" | jq -r '.host_bandwidth_mbps')"
    abw="$(printf '%s' "$sj" | jq -r '.allocated_speed_mbps')"
    hrday="$(printf '%s' "$sj" | jq -r '.host_reset_day')"
    tup="$(printf '%s' "$sj" | jq -r '.total_up_bytes')"
    tdown="$(printf '%s' "$sj" | jq -r '.total_down_bytes')"
    tbill="$(printf '%s' "$sj" | jq -r '.total_billed_bytes')"

    printf '\n%s=== 合租流量统计与超售分配看板（纯统计参考，不设自动总闸） ===%s\n' "$C_BOLD" "$C_RESET"
    printf '节点/租户数 : 活跃 %s / 共 %s 条 (停用/异常:%s, 其中到期:%s, 超量:%s)\n' "$nact" "$ntot" "$ndis" "$nexp" "$nov"
    if [ "${max_p:-0}" -gt 0 ]; then
        local rem_p=$((max_p - ntot))
        [ "$rem_p" -lt 0 ] && rem_p=0
        printf '端口映射    : 已用 %s / 总可用 %s 个 (剩余 %s 个)\n' "$ntot" "$max_p" "$rem_p"
    fi
    if [ "${hbw:-0}" -gt 0 ]; then
        printf '带宽情况    : 本机总带宽 %s Mbps | 节点限速合计 %s Mbps\n' "$hbw" "$abw"
    fi
    [ "${hrday:-0}" -gt 0 ] && printf '账单重置日  : 每月 %s 日\n' "$hrday"
    printf '整机实耗流量: ↑上行 %s  |  ↓下行 %s  |  计费合计 %s\n' "$(format_bytes "$tup")" "$(format_bytes "$tdown")" "$(format_bytes "$tbill")"

    if num_gt "$host_q" 0; then
        local oversell_pct real_pct
        oversell_pct="$(LC_ALL=C awk -v a="$alloc" -v h="$host_q" 'BEGIN{ printf "%.1f", (a * 100.0) / h }')"
        real_pct="$(LC_ALL=C awk -v u="$tbill" -v h="$host_q" 'BEGIN{ printf "%.1f", (u * 100.0) / h }')"
        printf '本机月参考额: %s\n' "$(format_bytes "$host_q")"
        if num_le "$alloc" "$host_q"; then
            printf '已分配总配额: %s  (剩余未分配: %s | 分配率 %s%%，另有 %s 条不限流量节点)\n' \
                "$(format_bytes "$alloc")" "$(format_bytes "$(num_sub "$host_q" "$alloc")")" "$oversell_pct" "$unlim"
        else
            printf '已分配总配额: %s  (%s已超售 %s | 名义超售率 %s%%%s，另有 %s 条不限流量节点)\n' \
                "$(format_bytes "$alloc")" "$C_YELLOW" "$(format_bytes "$(num_sub "$alloc" "$host_q")")" "$oversell_pct" "$C_RESET" "$unlim"
        fi
        printf '实际整机进度: %s  (已消耗参考总额 %s%%)\n' "$(progress_bar "$tbill" "$host_q" 20)" "$real_pct"
    else
        printf '本机月参考额: 未设置（可在「4. 系统与网络设置 -> 本机配置向导」中设置）\n'
        printf '已分配总配额: %s  (另有 %s 条不限流量节点)\n' "$(format_bytes "$alloc")" "$unlim"
    fi

    node_list_table
}
