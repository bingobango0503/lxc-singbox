#!/bin/sh
# lxc-singbox - menu.sh
# Clean, unified 6-section interactive menu launched via `lsb`.

menu_header() {
    local ver pid rss ram_tot ram_used cn_mode nact ntot host fw_st sname max_p hq_gb hbw
    ver="$(engine_current_version 2>/dev/null || echo "未安装")"
    pid="$(os_find_singbox_pid 2>/dev/null || true)"
    ram_tot="$(os_detect_ram_mb)"
    ram_used="$(os_current_ram_used_mb)"
    if [ -n "$pid" ]; then
        rss="$(os_pid_rss_mb "$pid")"
        pid="${C_GREEN}运行中${C_RESET} (${rss}MB)"
    else
        pid="${C_RED}未运行${C_RESET}"
    fi

    cn_mode="$(db_get '.security.cn_block_mode // "off"' 2>/dev/null || echo "off")"
    case "$cn_mode" in
        blacklist) cn_mode="${C_GREEN}屏蔽CN直连(黑名单)${C_RESET}" ;;
        whitelist) cn_mode="${C_YELLOW}仅限白名单中转${C_RESET}" ;;
        *)         cn_mode="${C_YELLOW}关闭（允许直连）${C_RESET}" ;;
    esac

    sname="$(db_get '.meta.server_name // ""' 2>/dev/null || true)"
    ntot="$(db_get '.nodes | length' 2>/dev/null || echo 0)"
    nact="$(db_get '[.nodes[]? | select(.enabled == true and (.status // "active") == "active")] | length' 2>/dev/null || echo 0)"
    max_p="$(db_get '.meta.max_port_mappings // 0' 2>/dev/null || echo 0)"
    hq_gb="$(db_get '.meta.host_monthly_quota_gb // 0' 2>/dev/null || echo 0)"
    hbw="$(db_get '.meta.host_bandwidth_mbps // 0' 2>/dev/null || echo 0)"
    host="$(db_effective_host 2>/dev/null || echo "未设置")"
    fw_probe_caps 0
    fw_st="$FW_BACKEND"

    local port_info="活跃 ${nact}/${ntot}"
    if [ "${max_p:-0}" -gt 0 ]; then
        local rem_p=$((max_p - ntot))
        [ "$rem_p" -lt 0 ] && rem_p=0
        port_info="活跃 ${nact}/${ntot} (端口映射剩余 ${rem_p}/${max_p})"
    fi

    printf '\n'
    hr
    printf '%s  lxc-singbox (lsb) v%s%s  |  极致轻量 LXC / KVM 合租节点管理\n' \
        "$C_BOLD" "$LSB_VERSION" "${sname:+  [${sname}]}$C_RESET"
    hr
    printf '  环境: %s (%s/%s/%s)   内存: %s / %s MB   防火墙: %s\n' "$LSB_OS" "$LSB_ARCH" "$LSB_INIT" "$(os_virt_label)" "$ram_used" "$ram_tot" "$fw_st"
    printf '  内核: sing-box %s [%b]   对外地址: %s\n' "$ver" "$pid" "$host"
    printf '  节点: %s   总流量: %s   总带宽: %s\n' \
        "$port_info" \
        "$( num_gt "$hq_gb" 0 && echo "${hq_gb}GB" || echo "未设" )" \
        "$( [ "${hbw:-0}" -gt 0 ] && echo "${hbw}Mbps" || echo "未设" )"
    printf '  落地防护: %b\n' "$cn_mode"
    hr
}

