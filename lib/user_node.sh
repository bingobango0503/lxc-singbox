#!/bin/sh
# lxc-singbox - user_node.sh
# 3x-ui-inspired multi-tenant user & protocol-node lifecycle management,
# live traffic monitoring, oversell dashboard, share links, and on-demand QR.

# Helper: resolve date input (empty=permanent, +N=N days from today, YYYY-MM-DD=exact date)
un_parse_expire_input() {
    local inp="$1"
    case "$inp" in
        ""|"0"|"none"|"永久")
            echo ""
            return 0
            ;;
        +*)
            local d="${inp#+}"
            if is_uint "$d" && [ "$d" -gt 0 ]; then
                date_add_days "$d"
                return 0
            fi
            return 1
            ;;
        *)
            if is_valid_date "$inp"; then
                echo "$inp"
                return 0
            fi
            return 1
            ;;
    esac
}

# Print formatted user table (with aggregated traffic & quotas)
user_list_table() {
    quota_sync_counters >/dev/null 2>&1 || true
    local cnt
    cnt="$(db_get '.users | length')"
    printf '\n%s=== 用户列表 (共 %s 位租户) ===%s\n' "$C_BOLD" "$cnt" "$C_RESET"
    if [ "${cnt:-0}" -eq 0 ]; then
        printf '  (暂无用户，请先创建节点或新增用户)\n'
        return 0
    fi

    printf '%s%s %s %s %s %s %s %s%s\n' "$C_CYAN" \
        "$(pad_right "用户ID" 8)" \
        "$(pad_right "用户名" 14)" \
        "$(pad_right "状态" 6)" \
        "$(pad_right "节点" 6)" \
        "$(pad_right "计费已用 / 配额" 22)" \
        "$(pad_right "仅本机备注" 24)" \
        "" "$C_RESET"
    hr

    local rows uid uname enabled ncnt used quota note st_txt traffic_txt
    rows="$(jq -r '
        .nodes as $all_nodes |
        .users[]? |
        .id as $uid |
        ([$all_nodes[]? | select(.user_id == $uid)]) as $unodes |
        ([$unodes[] |
            (if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0)
             else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end) * (.rate_multiplier // 1.0)
         ] | add // 0 | floor) as $used |
        ([$unodes[] | select((.quota_bytes // 0) > 0) | .quota_bytes] | add // 0) as $qsum |
        ([$unodes[] | select((.quota_bytes // 0) <= 0)] | length) as $unlim |
        [
            .id,
            .name,
            (if .enabled then "1" else "0" end),
            ($unodes | length | tostring),
            ($used | tostring),
            ($qsum | tostring),
            ($unlim | tostring),
            (if (.local_note // "") == "" then "-" else .local_note end)
        ] | join("\t")
    ' "$LSB_DB_FILE")"

    local unlim
    while IFS='	' read -r uid uname enabled ncnt used quota unlim note; do
        [ -z "$uid" ] && continue
        if [ "$enabled" = "1" ]; then
            st_txt="启用"
        else
            st_txt="停用"
        fi
        if [ "$quota" -gt 0 ] && [ "$unlim" -eq 0 ]; then
            traffic_txt="$(format_bytes "$used") / $(format_bytes "$quota")"
        elif [ "$quota" -gt 0 ]; then
            traffic_txt="$(format_bytes "$used") / $(format_bytes "$quota")+"
        else
            traffic_txt="$(format_bytes "$used") / 不限"
        fi
        printf '%s %s %s %s %s %s\n' \
            "$(pad_right "$uid" 8)" \
            "$(pad_right "$uname" 14)" \
            "$(pad_right "$st_txt" 6)" \
            "$(pad_right "$ncnt" 6)" \
            "$(pad_right "$traffic_txt" 22)" \
            "$(pad_right "$note" 24)"
    done <<EOF
$rows
EOF
}

# Global return slot to avoid POSIX sh local variable shadowing bugs with eval
LSB_SELECTED_UID=""

# Show current host traffic budget & remaining unallocated quota (purely informational)
un_print_host_quota_hint() {
    local sj host_q alloc unlim
    sj="$(db_oversell_stats_json)"
    host_q="$(printf '%s' "$sj" | jq -r '.host_monthly_quota_bytes')"
    alloc="$(printf '%s' "$sj" | jq -r '.allocated_quota_bytes')"
    unlim="$(printf '%s' "$sj" | jq -r '.unlimited_nodes')"

    if [ "${host_q:-0}" -gt 0 ]; then
        if [ "$alloc" -le "$host_q" ]; then
            local rem=$((host_q - alloc))
            printf '%s[流量参考] 服务器总流量: %s | 已分配: %s | 剩余未分配: %s' \
                "$C_CYAN" "$(format_bytes "$host_q")" "$(format_bytes "$alloc")" "$(format_bytes "$rem")"
        else
            local over=$((alloc - host_q))
            local pct
            pct="$(awk -v a="$alloc" -v h="$host_q" 'BEGIN{ printf "%.1f", (a * 100.0) / h }')"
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

# Interactive prompt for max_conns with clear description & anti-footgun guard
un_prompt_max_conns() {
    local _cur="${1:-0}"
    local _val=""
    printf '\n%s[说明] 最大并发连接数 = 此节点同一时刻允许打开的连接总条数。%s\n' "$C_CYAN" "$C_RESET"
    printf '%s       注意：正常浏览一个网页或刷视频会同时开启 20~80 条连接，填 1 会导致打不开网页！%s\n' "$C_CYAN" "$C_RESET"
    printf '%s       个人日常建议 100~200，或填 0（不限制）；如只想限制“几个人同时用”，请看下一项。%s\n' "$C_CYAN" "$C_RESET"
    prompt_input _val "最大并发连接数（0=不限制，推荐 0 或 100）" "$_cur"
    is_uint "$_val" || _val="0"
    if [ "$_val" -ge 1 ] && [ "$_val" -le 15 ]; then
        printf '%s[提醒] 你输入了 %s 条并发连接，数值过小会导致网页/视频频繁断流打不开！%s\n' "$C_YELLOW" "$_val" "$C_RESET"
        if confirm_yn "是否改为 0（不限制并发连接数，仅用下一项限制在线设备/IP数）？" "y"; then
            _val="0"
        fi
    fi
    LSB_PROMPT_RES="$_val"
}

un_prompt_max_ips() {
    local _cur="${1:-0}"
    local _val=""
    printf '\n%s[说明] 同时在线独立 IP 数（仅针对「当前这一条节点」独立生效，绝不影响机主或其他租户的节点！）%s\n' "$C_CYAN" "$C_RESET"
    printf '%s       原理：在内核实时限制同一时刻最多几个不同公网 IP 连接此节点端口，超出的第 N+1 个 IP 秒级丢包拦截；%s\n' "$C_CYAN" "$C_RESET"
    printf '%s             原设备断开或切 WiFi/5G 后约 45 秒自动释放名额。填 1=防多人共用，填 0=不限制。%s\n' "$C_CYAN" "$C_RESET"
    prompt_input _val "当前节点最多允许同时在线的独立 IP 数（0=不限制）" "$_cur"
    is_uint "$_val" || _val="0"
    LSB_PROMPT_RES="$_val"
}

# Interactive add user; stores created user_id in global LSB_SELECTED_UID
user_create_interactive() {
    local uname note new_uid now
    LSB_SELECTED_UID=""
    printf '\n%s--- 新增租户用户 ---%s\n' "$C_BOLD" "$C_RESET"
    un_print_host_quota_hint
    prompt_input uname "请输入用户名（字母/数字/短横线，如 zhangsan）" ""
    uname="$(printf '%s' "$uname" | tr -cd 'A-Za-z0-9._-')"
    if [ -z "$uname" ]; then
        log_err "用户名不能为空（且仅支持字母/数字/._-）。"
        return 1
    fi
    if jq -e --arg n "$uname" '.users[]? | select(.name == $n)' "$LSB_DB_FILE" >/dev/null 2>&1; then
        log_err "用户名 ${uname} 已存在。"
        return 1
    fi

    prompt_input note "仅本机可见备注（如 月付10元-微信xxx，可留空）" ""
    new_uid="$(db_next_id users u_)"
    now="$(date +%s)"

    db_mutate \
        --arg id "$new_uid" \
        --arg name "$uname" \
        --arg note "$note" \
        --argjson now "$now" \
        '.users += [{id:$id, name:$name, local_note:$note, enabled:true, created_at:$now}]' || return 1

    log_ok "已创建用户: ${uname} (${new_uid})"
    LSB_SELECTED_UID="$new_uid"
    return 0
}

# Select an existing user or create a new one; stores result in global LSB_SELECTED_UID
user_select_or_create() {
    local cnt choice found_uid="" first_uid
    LSB_SELECTED_UID=""
    cnt="$(db_get '.users | length')"
    if [ "${cnt:-0}" -eq 0 ]; then
        log_info "当前尚无用户，先创建一个租户用户："
        user_create_interactive
        return $?
    fi

    user_list_table
    first_uid="$(db_get '.users[0].id // "u_001"')"
    printf '\n  %sN)%s 新建一个用户\n' "$C_GREEN" "$C_RESET"
    prompt_input choice "请输入归属用户 ID（如 ${first_uid}）或用户名，输入 N 新建" "$first_uid"
    case "$choice" in
        n|N|new|NEW)
            user_create_interactive
            return $?
            ;;
        *)
            if jq -e --arg id "$choice" '.users[]? | select(.id == $id)' "$LSB_DB_FILE" >/dev/null 2>&1; then
                found_uid="$choice"
            else
                found_uid="$(jq -r --arg n "$choice" '.users[]? | select(.name == $n) | .id' "$LSB_DB_FILE" | head -n 1)"
            fi
            if [ -z "$found_uid" ]; then
                log_err "未找到用户: $choice"
                return 1
            fi
            LSB_SELECTED_UID="$found_uid"
            return 0
            ;;
    esac
}

user_manage_single() {
    user_list_table
    local target uid
    printf '\n'
    prompt_input target "请输入要管理的用户 ID 或用户名（回车返回）" ""
    [ -z "$target" ] && return 0

    uid="$(jq -r --arg t "$target" '.users[]? | select(.id == $t or .name == $t) | .id' "$LSB_DB_FILE" | head -n 1)"
    if [ -z "$uid" ]; then
        log_err "未找到用户: $target"
        return 1
    fi

    while true; do
        local ujson uname note enabled
        ujson="$(jq -c --arg id "$uid" '.users[]? | select(.id == $id)' "$LSB_DB_FILE")"
        [ -z "$ujson" ] && return 0
        uname="$(printf '%s' "$ujson" | jq -r '.name')"
        note="$(printf '%s' "$ujson" | jq -r '.local_note // "-"')"
        enabled="$(printf '%s' "$ujson" | jq -r '.enabled')"

        printf '\n%s=== 管理用户: %s (%s) ===%s\n' "$C_BOLD" "$uname" "$uid" "$C_RESET"
        printf '状态: %s   仅本机备注: %s\n' "$( [ "$enabled" = "true" ] && echo "启用" || echo "已停用" )" "$note"
        printf '  1) 修改仅本机可见备注\n'
        printf '  2) %s该用户（联动旗下所有节点）\n' "$( [ "$enabled" = "true" ] && echo "停用" || echo "启用" )"
        printf '  3) 查看该用户旗下所有节点与分享链接\n'
        printf '  4) 一键重置该用户所有节点已用流量\n'
        printf '  5) 删除该用户（连同旗下所有节点）\n'
        printf '  0) 返回\n'
        local act=""
        prompt_input act "请选择" "0"
        case "$act" in
            1)
                local new_note=""
                prompt_input new_note "输入新的仅本机可见备注" "$note"
                db_mutate --arg id "$uid" --arg n "$new_note" '(.users[] | select(.id == $id)).local_note = $n'
                log_ok "已更新用户备注。"
                ;;
            2)
                local next_en="true"
                [ "$enabled" = "true" ] && next_en="false"
                db_mutate --arg id "$uid" --argjson e "$next_en" '(.users[] | select(.id == $id)).enabled = $e'
                engine_apply_all && log_ok "用户状态已更新并生效。"
                ;;
            3)
                printf '\n%s--- 用户 %s 的节点分享链接 ---%s\n' "$C_CYAN" "$uname" "$C_RESET"
                local nids nid uri
                nids="$(jq -r --arg u "$uid" '.nodes[]? | select(.user_id == $u) | .id' "$LSB_DB_FILE")"
                if [ -z "$nids" ]; then
                    printf '  (该用户下暂无节点)\n'
                else
                    for nid in $nids; do
                        local p lnote
                        p="$(jq -r --arg id "$nid" '.nodes[]? | select(.id == $id) | .protocol' "$LSB_DB_FILE")"
                        lnote="$(jq -r --arg id "$nid" '.nodes[]? | select(.id == $id) | .local_note // "-"' "$LSB_DB_FILE")"
                        uri="$(proto_build_uri "$nid")"
                        printf '%s[%s | %s | 本机备注: %s]%s\n%s\n\n' "$C_GRAY" "$nid" "$(proto_label "$p")" "$lnote" "$C_RESET" "$uri"
                    done
                fi
                press_any_key
                ;;
            4)
                if confirm_yn "确定清零用户 ${uname} 名下所有节点的已用流量吗？" "n"; then
                    quota_sync_counters >/dev/null 2>&1 || true
                    db_mutate --arg u "$uid" '
                        .nodes = [.nodes[] | if .user_id == $u then
                            .used_up_bytes = 0 | .used_down_bytes = 0 |
                            (if (.status // "") == "quota_exceeded" then .status = "active" | .status_reason = "" else . end)
                        else . end]
                    '
                    engine_apply_all && log_ok "已清零该用户流量并刷新规则。"
                fi
                ;;
            5)
                if confirm_yn "确定删除用户 ${uname} 及其名下所有节点吗？（不可恢复）" "n"; then
                    local ports p
                    ports="$(jq -r --arg u "$uid" '.nodes[]? | select(.user_id == $u) | .listen_port' "$LSB_DB_FILE")"
                    db_mutate --arg u "$uid" '.nodes = [.nodes[] | select(.user_id != $u)] | .users = [.users[] | select(.id != $u)]'
                    for p in $ports; do fw_kill_port_conns "$p"; done
                    engine_apply_all && log_ok "已删除用户 ${uname} 及其全部节点。"
                    return 0
                fi
                ;;
            0) return 0 ;;
        esac
    done
}

# Print formatted node list table with traffic, limits, expiry, and local-only remarks
node_list_table() {
    quota_sync_counters >/dev/null 2>&1 || true
    local cnt
    cnt="$(db_get '.nodes | length')"
    printf '\n%s=== 节点列表 (共 %s 条协议节点) ===%s\n' "$C_BOLD" "$cnt" "$C_RESET"
    if [ "${cnt:-0}" -eq 0 ]; then
        printf '  (暂无节点，请选择「新增节点」创建第一条协议)\n'
        return 0
    fi

    printf '%s%s %s %s %s %s %s %s %s%s\n' "$C_CYAN" \
        "$(pad_right "ID" 6)" \
        "$(pad_right "用户" 10)" \
        "$(pad_right "协议" 13)" \
        "$(pad_right "端口(内/外)" 12)" \
        "$(pad_right "状态" 6)" \
        "$(pad_right "计费流量 / 上限" 21)" \
        "$(pad_right "限速/并发/IP" 14)" \
        "$(pad_right "到期日 | 本机备注" 24)" \
        "$C_RESET"
    hr

    local rows
    rows="$(jq -r '
        (.users | map({(.id): {name:.name, enabled:(.enabled == true)}}) | add // {}) as $umap |
        .nodes[]? |
        ($umap[.user_id] // {name:.user_id, enabled:false}) as $u |
        ((if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0)
          else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end) * (.rate_multiplier // 1.0) | floor) as $billed |
        (if (.enabled != true) or ($u.enabled != true) then "停用"
         elif (.status // "active") == "expired" then "到期"
         elif (.status // "active") == "quota_exceeded" then "超量"
         else "正常" end) as $st |
        [
            .id,
            $u.name,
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

    local nid uname proto lport pport st billed quota spd mconn mip exp note port_s traf_s lim_s exp_note
    while IFS='	' read -r nid uname proto lport pport st billed quota spd mconn mip exp note; do
        [ -z "$nid" ] && continue
        if [ "$lport" = "$pport" ]; then
            port_s="$lport"
        else
            port_s="${lport}->${pport}"
        fi
        if [ "$quota" -gt 0 ]; then
            traf_s="$(format_bytes "$billed")/$(format_bytes "$quota")"
        else
            traf_s="$(format_bytes "$billed")/不限"
        fi
        lim_s="$( [ "$spd" -gt 0 ] && echo "${spd}M" || echo "-" )/$( [ "$mconn" -gt 0 ] && echo "$mconn" || echo "-" )/$( [ "$mip" -gt 0 ] && echo "$mip" || echo "-" )"
        [ -z "$exp" ] && exp="永久"
        exp_note="${exp} | ${note}"

        printf '%s %s %s %s %s %s %s %s\n' \
            "$(pad_right "$nid" 6)" \
            "$(pad_right "$uname" 10)" \
            "$(pad_right "$(proto_label "$proto")" 13)" \
            "$(pad_right "$port_s" 12)" \
            "$(pad_right "$st" 6)" \
            "$(pad_right "$traf_s" 21)" \
            "$(pad_right "$lim_s" 14)" \
            "$(pad_right "$exp_note" 24)"
    done <<EOF
$rows
EOF
}

# Interactive node creation wizard
node_add_interactive() {
    if [ ! -x "$LSB_SINGBOX_BIN" ]; then
        log_err "sing-box 内核尚未安装，请先在「内核与脚本维护」中安装内核。"
        return 1
    fi

    un_print_host_port_hint

    local uid=""
    user_select_or_create || return 1
    uid="$LSB_SELECTED_UID"
    if [ -z "$uid" ]; then
        log_err "归属用户选择异常，请重试。"
        return 1
    fi

    proto_print_choices
    local pchoice="" proto="" opt=""
    printf '\n'
    prompt_input pchoice "请输入协议编号 [1-7]" "1"
    case "$pchoice" in
        1) proto="vless-reality" ;;
        2) proto="ss-2022" ;;
        3) proto="hysteria2" ;;
        4) proto="tuic" ;;
        5) proto="anytls" ;;
        6) proto="trojan" ;;
        7) proto="socks5" ;;
        *) log_err "无效协议编号。"; return 1 ;;
    esac

    # Protocol-specific optional parameters
    if [ "$proto" = "vless-reality" ]; then
        prompt_input opt "Reality 伪装目标域名 (SNI)" "www.microsoft.com"
    elif [ "$proto" = "ss-2022" ]; then
        printf '\n%s请选择 Shadowsocks 加密方式：%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) aes-128-gcm                    %s— 经典 AEAD（老客户端兼容）%s\n' "$C_CYAN" "$C_RESET"
        printf '  2) aes-256-gcm                    %s— 经典 AEAD-256（兼容性极广）%s\n' "$C_CYAN" "$C_RESET"
        printf '  3) chacha20-ietf-poly1305         %s— 经典 ChaCha20（无 AES-NI 硬件加速适用）%s\n' "$C_CYAN" "$C_RESET"
        printf '  4) 2022-blake3-aes-128-gcm        %s— 新一代 SS-2022（16字节密钥，轻量高速）%s\n' "$C_CYAN" "$C_RESET"
        printf '  5) 2022-blake3-aes-256-gcm        %s— 新一代 SS-2022 256位强加密（32字节密钥，推荐）%s\n' "$C_GREEN" "$C_RESET"
        printf '  6) 2022-blake3-chacha20-poly1305  %s— 新一代 SS-2022 ChaCha20（32字节密钥，无 AES-NI 推荐）%s\n' "$C_CYAN" "$C_RESET"
        local mc=""
        prompt_input mc "请选择加密方式 [1-6]" "5"
        case "$mc" in
            1) opt="aes-128-gcm" ;;
            2) opt="aes-256-gcm" ;;
            3) opt="chacha20-ietf-poly1305" ;;
            4) opt="2022-blake3-aes-128-gcm" ;;
            5) opt="2022-blake3-aes-256-gcm" ;;
            6) opt="2022-blake3-chacha20-poly1305" ;;
            *) opt="2022-blake3-aes-256-gcm" ;;
        esac
    fi

    # High random port (20000-59999) + optional NAT external port
    local def_port lport pport
    def_port="$(os_pick_high_port)"
    printf '\n%s[端口提示] %s%s\n' "$C_YELLOW" "$(proto_port_mapping_hint "$proto")" "$C_RESET"
    prompt_input lport "容器监听端口（自动随机高位端口，可直接回车）" "$def_port"
    if ! is_valid_port "$lport"; then
        log_err "端口必须在 1-65535 之间。"
        return 1
    fi
    if jq -e --argjson p "$lport" '.nodes[]? | select(.listen_port == $p)' "$LSB_DB_FILE" >/dev/null 2>&1; then
        log_err "端口 ${lport} 已被现有节点占用，请更换。"
        return 1
    fi

    prompt_input pport "外网 NAT 映射端口（若宿主机面板映射到其他外网端口请填写，一致直接回车）" "$lport"
    if ! is_valid_port "$pport"; then
        log_err "外网端口无效。"
        return 1
    fi

    # Dual remarks: local-only private note vs public link name
    local local_note="" def_pub pub_name=""
    prompt_input local_note "仅本机可见备注（仅管理员可见，绝不写入分享链接，可留空）" ""
    def_pub="$(proto_default_prefix "$proto")-${pport}"
    prompt_input pub_name "对外节点名称（用于分享链接 #名称）" "$def_pub"

    # Quota, billing mode, multiplier, monthly reset (with host quota & remaining budget display!)
    local quota_gb="0" quota_bytes=0 bmode_c="1" bmode="both" mult="1.0" def_rday reset_day="0"
    printf '\n'
    un_print_host_quota_hint
    prompt_input quota_gb "流量上限 GB（输入 0 表示不限制，例如 100）" "0"
    if ! is_nonneg_float "$quota_gb"; then
        log_err "流量上限必须为非负数字。"
        return 1
    fi
    quota_bytes="$(gb_to_bytes "$quota_gb")"

    def_rday="$(db_get '.meta.host_reset_day // 0')"
    if [ "$quota_bytes" -gt 0 ]; then
        printf '计费方向：1) 双向计费(上行+下行)  2) 仅出站/下行计费\n'
        prompt_input bmode_c "请选择计费方向 [1-2]" "1"
        [ "$bmode_c" = "2" ] && bmode="out_only" || bmode="both"

        prompt_input mult "计费倍率（默认 1.0，例如 0.5 / 1.5 / 2.0）" "1.0"
        is_positive_float "$mult" || mult="1.0"

        prompt_input reset_day "每月流量重置日（1-28，输入 0 表示不自动月结重置）" "$def_rday"
        if ! is_uint "$reset_day" || [ "$reset_day" -gt 28 ]; then
            reset_day="0"
        fi
    fi

    # Speed limit, connection limit, online IP limit (with intuitive explanations!)
    local speed_mbps="0" max_conns="0" max_ips="0"
    printf '\n'
    un_print_host_bw_hint
    prompt_input speed_mbps "速率上限 Mbps（0 表示不限速，例如 50）" "0"
    is_uint "$speed_mbps" || speed_mbps="0"

    un_prompt_max_conns "0"
    max_conns="$LSB_PROMPT_RES"

    un_prompt_max_ips "0"
    max_ips="$LSB_PROMPT_RES"

    # Expiry date
    local exp_in="" exp_date=""
    printf '\n'
    prompt_input exp_in "到期日（格式 YYYY-MM-DD 或 +30 表示30天后，直接回车=永久）" ""
    if [ -n "$exp_in" ]; then
        exp_date="$(un_parse_expire_input "$exp_in")" || {
            log_err "日期格式无效，应为 YYYY-MM-DD 或 +天数（如 +30）。"
            return 1
        }
    fi

    # Generate protocol params
    local params_json nid now ym snap
    params_json="$(proto_gen_params_json "$proto" "$opt")" || return 1
    nid="$(db_next_id nodes n_)"
    now="$(date +%s)"
    ym="$(today_ym)"

    snap="$(db_snapshot_create)" || return 1
    if ! db_mutate \
        --arg id "$nid" \
        --arg uid "$uid" \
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
            user_id: $uid,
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
        return 1
    fi

    if ! engine_apply_all; then
        log_err "应用节点配置失败，正在回滚数据库..."
        db_snapshot_restore "$snap"
        engine_apply_all >/dev/null 2>&1 || true
        return 1
    fi
    db_snapshot_discard "$snap"

    local uri
    uri="$(proto_build_uri "$nid")"
    printf '\n%s[节点创建成功]%s ID: %s | 协议: %s | 监听端口: %s | 外网端口: %s\n' \
        "$C_GREEN" "$C_RESET" "$nid" "$(proto_label "$proto")" "$lport" "$pport"
    [ -n "$local_note" ] && printf '%s仅本机备注: %s（未包含在下方链接中）%s\n' "$C_GRAY" "$local_note" "$C_RESET"
    printf '\n%s节点分享链接：%s\n%s\n\n' "$C_BOLD" "$C_RESET" "$uri"
    printf '%s[端口映射提醒] 外网端口 %s -> 内网端口 %s；%s%s\n' \
        "$C_YELLOW" "$pport" "$lport" "$(proto_port_mapping_hint "$proto")" "$C_RESET"
}

