#!/bin/sh
# lxc-singbox - engine.sh
# sing-box lifecycle: musl/glibc install, SHA-256 check, atomic upgrade with rollback,
# self-signed TLS cert, 1.12-1.14+ config with domain-resolving SSRF guard,
# hardened systemd & OpenRC services, GOMEMLIMIT/GOGC tuning, status, and clean uninstall.

engine_current_version() {
    if [ ! -x "$LSB_SINGBOX_BIN" ]; then
        echo ""
        return 1
    fi
    "$LSB_SINGBOX_BIN" version 2>/dev/null | awk 'NR==1{print $3; exit}'
}

engine_latest_release_json() {
    http_get "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 15
}

engine_ensure_self_cert() {
    local cert="${LSB_CERT_DIR}/self.cer"
    local key="${LSB_CERT_DIR}/self.key"

    if [ -s "$cert" ] && [ -s "$key" ]; then
        return 0
    fi

    mkdir -p "$LSB_CERT_DIR"
    if [ ! -x "$LSB_SINGBOX_BIN" ]; then
        log_err "sing-box 内核尚未安装，无法生成自签 TLS 证书。"
        return 1
    fi

    local raw tmp_cert tmp_key
    raw="$("$LSB_SINGBOX_BIN" generate tls-keypair "www.bing.com" -m 120 2>/dev/null)" || {
        log_err "生成自签 TLS 证书失败。"
        return 1
    }

    tmp_key="$(mktemp "${LSB_CERT_DIR}/.key.XXXXXX")" || return 1
    tmp_cert="$(mktemp "${LSB_CERT_DIR}/.cer.XXXXXX")" || { rm -f "$tmp_key"; return 1; }

    printf '%s\n' "$raw" | awk '/-----BEGIN PRIVATE KEY-----/,/-----END PRIVATE KEY-----/' > "$tmp_key"
    printf '%s\n' "$raw" | awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' > "$tmp_cert"

    if [ ! -s "$tmp_key" ] || [ ! -s "$tmp_cert" ]; then
        rm -f "$tmp_key" "$tmp_cert"
        log_err "解析 sing-box 自签证书输出失败。"
        return 1
    fi

    chmod 640 "$tmp_key" 2>/dev/null || chmod 600 "$tmp_key"
    chmod 644 "$tmp_cert"
    mv -f "$tmp_key" "$key"
    mv -f "$tmp_cert" "$cert"
    engine_fix_permissions
    return 0
}

# Hardened directory & file ownership:
# LSB_LOG_DIR stays owned by root:lsb (0750) so unprivileged `lsb` CANNOT plant symlinks in it;
# sing-box.log itself is pre-created as regular file owned by lsb:lsb (0640).
engine_fix_permissions() {
    mkdir -p "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_LOG_DIR" "$LSB_GEO_DIR"
    if id "$LSB_SVC_USER" >/dev/null 2>&1; then
        chown root:"$LSB_SVC_USER" "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_LOG_DIR" "$LSB_GEO_DIR" 2>/dev/null || true
        chmod 750 "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_LOG_DIR" "$LSB_GEO_DIR" 2>/dev/null || true
        [ -f "$LSB_CFG_FILE" ] && chown root:"$LSB_SVC_USER" "$LSB_CFG_FILE" 2>/dev/null && chmod 640 "$LSB_CFG_FILE" 2>/dev/null || true
        [ -f "${LSB_CERT_DIR}/self.key" ] && chown root:"$LSB_SVC_USER" "${LSB_CERT_DIR}/self.key" 2>/dev/null && chmod 640 "${LSB_CERT_DIR}/self.key" 2>/dev/null || true
        [ -f "${LSB_CERT_DIR}/self.cer" ] && chmod 644 "${LSB_CERT_DIR}/self.cer" 2>/dev/null || true
        if [ ! -L "$LSB_SINGBOX_LOG" ]; then
            [ -e "$LSB_SINGBOX_LOG" ] || : > "$LSB_SINGBOX_LOG"
            chown "${LSB_SVC_USER}:${LSB_SVC_USER}" "$LSB_SINGBOX_LOG" 2>/dev/null || true
            chmod 640 "$LSB_SINGBOX_LOG" 2>/dev/null || true
        fi
    fi
}

