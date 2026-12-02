#!/bin/sh
# lxc-singbox - protocol.sh
# 7 mainstream protocols with concise descriptions, credential generation,
# clean standard share URI export (never exposes local_note), and on-demand QR code.

proto_print_choices() {
    printf '\n%s请选择节点协议：%s\n' "$C_BOLD" "$C_RESET"
    printf '  %s1)%s VLESS-Reality    %s— [仅需TCP] 免域名免证书，伪装知名大站 TLS 握手，抗封锁最强、通用性最好（推荐首选）%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf '  %s2)%s Shadowsocks      %s— [需TCP/UDP可选] 含经典 AEAD 与新一代 SS-2022 256位加密，极低内存/CPU开销，适合中转拉流%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf '  %s3)%s Hysteria2        %s— [必须UDP] 基于 QUIC/UDP 暴力抗丢包，适合高延迟/晚高峰拥堵线路，支持协议原生限速%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf '  %s4)%s TUIC v5          %s— [必须UDP] 基于 QUIC/UDP + BBR 拥塞控制，低延迟多路复用，体验顺滑且开销低于 Hy2%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf '  %s5)%s AnyTLS           %s— [仅需TCP] sing-box ≥1.12 新一代抗特征 TLS 隧道，自带填充混淆防主动探测%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf '  %s6)%s Trojan           %s— [仅需TCP] 经典伪装 HTTPS 协议（TCP+TLS），几乎全平台客户端兼容，稳定成熟%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf '  %s7)%s SOCKS5           %s— [需TCP/UDP可选] 账号密码鉴权转发，零加解密开销，专供海外中转机链式拉流（建议禁CN直连）%s\n' "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
}

proto_port_mapping_hint() {
    case "$1" in
        vless-reality|anytls|trojan)
            printf '纯 TCP 协议：在供应商面板只需映射 TCP 端口即可（无需映射 UDP）。'
            ;;
        hysteria2|tuic)
            printf '基于 QUIC/UDP：在供应商面板【必须映射 UDP 端口】（仅映射 TCP 将无法连接）。'
            ;;
        ss-2022|socks5)
            printf 'TCP 必选、UDP 可选：只映射 TCP 即可正常浏览网页/视频；如需游戏/QUIC/语音等 UDP 转发可再映射 UDP。'
            ;;
    esac
}

proto_label() {
    case "$1" in
        vless-reality) echo "VLESS-Reality" ;;
        ss-2022)       echo "SS-2022" ;;
        hysteria2)     echo "Hysteria2" ;;
        tuic)          echo "TUIC-v5" ;;
        anytls)        echo "AnyTLS" ;;
        trojan)        echo "Trojan" ;;
        socks5)        echo "SOCKS5" ;;
        *)             echo "$1" ;;
    esac
}

proto_default_prefix() {
    case "$1" in
        vless-reality) echo "VLESS" ;;
        ss-2022)       echo "SS2022" ;;
        hysteria2)     echo "HY2" ;;
        tuic)          echo "TUIC" ;;
        anytls)        echo "AnyTLS" ;;
        trojan)        echo "Trojan" ;;
        socks5)        echo "SOCKS5" ;;
        *)             echo "NODE" ;;
    esac
}

# Generate a base64 random key of N bytes (uses sing-box if available, else /dev/urandom)
proto_gen_b64_key() {
    local nbytes="${1:-16}"
    if [ -x "$LSB_SINGBOX_BIN" ]; then
        "$LSB_SINGBOX_BIN" generate rand "$nbytes" --base64 2>/dev/null && return 0
    fi
    head -c "$nbytes" /dev/urandom | base64 | tr -d '\r\n'
    printf '\n'
}