# Interactive node detail & editing submenu
node_manage_single() {
    node_list_table
    local nid=""
    printf '\n'
    prompt_input nid "请输入要管理的节点 ID（如 n_001，回车返回）" ""
    [ -z "$nid" ] && return 0

    if ! jq -e --arg id "$nid" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE" >/dev/null 2>&1; then
        log_err "未找到节点: $nid"
        return 1
    fi

    while true; do
        quota_sync_counters >/dev/null 2>&1 || true
        local nj proto lport pport pname lnote enabled status reason exp qbytes bmode mult up down billed spd mconn mip rday
        nj="$(jq -c --arg id "$nid" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE")"
        [ -z "$nj" ] && return 0

        proto="$(printf '%s' "$nj" | jq -r '.protocol')"
        lport="$(printf '%s' "$nj" | jq -r '.listen_port')"
        pport="$(printf '%s' "$nj" | jq -r '.public_port // .listen_port')"
        pname="$(printf '%s' "$nj" | jq -r '.public_name')"
        lnote="$(printf '%s' "$nj" | jq -r '.local_note // "-"')"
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

        printf '\n%s=== 节点详情: %s (%s) ===%s\n' "$C_BOLD" "$nid" "$(proto_label "$proto")" "$C_RESET"
        printf '本机备注  : %s  (对外名称: %s)\n' "$lnote" "$pname"
        printf '端口映射  : 内网 %s -> 外网 %s   状态: %s %s\n' "$lport" "$pport" "$( [ "$enabled" = "true" ] && echo "$status" || echo "手动停用" )" "${reason:+(${reason})}"
        printf '流量详情  : ↑%s / ↓%s | 计费(%s x%s): %s / %s  %s\n' \
            "$(format_bytes "$up")" "$(format_bytes "$down")" \
            "$( [ "$bmode" = "out_only" ] && echo "仅出站" || echo "双向" )" "$mult" \
            "$(format_bytes "$billed")" "$( [ "$qbytes" -gt 0 ] && format_bytes "$qbytes" || echo "不限" )" \
            "$(progress_bar "$billed" "$qbytes" 12)"
        printf '限控策略  : 限速 %s | 并发连接 %s | 在线IP %s | 到期日 %s | 月重置日 %s\n' \
            "$( [ "$spd" -gt 0 ] && echo "${spd}Mbps" || echo "不限" )" \
            "$( [ "$mconn" -gt 0 ] && echo "$mconn" || echo "不限" )" \
            "$( [ "$mip" -gt 0 ] && echo "$mip" || echo "不限" )" \
            "${exp:-永久}" "$( [ "$rday" -gt 0 ] && echo "每月${rday}日" || echo "关闭" )"
        hr
        printf '  1) 查看分享链接               2) 修改本机备注 / 对外名称\n'
        printf '  3) 修改监听/外网映射端口      4) 修改流量上限 / 倍率 / 重置日\n'
        printf '  5) 修改速率上限 (Mbps)        6) 修改并发连接数 / 最大在线 IP 数\n'
        printf '  7) 续期 / 修改到期日          8) %s本节点\n' "$( [ "$enabled" = "true" ] && echo "停用" || echo "启用" )"
        printf '  9) 重置已用流量              10) 重置密码 / UUID / 密钥\n'
        printf ' 11) 查看实时在线客户端 IP     12) 删除本节点\n'
        printf '  0) 返回\n'

        local act=""
        prompt_input act "请选择" "0"
        case "$act" in
            1)
                printf '\n%s分享链接：%s\n%s\n' "$C_BOLD" "$C_RESET" "$(proto_build_uri "$nid")"
                press_any_key
                ;;
            2)
                local new_ln new_pn
                prompt_input new_ln "新的仅本机可见备注" "$lnote"
                prompt_input new_pn "新的对外名称（用于分享链接 #名称）" "$pname"
                db_mutate --arg id "$nid" --arg ln "$new_ln" --arg pn "$new_pn" \
                    '(.nodes[] | select(.id == $id)) |= (.local_note = $ln | .public_name = $pn)'
                log_ok "已更新备注与对外名称。"
                ;;
            3)
                local nlp npp
                prompt_input nlp "新的容器监听端口" "$lport"
                prompt_input npp "新的外网映射端口" "$pport"
                if ! is_valid_port "$nlp" || ! is_valid_port "$npp"; then
                    log_err "端口号无效。"
                elif [ "$nlp" != "$lport" ] && jq -e --argjson p "$nlp" '.nodes[]? | select(.listen_port == $p)' "$LSB_DB_FILE" >/dev/null 2>&1; then
                    log_err "端口 ${nlp} 已被其他节点占用。"
                else
                    db_mutate --arg id "$nid" --argjson lp "$nlp" --argjson pp "$npp" \
                        '(.nodes[] | select(.id == $id)) |= (.listen_port = $lp | .public_port = $pp)'
                    engine_apply_all && log_ok "端口已更新并生效。"
                fi
                ;;
            4)
                local qgb qb bm_c bm nm nr
                un_print_host_quota_hint
                prompt_input qgb "新的流量上限 GB（0=不限）" "$(awk -v b="$qbytes" 'BEGIN{printf "%.2f", b/1073741824}')"
                if is_nonneg_float "$qgb"; then
                    qb="$(gb_to_bytes "$qgb")"
                    printf '计费方向：1) 双向计费  2) 仅出站计费\n'
                    prompt_input bm_c "请选择 [1-2]" "$( [ "$bmode" = "out_only" ] && echo 2 || echo 1 )"
                    [ "$bm_c" = "2" ] && bm="out_only" || bm="both"
                    prompt_input nm "计费倍率" "$mult"
                    is_positive_float "$nm" || nm="$mult"
                    prompt_input nr "月结重置日 (1-28, 0=关闭)" "$rday"
                    if ! is_uint "$nr" || [ "$nr" -gt 28 ]; then nr="$rday"; fi
                    db_mutate --arg id "$nid" --argjson qb "$qb" --arg bm "$bm" --argjson m "$nm" --argjson r "$nr" \
                        '(.nodes[] | select(.id == $id)) |= (.quota_bytes = $qb | .billing_mode = $bm | .rate_multiplier = $m | .reset_day = $r)'
                    quota_evaluate_states || true
                    engine_apply_all && log_ok "流量策略已更新。"
                else
                    log_err "输入数字无效。"
                fi
                ;;
            5)
                local nspd
                un_print_host_bw_hint
                prompt_input nspd "新的速率上限 Mbps（0=不限速）" "$spd"
                if is_uint "$nspd"; then
                    db_mutate --arg id "$nid" --argjson s "$nspd" '(.nodes[] | select(.id == $id)).speed_limit_mbps = $s'
                    engine_apply_all && log_ok "速率上限已更新。"
                else
                    log_err "请输入非负整数。"
                fi
                ;;
            6)
                local nmc nmi
                un_prompt_max_conns "$mconn"
                nmc="$LSB_PROMPT_RES"
                un_prompt_max_ips "$mip"
                nmi="$LSB_PROMPT_RES"
                db_mutate --arg id "$nid" --argjson c "$nmc" --argjson i "$nmi" \
                    '(.nodes[] | select(.id == $id)) |= (.max_conns = $c | .max_ips = $i)'
                engine_apply_all && log_ok "连接数与在线 IP 上限已更新。"
                ;;
            7)
                local nexp_in nexp
                prompt_input nexp_in "新到期日（YYYY-MM-DD / +天数 如 +30 / 输入 0 设为永久）" "$exp"
                if nexp="$(un_parse_expire_input "$nexp_in")"; then
                    db_mutate --arg id "$nid" --arg e "$nexp" '(.nodes[] | select(.id == $id)).expire_date = $e'
                    quota_evaluate_states || true
                    engine_apply_all && log_ok "到期日已更新为: ${nexp:-永久}。"
                else
                    log_err "日期格式无效。"
                fi
                ;;
            8)
                local next_en="true"
                [ "$enabled" = "true" ] && next_en="false"
                db_mutate --arg id "$nid" --argjson e "$next_en" '(.nodes[] | select(.id == $id)).enabled = $e'
                [ "$next_en" = "false" ] && fw_kill_port_conns "$lport"
                engine_apply_all && log_ok "节点启停状态已更新。"
                ;;
            9)
                if confirm_yn "确定清零节点 ${nid} 的已用流量吗？" "n"; then
                    db_mutate --arg id "$nid" \
                        '(.nodes[] | select(.id == $id)) |= (.used_up_bytes = 0 | .used_down_bytes = 0)'
                    quota_evaluate_states || true
                    engine_apply_all && log_ok "已清零流量并刷新限额。"
                fi
                ;;
            10)
                if confirm_yn "重置凭据后旧客户端链接将失效，确定重置吗？" "n"; then
                    local opt_keep="" np
                    [ "$proto" = "vless-reality" ] && opt_keep="$(printf '%s' "$nj" | jq -r '.params.sni')"
                    [ "$proto" = "ss-2022" ] && opt_keep="$(printf '%s' "$nj" | jq -r '.params.method')"
                    np="$(proto_gen_params_json "$proto" "$opt_keep")" || continue
                    db_mutate --arg id "$nid" --argjson p "$np" '(.nodes[] | select(.id == $id)).params = $p'
                    engine_apply_all && {
                        log_ok "凭据已重置，新链接如下："
                        proto_build_uri "$nid"
                        press_any_key
                    }
                fi
                ;;
            11)
                printf '\n%s--- 节点 %s (端口 %s) 当前活跃来源 IP ---%s\n' "$C_CYAN" "$nid" "$lport" "$C_RESET"
                local ips
                ips="$(fw_list_node_online_ips "$nid" "$lport")"
                if [ -z "$ips" ]; then
                    printf '  (当前无检测到活跃连接 IP)\n'
                else
                    printf '%s\n' "$ips" | awk '{ printf "  • %s\n", $1 }'
                fi
                press_any_key
                ;;
            12)
                if confirm_yn "确定删除节点 ${nid} (端口 ${lport}) 吗？" "n"; then
                    db_mutate --arg id "$nid" '.nodes = [.nodes[] | select(.id != $id)]'
                    fw_kill_port_conns "$lport"
                    engine_apply_all && log_ok "节点 ${nid} 已删除。"
                    return 0
                fi
                ;;
            0) return 0 ;;
        esac
    done
}