engine_install_binary() {
    local target_ver="${1:-}"
    local rel_json tag ver asset_url asset_name asset_digest
    local tmp_dir archive extracted_bin new_bin backup_bin

    [ -z "$LSB_ARCH" ] && os_detect
    mkdir -p "$LSB_LIB_DIR"

    log_info "正在获取 sing-box 最新版本信息..."
    if [ -n "$target_ver" ]; then
        tag="v${target_ver#v}"
        rel_json="$(http_get "https://api.github.com/repos/SagerNet/sing-box/releases/tags/${tag}" 15)" || {
            log_err "获取指定版本 ${tag} 失败。"
            return 1
        }
    else
        rel_json="$(engine_latest_release_json)" || {
            log_err "无法连接 GitHub API 获取 sing-box 版本，请检查网络。"
            return 1
        }
        tag="$(printf '%s' "$rel_json" | jq -r '.tag_name // empty')"
    fi

    [ -z "$tag" ] && { log_err "解析版本号失败。"; return 1; }
    ver="${tag#v}"

    if [ "$LSB_IS_MUSL" -eq 1 ]; then
        asset_name="sing-box-${ver}-linux-${LSB_ARCH}-musl.tar.gz"
    else
        asset_name="sing-box-${ver}-linux-${LSB_ARCH}.tar.gz"
    fi

    asset_url="$(printf '%s' "$rel_json" | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .browser_download_url' | head -n 1)"
    asset_digest="$(printf '%s' "$rel_json" | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .digest // empty' | head -n 1)"

    if [ -z "$asset_url" ]; then
        asset_name="sing-box-${ver}-linux-${LSB_ARCH}.tar.gz"
        asset_url="$(printf '%s' "$rel_json" | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .browser_download_url' | head -n 1)"
        asset_digest="$(printf '%s' "$rel_json" | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .digest // empty' | head -n 1)"
    fi

    if [ -z "$asset_url" ]; then
        log_err "未找到适配当前架构 (${LSB_ARCH}) 的 sing-box 安装包。"
        return 1
    fi

    tmp_dir="$(mktemp -d "${LSB_LIB_DIR}/.dl.XXXXXX")" || return 1
    archive="${tmp_dir}/${asset_name}"

    log_info "正在下载 ${asset_name} ..."
    if ! http_download "$asset_url" "$archive" 25; then
        rm -rf "$tmp_dir"
        log_err "下载 sing-box 失败。"
        return 1
    fi

    if [ -n "$asset_digest" ] && command -v sha256sum >/dev/null 2>&1; then
        local expected_sha actual_sha
        expected_sha="${asset_digest#sha256:}"
        actual_sha="$(sha256sum "$archive" | awk '{print $1}')"
        if [ -n "$expected_sha" ] && [ "$expected_sha" != "$actual_sha" ]; then
            rm -rf "$tmp_dir"
            log_err "SHA-256 校验失败！预期: ${expected_sha}，实际: ${actual_sha}"
            return 1
        fi
        log_ok "SHA-256 完整性校验通过。"
    fi

    if ! safe_tar_extract "$archive" "${tmp_dir}/extract"; then
        rm -rf "$tmp_dir"
        return 1
    fi

    extracted_bin="$(find "${tmp_dir}/extract" -type f -name 'sing-box' | head -n 1)"
    if [ -z "$extracted_bin" ] || [ ! -f "$extracted_bin" ]; then
        rm -rf "$tmp_dir"
        log_err "压缩包内未找到 sing-box 可执行文件。"
        return 1
    fi

    new_bin="${LSB_LIB_DIR}/.sing-box.new.$$"
    cp "$extracted_bin" "$new_bin"
    chmod 755 "$new_bin"
    rm -rf "$tmp_dir"

    if ! "$new_bin" version >/dev/null 2>&1; then
        rm -f "$new_bin"
        log_err "新下载的 sing-box 无法在当前环境运行（架构或运行库不兼容）。"
        return 1
    fi

    backup_bin="${LSB_SINGBOX_BIN}.bak"
    [ -f "$LSB_SINGBOX_BIN" ] && cp -p "$LSB_SINGBOX_BIN" "$backup_bin"
    mv -f "$new_bin" "$LSB_SINGBOX_BIN"
    log_ok "sing-box ${tag} 安装完成。"
    return 0
}

# Optional tenant controls use local sing-box rules, independent of the host firewall.
# A download must parse with the installed engine and cover domains and both IP families.
engine_cn_rules_valid() {
    local dir="$1" kind target
    [ -x "$LSB_SINGBOX_BIN" ] || return 1
    for kind in geosite geoip; do
        [ -s "${dir}/${kind}-cn.srs" ] && [ ! -L "${dir}/${kind}-cn.srs" ] || return 1
    done
    for target in www.baidu.com 114.114.114.114 2400:3200::1; do
        case "$target" in
            www.*) kind=geosite ;;
            *) kind=geoip ;;
        esac
        # "rule-set match" also exits 0 on a miss, with no output.
        "$LSB_SINGBOX_BIN" rule-set match -f binary "${dir}/${kind}-cn.srs" "$target" 2>&1 |
            grep -q '^match ' || return 1
    done
}