# Generate protocol-specific params JSON
# Args: protocol [sni_or_method]
proto_gen_params_json() {
    local proto="$1"
    local opt="${2:-}"

    case "$proto" in
        vless-reality)
            local sni="${opt:-www.microsoft.com}"
            local uuid kp priv pub sid
            uuid="$(gen_uuid)"
            sid="$(rand_hex 4)"
            if [ -x "$LSB_SINGBOX_BIN" ]; then
                kp="$("$LSB_SINGBOX_BIN" generate reality-keypair 2>/dev/null || true)"
                priv="$(printf '%s\n' "$kp" | awk '/PrivateKey:/{print $2; exit}')"
                pub="$(printf '%s\n' "$kp" | awk '/PublicKey:/{print $2; exit}')"
            fi
            if [ -z "$priv" ] || [ -z "$pub" ]; then
                log_err "需要安装 sing-box 内核才能生成 Reality X25519 密钥对。"
                return 1
            fi
            jq -n \
                --arg uuid "$uuid" \
                --arg priv "$priv" \
                --arg pub "$pub" \
                --arg sid "$sid" \
                --arg sni "$sni" \
                '{uuid:$uuid, private_key:$priv, public_key:$pub, short_id:$sid, sni:$sni, flow:"xtls-rprx-vision", fp:"chrome"}'
            ;;
        ss-2022)
            local method="${opt:-2022-blake3-aes-256-gcm}"
            local pass
            case "$method" in
                2022-blake3-aes-128-gcm)
                    pass="$(proto_gen_b64_key 16)"
                    ;;
                2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305)
                    pass="$(proto_gen_b64_key 32)"
                    ;;
                aes-128-gcm|aes-256-gcm|chacha20-ietf-poly1305)
                    pass="$(rand_hex 16)"
                    ;;
                *)
                    method="2022-blake3-aes-256-gcm"
                    pass="$(proto_gen_b64_key 32)"
                    ;;
            esac
            jq -n --arg m "$method" --arg p "$pass" '{method:$m, password:$p}'
            ;;
        hysteria2)
            local pass
            pass="$(rand_alnum 24)"
            jq -n --arg p "$pass" --arg sni "${opt:-www.bing.com}" '{password:$p, sni:$sni}'
            ;;
        tuic)
            local uuid pass
            uuid="$(gen_uuid)"
            pass="$(rand_alnum 20)"
            jq -n --arg u "$uuid" --arg p "$pass" --arg sni "${opt:-www.bing.com}" '{uuid:$u, password:$p, congestion:"bbr", sni:$sni}'
            ;;
        anytls)
            local pass
            pass="$(rand_alnum 24)"
            jq -n --arg p "$pass" --arg sni "${opt:-www.bing.com}" '{password:$p, sni:$sni}'
            ;;
        trojan)
            local pass
            pass="$(rand_alnum 24)"
            jq -n --arg p "$pass" --arg sni "${opt:-www.bing.com}" '{password:$p, sni:$sni}'
            ;;
        socks5)
            local uname pass
            uname="u$(rand_hex 4)"
            pass="$(rand_alnum 20)"
            jq -n --arg u "$uname" --arg p "$pass" '{username:$u, password:$p}'
            ;;
        *)
            log_err "不支持的协议: $proto"
            return 1
            ;;
    esac
}

# Format host for URI (wraps bare IPv6 in brackets)
proto_format_uri_host() {
    local h="$1"
    case "$h" in
        \[*\]) printf '%s' "$h" ;;
        *:*)   printf '[%s]' "$h" ;;
        *)     printf '%s' "$h" ;;
    esac
}

