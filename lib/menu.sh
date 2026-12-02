#!/bin/sh
# lxc-singbox - menu.sh
# Clean, human-friendly interactive menu system launched via `lsb`.

menu_header() {
    local ver pid rss ram_tot ram_used cn_mode nact ntot host fw_st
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
        *)         cn_mode="${C_GRAY}关闭${C_RESET}" ;;
    esac

    ntot="$(db_get '.nodes | length' 2>/dev/null || echo 0)"
    nact="$(db_get '[.nodes[]? | select(.enabled == true and (.status // "active") == "active")] | length' 2>/dev/null || echo 0)"
    host="$(db_effective_host 2>/dev/null || echo "未设置")"
    fw_probe_caps 0
    fw_st="$FW_BACKEND"

    printf '\n'
    hr
    printf '%s  lxc-singbox (lsb) v%s  |  极致轻量 LXC 合租节点管理%s\n' "$C_BOLD" "$LSB_VERSION" "$C_RESET"
    hr
    printf '  系统: %s (%s/%s)   容器内存: %s / %s MB   防火墙: %s\n' "$LSB_OS" "$LSB_ARCH" "$LSB_INIT" "$ram_used" "$ram_tot" "$fw_st"
    printf '  内核: sing-box %s [%b]   节点: 活跃 %s/%s   对外地址: %s\n' "$ver" "$pid" "$nact" "$ntot" "$host"
    printf '  落地防护: %b\n' "$cn_mode"
    hr
}

# Submenu 1: Node Management
menu_nodes() {
    while true; do
        printf '\n%s=== 1. 节点管理 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 新增节点（支持 7 大主流协议，附特点说明）\n'
        printf '  2) 节点列表与详情编辑（备注/限额/限速/连接数/到期/重置/删除）\n'
        printf '  3) 查看 / 导出节点分享链接\n'
        printf '  4) 生成节点二维码（按需单独生成）\n'
        printf '  0) 返回主菜单\n'
        local ch=""
        prompt_input ch "请选择" "0"
        case "$ch" in
            1) node_add_interactive; press_any_key ;;
            2) node_manage_single ;;
            3) node_show_links_interactive; press_any_key ;;
            4) node_qr_interactive; press_any_key ;;
            0) return 0 ;;
        esac
    done
}

# Submenu 2: User Management
menu_users() {
    while true; do
        printf '\n%s=== 2. 用户管理 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 查看用户列表与流量汇总\n'
        printf '  2) 新增租户用户\n'
        printf '  3) 管理指定用户（改备注/启停/导出全部链接/清零流量/删除）\n'
        printf '  0) 返回主菜单\n'
        local ch=""
        prompt_input ch "请选择" "0"
        case "$ch" in
            1) user_list_table; press_any_key ;;
            2) user_create_interactive; press_any_key ;;
            3) user_manage_single ;;
            0) return 0 ;;
        esac
    done
}

# Submenu 3: Traffic & Oversell Dashboard
menu_dashboard() {
    while true; do
        printf '\n%s=== 3. 流量统计与超售看板 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 查看超售分配与流量总览看板\n'
        printf '  2) 立即同步内核实时流量 & 检查到期/配额\n'
        printf '  3) 设置本机月套餐参考总额 GB（仅用于计算超售率，不熔断）\n'
        printf '  4) 查看各节点当前在线客户端 IP\n'
        printf '  0) 返回主菜单\n'
        local ch=""
        prompt_input ch "请选择" "0"
        case "$ch" in
            1) dashboard_show_oversell; press_any_key ;;
            2)
                quota_sync_counters || true
                if quota_process_monthly_resets || quota_evaluate_states; then
                    engine_apply_all || true
                fi
                log_ok "流量已同步，到期与配额状态已更新。"
                press_any_key
                ;;
            3)
                local cur_gb new_gb
                cur_gb="$(db_get '.meta.host_monthly_quota_gb // 0')"
                prompt_input new_gb "请输入本机商家月总流量参考值 GB（0=取消参考值）" "$cur_gb"
                if is_nonneg_float "$new_gb"; then
                    db_mutate --argjson g "$new_gb" '.meta.host_monthly_quota_gb = $g'
                    log_ok "已更新本机月套餐参考总额为 ${new_gb} GB。"
                else
                    log_err "请输入有效非负数字。"
                fi
                press_any_key
                ;;
            4)
                printf '\n%s=== 各活跃节点当前在线来源 IP ===%s\n' "$C_BOLD" "$C_RESET"
                local rows nid port lnote mip ips cnt
                rows="$(jq -r '.nodes[]? | select(.enabled == true and (.status // "active") == "active") | "\(.id)\t\(.listen_port)\t\(.max_ips // 0)\t\(.local_note // "-")"' "$LSB_DB_FILE")"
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
            0) return 0 ;;
        esac
    done
}