engine_update_cn_rules() {
    local stage kind rc=1
    [ -x "$LSB_SINGBOX_BIN" ] || { log_err "需先安装 sing-box 才能校验出站规则。"; return 1; }
    mkdir -p "$LSB_GEO_DIR" || return 1
    stage="$(mktemp -d "${LSB_ETC_DIR}/.rules.XXXXXX")" || return 1
    log_info "正在下载节点出站规则（SagerNet geosite-cn / geoip-cn）..."
    for kind in geosite geoip; do
        http_download "https://raw.githubusercontent.com/SagerNet/sing-${kind}/rule-set/${kind}-cn.srs" \
            "${stage}/${kind}-cn.srs" 10 || {
                rm -rf "$stage"
                log_err "下载 ${kind}-cn 失败，保留原规则。"
                return 1
            }
    done
    if ! engine_cn_rules_valid "$stage"; then
        rm -rf "$stage"
        log_err "大陆域名或双栈 IP 规则下载、校验失败，保留原规则。"
        return 1
    fi
    # Local rule-sets reload on atomic replacement, without restarting the shared service.
    lsb_lock_acquire 15 || { rm -rf "$stage"; return 1; }
    if chmod 644 "$stage"/*.srs && mv -f "$stage"/*.srs "$LSB_GEO_DIR/" &&
        db_mutate --argjson now "$(date +%s)" '.security.cn_rules_updated_at = $now'; then
        rc=0
    else
        log_err "保存节点出站规则或更新时间失败。"
    fi
    lsb_lock_release
    rm -rf "$stage"
    return "$rc"
}

# Render sing-box 1.12-1.14+ config.json from db.json and validate via `sing-box check`
engine_render_config() {
    local listen_addr cert_path key_path tmp_cfg
    listen_addr="$(os_listen_addr)"
    cert_path="${LSB_CERT_DIR}/self.cer"
    key_path="${LSB_CERT_DIR}/self.key"

    if jq -e '.nodes[]? | select(.protocol == "hysteria2" or .protocol == "tuic" or .protocol == "anytls" or .protocol == "trojan")' "$LSB_DB_FILE" >/dev/null 2>&1; then
        engine_ensure_self_cert || return 1
    fi

    mkdir -p "$LSB_ETC_DIR"
    tmp_cfg="$(mktemp "${LSB_ETC_DIR}/.cfg.XXXXXX")" || return 1

    jq \
        --arg listen "$listen_addr" \
        --arg cert "$cert_path" \
        --arg key "$key_path" \
        --arg log_file "$LSB_SINGBOX_LOG" \
        --arg geo "$LSB_GEO_DIR" \
        '
        (if .meta.access_log_enabled == true then "info" else .meta.log_level // "error" end) as $lvl |
        (.meta.outbound_strategy // "auto") as $ost |
        (if .security.block_private_ssrf == null then true else .security.block_private_ssrf end) as $blk_priv |

        def active_nodes:
            [.nodes[]? | select(.enabled == true and (.status // "active") == "active")];

        def build_inbound:
            if .protocol == "vless-reality" then
                {
                    type: "vless",
                    tag: .id,
                    listen: $listen,
                    listen_port: .listen_port,
                    users: [
                        {
                            name: .id,
                            uuid: .params.uuid,
                            flow: (.params.flow // "xtls-rprx-vision")
                        }
                    ],
                    tls: {
                        enabled: true,
                        server_name: .params.sni,
                        reality: {
                            enabled: true,
                            handshake: {
                                server: .params.sni,
                                server_port: 443
                            },
                            private_key: .params.private_key,
                            short_id: [(.params.short_id // "")]
                        }
                    }
                }
            elif .protocol == "ss-2022" then
                {
                    type: "shadowsocks",
                    tag: .id,
                    listen: $listen,
                    listen_port: .listen_port,
                    method: (.params.method // "2022-blake3-aes-256-gcm"),
                    password: .params.password
                }
            elif .protocol == "hysteria2" then
                ({
                    type: "hysteria2",
                    tag: .id,
                    listen: $listen,
                    listen_port: .listen_port,
                    users: [
                        {
                            name: .id,
                            password: .params.password
                        }
                    ],
                    tls: {
                        enabled: true,
                        alpn: ["h3"],
                        certificate_path: $cert,
                        key_path: $key
                    }
                } + (if (.speed_limit_mbps // 0) > 0 then
                    { up_mbps: .speed_limit_mbps, down_mbps: .speed_limit_mbps, ignore_client_bandwidth: false }
                else
                    { ignore_client_bandwidth: true }
                end))
            elif .protocol == "tuic" then
                {
                    type: "tuic",
                    tag: .id,
                    listen: $listen,
                    listen_port: .listen_port,
                    congestion_control: (.params.congestion // "bbr"),
                    zero_rtt_handshake: false,
                    users: [
                        {
                            name: .id,
                            uuid: .params.uuid,
                            password: .params.password
                        }
                    ],
                    tls: {
                        enabled: true,
                        alpn: ["h3"],
                        certificate_path: $cert,
                        key_path: $key
                    }
                }
            elif .protocol == "anytls" then
                {
                    type: "anytls",
                    tag: .id,
                    listen: $listen,
                    listen_port: .listen_port,
                    users: [
                        {
                            name: .id,
                            password: .params.password
                        }
                    ],
                    tls: {
                        enabled: true,
                        alpn: ["h2", "http/1.1"],
                        certificate_path: $cert,
                        key_path: $key
                    }
                }
            elif .protocol == "trojan" then
                {
                    type: "trojan",
                    tag: .id,
                    listen: $listen,
                    listen_port: .listen_port,
                    users: [
                        {
                            name: .id,
                            password: .params.password
                        }
                    ],
                    tls: {
                        enabled: true,
                        alpn: ["h2", "http/1.1"],
                        certificate_path: $cert,
                        key_path: $key
                    }
                }
            elif .protocol == "socks5" then
                {
                    type: "socks",
                    tag: .id,
                    listen: $listen,
                    listen_port: .listen_port,
                    users: [
                        {
                            username: .params.username,
                            password: .params.password
                        }
                    ]
                }
            else empty end;

        def resolve_rule:
            ({ action: "resolve", server: "dns-local" } +
             (if $ost == "ipv4_only" or $ost == "ipv6_only" or $ost == "prefer_ipv4" or $ost == "prefer_ipv6" then
                 { strategy: $ost }
              else {} end));

        active_nodes as $active |
        [$active[] | select(.block_cn_outbound == true) | .id] as $cn |
        def cn_sets:
            ["geosite-cn", "geoip-cn"] | map({
                type: "local", tag: ., format: "binary", path: ($geo + "/" + . + ".srs")
            });
        def tenant_rules:
            [
                ($active[] | select((.blocked_ports // []) | length > 0) |
                    {inbound: [.id], port: .blocked_ports, action: "reject"}),
                (if ($cn | length) > 0 then
                    {inbound: $cn, rule_set: ["geosite-cn"], action: "reject"}
                 else empty end),
                (if $blk_priv then resolve_rule, {ip_is_private: true, action: "reject"}
                 elif ($cn | length) > 0 then resolve_rule + {inbound: $cn}
                 else empty end),
                (if ($cn | length) > 0 then
                    {inbound: $cn, rule_set: ["geoip-cn"], action: "reject"}
                 else empty end)
            ];

        {
            log: (if $lvl == "disabled" then
                { disabled: true, level: "error" }
            else
                { disabled: false, level: $lvl, output: $log_file, timestamp: true }
            end),
            dns: {
                servers: [
                    { type: "local", tag: "dns-local" }
                ]
            },
            inbounds: ($active | map(build_inbound)),
            outbounds: [
                ({
                    type: "direct",
                    tag: "direct"
                } + (if $ost == "ipv4_only" or $ost == "ipv6_only" or $ost == "prefer_ipv4" or $ost == "prefer_ipv6" then
                    { domain_resolver: { server: "dns-local", strategy: $ost } }
                else {} end))
            ],
            route: ({
                default_domain_resolver: "dns-local",
                final: "direct",
                rules: tenant_rules
            } + (if ($cn | length) > 0 then {rule_set: cn_sets} else {} end))
        }
        ' "$LSB_DB_FILE" > "$tmp_cfg" || { rm -f "$tmp_cfg"; log_err "渲染 sing-box 配置失败。"; return 1; }

    if [ -x "$LSB_SINGBOX_BIN" ]; then
        if ! "$LSB_SINGBOX_BIN" check -c "$tmp_cfg" >/dev/null 2>&1; then
            log_err "sing-box 配置预检失败！详细输出如下："
            "$LSB_SINGBOX_BIN" check -c "$tmp_cfg" >&2 || true
            rm -f "$tmp_cfg"
            return 1
        fi
    fi

    chmod 640 "$tmp_cfg" 2>/dev/null || chmod 600 "$tmp_cfg"
    mv -f "$tmp_cfg" "$LSB_CFG_FILE" || { rm -f "$tmp_cfg"; return 1; }
    engine_fix_permissions
    return 0
}

engine_install_service() {
    local ram_mb profile_str tier memlimit gogc procs run_user nofile
    [ "$LSB_INIT" = "none" ] && os_detect

    ram_mb="$(os_detect_ram_mb)"
    profile_str="$(os_ram_profile_params "$ram_mb")"
    tier="$(printf '%s' "$profile_str" | awk '{print $1}')"
    memlimit="$(printf '%s' "$profile_str" | awk '{print $2}')"
    gogc="$(printf '%s' "$profile_str" | awk '{print $3}')"
    procs="$(printf '%s' "$profile_str" | awk '{print $4}')"
    nofile="$(os_safe_nofile_limit)"

    if [ -f "$LSB_DB_FILE" ]; then
        db_mutate --argjson r "$ram_mb" --arg t "$tier" '.meta.ram_mb = $r | .meta.ram_tier = $t' >/dev/null 2>&1 || true
    fi

    run_user="root"
    if os_ensure_service_user; then
        run_user="$LSB_SVC_USER"
    fi
    engine_fix_permissions

    if [ "$LSB_INIT" = "systemd" ]; then
        local procs_line="" oom_line=""
        [ "$procs" -gt 0 ] && procs_line="Environment=GOMAXPROCS=${procs}"
        # Only set negative OOMScoreAdjust outside unprivileged containers
        [ "$LSB_IS_LXC" -eq 0 ] && oom_line="OOMScoreAdjust=-500"
        cat > "/etc/systemd/system/${LSB_SVC_NAME}.service" <<EOF
[Unit]
Description=lxc-singbox Ultra-Lightweight Proxy Service
After=network-online.target ${LSB_SVC_NAME}-boot.service
Wants=network-online.target

[Service]
Type=simple
User=${run_user}
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
Environment=GOMEMLIMIT=${memlimit}
Environment=GOGC=${gogc}
${procs_line}
ExecStart=${LSB_SINGBOX_BIN} run -c ${LSB_CFG_FILE}
Restart=on-failure
RestartSec=5s
LimitNOFILE=${nofile}
${oom_line}

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$LSB_SVC_NAME" >/dev/null 2>&1 || true
        log_ok "已配置 systemd 服务 (内存档位: ${tier} / ${ram_mb}MB, GOMEMLIMIT=${memlimit}, GOGC=${gogc})。"
        return 0
    fi

    if [ "$LSB_INIT" = "openrc" ]; then
        local env_exports="export GOMEMLIMIT=${memlimit} GOGC=${gogc}"
        [ "$procs" -gt 0 ] && env_exports="${env_exports} GOMAXPROCS=${procs}"
        local user_line="" cap_line=""
        if [ "$run_user" != "root" ]; then
            user_line="command_user=\"${run_user}:${run_user}\""
            cap_line='capabilities="^cap_net_bind_service"'
        fi

        # NOTE: supervisor=supervise-daemon runs foreground (no command_background=true);
        # boot firewall/quota restore runs in start_pre BEFORE sing-box binds any port;
        # no root-opened output_log to avoid conflicting ownership with sing-box log.output.
        cat > "/etc/init.d/${LSB_SVC_NAME}" <<EOF
#!/sbin/openrc-run

name="lxc-singbox"
description="lxc-singbox Ultra-Lightweight Proxy Service"
command="${LSB_SINGBOX_BIN}"
command_args="run -c ${LSB_CFG_FILE}"
${user_line}
${cap_line}
supervisor="supervise-daemon"
pidfile="/run/${LSB_SVC_NAME}.pid"
rc_ulimit="-n ${nofile}"

depend() {
    need net
    after firewall
}

start_pre() {
    ${env_exports}
    mkdir -p "${LSB_LOG_DIR}"
    if [ -x "${LSB_BIN_PATH}" ] && [ -z "\${LSB_SKIP_START_PRE_BOOT:-}" ]; then
        "${LSB_BIN_PATH}" __boot >/dev/null 2>&1 || true
    fi
}
EOF
        chmod +x "/etc/init.d/${LSB_SVC_NAME}"
        rc-update add "$LSB_SVC_NAME" default >/dev/null 2>&1 || true
        log_ok "已配置 OpenRC 服务 (内存档位: ${tier} / ${ram_mb}MB, GOMEMLIMIT=${memlimit}, GOGC=${gogc})。"
        return 0
    fi

    log_warn "未检测到 systemd 或 OpenRC，将跳过系统服务注册（可手动运行 sing-box）。"
    return 0
}

engine_start() {
    [ "$LSB_INIT" = "none" ] && os_detect
    if [ ! -x "$LSB_SINGBOX_BIN" ]; then
        log_err "sing-box 内核未安装。"
        return 1
    fi
    [ ! -f "$LSB_CFG_FILE" ] && { engine_render_config || return 1; }

    if [ "$LSB_INIT" = "systemd" ]; then
        systemctl start "$LSB_SVC_NAME"
    elif [ "$LSB_INIT" = "openrc" ]; then
        LSB_SKIP_START_PRE_BOOT=1 rc-service "$LSB_SVC_NAME" start
    else
        log_warn "无可用 init 系统。"
        return 1
    fi
}

engine_stop() {
    [ "$LSB_INIT" = "none" ] && os_detect
    if [ "$LSB_INIT" = "systemd" ]; then
        systemctl stop "$LSB_SVC_NAME" 2>/dev/null || true
    elif [ "$LSB_INIT" = "openrc" ]; then
        rc-service "$LSB_SVC_NAME" stop 2>/dev/null || true
    fi
    # Ensure no orphaned sing-box process survives
    local pid
    pid="$(os_find_singbox_pid 2>/dev/null || true)"
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        sleep 1
        kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
    fi
}

engine_restart() {
    [ "$LSB_INIT" = "none" ] && os_detect
    if [ ! -x "$LSB_SINGBOX_BIN" ]; then
        log_err "sing-box 内核未安装。"
        return 1
    fi

    if [ "$LSB_INIT" = "systemd" ]; then
        systemctl restart "$LSB_SVC_NAME"
    elif [ "$LSB_INIT" = "openrc" ]; then
        LSB_SKIP_START_PRE_BOOT=1 rc-service "$LSB_SVC_NAME" restart
    else
        log_warn "无可用 init 系统。"
        return 1
    fi

    # Poll up to 5 seconds (avoids false rollback on CPU-throttled 65MB LXC)
    local tries=0
    while [ "$tries" -lt 5 ]; do
        if os_find_singbox_pid >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        tries=$((tries + 1))
    done
    log_err "sing-box 启动后未检测到存活进程，请检查日志！"
    return 1
}

engine_apply_all() {
    engine_render_config || return 1
    if command -v fw_apply >/dev/null 2>&1; then
        fw_apply || log_warn "防火墙规则同步出现警告，代理配置仍已生效。"
    fi
    if [ -x "$LSB_SINGBOX_BIN" ] && [ "$LSB_INIT" != "none" ]; then
        engine_restart || return 1
    fi
    return 0
}

engine_check_and_upgrade() {
    local cur_ver rel_json latest_tag latest_ver
    cur_ver="$(engine_current_version 2>/dev/null || echo "未安装")"
    log_info "当前 sing-box 内核版本: ${cur_ver}"

    rel_json="$(engine_latest_release_json)" || {
        log_err "获取最新版本失败，请检查网络连接。"
        return 1
    }
    latest_tag="$(printf '%s' "$rel_json" | jq -r '.tag_name // empty')"
    latest_ver="${latest_tag#v}"
    [ -z "$latest_ver" ] && { log_err "无法解析最新版本号。"; return 1; }

    log_info "GitHub 最新稳定版本: ${latest_tag}"
    if [ "$cur_ver" = "$latest_ver" ]; then
        log_ok "当前内核已是最新版本，无需更新。"
        return 0
    fi

    if ! confirm_yn "是否立即更新 sing-box 到 ${latest_tag}？" "y"; then
        return 0
    fi

    if ! engine_install_binary "$latest_tag"; then
        return 1
    fi

    if engine_render_config && engine_restart; then
        rm -f "${LSB_SINGBOX_BIN}.bak"
        log_ok "sing-box 已成功升级至 ${latest_tag} 并正常运行！"
    else
        log_warn "新版本启动或配置校验失败，正在自动回滚旧版本内核..."
        if [ -f "${LSB_SINGBOX_BIN}.bak" ]; then
            mv -f "${LSB_SINGBOX_BIN}.bak" "$LSB_SINGBOX_BIN"
            engine_restart >/dev/null 2>&1 || true
            log_ok "已回滚至旧版本 ${cur_ver}。"
        fi
        return 1
    fi
}

engine_show_status() {
    local ver pid rss ram_total ram_used profile_str tier memlimit gogc state
    [ "$LSB_INIT" = "none" ] && os_detect
    ver="$(engine_current_version 2>/dev/null || echo "未安装")"
    pid="$(os_find_singbox_pid 2>/dev/null || true)"
    ram_total="$(os_detect_ram_mb)"
    ram_used="$(os_current_ram_used_mb)"
    profile_str="$(os_ram_profile_params "$ram_total")"
    tier="$(printf '%s' "$profile_str" | awk '{print $1}')"
    memlimit="$(printf '%s' "$profile_str" | awk '{print $2}')"
    gogc="$(printf '%s' "$profile_str" | awk '{print $3}')"

    if [ -n "$pid" ]; then
        state="${C_GREEN}运行中 (PID: ${pid})${C_RESET}"
        rss="$(os_pid_rss_mb "$pid")"
    else
        state="${C_RED}未运行${C_RESET}"
        rss="0.0"
    fi

    printf '\n%s=== sing-box 内核与系统运行状态 ===%s\n' "$C_BOLD" "$C_RESET"
    printf '系统环境    : %s (%s / %s / %s)\n' "$LSB_OS" "$LSB_ARCH" "$LSB_INIT" "$(os_virt_label)"
    printf '网络拥塞/队列: %s\n' "$(os_tcp_net_summary)"
    printf '内核状态    : %b\n' "$state"
    printf '内核版本    : %s\n' "$ver"
    printf '内核内存占用: %s MB (RSS)\n' "$rss"
    printf '系统内存占用: %s MB / %s MB (档位: %s, GOMEMLIMIT=%s, GOGC=%s)\n' "$ram_used" "$ram_total" "$tier" "$memlimit" "$gogc"
    local host_fw=""
    host_fw="$(os_detect_host_firewall 2>/dev/null || true)"
    if [ -n "$host_fw" ]; then
        printf '%s宿主防火墙  : 检测到 %s 处于运行状态（请确保节点端口已在 %s 及云安全组放行）%s\n' "$C_YELLOW" "$host_fw" "$host_fw" "$C_RESET"
    fi
    if [ -f "$LSB_DB_FILE" ]; then
        local active_cnt total_cnt
        total_cnt="$(db_get '.nodes | length')"
        active_cnt="$(db_get '[.nodes[] | select(.enabled == true and (.status // "active") == "active")] | length')"
        printf '托管节点数  : 活跃 %s / 共 %s\n' "$active_cnt" "$total_cnt"
    fi

    printf '\n%s--- 监听端口状态 ---%s\n' "$C_CYAN" "$C_RESET"
    if command -v ss >/dev/null 2>&1 && [ -n "$pid" ]; then
        ss -H -lnptu 2>/dev/null | grep "pid=${pid}," || printf '  (当前无活跃监听端口或受容器权限限制)\n'
    elif [ -n "$pid" ]; then
        printf '  (未安装 ss，跳过端口明细；sing-box PID %s 正在运行)\n' "$pid"
    else
        printf '  (服务未运行)\n'
    fi

    printf '\n%s--- 最近日志 (最多 15 行) ---%s\n' "$C_CYAN" "$C_RESET"
    if [ -s "$LSB_SINGBOX_LOG" ] && [ ! -L "$LSB_SINGBOX_LOG" ]; then
        tail -n 15 "$LSB_SINGBOX_LOG" | awk '/password=|authentication failed/ {print "[认证失败，已隐藏详情]"; next} {print}'
    elif [ "$LSB_INIT" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
        journalctl -u "$LSB_SVC_NAME" -n 15 --no-pager 2>/dev/null || printf '  (无日志)\n'
    else
        printf '  (日志已禁用或暂无记录)\n'
    fi
}

# The existing maintenance job reads sing-box's append-only log. Only the admin
# process can write archives. No access history is included in db.json or backups.
engine_access_dir() {
    [ ! -L "$LSB_ACCESS_LOG_DIR" ] || return 1
    (umask 077; mkdir -p "$LSB_ACCESS_LOG_DIR") || return 1
    [ "$(stat -c %u "$LSB_ACCESS_LOG_DIR")" = "$(id -u)" ] || return 1
    chmod 700 "$LSB_ACCESS_LOG_DIR"
}

engine_access_file_safe() {
    [ ! -L "$1" ] && [ -f "$1" ] && [ "$(stat -c '%u:%h' "$1")" = "$(id -u):1" ]
}

# A short fingerprint detects copy-truncate even if the file grew back past
# the old cursor. The cursor itself contains no log text.
engine_access_fingerprint() {
    local offset="$1" count=128
    [ "$offset" -lt "$count" ] && count="$offset"
    tail -c "+$((offset - count + 1))" "$LSB_SINGBOX_LOG" |
        head -c "$count" | sha256sum | awk '{print $1}'
}

engine_access_mark() {
    local offset="${1:-}" identity fingerprint
    [ ! -L "$LSB_SINGBOX_LOG" ] || return 1
    if [ ! -f "$LSB_SINGBOX_LOG" ]; then
        printf '0:0 0 -\n' | atomic_write_file "$LSB_ACCESS_CURSOR" 600
        return $?
    fi
    identity="$(stat -c '%d:%i' "$LSB_SINGBOX_LOG")" || return 1
    [ -n "$offset" ] || offset="$(stat -c %s "$LSB_SINGBOX_LOG")" || return 1
    fingerprint="$(engine_access_fingerprint "$offset")"
    [ -n "$fingerprint" ] || return 1
    printf '%s %s %s\n' "$identity" "$offset" "$fingerprint" | atomic_write_file "$LSB_ACCESS_CURSOR" 600
}

# Parse only terminal "inbound [packet] connection to" messages. A request
# may later be rejected or fail. Never copy a raw line, source IP or username.
engine_access_parse() {
    local stage="$1" start="$2" span="$3"
    {
        tail -c "+$((start + 1))" "$LSB_SINGBOX_LOG" | head -c "$span"
        # Delimit the snapshot even if its last line is incomplete.
        printf '#'
    } | LC_ALL=C LSB_STAGE="$stage" awk -v span="$span" '
        {
            seen += length($0) + 1
            if (seen > span) next
            complete = seen
        }
        $4 != "INFO" || $1 !~ /^[+-][0-9][0-9][0-9][0-9]$/ { next }
        $2 !~ /^20[0-9][0-9]-[01][0-9]-[0-3][0-9]$/ || $3 !~ /^[0-2][0-9]:[0-5][0-9]:[0-5][0-9]$/ { next }
        {
            i = 5
            if ($i ~ /^\[[0-9]+$/ && $(i+1) ~ /\]$/) i += 2
            if ($i !~ /^inbound\/(vless|shadowsocks|hysteria2|tuic|anytls|trojan|socks)\[[A-Za-z0-9_]+\]:$/) next
            bracket = index($i, "[")
            proto = substr($i, 9, bracket - 9)
            tag = substr($i, bracket + 1, length($i) - bracket - 2)
            i++
            if ($i ~ /^\[[^][]+\]$/) i++
            if ($i != "inbound") next
            i++
            net = "tcp"
            if ($i == "packet") { net = "udp"; i++ }
            if (i + 2 != NF || $i != "connection" || $(i+1) != "to") next

            if ($NF !~ /:[0-9]+$/ || length($NF) > 260) next
            host = $NF
            sub(/:[0-9]+$/, "", host)
            port = substr($NF, length(host) + 2)
            if (length(port) > 5 || port+0 < 1 || port+0 > 65535) next
            if (host ~ /^\[[0-9A-Fa-f:.]+\]$/) host = substr(host, 2, length(host)-2)
            else if (host !~ /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/) next

            if (day != $2) {
                if (file != "") close(file)
                day = $2
                file = ENVIRON["LSB_STAGE"] "/access-" day ".log"
            }
            printf "%sT%s%s\t%s\t%s\t%s\t%s\t%d\n", day, $3, $1, tag, proto, net, tolower(host), port >> file
        }
        END {
            if (file != "") close(file)
            if (seen != span + 2) exit 1
            printf "%.0f\n", complete
        }
    '
}

# Caller holds the project lock. Append only complete records, before log trimming.
engine_access_collect() (
    umask 077
    local identity size old="" start=0 sig="" stage count part dest day
    [ -f "$LSB_SINGBOX_LOG" ] || return 0
    [ ! -L "$LSB_SINGBOX_LOG" ] && engine_access_dir || return 1
    identity="$(stat -c '%d:%i' "$LSB_SINGBOX_LOG")" || return 1
    size="$(stat -c %s "$LSB_SINGBOX_LOG")" || return 1
    if [ -f "$LSB_ACCESS_CURSOR" ]; then
        IFS=' ' read -r old start sig < "$LSB_ACCESS_CURSOR" || return 1
        is_uint "$start" || return 1
        if [ "$old" != "$identity" ] || [ "$start" -gt "$size" ] ||
            [ "$sig" != "$(engine_access_fingerprint "$start")" ]; then
            start=0
        fi
    fi
    if [ "$start" -lt "$size" ]; then
        stage="$(mktemp -d "${LSB_ACCESS_LOG_DIR}/.batch.XXXXXX")" || return 1
        trap 'rm -rf "$stage"' EXIT
        count="$(engine_access_parse "$stage" "$start" "$((size - start))")" || return 1
        is_uint "$count" && [ "$(stat -c '%d:%i' "$LSB_SINGBOX_LOG")" = "$identity" ] || return 1
        # Check all destinations before appending, including a batch spanning midnight.
        for part in "$stage"/access-*.log; do
            [ -f "$part" ] || continue
            day="${part##*/access-}"
            if ! is_valid_date "${day%.log}"; then
                rm -f "$part"
                continue
            fi
            dest="${LSB_ACCESS_LOG_DIR}/${part##*/}"
            if [ -e "$dest" ] || [ -L "$dest" ]; then
                engine_access_file_safe "$dest" || return 1
                chmod 600 "$dest" || return 1
            fi
        done
        for part in "$stage"/access-*.log; do
            [ -f "$part" ] || continue
            cat "$part" >> "${LSB_ACCESS_LOG_DIR}/${part##*/}" || return 1
        done
        start=$((start + count))
        engine_access_mark "$start" || return 1
    fi
    engine_trim_log "$start"
)