# Build standard client share link for a node ID (strictly uses public_name, NEVER local_note)
proto_build_uri() {
    local nid="$1"
    local host_override="${2:-}"
    local node_json host hfmt proto pub_port pub_name enc_name

    node_json="$(jq -c --arg id "$nid" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE")"
    [ -z "$node_json" ] && return 1

    if [ -n "$host_override" ]; then
        host="$host_override"
    else
        host="$(db_effective_host)"
    fi
    hfmt="$(proto_format_uri_host "$host")"

    proto="$(printf '%s' "$node_json" | jq -r '.protocol')"
    pub_port="$(printf '%s' "$node_json" | jq -r '.public_port // .listen_port')"
    pub_name="$(printf '%s' "$node_json" | jq -r '.public_name // .id')"
    enc_name="$(url_encode "$pub_name")"

    case "$proto" in
        vless-reality)
            local uuid pbk sid sni flow fp
            uuid="$(printf '%s' "$node_json" | jq -r '.params.uuid')"
            pbk="$(printf '%s' "$node_json" | jq -r '.params.public_key')"
            sid="$(printf '%s' "$node_json" | jq -r '.params.short_id // ""')"
            sni="$(printf '%s' "$node_json" | jq -r '.params.sni')"
            flow="$(printf '%s' "$node_json" | jq -r '.params.flow // "xtls-rprx-vision"')"
            fp="$(printf '%s' "$node_json" | jq -r '.params.fp // "chrome"')"
            printf 'vless://%s@%s:%s?encryption=none&flow=%s&security=reality&sni=%s&fp=%s&pbk=%s&sid=%s&type=tcp#%s\n' \
                "$uuid" "$hfmt" "$pub_port" "$flow" "$sni" "$fp" "$pbk" "$sid" "$enc_name"
            ;;
        ss-2022)
            local method pass userinfo
            method="$(printf '%s' "$node_json" | jq -r '.params.method')"
            pass="$(printf '%s' "$node_json" | jq -r '.params.password')"
            case "$method" in
                2022-*)
                    # SIP022 standard URL-encoded userinfo for 2022-* ciphers
                    userinfo="$(url_encode "${method}:${pass}")"
                    ;;
                *)
                    # Classic AEAD SIP002 standard base64url (no padding)
                    userinfo="$(b64_encode "${method}:${pass}" | tr '+/' '-_' | tr -d '=')"
                    ;;
            esac
            printf 'ss://%s@%s:%s#%s\n' "$userinfo" "$hfmt" "$pub_port" "$enc_name"
            ;;
        hysteria2)
            local pass sni enc_pass
            pass="$(printf '%s' "$node_json" | jq -r '.params.password')"
            sni="$(printf '%s' "$node_json" | jq -r '.params.sni // "www.bing.com"')"
            enc_pass="$(url_encode "$pass")"
            printf 'hysteria2://%s@%s:%s/?insecure=1&sni=%s#%s\n' \
                "$enc_pass" "$hfmt" "$pub_port" "$sni" "$enc_name"
            ;;
        tuic)
            local uuid pass sni cong enc_pass
            uuid="$(printf '%s' "$node_json" | jq -r '.params.uuid')"
            pass="$(printf '%s' "$node_json" | jq -r '.params.password')"
            sni="$(printf '%s' "$node_json" | jq -r '.params.sni // "www.bing.com"')"
            cong="$(printf '%s' "$node_json" | jq -r '.params.congestion // "bbr"')"
            enc_pass="$(url_encode "$pass")"
            printf 'tuic://%s:%s@%s:%s/?congestion_control=%s&alpn=h3&allow_insecure=1&sni=%s#%s\n' \
                "$uuid" "$enc_pass" "$hfmt" "$pub_port" "$cong" "$sni" "$enc_name"
            ;;
        anytls)
            local pass sni enc_pass
            pass="$(printf '%s' "$node_json" | jq -r '.params.password')"
            sni="$(printf '%s' "$node_json" | jq -r '.params.sni // "www.bing.com"')"
            enc_pass="$(url_encode "$pass")"
            printf 'anytls://%s@%s:%s/?insecure=1&sni=%s#%s\n' \
                "$enc_pass" "$hfmt" "$pub_port" "$sni" "$enc_name"
            ;;
        trojan)
            local pass sni enc_pass
            pass="$(printf '%s' "$node_json" | jq -r '.params.password')"
            sni="$(printf '%s' "$node_json" | jq -r '.params.sni // "www.bing.com"')"
            enc_pass="$(url_encode "$pass")"
            printf 'trojan://%s@%s:%s?security=tls&sni=%s&allowInsecure=1&type=tcp#%s\n' \
                "$enc_pass" "$hfmt" "$pub_port" "$sni" "$enc_name"
            ;;
        socks5)
            local uname pass b64_auth
            uname="$(printf '%s' "$node_json" | jq -r '.params.username')"
            pass="$(printf '%s' "$node_json" | jq -r '.params.password')"
            b64_auth="$(b64_encode "${uname}:${pass}")"
            printf 'socks://%s@%s:%s#%s\n' "$b64_auth" "$hfmt" "$pub_port" "$enc_name"
            ;;
        *)
            return 1
            ;;
    esac
}

# On-demand QR code generator (never auto-invoked; installs qrencode only if user approves)
proto_render_qr() {
    local uri="$1"
    if ! command -v qrencode >/dev/null 2>&1; then
        log_warn "生成终端二维码需要轻量工具 qrencode（卸载脚本时可自动一并清理）。"
        if ! confirm_yn "是否现在安装 qrencode？" "y"; then
            log_info "已取消二维码生成，请直接复制上方节点链接。"
            return 0
        fi
        pkg_install_tracked qrencode || {
            log_err "安装 qrencode 失败。"
            return 1
        }
    fi
    printf '\n'
    qrencode -t ANSIUTF8 -m 2 "$uri"
    printf '\n'
}