# Submenu 4: Pure Landing CN Blocking & Anti-Abuse Security
menu_security() {
    while true; do
        local cn_mode wl_cnt blk_priv blk_smtp blk_cn_out ssh_ports cn_ts
        cn_mode="$(db_get '.security.cn_block_mode // "off"')"
        wl_cnt="$(db_get '.security.whitelist_ips | length')"
        blk_priv="$(db_get '.security.block_private_ssrf // true')"
        blk_smtp="$(db_get '.security.block_smtp_outbound // true')"
        blk_cn_out="$(db_get '.security.block_cn_outbound // false')"
        ssh_ports="$(db_get '(.security.ssh_ports // [22]) | map(tostring) | join(", ")')"
        cn_ts="$(db_get '.security.cn_updated_at // 0')"

        printf '\n%s=== 4. 纯落地防直连与安全防护 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '当前入站模式 : %s   (白名单数量: %s, SSH 放行端口: %s)\n' "$cn_mode" "$wl_cnt" "$ssh_ports"
        printf '防火墙后端   : %s\n' "$(fw_cap_summary)"
        printf '出站防滥用   : 禁内网SSRF=%s | 禁SMTP发信=%s | 禁回国出站=%s\n' "$blk_priv" "$blk_smtp" "$blk_cn_out"
        hr
        printf '  1) 开启「屏蔽中国 IP 直连」（黑名单模式，纯落地推荐）\n'
        printf '  2) 开启「仅允许指定中转 IP 连入」（白名单模式，极严防扫）\n'
        printf '  3) 关闭入站地区限制（允许全球直连）\n'
        printf '  4) 管理白名单 IP / CIDR（放行中转机或管理员直连 IP）\n'
        printf '  5) 立即更新中国大陆 IPv4+IPv6 地址库\n'
        printf '  6) 切换出站防滥用开关（SSRF / SMTP / 禁回国出站）\n'
        printf '  0) 返回主菜单\n'

        local ch=""
        prompt_input ch "请选择" "0"
        case "$ch" in
            1)
                if [ ! -s "${LSB_GEO_DIR}/cn_v4.txt" ]; then
                    log_info "首次启用需要下载中国大陆 IPv4+IPv6 段..."
                    fw_update_cn_lists || { press_any_key; continue; }
                fi
                db_mutate '.security.cn_block_mode = "blacklist"'
                if fw_apply; then
                    log_ok "已开启「屏蔽中国 IP 直连」（仅作用于代理端口，SSH 端口 ${ssh_ports} 已自动保护）。"
                fi
                press_any_key
                ;;
            2)
                if [ "$wl_cnt" -eq 0 ]; then
                    log_warn "当前白名单为空！开启白名单模式前请先在菜单 4 中添加至少一个中转机 IP。"
                    press_any_key
                    continue
                fi
                db_mutate '.security.cn_block_mode = "whitelist"'
                fw_apply && log_ok "已开启「仅允许白名单 IP 连入」模式。"
                press_any_key
                ;;
            3)
                db_mutate '.security.cn_block_mode = "off"'
                fw_apply && log_ok "已关闭入站地区限制。"
                press_any_key
                ;;
            4)
                printf '\n当前白名单 IP/CIDR：\n'
                db_get '.security.whitelist_ips[]?' | awk '{ printf "  • %s\n", $1 }'
                [ "$wl_cnt" -eq 0 ] && printf '  (空)\n'
                printf '\n  a) 添加 IP 或 CIDR    d) 删除 IP 或 CIDR    0) 返回\n'
                local wa="" wip=""
                prompt_input wa "请选择 [a/d/0]" "0"
                case "$wa" in
                    a|A)
                        prompt_input wip "输入要放行的 IP 或 CIDR（如 1.2.3.4 或 10.0.0.0/24）" ""
                        if is_valid_ip_or_cidr "$wip"; then
                            db_mutate --arg ip "$wip" '.security.whitelist_ips = ((.security.whitelist_ips + [$ip]) | unique)'
                            fw_apply && log_ok "已添加白名单: $wip"
                        else
                            log_err "IP / CIDR 格式无效。"
                        fi
                        ;;
                    d|D)
                        prompt_input wip "输入要移除的 IP 或 CIDR" ""
                        db_mutate --arg ip "$wip" '.security.whitelist_ips = [.security.whitelist_ips[] | select(. != $ip)]'
                        fw_apply && log_ok "已移除白名单: $wip"
                        ;;
                esac
                press_any_key
                ;;
            5)
                if fw_update_cn_lists; then
                    [ "$cn_mode" != "off" ] || [ "$blk_cn_out" = "true" ] && fw_apply
                fi
                press_any_key
                ;;
            6)
                printf '\n  1) 切换 禁止代理访问本机/内网私有 IP (SSRF防护) [当前: %s]\n' "$blk_priv"
                printf '  2) 切换 禁止代理发 SMTP 垃圾邮件 (25/465/587)    [当前: %s]\n' "$blk_smtp"
                printf '  3) 切换 禁止租户通过落地机出站访问中国大陆 IP     [当前: %s]\n' "$blk_cn_out"
                local sc=""
                prompt_input sc "请选择 [1-3, 0返回]" "0"
                case "$sc" in
                    1)
                        db_mutate '.security.block_private_ssrf = ((.security.block_private_ssrf // true) | not)'
                        engine_apply_all && log_ok "已更新 SSRF 防护设置。"
                        ;;
                    2)
                        db_mutate '.security.block_smtp_outbound = ((.security.block_smtp_outbound // true) | not)'
                        fw_apply && log_ok "已更新 SMTP 出站拦截设置。"
                        ;;
                    3)
                        if [ "$blk_cn_out" != "true" ] && [ ! -s "${LSB_GEO_DIR}/cn_v4.txt" ]; then
                            fw_update_cn_lists || { press_any_key; continue; }
                        fi
                        db_mutate '.security.block_cn_outbound = ((.security.block_cn_outbound // false) | not)'
                        fw_apply && log_ok "已更新禁回国出站设置。"
                        ;;
                esac
                press_any_key
                ;;
            0) return 0 ;;
        esac
    done
}