engine_access_expire() {
    local cutoff path day
    [ -d "$LSB_ACCESS_LOG_DIR" ] && [ ! -L "$LSB_ACCESS_LOG_DIR" ] || return 0
    cutoff="$(db_get --arg today "$(today_ymd)" '
        ($today | strptime("%Y-%m-%d") | mktime) - ((.meta.access_log_days // 7) - 1) * 86400
        | strftime("%Y-%m-%d")')" || return 1
    is_valid_date "$cutoff" || return 1
    for path in "$LSB_ACCESS_LOG_DIR"/access-????-??-??.log; do
        [ -f "$path" ] || continue
        day="${path##*/access-}"
        day="${day%.log}"
        [ "$day" \< "$cutoff" ] && is_valid_date "$day" && engine_access_file_safe "$path" || continue
        rm -f "$path" || return 1
    done
}

engine_manage_logs() {
    local enabled
    enabled="$(db_get '.meta.access_log_enabled == true')" || return 1
    # Continue honoring the retention window after logging is turned off.
    if [ -f "$LSB_ACCESS_CURSOR" ]; then
        engine_access_expire || log_warn "清理过期访问记录失败。"
    fi
    if [ "$enabled" = true ]; then
        engine_access_collect || { log_warn "访问记录归档失败，请检查目录权限和剩余空间。"; return 1; }
    else
        engine_trim_log
    fi
}

# Stage the log level without restarting the shared service. Remember the existing
# end of the operational log so enabling the archive never imports earlier traffic.
engine_access_set() {
    local enabled="$1" snap rc=1
    case "$enabled" in true|false) ;; *) return 1 ;; esac
    [ -x "$LSB_SINGBOX_BIN" ] || { log_err "请先安装 sing-box，以便预检配置。"; return 1; }
    lsb_lock_acquire 15 || return 1
    if [ "$(db_get '.meta.access_log_enabled == true')" = "$enabled" ]; then
        lsb_lock_release
        return 0
    fi
    if [ "$enabled" = true ]; then
        if ! engine_access_dir || ! engine_access_mark; then
            lsb_lock_release
            log_err "无法初始化访问记录目录或读取运行日志。"
            return 1
        fi
    else
        engine_manage_logs || log_warn "关闭前的最后一次同步未完成。"
    fi
    snap="$(db_snapshot_create)" || { lsb_lock_release; return 1; }
    if db_mutate --argjson enabled "$enabled" '.meta.access_log_enabled = $enabled' && engine_render_config; then
        db_snapshot_discard "$snap"
        log_ok "设置已保存，未重启服务。新的运行日志级别在 sing-box 下次启动时生效。"
        rc=0
    else
        db_snapshot_restore "$snap"
        log_err "未能保存访问记录设置，已还原数据库。"
    fi
    lsb_lock_release
    return "$rc"
}