# Print share link for chosen node (or all nodes)
node_show_links_interactive() {
    node_list_table
    local cnt
    cnt="$(db_get '.nodes | length')"
    [ "${cnt:-0}" -eq 0 ] && return 0

    local pick=""
    printf '\n'
    prompt_input pick "输入节点 ID 查看单条链接，或输入 all 导出全部（回车返回）" ""
    [ -z "$pick" ] && return 0

    printf '\n'
    if [ "$pick" = "all" ] || [ "$pick" = "ALL" ]; then
        local nid
        for nid in $(db_get '.nodes[]?.id'); do
            local p ln
            p="$(jq -r --arg id "$nid" '.nodes[]? | select(.id == $id) | .protocol' "$LSB_DB_FILE")"
            ln="$(jq -r --arg id "$nid" '.nodes[]? | select(.id == $id) | .local_note // "-"' "$LSB_DB_FILE")"
            printf '%s# %s (%s) 本机备注: %s%s\n' "$C_GRAY" "$nid" "$(proto_label "$p")" "$ln" "$C_RESET"
            proto_build_uri "$nid"
            printf '\n'
        done
    else
        if jq -e --arg id "$pick" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE" >/dev/null 2>&1; then
            proto_build_uri "$pick"
        else
            log_err "未找到节点: $pick"
        fi
    fi
}