# Validate custom public_host (empty, domain name, or single IPv4/IPv6 without CIDR)
menu_valid_public_host() {
    local h="${1:-}"
    [ -z "$h" ] && return 0
    case "$h" in */*) return 1 ;; esac
    is_valid_hostname "$h" || is_valid_ip_or_cidr "$h"
}

menu_first_run_wizard() {
    local is_rerun="${1:-0}"
    printf '\n'
    hr
    if [ "$is_rerun" = "1" ]; then
        printf '%s  本机基础信息配置向导%s\n' "$C_BOLD" "$C_RESET"
    else
        printf '%s  欢迎使用 lxc-singbox！首次启动本机配置向导%s\n' "$C_BOLD" "$C_RESET"
        printf '  按步骤设置本机情况后，创建节点时将自动显示剩余流量、端口映射数与默认重置日。\n'
        printf '  （所有项目均可直接回车使用默认值，后续随时可在「4. 系统与网络设置」修改）\n'
    fi
    hr

    local cur_name cur_host cur_v4 cur_v6 cur_maxp cur_qgb cur_bw cur_rday cur_cn
    cur_name="$(db_get '.meta.server_name // ""')"
    [ -z "$cur_name" ] && cur_name="$(hostname 2>/dev/null || echo "lxc-node")"
    cur_host="$(db_get '.meta.public_host // ""')"
    cur_v4="$(db_get '.meta.ipv4 // ""')"
    cur_v6="$(db_get '.meta.ipv6 // ""')"
    cur_maxp="$(db_get '.meta.max_port_mappings // 0')"
    cur_qgb="$(db_get '.meta.host_monthly_quota_gb // 0')"
    cur_bw="$(db_get '.meta.host_bandwidth_mbps // 0')"
    cur_rday="$(db_get '.meta.host_reset_day // 0')"
    cur_cn="$(db_get '.security.cn_block_mode // "off"')"

    if [ -z "$cur_v4" ] && [ -z "$cur_v6" ]; then
        log_info "正在探测本机公网 IP..."
        cur_v4="$(os_detect_ipv4 2>/dev/null || true)"
        cur_v6="$(os_detect_ipv6 2>/dev/null || true)"
        [ -n "$cur_v4" ] && db_mutate --arg v4 "$cur_v4" '.meta.ipv4 = $v4' >/dev/null 2>&1 || true
        [ -n "$cur_v6" ] && db_mutate --arg v6 "$cur_v6" '.meta.ipv6 = $v6' >/dev/null 2>&1 || true
    fi

    local new_name="" new_host="" new_maxp="" new_qgb="" new_bw="" new_rday="" _wtmp=""
    printf '\n%s[步骤 1/8] 本机名称标识（仅本机展示用，如 LA-NTT-9929）%s\n' "$C_CYAN" "$C_RESET"
    prompt_input new_name "本机名称" "$cur_name" || return 0

    printf '\n%s[步骤 2/8] 对外连接地址（自动探测 IPv4=%s | IPv6=%s）%s\n' "$C_CYAN" "${cur_v4:-无}" "${cur_v6:-无}" "$C_RESET"
    while true; do
        prompt_input new_host "自定义对外域名或共享 NAT IP（直接回车使用探测 IP）" "$cur_host" || return 0
        if menu_valid_public_host "$new_host"; then
            break
        fi
        log_err "对外地址格式无效，请输入合法域名或 IP（不含 http:// 或端口），或直接回车跳过。"
    done

    if [ "$LSB_IS_LXC" -eq 1 ]; then
        printf '\n%s[步骤 3/8] 除去 SSH 映射后，供应商面板剩余可用的端口映射数量（如 10、20，0=不限）%s\n' "$C_CYAN" "$C_RESET"
    else
        printf '\n%s[步骤 3/8] 可用端口数量上限（检测到 %s：独立公网 IP 通常无端口映射限制，直接回车选 0=不限；NAT 机填面板剩余映射数）%s\n' "$C_CYAN" "$(os_virt_label)" "$C_RESET"
    fi
    while true; do
        prompt_input new_maxp "剩余可用端口映射数量" "$cur_maxp" || return 0
        _wtmp="$(norm_uint "$new_maxp" 2>/dev/null || true)"
        if [ -n "$_wtmp" ]; then
            new_maxp="$_wtmp"
            break
        fi
        log_err "请输入非负整数（如 0、10、20），请重新输入。"
    done

    printf '\n%s[步骤 4/8] 本机月总流量套餐 GB（仅用于展示剩余未分配流量与超售率，0=不限）%s\n' "$C_CYAN" "$C_RESET"
    while true; do
        prompt_input new_qgb "服务器月总流量 (GB)" "$cur_qgb" || return 0
        _wtmp="$(norm_float "$new_qgb" 2>/dev/null || true)"
        if [ -n "$_wtmp" ]; then
            new_qgb="$_wtmp"
            break
        fi
        log_err "请输入非负数字（如 0、500、1024），请重新输入。"
    done

    printf '\n%s[步骤 5/8] 本机总带宽 Mbps（如 500、1000，创建节点限速时作为参考，0=不限）%s\n' "$C_CYAN" "$C_RESET"
    while true; do
        prompt_input new_bw "服务器总带宽 (Mbps)" "$cur_bw" || return 0
        _wtmp="$(norm_uint "$new_bw" 2>/dev/null || true)"
        if [ -n "$_wtmp" ]; then
            new_bw="$_wtmp"
            break
        fi
        log_err "请输入非负整数（如 0、500、1000），请重新输入。"
    done

    printf '\n%s[步骤 6/8] 本机账单每月流量重置日（1-28，创建节点时自动作为默认重置日，0=不设置）%s\n' "$C_CYAN" "$C_RESET"
    while true; do
        prompt_input new_rday "流量重置日期 (1-28)" "$cur_rday" || return 0
        _wtmp="$(norm_uint "$new_rday" 2>/dev/null || true)"
        if [ -n "$_wtmp" ] && [ "$_wtmp" -le 28 ]; then
            new_rday="$_wtmp"
            break
        fi
        log_err "请输入 0-28 之间的整数（0 表示不设置），请重新输入。"
    done

    if ! db_mutate \
        --arg sn "$new_name" \
        --arg ph "$new_host" \
        --argjson mp "$new_maxp" \
        --argjson qg "$new_qgb" \
        --argjson bw "$new_bw" \
        --argjson rd "$new_rday" \
        '.meta.server_name = $sn | .meta.public_host = $ph | .meta.max_port_mappings = $mp | .meta.host_monthly_quota_gb = $qg | .meta.host_bandwidth_mbps = $bw | .meta.host_reset_day = $rd | .meta.initialized = true'; then
        log_err "保存本机基础配置失败。"
        return 1
    fi

    printf '\n%s[步骤 7/8] 纯落地防直连保护（屏蔽中国大陆 IPv4+IPv6 直连代理端口，自动保护 SSH）%s\n' "$C_CYAN" "$C_RESET"
    local cn_def="y"
    [ "$cur_cn" = "off" ] && [ "$is_rerun" = "1" ] && cn_def="n"
    if confirm_yn "是否立即开启「屏蔽中国 IP 直连 (黑名单)」纯落地防护？" "$cn_def"; then
        if [ ! -s "${LSB_GEO_DIR}/cn_v4.txt" ]; then
            fw_update_cn_lists || log_warn "拉取 CN IP 列表失败，可稍后在「3. 纯落地防直连」中重试。"
        fi
        if [ -s "${LSB_GEO_DIR}/cn_v4.txt" ]; then
            db_mutate '.security.cn_block_mode = "blacklist"' >/dev/null 2>&1 || true
            if confirm_yn "是否现在添加放行的白名单 IP（如你的中转机或个人固定 IP）？" "n"; then
                local wip="" _ip
                prompt_input wip "输入白名单 IP 或 CIDR（多个用空格分隔，回车跳过）" "" || wip=""
                set -f
                for _ip in $wip; do
                    if is_valid_ip_or_cidr "$_ip"; then
                        db_mutate --arg ip "$_ip" '.security.whitelist_ips = ((.security.whitelist_ips + [$ip]) | unique)' >/dev/null 2>&1 || true
                        log_ok "已添加白名单: $_ip"
                    else
                        log_warn "忽略无效 IP: $_ip"
                    fi
                done
                set +f
            fi
            fw_apply && log_ok "已开启「屏蔽中国 IP 直连」落地防护！"
        fi
    else
        if [ "$is_rerun" = "1" ] && [ "$cur_cn" != "off" ]; then
            if ! confirm_yn "当前已开启落地防护 (${cur_cn})，是否保持原样？" "y"; then
                db_mutate '.security.cn_block_mode = "off"' >/dev/null 2>&1 || true
                fw_apply || true
            fi
        fi
    fi

    printf '\n%s[步骤 8/8] 自适应网络参数优化（已识别: %s — 探测启用 BBR/FQ、防空闲降速与内存匹配缓冲，开机自动恢复）%s\n' "$C_CYAN" "$(os_virt_label)" "$C_RESET"
    if confirm_yn "是否立即执行自适应网络参数优化？" "y"; then
        os_apply_net_tuning 0
    else
        db_mutate '.meta.lxc_tcp_tune = false' >/dev/null 2>&1 || true
    fi

    log_ok "本机基础配置已保存！"
    press_any_key
}

# Submenu 1: Unified Node / Tenant Management
menu_nodes() {
    while true; do
        printf '\n%s=== 1. 节点 / 租户管理 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 新增节点（7 大主流协议 + Reality 自动测速选 Top 10 域名）\n'
        printf '  2) 节点 / 租户列表与编辑（访问控制/限额/限速/连接数/IP/到期/重置/删除）\n'
        printf '  3) 查看 / 导出节点分享链接\n'
        printf '  4) 生成节点二维码（按需单独生成）\n'
        printf '  0) 返回主菜单\n'
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) node_add_interactive; press_any_key ;;
            2) node_manage_single ;;
            3) node_show_links_interactive; press_any_key ;;
            4) node_qr_interactive; press_any_key ;;
            0) return 0 ;;
        esac
    done
}

menu_access_view() {
    local day="" filter="" node="" file
    prompt_input day "查询日期 YYYY-MM-DD" "$(today_ymd)" || return 0
    is_valid_date "$day" || { log_err "无效日期。"; return 1; }
    prompt_input filter "节点编号（如 n01，留空查看全部）" "" || return 0
    case "$filter" in
        "") ;;
        *[!A-Za-z0-9_]*) log_err "无效节点编号。"; return 1 ;;
        *) node="$(db_resolve_node_id "$filter" 2>/dev/null || printf '%s' "$filter")" ;;
    esac
    file="${LSB_ACCESS_LOG_DIR}/access-${day}.log"
    if [ -L "$LSB_ACCESS_LOG_DIR" ] || ! engine_access_file_safe "$file"; then
        log_info "当日暂无可读取的访问记录。"
        return 0
    fi
    printf '\n时间（含时区）\t\t节点\t入站协议\t传输\t目标\t端口\n'
    LC_ALL=C awk -F '\t' -v node="$node" '
        NF == 6 && (node == "" || $2 == node) { rows[n % 50] = $0; n++ }
        END {
            for (i = (n > 50 ? n-50 : 0); i < n; i++) print rows[i % 50]
            printf "匹配 %d 条，最多显示最近 50 条。\n", n
        }
    ' "$file"
}

menu_access_logs() {
    local enabled days ch="" new_days=""
    while true; do
        enabled="$(db_get '.meta.access_log_enabled == true')"
        days="$(db_get '.meta.access_log_days // 7')"
        printf '\n%s=== 租户访问请求记录 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '归档%s，保留 %s 天，文件位于 %s/access-YYYY-MM-DD.log\n' \
            "$( [ "$enabled" = true ] && echo 已开启 || echo 已关闭 )" "$days" "$LSB_ACCESS_LOG_DIR"
        printf '按请求发生日期归档，包含被拒绝或失败的请求。仅能看到代理收到的域名或 IP。\n'
        printf '  1) %s全部节点访问记录\n' "$( [ "$enabled" = true ] && echo 关闭 || echo 开启 )"
        printf '  2) 按日期和节点查询\n'
        printf '  3) 设置保留天数（1–365）\n'
        printf '  4) 立即同步（定时任务正常运行时每 5 分钟自动同步）\n'
        printf '  0) 返回\n'
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1)
                if [ "$enabled" = true ]; then
                    confirm_yn "关闭后停止归档，已有文件继续按保留期清理。确认关闭？" n || continue
                    engine_access_set false
                else
                    log_warn "将对全部节点启用 info 运行日志，增加磁盘写入。原始日志可能含来源 IP 和认证报错，请限制读取权限。"
                    log_info "每日文件只保存时间、节点、协议、目标域名或 IP 及端口。请确认已告知使用者并有权记录。"
                    confirm_yn "确认开启访问记录？" n || continue
                    engine_access_set true
                fi
                ;;
            2) menu_access_view ;;
            3)
                prompt_input new_days "保留天数（包含今天）" "$days" || continue
                new_days="$(norm_uint "$new_days" 2>/dev/null || true)"
                if [ -z "$new_days" ] || [ "$new_days" -lt 1 ] || [ "$new_days" -gt 365 ]; then
                    log_err "请输入 1–365 的整数。"
                elif confirm_yn "下次同步会清理超过 ${new_days} 天的每日记录，确定保存？" n; then
                    db_mutate --argjson days "$new_days" '.meta.access_log_days = $days' && log_ok "保留期已更新。"
                fi
                ;;
            4)
                if [ "$enabled" != true ]; then
                    log_info "访问记录尚未开启。"
                elif lsb_lock_acquire 10; then
                    engine_manage_logs && log_ok "已同步当前运行日志中可用的访问请求。"
                    lsb_lock_release
                fi
                ;;
            0) return 0 ;;
            *) continue ;;
        esac
        press_any_key
    done
}

# Submenu 2: Traffic & Oversell Dashboard
menu_dashboard() {
    while true; do
        printf '\n%s=== 2. 流量统计与超售看板 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 查看超售分配与流量总览看板\n'
        printf '  2) 立即同步内核实时流量 & 检查到期/配额\n'
        printf '  3) 设置本机月套餐参考总额 GB（仅用于计算超售率，不熔断）\n'
        printf '  4) 查看各节点当前实时在线来源 IP\n'
        printf '  5) 租户监控（访问策略 / TCP 连接数 / 拦截 / 配额与到期提醒）\n'
        printf '  6) 租户访问记录（按日归档 / 查询 / 保留天数）\n'
        printf '  0) 返回主菜单\n'
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) dashboard_show_oversell; press_any_key ;;
            2)
                quota_sync_counters || true
                local need_apply=0
                quota_process_monthly_resets && need_apply=1
                quota_evaluate_states && need_apply=1
                if [ "$need_apply" -eq 1 ]; then
                    engine_apply_all || true
                    quota_kill_blocked_ports
                fi
                log_ok "流量已同步，到期与配额状态已更新。"
                press_any_key
                ;;
            3)
                local cur_gb new_gb=""
                cur_gb="$(db_get '.meta.host_monthly_quota_gb // 0')"
                prompt_input new_gb "请输入本机商家月总流量参考值 GB（0=取消参考值）" "$cur_gb" || continue
                new_gb="$(norm_float "$new_gb" 2>/dev/null || true)"
                if [ -n "$new_gb" ]; then
                    if db_mutate --argjson g "$new_gb" '.meta.host_monthly_quota_gb = $g'; then
                        log_ok "已更新本机月套餐参考总额为 ${new_gb} GB。"
                    fi
                else
                    log_err "请输入有效非负数字。"
                fi
                press_any_key
                ;;
            4)
                printf '\n%s=== 各活跃节点当前实时在线来源 IP ===%s\n' "$C_BOLD" "$C_RESET"
                local rows nid port lnote mip ips cnt
                rows="$(jq -r '.nodes[]? | select(.enabled == true and (.status // "active") == "active") | "\(.id)\t\(.listen_port)\t\(.max_ips // 0)\t\(if (.local_note // "") == "" then "-" else .local_note end)"' "$LSB_DB_FILE")"
                if [ -z "$rows" ]; then
                    printf '  (暂无活跃节点)\n'
                else
                    while IFS='	' read -r nid port mip lnote; do
                        [ -z "$nid" ] && continue
                        ips="$(fw_list_node_online_ips "$nid" "$port")"
                        if [ -z "$ips" ]; then
                            cnt=0
                        else
                            cnt="$(printf '%s\n' "$ips" | wc -l | tr -d ' ')"
                        fi
                        printf '  [%s | 端口:%s | 备注:%s] 在线 %s / 上限 %s\n' \
                            "$nid" "$port" "$lnote" "$cnt" "$( [ "$mip" -gt 0 ] && echo "$mip" || echo "不限" )"
                        if [ "$cnt" -gt 0 ]; then
                            printf '%s\n' "$ips" | awk '{ printf "      - %s\n", $1 }'
                        fi
                    done <<EOF
$rows
EOF
                fi
                press_any_key
                ;;
            5) dashboard_show_access; press_any_key ;;
            6) menu_access_logs ;;
            0) return 0 ;;
        esac
    done
}

# Submenu 3: Pure Landing CN Blocking & Anti-Abuse Security
menu_security() {
    while true; do
        local cn_mode wl_cnt blk_priv blk_smtp blk_cn_out ssh_ports
        cn_mode="$(db_get '.security.cn_block_mode // "off"')"
        wl_cnt="$(db_get '.security.whitelist_ips | length')"
        blk_priv="$(db_get 'if .security.block_private_ssrf == null then true else .security.block_private_ssrf end')"
        blk_smtp="$(db_get 'if .security.block_smtp_outbound == null then true else .security.block_smtp_outbound end')"
        blk_cn_out="$(db_get 'if .security.block_cn_outbound == null then false else .security.block_cn_outbound end')"
        ssh_ports="$(db_get '(.security.ssh_ports // [22]) | map(tostring) | join(", ")')"

        printf '\n%s=== 3. 纯落地防直连与安全防护 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '当前入站模式 : %s   (白名单数量: %s, SSH 放行端口: %s)\n' "$cn_mode" "$wl_cnt" "$ssh_ports"
        printf '防火墙后端   : %s\n' "$(fw_cap_summary)"
        if [ "$cn_mode" = "blacklist" ]; then
            printf '实时拦截统计 : CN黑名单已拦截 %s 包\n' "$(fw_get_counter_packets cnt_cn_drop 2>/dev/null || echo 0)"
        elif [ "$cn_mode" = "whitelist" ]; then
            printf '实时拦截统计 : 非白名单已拦截 %s 包\n' "$(fw_get_counter_packets cnt_wl_drop 2>/dev/null || echo 0)"
        fi
        printf '全局出站配置  : 禁内网SSRF=%s | 禁SMTP发信=%s | 禁大陆 IP=%s\n' "$blk_priv" "$blk_smtp" "$blk_cn_out"
        if { [ "$blk_smtp" = true ] || [ "$blk_cn_out" = true ]; } && ! fw_has_uid_filter; then
            log_warn "当前环境缺少 nftables UID 过滤或专用服务用户，全局 SMTP 和大陆出站拦截不可用。"
        fi
        if [ "$blk_cn_out" = true ] && { [ ! -s "${LSB_GEO_DIR}/cn_v4.txt" ] || [ ! -s "${LSB_GEO_DIR}/cn_v6.txt" ]; }; then
            log_warn "全局大陆出站 IP 库不完整，请用选项 5 更新。"
        fi
        printf '大陆入站黑名单例外节点  %s\n' "$(db_get '[.nodes[]? | select(.allow_cn_inbound == true) | .id] | join(", ") | if . == "" then "无" else . end')"
        printf '单节点限制请用 1 → 2 → 节点编号 → 14，可允许大陆连入并禁止访问大陆网站。\n'
        hr
        printf '  1) 开启「屏蔽中国 IP 直连」（黑名单模式，纯落地推荐）\n'
        printf '  2) 开启「仅允许指定中转 IP 连入」（白名单模式，极严防扫）\n'
        printf '  3) 关闭入站地区限制（允许全球直连）\n'
        printf '  4) 管理白名单 IP / CIDR（放行中转机或管理员直连 IP）\n'
        printf '  5) 立即更新中国大陆 IPv4+IPv6 地址库\n'
        printf '  6) 切换出站防滥用开关（SSRF / SMTP / 禁回国出站）\n'
        printf '  7) 更新节点出站规则（大陆域名及双栈 IP，不重启服务）\n'
        printf '  0) 返回主菜单\n'

        local ch="" snap=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1)
                if [ ! -s "${LSB_GEO_DIR}/cn_v4.txt" ]; then
                    log_info "首次启用需要下载中国大陆 IPv4+IPv6 段..."
                    fw_update_cn_lists || { press_any_key; continue; }
                fi
                snap="$(db_snapshot_create)" || continue
                if db_mutate '.security.cn_block_mode = "blacklist"' && fw_apply; then
                    db_snapshot_discard "$snap"
                    log_ok "已开启「屏蔽中国 IP 直连」（仅作用于代理端口，SSH 端口 ${ssh_ports} 已自动保护）。"
                else
                    db_snapshot_restore "$snap"
                    log_err "应用黑名单规则失败，已自动回滚。"
                fi
                press_any_key
                ;;
            2)
                if [ "$wl_cnt" -eq 0 ]; then
                    log_warn "当前白名单为空！开启白名单模式前请先在菜单 4 中添加至少一个中转机 IP。"
                    press_any_key
                    continue
                fi
                snap="$(db_snapshot_create)" || continue
                if db_mutate '.security.cn_block_mode = "whitelist"' && fw_apply; then
                    db_snapshot_discard "$snap"
                    log_ok "已开启「仅允许白名单 IP 连入」模式。"
                else
                    db_snapshot_restore "$snap"
                    log_err "应用白名单规则失败，已自动回滚。"
                fi
                press_any_key
                ;;
            3)
                snap="$(db_snapshot_create)" || continue
                if db_mutate '.security.cn_block_mode = "off"' && fw_apply; then
                    db_snapshot_discard "$snap"
                    log_ok "已关闭入站地区限制。"
                else
                    db_snapshot_restore "$snap"
                fi
                press_any_key
                ;;
            4)
                printf '\n当前白名单 IP/CIDR：\n'
                db_get '.security.whitelist_ips[]?' | awk '{ printf "  • %s\n", $1 }'
                [ "$wl_cnt" -eq 0 ] && printf '  (空)\n'
                printf '\n  a) 添加 IP 或 CIDR    d) 删除 IP 或 CIDR    0) 返回\n'
                local wa="" wip=""
                prompt_input wa "请选择 [a/d/0]" "0" || continue
                case "$wa" in
                    a|A)
                        prompt_input wip "输入要放行的 IP 或 CIDR（如 1.2.3.4 或 10.0.0.0/24）" "" || continue
                        if is_valid_ip_or_cidr "$wip"; then
                            snap="$(db_snapshot_create)" || continue
                            if db_mutate --arg ip "$wip" '.security.whitelist_ips = ((.security.whitelist_ips + [$ip]) | unique)' && fw_apply; then
                                db_snapshot_discard "$snap"
                                log_ok "已添加白名单: $wip"
                            else
                                db_snapshot_restore "$snap"
                                log_err "加载白名单失败，已自动回滚。"
                            fi
                        else
                            log_err "IP / CIDR 格式无效。"
                        fi
                        ;;
                    d|D)
                        prompt_input wip "输入要移除的 IP 或 CIDR" "" || continue
                        snap="$(db_snapshot_create)" || continue
                        if db_mutate --arg ip "$wip" '.security.whitelist_ips = [.security.whitelist_ips[] | select(. != $ip)]' && fw_apply; then
                            db_snapshot_discard "$snap"
                            log_ok "已移除白名单: $wip"
                        else
                            db_snapshot_restore "$snap"
                        fi
                        ;;
                esac
                press_any_key
                ;;
            5)
                if fw_update_cn_lists; then
                    if [ "$cn_mode" != "off" ] || [ "$blk_cn_out" = "true" ]; then
                        fw_apply || log_err "大陆 IP 库已下载，防火墙规则应用失败。"
                    fi
                fi
                press_any_key
                ;;
            6)
                printf '\n  1) 切换 禁止代理访问本机/内网私有 IP (SSRF防护) [当前: %s]\n' "$blk_priv"
                printf '  2) 切换 禁止代理发 SMTP 垃圾邮件 (25/465/587)    [当前: %s]\n' "$blk_smtp"
                printf '  3) 切换 全局禁止出站访问中国大陆 IP（不拦客户端回包） [当前: %s]\n' "$blk_cn_out"
                local sc=""
                prompt_input sc "请选择 [1-3, 0返回]" "0" || continue
                case "$sc" in
                    1)
                        snap="$(db_snapshot_create)" || continue
                        if db_mutate '.security.block_private_ssrf = ((if .security.block_private_ssrf == null then true else .security.block_private_ssrf end) | not)' && engine_apply_all; then
                            db_snapshot_discard "$snap"
                            log_ok "已更新 SSRF 防护设置。"
                        else
                            db_snapshot_restore "$snap"
                        fi
                        ;;
                    2)
                        if [ "$blk_smtp" != true ] && ! fw_has_uid_filter; then
                            log_err "当前环境不支持全局 SMTP 规则，可在节点访问控制中设置禁用目标端口。"
                            press_any_key
                            continue
                        fi
                        snap="$(db_snapshot_create)" || continue
                        if db_mutate '.security.block_smtp_outbound = ((if .security.block_smtp_outbound == null then true else .security.block_smtp_outbound end) | not)' && fw_apply; then
                            db_snapshot_discard "$snap"
                            log_ok "已更新 SMTP 出站拦截设置。"
                        else
                            db_snapshot_restore "$snap"
                        fi
                        ;;
                    3)
                        confirm_yn "此操作影响全部节点的 IP 出站限制，确定继续？" n || continue
                        if [ "$blk_cn_out" != true ]; then
                            if ! fw_has_uid_filter; then
                                log_err "当前环境不支持全局 UID 过滤，请使用节点访问控制。"
                                press_any_key
                                continue
                            fi
                            if [ ! -s "${LSB_GEO_DIR}/cn_v4.txt" ] || [ ! -s "${LSB_GEO_DIR}/cn_v6.txt" ]; then
                                fw_update_cn_lists || { press_any_key; continue; }
                                if [ ! -s "${LSB_GEO_DIR}/cn_v6.txt" ]; then
                                    log_err "IPv6 地址库缺失，未开启全局大陆出站限制。"
                                    press_any_key
                                    continue
                                fi
                            fi
                        fi
                        snap="$(db_snapshot_create)" || continue
                        if db_mutate '.security.block_cn_outbound = ((if .security.block_cn_outbound == null then false else .security.block_cn_outbound end) | not)' && fw_apply; then
                            db_snapshot_discard "$snap"
                            log_ok "已更新禁回国出站设置。"
                        else
                            db_snapshot_restore "$snap"
                        fi
                        ;;
                esac
                press_any_key
                ;;
            7)
                engine_update_cn_rules && log_ok "节点出站规则已更新。"
                press_any_key
                ;;
            0) return 0 ;;
        esac
    done
}

# Submenu 4: Network & System Settings
menu_system() {
    while true; do
        local pub_h v4 v6 ost lvl archive
        pub_h="$(db_get '.meta.public_host // ""')"
        v4="$(db_get '.meta.ipv4 // ""')"
        v6="$(db_get '.meta.ipv6 // ""')"
        ost="$(db_get '.meta.outbound_strategy // "auto"')"
        lvl="$(db_get '.meta.log_level // "error"')"
        archive="$(db_get '.meta.access_log_enabled == true')"

        printf '\n%s=== 4. 系统与网络设置 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '虚拟化与网络拥塞   : %s  |  TCP 拥塞/队列: %s\n' "$(os_virt_label)" "$(os_tcp_net_summary)"
        printf '自定义对外地址/DDNS: %s  (探测 IPv4: %s | IPv6: %s)\n' "${pub_h:-未设置}" "${v4:-无}" "${v6:-无}"
        printf '出站 IP 策略       : %s   日志级别: %s\n' "$ost" "$lvl"
        [ "$archive" = true ] && printf '访问记录已开启，运行日志使用 info。选项 4 将修改关闭访问记录后使用的级别。\n'
        hr
        printf '  1) 设置自定义对外公网 IP / DDNS 域名（用于导出链接）\n'
        printf '  2) 重新自动探测本机公网 IPv4 / IPv6\n'
        printf '  3) 修改出站 IP 优先级（auto / ipv4_only / ipv6_only / prefer_ipv4 / prefer_ipv6）\n'
        printf '  4) 修改 sing-box 日志级别（disabled / error / warn / info）\n'
        printf '  5) 执行自适应网络参数优化（自动识别 LXC/KVM：探测启用 BBR/FQ 与内存匹配缓冲）\n'
        printf '  6) 重新探测防火墙内核能力\n'
        printf '  7) 重新运行本机初始化配置向导（端口数/总流量/总带宽/重置日/落地防护/网络优化）\n'
        printf '  0) 返回主菜单\n'

        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1)
                local nh=""
                prompt_input nh "输入对外域名或共享 NAT IP（输入 clear 清除并恢复自动探测 IP）" "$pub_h" || continue
                [ "$nh" = "clear" ] && nh=""
                if menu_valid_public_host "$nh"; then
                    if db_mutate --arg h "$nh" '.meta.public_host = $h'; then
                        log_ok "已更新对外地址为: ${nh:-自动探测 IP}"
                    fi
                else
                    log_err "地址格式无效，请输入合法域名或 IP（不含 http:// 或端口）。"
                fi
                press_any_key
                ;;
            2)
                log_info "正在探测公网 IP..."
                v4="$(os_detect_ipv4 2>/dev/null || true)"
                v6="$(os_detect_ipv6 2>/dev/null || true)"
                [ -n "$v4" ] && db_mutate --arg v4 "$v4" '.meta.ipv4 = $v4' >/dev/null 2>&1 || true
                [ -n "$v6" ] && db_mutate --arg v6 "$v6" '.meta.ipv6 = $v6' >/dev/null 2>&1 || true
                log_ok "探测完成：IPv4=${v4:-无} | IPv6=${v6:-无}"
                press_any_key
                ;;
            3)
                printf '  1) auto (默认)  2) ipv4_only  3) ipv6_only  4) prefer_ipv4  5) prefer_ipv6\n'
                local oc="" ns="auto" snap=""
                prompt_input oc "请选择 [1-5]" "1" || continue
                case "$oc" in
                    2) ns="ipv4_only" ;;
                    3) ns="ipv6_only" ;;
                    4) ns="prefer_ipv4" ;;
                    5) ns="prefer_ipv6" ;;
                    *) ns="auto" ;;
                esac
                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg s "$ns" '.meta.outbound_strategy = $s' && engine_apply_all; then
                    db_snapshot_discard "$snap"
                    log_ok "出站策略已切换为 ${ns}。"
                else
                    db_snapshot_restore "$snap"
                    log_err "切换出站策略失败，已回滚。"
                fi
                press_any_key
                ;;
            4)
                printf '  1) disabled (最省内存/磁盘)  2) error (推荐)  3) warn  4) info\n'
                local lc="" nl="error" snap=""
                prompt_input lc "请选择 [1-4]" "2" || continue
                case "$lc" in
                    1) nl="disabled" ;;
                    3) nl="warn" ;;
                    4) nl="info" ;;
                    *) nl="error" ;;
                esac
                if [ "$archive" = true ]; then
                    db_mutate --arg l "$nl" '.meta.log_level = $l' && log_ok "已保存关闭访问记录后使用的日志级别。"
                    press_any_key
                    continue
                fi
                snap="$(db_snapshot_create)" || continue
                if db_mutate --arg l "$nl" '.meta.log_level = $l' && engine_apply_all; then
                    db_snapshot_discard "$snap"
                    log_ok "日志级别已设为 ${nl}。"
                else
                    db_snapshot_restore "$snap"
                fi
                press_any_key
                ;;
            5) os_apply_net_tuning 0; press_any_key ;;
            6)
                fw_probe_caps 1
                log_ok "当前防火墙能力: $(fw_cap_summary)"
                press_any_key
                ;;
            7) menu_first_run_wizard 1 ;;
            0) return 0 ;;
        esac
    done
}

# Submenu 5: Backup & Migration
menu_backup() {
    while true; do
        printf '\n%s=== 5. 备份与换鸡迁移 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 立即创建完整备份（含节点、本机备注、流量快照、证书）\n'
        printf '  2) 从备份文件恢复 / 迁移到新机器\n'
        printf '  3) 查看本地备份列表\n'
        printf '  0) 返回主菜单\n'
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) backup_create; press_any_key ;;
            2) backup_restore; press_any_key ;;
            3) backup_list; press_any_key ;;
            0) return 0 ;;
        esac
    done
}

# Atomic, lock-protected self-update (stages inside $LSB_LIB_DIR for same-FS atomic mv + refreshes service/cron)
lsb_self_update() {
    local remote_ver tmp_dir mod
    log_info "正在检查 lxc-singbox 脚本更新..."
    remote_ver="$(http_get "${LSB_RAW_BASE}/lib/core.sh" 15 2>/dev/null | awk -F'"' '/^LSB_VERSION=/{print $2; exit}')"
    if [ -z "$remote_ver" ]; then
        log_err "无法获取远端脚本版本，请检查网络。"
        return 1
    fi

    log_info "本地版本: v${LSB_VERSION}  |  远端版本: v${remote_ver}"
    if [ "$remote_ver" = "$LSB_VERSION" ]; then
        if ! confirm_yn "已是相同版本，是否强制重新拉取覆盖？" "n"; then
            return 0
        fi
    else
        if ! confirm_yn "发现新版本 v${remote_ver}，是否立即更新脚本？" "y"; then
            return 0
        fi
    fi

    lsb_lock_acquire 15 || return 1
    mkdir -p "$LSB_LIB_DIR" "$(dirname "$LSB_BIN_PATH")"
    tmp_dir="$(mktemp -d "${LSB_LIB_DIR}/.upd.XXXXXX")" || { lsb_lock_release; return 1; }
    mkdir -p "${tmp_dir}/lib"

    local modules="core.sh os.sh db.sh engine.sh firewall.sh protocol.sh quota.sh user_node.sh backup.sh menu.sh"
    for mod in $modules; do
        if ! http_download "${LSB_RAW_BASE}/lib/${mod}" "${tmp_dir}/lib/${mod}" 15; then
            rm -rf "$tmp_dir"
            lsb_lock_release
            log_err "下载模块 ${mod} 失败，已放弃更新。"
            return 1
        fi
        if ! sh -n "${tmp_dir}/lib/${mod}" 2>/dev/null; then
            rm -rf "$tmp_dir"
            lsb_lock_release
            log_err "模块 ${mod} 语法校验失败，已放弃更新。"
            return 1
        fi
    done

    if ! http_download "${LSB_RAW_BASE}/bin/lsb" "${tmp_dir}/lsb" 15 || ! sh -n "${tmp_dir}/lsb" 2>/dev/null; then
        rm -rf "$tmp_dir"
        lsb_lock_release
        log_err "下载主入口 lsb 失败或校验失败，已放弃更新。"
        return 1
    fi

    for mod in $modules; do
        chmod 644 "${tmp_dir}/lib/${mod}"
        mv -f "${tmp_dir}/lib/${mod}" "${LSB_LIB_DIR}/${mod}"
    done
    local bin_tmp
    bin_tmp="$(mktemp "$(dirname "$LSB_BIN_PATH")/.lsb.XXXXXX")"
    cp "${tmp_dir}/lsb" "$bin_tmp"
    chmod 755 "$bin_tmp"
    mv -f "$bin_tmp" "$LSB_BIN_PATH"
    rm -rf "$tmp_dir"

    # Refresh service unit & cron definitions to match updated release
    # shellcheck disable=SC1090
    . "${LSB_LIB_DIR}/os.sh"
    # shellcheck disable=SC1090
    . "${LSB_LIB_DIR}/engine.sh"
    os_detect
    engine_install_service >/dev/null 2>&1 || true
    os_install_cron_jobs >/dev/null 2>&1 || true
    lsb_lock_release

    log_ok "脚本已成功更新至 v${remote_ver}！请重新输入 lsb 运行新版本。"
    exit 0
}

# Full uninstall of everything (double confirmation + separate double confirmation for safe auto-installed deps)
lsb_full_uninstall() {
    local tracked_pkgs
    tracked_pkgs="$(pkg_list_tracked_present | tr '\n' ' ' | sed 's/ *$//')"

    printf '\n%s====================================================================%s\n' "$C_RED" "$C_RESET"
    printf '%s  [危险操作] 彻底卸载 lxc-singbox 脚本及全部运行环境%s\n' "$C_RED" "$C_RESET"
    printf '%s====================================================================%s\n' "$C_RED" "$C_RESET"
    printf '将彻底清理以下内容：\n'
    printf '  1. 停止并删除系统服务 (%s) 与定时/开机任务\n' "$LSB_SVC_NAME"
    printf '  2. 删除独立防火墙表 (table inet %s) 及规则文件（不影响宿主机其他规则）\n' "$LSB_NFT_TABLE"
    printf '  3. 删除 sing-box 内核、脚本库与快捷命令 (%s, %s)\n' "$LSB_LIB_DIR" "$LSB_BIN_PATH"
    printf '  4. 删除所有配置、节点数据库、证书、日志与备份 (%s, %s)\n' "$LSB_ETC_DIR" "$LSB_LOG_DIR"
    printf '  5. 移除专用低权限系统用户 (%s)\n' "$LSB_SVC_USER"
    if [ -n "$tracked_pkgs" ]; then
        printf '  6. 可选安全清理脚本自动安装的依赖包: %s%s%s\n' "$C_YELLOW" "$tracked_pkgs" "$C_RESET"
    fi
    printf '\n'

    if ! confirm_yn "第一次确认：确定要彻底卸载整个脚本与全部数据吗？（建议先备份）" "n"; then
        log_info "已取消卸载。"
        return 0
    fi

    local word=""
    printf '第二次确认：请输入大写 UNINSTALL 以执行彻底卸载: '
    IFS= read -r word || word=""
    if [ "$word" != "UNINSTALL" ]; then
        log_info "输入不匹配，已安全取消卸载。"
        return 0
    fi

    local remove_pkgs=0
    if [ -n "$tracked_pkgs" ]; then
        printf '\n检测到以下软件包由本脚本自动安装（系统原本未安装，且卸载前会自动检查反向依赖防止误删）：\n  %s%s%s\n' "$C_YELLOW" "$tracked_pkgs" "$C_RESET"
        if confirm_yn "是否一并卸载这些自动安装的依赖包？" "n"; then
            local pword=""
            printf '请再次输入 YES 确认卸载上述依赖包（回车跳过卸载依赖）: '
            IFS= read -r pword || pword=""
            [ "$pword" = "YES" ] && remove_pkgs=1
        fi
    fi

    log_info "正在停止服务与定时任务..."
    engine_stop
    os_remove_cron_jobs
    if [ "$LSB_INIT" = "systemd" ]; then
        systemctl disable "$LSB_SVC_NAME" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${LSB_SVC_NAME}.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    elif [ "$LSB_INIT" = "openrc" ]; then
        rc-update del "$LSB_SVC_NAME" default >/dev/null 2>&1 || true
        rm -f "/etc/init.d/${LSB_SVC_NAME}"
    fi

    log_info "正在清理防火墙规则..."
    fw_teardown

    if [ "$remove_pkgs" -eq 1 ]; then
        pkg_remove_tracked
    fi

    log_info "正在删除程序文件、数据目录与系统用户..."
    os_remove_service_user
    rm -rf "$LSB_ETC_DIR" "$LSB_LIB_DIR" "$LSB_LOG_DIR" "$LSB_RUN_DIR" "/tmp/lxc-singbox.lock"
    rm -f "$LSB_BIN_PATH" "/run/${LSB_SVC_NAME}.pid"

    printf '\n%s[完成] lxc-singbox 及相关环境已彻底卸载清理完毕！%s\n' "$C_GREEN" "$C_RESET"
    exit 0
}

# Submenu 6: Kernel & Script Maintenance
menu_maintenance() {
    while true; do
        printf '\n%s=== 6. 内核与脚本维护 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 查看内核运行状态、内存占用、监听端口与日志\n'
        printf '  2) 重启 sing-box 内核\n'
        printf '  3) 启动 sing-box 内核\n'
        printf '  4) 停止 sing-box 内核\n'
        printf '  5) 检查并更新 sing-box 内核（失败自动回滚）\n'
        printf '  6) 检查并更新 lsb 管理脚本\n'
        printf '  7) 重装 / 修复系统服务与内存限制 (GOMEMLIMIT)\n'
        printf '  8) 仅卸载 sing-box 内核（保留节点数据）\n'
        printf '  9) %s彻底卸载脚本及全部环境（含自动安装依赖清理）%s\n' "$C_RED" "$C_RESET"
        printf '  0) 返回主菜单\n'

        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) engine_show_status; press_any_key ;;
            2) engine_restart && log_ok "sing-box 已重启。"; press_any_key ;;
            3) engine_start && log_ok "sing-box 已启动。"; press_any_key ;;
            4) engine_stop && log_ok "sing-box 已停止。"; press_any_key ;;
            5) engine_check_and_upgrade; press_any_key ;;
            6) lsb_self_update; press_any_key ;;
            7)
                if [ ! -x "$LSB_SINGBOX_BIN" ]; then
                    engine_install_binary || { press_any_key; continue; }
                fi
                engine_install_service
                os_install_cron_jobs
                engine_apply_all && log_ok "服务、定时任务与内存限制已刷新。"
                press_any_key
                ;;
            8) engine_uninstall_kernel; press_any_key ;;
            9) lsb_full_uninstall; press_any_key ;;
            0) return 0 ;;
        esac
    done
}

menu_main() {
    if [ "$(db_get 'if .meta.initialized == null then false else .meta.initialized end' 2>/dev/null || echo "false")" != "true" ]; then
        menu_first_run_wizard 0
    fi

    while true; do
        menu_header
        printf '  %s1)%s 节点 / 租户管理     %s— 新增 7 大协议 / 列表与到期 / 编辑限额 / 链接与二维码%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '  %s2)%s 流量与超售看板      %s— 租户监控与提醒 / 访问记录 / 在线来源 IP%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '  %s3)%s 纯落地防直连与安全  %s— 屏蔽中国 IP 直连 / 中转白名单 / 出站防滥用%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '  %s4)%s 系统与网络设置      %s— 本机向导 / 公网 IP / 出站策略 / 日志 / LXC 优化%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '  %s5)%s 备份与换鸡迁移      %s— 一键打包备份 / 异机恢复无缝续命%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '  %s6)%s 内核与脚本维护      %s— 状态 / 重启 / 更新 / 卸载内核 / 彻底卸载%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '  %s0)%s 退出菜单\n' "$C_YELLOW" "$C_RESET"
        hr

        local ch=""
        prompt_input ch "请输入菜单编号 [0-6]" "0" || { printf '\n已退出。\n'; exit 0; }
        case "$ch" in
            1) menu_nodes ;;
            2) menu_dashboard ;;
            3) menu_security ;;
            4) menu_system ;;
            5) menu_backup ;;
            6) menu_maintenance ;;
            0) printf '已退出，随时输入 lsb 再次打开管理菜单。\n'; exit 0 ;;
            *) log_warn "无效选项，请输入 0-6。" ;;
        esac
    done
}