# Symlink-safe log truncation (> 2MB -> keep last 200 lines)
engine_trim_log() {
    [ ! -f "$LSB_SINGBOX_LOG" ] && return 0
    [ -L "$LSB_SINGBOX_LOG" ] && return 0
    local sz cursor="${1:-}" kept total
    sz="$(stat -c %s "$LSB_SINGBOX_LOG" 2>/dev/null || echo 0)"
    if is_uint "$sz" && [ "$sz" -gt 2097152 ]; then
        local tmp
        tmp="$(mktemp "${LSB_LOG_DIR}/.trim.XXXXXX")" || return 0
        if [ -n "$cursor" ]; then
            # Only trim the processed prefix. Keep partial lines and any new
            # requests that arrived while this batch was being archived.
            head -c "$cursor" "$LSB_SINGBOX_LOG" | tail -n 200 > "$tmp" || { rm -f "$tmp"; return 1; }
            kept="$(stat -c %s "$tmp")" || { rm -f "$tmp"; return 1; }
            tail -c "+$((cursor + 1))" "$LSB_SINGBOX_LOG" >> "$tmp" || { rm -f "$tmp"; return 1; }
            total="$(stat -c %s "$tmp")" || { rm -f "$tmp"; return 1; }
            sz=$((cursor + total - kept))
        else
            tail -n 200 "$LSB_SINGBOX_LOG" > "$tmp" || { rm -f "$tmp"; return 1; }
        fi
        # If the tail changed again, defer trimming until the next pass.
        if [ ! -L "$LSB_SINGBOX_LOG" ] && [ "$(stat -c %s "$LSB_SINGBOX_LOG")" = "$sz" ]; then
            cat "$tmp" > "$LSB_SINGBOX_LOG" || { rm -f "$tmp"; return 1; }
            if [ -n "$cursor" ]; then
                engine_access_mark "$kept" || { rm -f "$tmp"; return 1; }
            fi
        fi
        rm -f "$tmp"
    fi
}