# Standalone on-demand QR code generator menu action
node_qr_interactive() {
    node_list_table
    local cnt
    cnt="$(db_get '.nodes | length')"
    [ "${cnt:-0}" -eq 0 ] && return 0

    local pick="" uri
    printf '\n'
    prompt_input pick "请输入要生成二维码的节点 ID（回车返回）" ""
    [ -z "$pick" ] && return 0

    uri="$(proto_build_uri "$pick" 2>/dev/null || true)"
    if [ -z "$uri" ]; then
        log_err "未找到节点: $pick"
        return 1
    fi
    printf '\n%s节点链接：%s\n%s\n' "$C_BOLD" "$C_RESET" "$uri"
    proto_render_qr "$uri"
}

# Clear Oversell & Traffic Allocation Dashboard (informational only, no forced master cutoff)
dashboard_show_oversell() {
    quota_sync_counters >/dev/null 2>&1 || true
    local sj
    sj="$(db_oversell_stats_json)"

    local utot uen ntot nact ndis nexp nov unlim alloc host_q max_p hbw abw hrday tup tdown tbill
    utot="$(printf '%s' "$sj" | jq -r '.user_total')"
    uen="$(printf '%s' "$sj" | jq -r '.user_enabled')"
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
    printf '租户统计    : 启用 %s / 总计 %s 位\n' "$uen" "$utot"
    printf '节点状态    : 活跃 %s / 共 %s 条 (停用/异常:%s, 其中到期:%s, 超量:%s)\n' "$nact" "$ntot" "$ndis" "$nexp" "$nov"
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

    if [ "$host_q" -gt 0 ]; then
        local oversell_pct real_pct
        oversell_pct="$(awk -v a="$alloc" -v h="$host_q" 'BEGIN{ printf "%.1f", (a * 100.0) / h }')"
        real_pct="$(awk -v u="$tbill" -v h="$host_q" 'BEGIN{ printf "%.1f", (u * 100.0) / h }')"
        printf '本机月参考额: %s\n' "$(format_bytes "$host_q")"
        if [ "$alloc" -le "$host_q" ]; then
            printf '已分配总配额: %s  (剩余未分配: %s | 分配率 %s%%，另有 %s 条不限流量节点)\n' \
                "$(format_bytes "$alloc")" "$(format_bytes $((host_q - alloc)))" "$oversell_pct" "$unlim"
        else
            printf '已分配总配额: %s  (%s已超售 %s | 名义超售率 %s%%%s，另有 %s 条不限流量节点)\n' \
                "$(format_bytes "$alloc")" "$C_YELLOW" "$(format_bytes $((alloc - host_q)))" "$oversell_pct" "$C_RESET" "$unlim"
        fi
        printf '实际整机进度: %s  (已消耗参考总额 %s%%)\n' "$(progress_bar "$tbill" "$host_q" 20)" "$real_pct"
    else
        printf '本机月参考额: 未设置（可在「系统与网络设置 -> 本机配置向导」中设置）\n'
        printf '已分配总配额: %s  (另有 %s 条不限流量节点)\n' "$(format_bytes "$alloc")" "$unlim"
    fi

    printf '\n%s--- 各用户流量与配额分配明细 ---%s\n' "$C_CYAN" "$C_RESET"
    user_list_table
}