# Submenu 5: Network & System Settings
menu_system() {
    while true; do
        local pub_h v4 v6 ost lvl
        pub_h="$(db_get '.meta.public_host // ""')"
        v4="$(db_get '.meta.ipv4 // ""')"
        v6="$(db_get '.meta.ipv6 // ""')"
        ost="$(db_get '.meta.outbound_strategy // "auto"')"
        lvl="$(db_get '.meta.log_level // "error"')"

        printf '\n%s=== 5. 系统与网络设置 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '自定义对外地址/DDNS: %s  (探测 IPv4: %s | IPv6: %s)\n' "${pub_h:-未设置}" "${v4:-无}" "${v6:-无}"
        printf '出站 IP 策略       : %s   日志级别: %s\n' "$ost" "$lvl"
        hr
        printf '  1) 设置自定义对外公网 IP / DDNS 域名（用于导出链接）\n'
        printf '  2) 重新自动探测本机公网 IPv4 / IPv6\n'
        printf '  3) 修改出站 IP 优先级（auto / ipv4_only / ipv6_only / prefer_ipv4 / prefer_ipv6）\n'
        printf '  4) 修改 sing-box 日志级别（disabled / error / warn / info）\n'
        printf '  5) 执行 LXC 温和网络参数优化（自动跳过容器只读项）\n'
        printf '  6) 重新探测容器防火墙内核能力\n'
        printf '  0) 返回主菜单\n'

        local ch=""
        prompt_input ch "请选择" "0"
        case "$ch" in
            1)
                local nh=""
                prompt_input nh "输入对外域名或共享 NAT IP（输入 clear 清除并恢复自动探测 IP）" "$pub_h"
                [ "$nh" = "clear" ] && nh=""
                db_mutate --arg h "$nh" '.meta.public_host = $h'
                log_ok "已更新对外地址为: ${nh:-自动探测 IP}"
                press_any_key
                ;;
            2)
                log_info "正在探测公网 IP..."
                v4="$(os_detect_ipv4 2>/dev/null || true)"
                v6="$(os_detect_ipv6 2>/dev/null || true)"
                db_mutate --arg v4 "$v4" --arg v6 "$v6" '.meta.ipv4 = $v4 | .meta.ipv6 = $v6'
                log_ok "探测完成：IPv4=${v4:-无} | IPv6=${v6:-无}"
                press_any_key
                ;;
            3)
                printf '  1) auto (默认)  2) ipv4_only  3) ipv6_only  4) prefer_ipv4  5) prefer_ipv6\n'
                local oc="" ns="auto"
                prompt_input oc "请选择 [1-5]" "1"
                case "$oc" in
                    2) ns="ipv4_only" ;;
                    3) ns="ipv6_only" ;;
                    4) ns="prefer_ipv4" ;;
                    5) ns="prefer_ipv6" ;;
                    *) ns="auto" ;;
                esac
                db_mutate --arg s "$ns" '.meta.outbound_strategy = $s'
                engine_apply_all && log_ok "出站策略已切换为 ${ns}。"
                press_any_key
                ;;
            4)
                printf '  1) disabled (最省内存/磁盘)  2) error (推荐)  3) warn  4) info\n'
                local lc="" nl="error"
                prompt_input lc "请选择 [1-4]" "2"
                case "$lc" in
                    1) nl="disabled" ;;
                    3) nl="warn" ;;
                    4) nl="info" ;;
                    *) nl="error" ;;
                esac
                db_mutate --arg l "$nl" '.meta.log_level = $l'
                engine_apply_all && log_ok "日志级别已设为 ${nl}。"
                press_any_key
                ;;
            5) os_apply_lxc_safe_tuning; press_any_key ;;
            6)
                fw_probe_caps 1
                log_ok "当前防火墙能力: $(fw_cap_summary)"
                press_any_key
                ;;
            0) return 0 ;;
        esac
    done
}