engine_uninstall_kernel() {
    printf '\n%s[警告] 即将卸载 sing-box 内核及相关系统服务！%s\n' "$C_YELLOW" "$C_RESET"
    printf '将清理：\n'
    printf '  - 停止并移除系统服务 (%s)\n' "$LSB_SVC_NAME"
    printf '  - 清理独立防火墙表 (table inet %s)\n' "$LSB_NFT_TABLE"
    printf '  - 删除内核二进制 (%s)\n' "$LSB_SINGBOX_BIN"
    printf '  - 删除生成的运行配置 (%s)\n' "$LSB_CFG_FILE"
    printf '  (您的节点/租户数据库 %s 默认保留，便于后续重装内核恢复)\n\n' "$LSB_DB_FILE"

    if ! confirm_yn "第一步确认：确定要卸载 sing-box 内核吗？" "n"; then
        log_info "已取消卸载内核。"
        return 0
    fi
    local word=""
    printf '第二步确认：请输入 YES 以继续卸载内核: '
    IFS= read -r word || word=""
    if [ "$word" != "YES" ]; then
        log_info "输入不匹配，已取消卸载内核。"
        return 0
    fi

    engine_stop
    fw_teardown
    if [ "$LSB_INIT" = "systemd" ]; then
        systemctl disable "$LSB_SVC_NAME" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${LSB_SVC_NAME}.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    elif [ "$LSB_INIT" = "openrc" ]; then
        rc-update del "$LSB_SVC_NAME" default >/dev/null 2>&1 || true
        rm -f "/etc/init.d/${LSB_SVC_NAME}"
    fi
    rm -f "$LSB_SINGBOX_BIN" "${LSB_SINGBOX_BIN}.bak" "$LSB_CFG_FILE" "/run/${LSB_SVC_NAME}.pid"
    log_ok "sing-box 内核与代理防火墙规则已卸载。"
}