# Submenu 6: Backup & Migration
menu_backup() {
    while true; do
        printf '\n%s=== 6. 备份与换鸡迁移 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 立即创建完整备份（含用户、节点、本机备注、流量快照、证书）\n'
        printf '  2) 从备份文件恢复 / 迁移到新机器\n'
        printf '  3) 查看本地备份列表\n'
        printf '  0) 返回主菜单\n'
        local ch=""
        prompt_input ch "请选择" "0"
        case "$ch" in
            1) backup_create; press_any_key ;;
            2) backup_restore; press_any_key ;;
            3) backup_list; press_any_key ;;
            0) return 0 ;;
        esac
    done
}

# Self-update lsb script modules from GitHub (validates POSIX syntax before swap)
lsb_self_update() {
    local remote_ver tmp_dir mod f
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

    tmp_dir="$(mktemp -d)" || return 1
    mkdir -p "${tmp_dir}/lib"
    local modules="core.sh os.sh db.sh engine.sh firewall.sh protocol.sh quota.sh user_node.sh backup.sh menu.sh"
    for mod in $modules; do
        if ! http_download "${LSB_RAW_BASE}/lib/${mod}" "${tmp_dir}/lib/${mod}" 15; then
            rm -rf "$tmp_dir"
            log_err "下载模块 ${mod} 失败，已放弃更新。"
            return 1
        fi
        if ! sh -n "${tmp_dir}/lib/${mod}" 2>/dev/null; then
            rm -rf "$tmp_dir"
            log_err "模块 ${mod} 语法校验失败，已放弃更新。"
            return 1
        fi
    done

    if ! http_download "${LSB_RAW_BASE}/bin/lsb" "${tmp_dir}/lsb" 15 || ! sh -n "${tmp_dir}/lsb" 2>/dev/null; then
        rm -rf "$tmp_dir"
        log_err "下载主入口 lsb 失败或校验失败，已放弃更新。"
        return 1
    fi

    mkdir -p "$LSB_LIB_DIR"
    for mod in $modules; do
        chmod 644 "${tmp_dir}/lib/${mod}"
        mv -f "${tmp_dir}/lib/${mod}" "${LSB_LIB_DIR}/${mod}"
    done
    chmod 755 "${tmp_dir}/lsb"
    mv -f "${tmp_dir}/lsb" "$LSB_BIN_PATH"
    rm -rf "$tmp_dir"

    log_ok "脚本已成功更新至 v${remote_ver}！请重新输入 lsb 运行新版本。"
    exit 0
}

# Full uninstall of everything (double confirmation + separate double confirmation for auto-installed deps)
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
    printf '  4. 删除所有配置、用户数据库、证书、日志与备份 (%s, %s)\n' "$LSB_ETC_DIR" "$LSB_LOG_DIR"
    printf '  5. 移除专用低权限系统用户 (%s)\n' "$LSB_SVC_USER"
    if [ -n "$tracked_pkgs" ]; then
        printf '  6. 可选清理脚本自动安装的依赖包: %s%s%s\n' "$C_YELLOW" "$tracked_pkgs" "$C_RESET"
    fi
    printf '\n'

    # Confirmation 1
    if ! confirm_yn "第一次确认：确定要彻底卸载整个脚本与全部数据吗？（建议先备份）" "n"; then
        log_info "已取消卸载。"
        return 0
    fi

    # Confirmation 2 (typed keyword to prevent accidents)
    local word=""
    printf '第二次确认：请输入大写 UNINSTALL 以执行彻底卸载: '
    IFS= read -r word || word=""
    if [ "$word" != "UNINSTALL" ]; then
        log_info "输入不匹配，已安全取消卸载。"
        return 0
    fi

    # Separate double confirmation for removing auto-installed packages (e.g. jq, nftables, qrencode)
    local remove_pkgs=0
    if [ -n "$tracked_pkgs" ]; then
        printf '\n检测到以下软件包由本脚本自动安装（系统原本未安装）：\n  %s%s%s\n' "$C_YELLOW" "$tracked_pkgs" "$C_RESET"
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
    rm -rf "$LSB_ETC_DIR" "$LSB_LIB_DIR" "$LSB_LOG_DIR" "$LSB_RUN_DIR"
    rm -f "$LSB_BIN_PATH"

    printf '\n%s[完成] lxc-singbox 及相关环境已彻底卸载清理完毕！%s\n' "$C_GREEN" "$C_RESET"
    exit 0
}

# Submenu 7: Kernel & Script Maintenance
menu_maintenance() {
    while true; do
        printf '\n%s=== 7. 内核与脚本维护 ===%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) 查看内核运行状态、内存占用、监听端口与日志\n'
        printf '  2) 重启 sing-box 内核\n'
        printf '  3) 启动 sing-box 内核\n'
        printf '  4) 停止 sing-box 内核\n'
        printf '  5) 检查并更新 sing-box 内核（失败自动回滚）\n'
        printf '  6) 检查并更新 lsb 管理脚本\n'
        printf '  7) 重装 / 修复系统服务与内存限制 (GOMEMLIMIT)\n'
        printf '  8) 仅卸载 sing-box 内核（保留用户与节点数据）\n'
        printf '  9) %s彻底卸载脚本及全部环境（含自动安装依赖清理）%s\n' "$C_RED" "$C_RESET"
        printf '  0) 返回主菜单\n'

        local ch=""
        prompt_input ch "请选择" "0"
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

# Main interactive loop launched by `lsb`
menu_main() {
    while true; do
        menu_header
        printf '  %s1)%s 节点管理            %s— 新增 7 种主流协议 / 编辑限额 / 导出链接 / 二维码%s\n' "$C_GREEN" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '  %s2)%s 用户管理            %s— 租户列表 / 隐私备注 / 启停联动 / 批量导出链接%s\n' "$C_GREEN" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '  %s3)%s 流量与超售看板      %s— 实时流量统计 / 超售分配占比 / 在线客户端 IP%s\n' "$C_GREEN" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '  %s4)%s 纯落地防直连与安全  %s— 屏蔽中国 IP 直连 / 中转白名单 / 出站防滥用%s\n' "$C_GREEN" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '  %s5)%s 系统与网络设置      %s— 公网 IP 与 DDNS / 出站策略 / 日志 / LXC 优化%s\n' "$C_GREEN" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '  %s6)%s 备份与换鸡迁移      %s— 一键打包备份 / 异机恢复无缝续命%s\n' "$C_GREEN" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '  %s7)%s 内核与脚本维护      %s— 状态 / 重启 / 更新 / 卸载内核 / 彻底卸载%s\n' "$C_GREEN" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '  %s0)%s 退出菜单\n' "$C_GRAY" "$C_RESET"
        hr

        local ch=""
        prompt_input ch "请输入菜单编号 [0-7]" "0"
        case "$ch" in
            1) menu_nodes ;;
            2) menu_users ;;
            3) menu_dashboard ;;
            4) menu_security ;;
            5) menu_system ;;
            6) menu_backup ;;
            7) menu_maintenance ;;
            0) printf '已退出，随时输入 lsb 再次打开管理菜单。\n'; exit 0 ;;
            *) log_warn "无效选项，请输入 0-7。" ;;
        esac
    done
}
