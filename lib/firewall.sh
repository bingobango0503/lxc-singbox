#!/bin/sh
# lxc-singbox - firewall.sh
# Kernel-space traffic accounting, hard quota cutoff, rate limiting, connection/IP limits,
# China IP direct-connection blocking (IPv4+IPv6), and UID-scoped outbound anti-abuse.
# Primary backend: nftables (isolated `table inet lsb`, NEVER touches other tables).
# Fallback backend: iptables + ipset -> graceful proxy-only degradation on locked LXC.

FW_BACKEND="none"
CAP_NFT_BASE=0
CAP_NFT_COUNTER=0
CAP_NFT_QUOTA=0
CAP_NFT_LIMIT=0
CAP_NFT_CT_COUNT=0
CAP_NFT_DYN_SET=0
CAP_NFT_SKUID=0
CAP_IPT_BASE=0

# Probe kernel capabilities without affecting existing host firewall rules
fw_probe_caps() {
    local force="${1:-0}"
    if [ "$force" != "1" ] && [ -r "$LSB_CAP_CACHE" ]; then
        # Safe key=value parser (never blindly source untrusted content)
        while IFS='=' read -r k v; do
            case "$k" in
                FW_BACKEND)       FW_BACKEND="$v" ;;
                CAP_NFT_BASE)     CAP_NFT_BASE="$v" ;;
                CAP_NFT_COUNTER)  CAP_NFT_COUNTER="$v" ;;
                CAP_NFT_QUOTA)    CAP_NFT_QUOTA="$v" ;;
                CAP_NFT_LIMIT)    CAP_NFT_LIMIT="$v" ;;
                CAP_NFT_CT_COUNT) CAP_NFT_CT_COUNT="$v" ;;
                CAP_NFT_DYN_SET)  CAP_NFT_DYN_SET="$v" ;;
                CAP_NFT_SKUID)    CAP_NFT_SKUID="$v" ;;
                CAP_IPT_BASE)     CAP_IPT_BASE="$v" ;;
            esac
        done < "$LSB_CAP_CACHE"
        return 0
    fi

    FW_BACKEND="none"
    CAP_NFT_BASE=0; CAP_NFT_COUNTER=0; CAP_NFT_QUOTA=0
    CAP_NFT_LIMIT=0; CAP_NFT_CT_COUNT=0; CAP_NFT_DYN_SET=0
    CAP_NFT_SKUID=0; CAP_IPT_BASE=0

    if command -v nft >/dev/null 2>&1; then
        local pt="_lsb_probe_$$"
        if nft "add table inet ${pt}" >/dev/null 2>&1; then
            CAP_NFT_BASE=1
            FW_BACKEND="nftables"
            if nft "add chain inet ${pt} inp { type filter hook input priority filter; policy accept; }" >/dev/null 2>&1; then
                nft "add counter inet ${pt} c1" >/dev/null 2>&1 && CAP_NFT_COUNTER=1
                nft "add quota inet ${pt} q1 { over 100 bytes }" >/dev/null 2>&1 && CAP_NFT_QUOTA=1
                nft "add rule inet ${pt} inp tcp dport 65530 limit rate over 100 kbytes/second burst 64 kbytes drop" >/dev/null 2>&1 && CAP_NFT_LIMIT=1
                nft "add rule inet ${pt} inp tcp dport 65530 ct state new ct count over 50 drop" >/dev/null 2>&1 && CAP_NFT_CT_COUNT=1
                nft "add set inet ${pt} s1 { type ipv4_addr; flags dynamic, timeout; timeout 45s; size 1; }" >/dev/null 2>&1 \
                    && nft "add rule inet ${pt} inp tcp dport 65530 ct state new update @s1 { ip saddr timeout 10s }" >/dev/null 2>&1 \
                    && nft "add rule inet ${pt} inp tcp dport 65530 ip saddr != @s1 drop" >/dev/null 2>&1 \
                    && CAP_NFT_DYN_SET=1
            fi
            if nft "add chain inet ${pt} outp { type filter hook output priority filter; policy accept; }" >/dev/null 2>&1; then
                nft "add rule inet ${pt} outp meta skuid 0 tcp dport 65530 accept" >/dev/null 2>&1 && CAP_NFT_SKUID=1
            fi
            nft "delete table inet ${pt}" >/dev/null 2>&1 || true
        fi
    fi

    if [ "$FW_BACKEND" = "none" ] && command -v iptables >/dev/null 2>&1; then
        if iptables -L INPUT -n >/dev/null 2>&1; then
            CAP_IPT_BASE=1
            FW_BACKEND="iptables"
        fi
    fi

    mkdir -p "$LSB_ETC_DIR"
    cat <<EOF | atomic_write_file "$LSB_CAP_CACHE" 600
FW_BACKEND=${FW_BACKEND}
CAP_NFT_BASE=${CAP_NFT_BASE}
CAP_NFT_COUNTER=${CAP_NFT_COUNTER}
CAP_NFT_QUOTA=${CAP_NFT_QUOTA}
CAP_NFT_LIMIT=${CAP_NFT_LIMIT}
CAP_NFT_CT_COUNT=${CAP_NFT_CT_COUNT}
CAP_NFT_DYN_SET=${CAP_NFT_DYN_SET}
CAP_NFT_SKUID=${CAP_NFT_SKUID}
CAP_IPT_BASE=${CAP_IPT_BASE}
EOF
}

fw_cap_summary() {
    fw_probe_caps 0
    if [ "$FW_BACKEND" = "nftables" ]; then
        printf 'nftables (计数:%s 配额:%s 限速:%s 连接数:%s 动态IP:%s UID防滥用:%s)' \
            "$CAP_NFT_COUNTER" "$CAP_NFT_QUOTA" "$CAP_NFT_LIMIT" "$CAP_NFT_CT_COUNT" "$CAP_NFT_DYN_SET" "$CAP_NFT_SKUID"
    elif [ "$FW_BACKEND" = "iptables" ]; then
        printf 'iptables 降级模式 (基础计数/屏蔽)'
    else
        printf '无防火墙权限 (纯代理降级模式：仅支持到期停用与Hy2原生限速)'
    fi
}

# Download and validate China IPv4 + IPv6 CIDR lists from resilient mirrors
fw_update_cn_lists() {
    local v4_tmp v6_tmp v4_clean v6_clean url count
    mkdir -p "$LSB_GEO_DIR"
    v4_tmp="$(mktemp)" || return 1
    v6_tmp="$(mktemp)" || { rm -f "$v4_tmp"; return 1; }
    v4_clean="$(mktemp)" || { rm -f "$v4_tmp" "$v6_tmp"; return 1; }
    v6_clean="$(mktemp)" || { rm -f "$v4_tmp" "$v6_tmp" "$v4_clean"; return 1; }

    local v4_ok=0
    for url in \
        "https://raw.githubusercontent.com/misakaio/chnroutes2/master/chnroutes.txt" \
        "https://ispip.clang.cn/all_cn.txt" \
        "https://raw.githubusercontent.com/17mon/china_ip_list/master/china_ip_list.txt"
    do
        log_info "正在拉取中国 IPv4 段: ${url}"
        if http_download "$url" "$v4_tmp" 15 2>/dev/null; then
            awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ { print $1 }' "$v4_tmp" | sort -u > "$v4_clean"
            count="$(wc -l < "$v4_clean" | tr -d ' ')"
            if is_uint "$count" && [ "$count" -ge 1000 ]; then
                v4_ok=1
                log_ok "IPv4 中国段校验通过，共 ${count} 条 CIDR。"
                break
            fi
        fi
    done

    local v6_ok=0
    for url in \
        "https://ispip.clang.cn/all_cn_ipv6.txt" \
        "https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china6.txt"
    do
        log_info "正在拉取中国 IPv6 段: ${url}"
        if http_download "$url" "$v6_tmp" 15 2>/dev/null; then
            awk '/^[0-9A-Fa-f:]+\/[0-9]+$/ { print $1 }' "$v6_tmp" | sort -u > "$v6_clean"
            count="$(wc -l < "$v6_clean" | tr -d ' ')"
            if is_uint "$count" && [ "$count" -ge 50 ]; then
                v6_ok=1
                log_ok "IPv6 中国段校验通过，共 ${count} 条 CIDR。"
                break
            fi
        fi
    done

    rm -f "$v4_tmp" "$v6_tmp"

    if [ "$v4_ok" -eq 0 ]; then
        rm -f "$v4_clean" "$v6_clean"
        log_err "所有中国 IPv4 源均拉取失败，保留原有数据不变。"
        return 1
    fi

    chmod 644 "$v4_clean"
    mv -f "$v4_clean" "${LSB_GEO_DIR}/cn_v4.txt"
    if [ "$v6_ok" -eq 1 ]; then
        chmod 644 "$v6_clean"
        mv -f "$v6_clean" "${LSB_GEO_DIR}/cn_v6.txt"
    else
        rm -f "$v6_clean"
        log_warn "中国 IPv6 源拉取失败，IPv4 屏蔽仍将正常生效。"
    fi

    if [ -f "$LSB_DB_FILE" ]; then
        local now
        now="$(date +%s)"
        db_mutate --argjson ts "$now" '.security.cn_updated_at = $ts' >/dev/null 2>&1 || true
    fi
    return 0
}

# Helper: format CIDR file into nftables elements comma-separated list
fw_cidr_file_to_nft() {
    local f="$1"
    [ ! -s "$f" ] && return 0
    awk 'NR>1{printf ", "} {printf "%s", $1} END{printf "\n"}' "$f"
}

# Determine L4 protocol(s) for each sing-box node protocol: tcp | udp | both
fw_proto_l4() {
    case "$1" in
        vless-reality|anytls|trojan) echo "tcp" ;;
        hysteria2|tuic)              echo "udp" ;;
        ss-2022|socks5)              echo "both" ;;
        *)                           echo "both" ;;
    esac
}

# Read current kernel byte counters into JSON: {"n_001": {"in": 123, "out": 456}}
fw_read_counters_json() {
    fw_probe_caps 0
    if [ "$FW_BACKEND" = "nftables" ] && [ "$CAP_NFT_COUNTER" -eq 1 ]; then
        local raw
        raw="$(nft -j list table inet "$LSB_NFT_TABLE" 2>/dev/null)" || { echo "{}"; return 0; }
        printf '%s' "$raw" | jq '
            reduce (.nftables[]? | select(.counter != null) | .counter) as $c ({};
                if ($c.name | startswith("cnt_")) and ($c.name | endswith("_in")) then
                    ($c.name | ltrimstr("cnt_") | rtrimstr("_in")) as $id |
                    .[$id].in = ($c.bytes // 0)
                elif ($c.name | startswith("cnt_")) and ($c.name | endswith("_out")) then
                    ($c.name | ltrimstr("cnt_") | rtrimstr("_out")) as $id |
                    .[$id].out = ($c.bytes // 0)
                else . end
            )
        ' 2>/dev/null || echo "{}"
        return 0
    fi

    if [ "$FW_BACKEND" = "iptables" ] && [ "$CAP_IPT_BASE" -eq 1 ]; then
        # Parse iptables -nvx comments /* lsb:n_001:in */
        {
            iptables -L LSB_IN -nvx 2>/dev/null || true
            iptables -L LSB_OUT -nvx 2>/dev/null || true
        } | awk '
            /lsb:/ {
                bytes = $2 + 0
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^lsb:/) {
                        split($i, a, ":")
                        id = a[2]; dir = a[3]
                        gsub(/[^A-Za-z0-9_]/, "", id)
                        gsub(/[^a-z]/, "", dir)
                        if (dir == "in")  cin[id] += bytes
                        if (dir == "out") cout[id] += bytes
                        seen[id] = 1
                    }
                }
            }
            END {
                printf "{"
                first = 1
                for (id in seen) {
                    if (!first) printf ","
                    first = 0
                    printf "\"%s\":{\"in\":%.0f,\"out\":%.0f}", id, cin[id]+0, cout[id]+0
                }
                printf "}\n"
            }
        '
        return 0
    fi

    echo "{}"
}

# Render isolated `table inet lsb` nftables ruleset to stdout (or file via caller)
fw_render_nft_ruleset() {
    local cn_mode blk_smtp blk_cn_out ssh_ports wl_v4 wl_v6
    cn_mode="$(db_get '.security.cn_block_mode // "off"')"
    blk_smtp="$(db_get '.security.block_smtp_outbound // true')"
    blk_cn_out="$(db_get '.security.block_cn_outbound // false')"
    ssh_ports="$(db_get '(.security.ssh_ports // [22]) | map(tostring) | join(", ")')"
    [ -z "$ssh_ports" ] && ssh_ports="22"

    wl_v4="$(db_get '[.security.whitelist_ips[]? | select(contains(":") | not)] | join(", ")')"
    wl_v6="$(db_get '[.security.whitelist_ips[]? | select(contains(":"))] | join(", ")')"

    local need_cn=0
    if [ "$cn_mode" = "blacklist" ] || [ "$blk_cn_out" = "true" ]; then
        need_cn=1
    fi

    local cn_v4_elems="" cn_v6_elems=""
    if [ "$need_cn" -eq 1 ]; then
        [ -s "${LSB_GEO_DIR}/cn_v4.txt" ] && cn_v4_elems="$(fw_cidr_file_to_nft "${LSB_GEO_DIR}/cn_v4.txt")"
        [ -s "${LSB_GEO_DIR}/cn_v6.txt" ] && cn_v6_elems="$(fw_cidr_file_to_nft "${LSB_GEO_DIR}/cn_v6.txt")"
    fi

    # Atomic table-scoped reset (NEVER `flush ruleset`!)
    printf 'add table inet %s\n' "$LSB_NFT_TABLE"
    printf 'flush table inet %s\n\n' "$LSB_NFT_TABLE"
    printf 'table inet %s {\n' "$LSB_NFT_TABLE"

    # Whitelist sets
    printf '    set whitelist_v4 {\n        type ipv4_addr\n        flags interval\n        auto-merge\n'
    [ -n "$wl_v4" ] && printf '        elements = { %s }\n' "$wl_v4"
    printf '    }\n'
    printf '    set whitelist_v6 {\n        type ipv6_addr\n        flags interval\n        auto-merge\n'
    [ -n "$wl_v6" ] && printf '        elements = { %s }\n' "$wl_v6"
    printf '    }\n'

    # CN sets (loaded only when needed)
    if [ "$need_cn" -eq 1 ]; then
        printf '    set cn_v4 {\n        type ipv4_addr\n        flags interval\n        auto-merge\n'
        [ -n "$cn_v4_elems" ] && printf '        elements = { %s }\n' "$cn_v4_elems"
        printf '    }\n'
        printf '    set cn_v6 {\n        type ipv6_addr\n        flags interval\n        auto-merge\n'
        [ -n "$cn_v6_elems" ] && printf '        elements = { %s }\n' "$cn_v6_elems"
        printf '    }\n'
    fi

    # Emit per-node named counters, quotas, and dynamic IP tracking/limiting sets
    local node_lines
    node_lines="$(jq -r '
        .nodes[]? |
        ((.enabled == true) and ((.status // "active") == "active")) as $active |
        ((if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0)
          else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end) * (.rate_multiplier // 1.0)) as $billed |
        (if (.quota_bytes // 0) > 0 then
            ((((.quota_bytes - $billed) / (.rate_multiplier // 1.0)) | floor) | if . < 0 then 0 else . end)
         else -1 end) as $rem_raw |
        [
            .id,
            .protocol,
            (.listen_port | tostring),
            (if $active then "1" else "0" end),
            ($rem_raw | tostring),
            (.billing_mode // "both"),
            ((.speed_limit_mbps // 0) | tostring),
            ((.max_conns // 0) | tostring),
            ((.max_ips // 0) | tostring)
        ] | join("\t")
    ' "$LSB_DB_FILE")"

    local nid proto port active rem_raw bmode speed mconns mips
    while IFS='	' read -r nid proto port active rem_raw bmode speed mconns mips; do
        [ -z "$nid" ] && continue
        if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
            printf '    counter cnt_%s_in {}\n' "$nid"
            printf '    counter cnt_%s_out {}\n' "$nid"
        fi
        if [ "$CAP_NFT_QUOTA" -eq 1 ]; then
            if [ "$active" = "0" ]; then
                printf '    quota q_%s { over 0 bytes }\n' "$nid"
            elif [ "$rem_raw" -ge 0 ]; then
                printf '    quota q_%s { over %s bytes }\n' "$nid" "$rem_raw"
            fi
        fi
        if [ "$CAP_NFT_DYN_SET" -eq 1 ] && [ "$active" = "1" ]; then
            if [ "$mips" -gt 0 ]; then
                printf '    set ips4_%s { type ipv4_addr; flags dynamic, timeout; timeout 45s; size %s; }\n' "$nid" "$mips"
                printf '    set ips6_%s { type ipv6_addr; flags dynamic, timeout; timeout 45s; size %s; }\n' "$nid" "$mips"
            else
                # Lightweight observation set so live TCP & UDP client IPs are always visible even when max_ips=0
                printf '    set ips4_%s { type ipv4_addr; flags dynamic, timeout; timeout 120s; size 64; }\n' "$nid"
                printf '    set ips6_%s { type ipv6_addr; flags dynamic, timeout; timeout 120s; size 64; }\n' "$nid"
            fi
        fi
    done <<EOF
$node_lines
EOF

    # Shared CN / Whitelist helper chains (avoids double ip saddr matches in one rule;
    # `return` hands whitelisted packets back to `input` so counters/quotas still apply!)
    if [ "$cn_mode" = "whitelist" ]; then
        printf '\n    chain wl_check {\n'
        printf '        ip saddr @whitelist_v4 return\n'
        printf '        ip6 saddr @whitelist_v6 return\n'
        printf '        drop\n'
        printf '    }\n'
    elif [ "$cn_mode" = "blacklist" ]; then
        printf '\n    chain cn_check {\n'
        [ -n "$wl_v4" ] && printf '        ip saddr @whitelist_v4 return\n'
        [ -n "$wl_v6" ] && printf '        ip6 saddr @whitelist_v6 return\n'
        [ -n "$cn_v4_elems" ] && printf '        ip saddr @cn_v4 drop\n'
        [ -n "$cn_v6_elems" ] && printf '        ip6 saddr @cn_v6 drop\n'
        printf '    }\n'
    fi

    # Per-node real-time IP tracking / 0ms slot-limiting helper chains (strictly isolated per node!)
    while IFS='	' read -r nid proto port active rem_raw bmode speed mconns mips; do
        [ -z "$nid" ] && continue
        if [ "$active" = "1" ] && [ "$CAP_NFT_DYN_SET" -eq 1 ]; then
            printf '\n    chain ipchk_%s {\n' "$nid"
            if [ "$mips" -gt 0 ]; then
                [ -n "$wl_v4" ] && printf '        ip saddr @whitelist_v4 return\n'
                [ -n "$wl_v6" ] && printf '        ip6 saddr @whitelist_v6 return\n'
                printf '        meta l4proto tcp ct state new update @ips4_%s { ip saddr timeout 10s }\n' "$nid"
                printf '        meta l4proto tcp ct state established,related update @ips4_%s { ip saddr timeout 45s }\n' "$nid"
                printf '        meta l4proto udp update @ips4_%s { ip saddr timeout 45s }\n' "$nid"
                printf '        ip saddr != @ips4_%s drop\n' "$nid"
                printf '        meta l4proto tcp ct state new update @ips6_%s { ip6 saddr timeout 10s }\n' "$nid"
                printf '        meta l4proto tcp ct state established,related update @ips6_%s { ip6 saddr timeout 45s }\n' "$nid"
                printf '        meta l4proto udp update @ips6_%s { ip6 saddr timeout 45s }\n' "$nid"
                printf '        ip6 saddr != @ips6_%s drop\n' "$nid"
            else
                # Observation-only mode (no drop): records active source IPs for live monitoring
                printf '        update @ips4_%s { ip saddr timeout 120s }\n' "$nid"
                printf '        update @ips6_%s { ip6 saddr timeout 120s }\n' "$nid"
            fi
            printf '    }\n'
        fi
    done <<EOF
$node_lines
EOF

    # INPUT chain
    printf '\n    chain input {\n'
    printf '        type filter hook input priority filter - 10; policy accept;\n'
    printf '        iifname "lo" accept\n'
    printf '        tcp dport { %s } accept\n' "$ssh_ports"

    while IFS='	' read -r nid proto port active rem_raw bmode speed mconns mips; do
        [ -z "$nid" ] && continue
        local l4 protos p4 kb burst
        l4="$(fw_proto_l4 "$proto")"
        [ "$l4" = "both" ] && protos="tcp udp" || protos="$l4"

        for p4 in $protos; do
            # Disabled / expired / over-quota -> immediate drop
            if [ "$active" = "0" ]; then
                printf '        %s dport %s drop\n' "$p4" "$port"
                continue
            fi

            # China direct-connection blocking (scoped strictly to managed proxy ports)
            if [ "$cn_mode" = "whitelist" ]; then
                printf '        %s dport %s jump wl_check\n' "$p4" "$port"
            elif [ "$cn_mode" = "blacklist" ]; then
                printf '        %s dport %s jump cn_check\n' "$p4" "$port"
            fi

            # Per-node IP tracking / 0ms slot limiting
            if [ "$CAP_NFT_DYN_SET" -eq 1 ]; then
                printf '        %s dport %s jump ipchk_%s\n' "$p4" "$port" "$nid"
            fi

            # Per-port concurrent connection limit
            if [ "$CAP_NFT_CT_COUNT" -eq 1 ] && [ "$mconns" -gt 0 ]; then
                printf '        %s dport %s ct state new ct count over %s drop\n' "$p4" "$port" "$mconns"
            fi

            # Traffic byte counter (all allowed packets)
            if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
                printf '        %s dport %s counter name "cnt_%s_in"\n' "$p4" "$port" "$nid"
            fi

            # Hard traffic quota on input (only when billing_mode == both)
            if [ "$CAP_NFT_QUOTA" -eq 1 ] && [ "$rem_raw" -ge 0 ] && [ "$bmode" != "out_only" ]; then
                printf '        %s dport %s quota name "q_%s" drop\n' "$p4" "$port" "$nid"
            fi

            # Uplink rate limit (give Hysteria2 +10% headroom so its native pacing leads cleanly)
            if [ "$CAP_NFT_LIMIT" -eq 1 ] && [ "$speed" -gt 0 ]; then
                if [ "$proto" = "hysteria2" ]; then
                    kb=$((speed * 138))
                else
                    kb=$((speed * 125))
                fi
                burst=$((kb / 2))
                [ "$burst" -lt 64 ] && burst=64
                printf '        %s dport %s limit rate over %s kbytes/second burst %s kbytes drop\n' "$p4" "$port" "$kb" "$burst"
            fi
        done
    done <<EOF
$node_lines
EOF
    printf '    }\n'

    # OUTPUT chain
    printf '\n    chain output {\n'
    printf '        type filter hook output priority filter - 10; policy accept;\n'
    printf '        oifname "lo" accept\n'

    # UID-scoped outbound anti-abuse (0 extra user-space RAM!)
    if [ "$CAP_NFT_SKUID" -eq 1 ] && id "$LSB_SVC_USER" >/dev/null 2>&1; then
        local uid_num
        uid_num="$(id -u "$LSB_SVC_USER" 2>/dev/null || true)"
        if is_uint "$uid_num"; then
            if [ "$blk_smtp" = "true" ]; then
                printf '        meta skuid %s tcp dport { 25, 465, 587 } drop\n' "$uid_num"
            fi
            if [ "$blk_cn_out" = "true" ]; then
                [ -n "$cn_v4_elems" ] && printf '        meta skuid %s ip daddr @cn_v4 drop\n' "$uid_num"
                [ -n "$cn_v6_elems" ] && printf '        meta skuid %s ip6 daddr @cn_v6 drop\n' "$uid_num"
            fi
        fi
    fi

    while IFS='	' read -r nid proto port active rem_raw bmode speed mconns mips; do
        [ -z "$nid" ] && continue
        local l4 protos p4 kb burst
        l4="$(fw_proto_l4 "$proto")"
        [ "$l4" = "both" ] && protos="tcp udp" || protos="$l4"

        for p4 in $protos; do
            [ "$active" = "0" ] && continue
            if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
                printf '        %s sport %s counter name "cnt_%s_out"\n' "$p4" "$port" "$nid"
            fi
            if [ "$CAP_NFT_QUOTA" -eq 1 ] && [ "$rem_raw" -ge 0 ]; then
                printf '        %s sport %s quota name "q_%s" drop\n' "$p4" "$port" "$nid"
            fi
            if [ "$CAP_NFT_LIMIT" -eq 1 ] && [ "$speed" -gt 0 ]; then
                kb=$((speed * 125))
                burst=$((kb / 2))
                [ "$burst" -lt 64 ] && burst=64
                printf '        %s sport %s limit rate over %s kbytes/second burst %s kbytes drop\n' "$p4" "$port" "$kb" "$burst"
            fi
        done
    done <<EOF
$node_lines
EOF
    printf '    }\n'
    printf '}\n'
}

# Fallback iptables applier (only when nftables is unavailable)
fw_apply_iptables() {
    iptables -N LSB_IN 2>/dev/null || iptables -F LSB_IN
    iptables -N LSB_OUT 2>/dev/null || iptables -F LSB_OUT
    iptables -C INPUT -j LSB_IN 2>/dev/null || iptables -I INPUT 1 -j LSB_IN
    iptables -C OUTPUT -j LSB_OUT 2>/dev/null || iptables -I OUTPUT 1 -j LSB_OUT

    local cn_mode
    cn_mode="$(db_get '.security.cn_block_mode // "off"')"
    if [ "$cn_mode" = "blacklist" ] && command -v ipset >/dev/null 2>&1 && [ -s "${LSB_GEO_DIR}/cn_v4.txt" ]; then
        ipset create lsb_cn_v4_tmp hash:net maxelem 70000 2>/dev/null || ipset flush lsb_cn_v4_tmp
        awk '{print "add lsb_cn_v4_tmp " $1}' "${LSB_GEO_DIR}/cn_v4.txt" | ipset restore -! 2>/dev/null || true
        if ipset list lsb_cn_v4 >/dev/null 2>&1; then
            ipset swap lsb_cn_v4_tmp lsb_cn_v4 2>/dev/null || true
            ipset destroy lsb_cn_v4_tmp 2>/dev/null || true
        else
            ipset rename lsb_cn_v4_tmp lsb_cn_v4 2>/dev/null || true
        fi
    fi

    local node_lines nid proto port active
    node_lines="$(jq -r '
        .nodes[]? |
        [ .id, .protocol, (.listen_port|tostring),
          (if (.enabled == true and (.status // "active") == "active") then "1" else "0" end)
        ] | join("\t")
    ' "$LSB_DB_FILE")"

    while IFS='	' read -r nid proto port active; do
        [ -z "$nid" ] && continue
        local l4 protos p4
        l4="$(fw_proto_l4 "$proto")"
        [ "$l4" = "both" ] && protos="tcp udp" || protos="$l4"
        for p4 in $protos; do
            if [ "$active" = "0" ]; then
                iptables -A LSB_IN -p "$p4" --dport "$port" -j DROP
                continue
            fi
            if [ "$cn_mode" = "blacklist" ] && command -v ipset >/dev/null 2>&1 && ipset list lsb_cn_v4 >/dev/null 2>&1; then
                iptables -A LSB_IN -p "$p4" --dport "$port" -m set --match-set lsb_cn_v4 src -j DROP
            fi
            iptables -A LSB_IN -p "$p4" --dport "$port" -m comment --comment "lsb:${nid}:in" -j ACCEPT 2>/dev/null || true
            iptables -A LSB_OUT -p "$p4" --sport "$port" -m comment --comment "lsb:${nid}:out" -j ACCEPT 2>/dev/null || true
        done
    done <<EOF
$node_lines
EOF
}

# Sync counters to db BEFORE reloading table, then atomically apply new ruleset
fw_apply() {
    fw_probe_caps 0
    [ "$FW_BACKEND" = "none" ] && return 0

    # Preserve accumulated traffic before table flush resets kernel counters
    if command -v quota_sync_counters >/dev/null 2>&1; then
        quota_sync_counters >/dev/null 2>&1 || true
    fi

    if [ "$FW_BACKEND" = "nftables" ]; then
        mkdir -p "$LSB_NFT_DIR"
        local tmp_nft
        tmp_nft="$(mktemp "${LSB_NFT_DIR}/.rules.XXXXXX")" || return 1
        fw_render_nft_ruleset > "$tmp_nft"

        if ! nft --check -f "$tmp_nft" >/dev/null 2>&1; then
            log_err "nftables 规则预检失败，已保持原有规则不变。"
            nft --check -f "$tmp_nft" >&2 || true
            rm -f "$tmp_nft"
            return 1
        fi

        chmod 600 "$tmp_nft"
        mv -f "$tmp_nft" "${LSB_NFT_DIR}/ruleset.nft"
        if ! nft -f "${LSB_NFT_DIR}/ruleset.nft"; then
            log_err "加载 nftables 规则失败。"
            return 1
        fi
    elif [ "$FW_BACKEND" = "iptables" ]; then
        fw_apply_iptables
    fi

    # Since kernel counters were just recreated at 0, reset last_kernel_* baselines
    if [ -f "$LSB_DB_FILE" ]; then
        db_mutate '.nodes = [.nodes[] | .last_kernel_up = 0 | .last_kernel_down = 0]' >/dev/null 2>&1 || true
    fi
    return 0
}

# List distinct online source IPs for a given node (nftables dynamic sets + live ss + /proc/net/tcp* fallback)
fw_list_node_online_ips() {
    local nid="$1"
    local port="$2"
    fw_probe_caps 0

    {
        # 1. Kernel nftables dynamic IP sets (works for BOTH TCP and UDP protocols!)
        if [ "$FW_BACKEND" = "nftables" ] && [ "$CAP_NFT_DYN_SET" -eq 1 ]; then
            local sname raw_j
            for sname in "ips4_${nid}" "ips6_${nid}"; do
                raw_j="$(nft -j list set inet "$LSB_NFT_TABLE" "$sname" 2>/dev/null || true)"
                if [ -n "$raw_j" ]; then
                    printf '%s' "$raw_j" | jq -r '
                        .nftables[]? | select(.set != null) | .set.elem[]? |
                        if type == "object" then (.elem.val // .val // empty)
                        elif type == "string" then .
                        else empty end
                    ' 2>/dev/null || true
                fi
            done
        fi

        # 2. Live established TCP sockets via ss (NOTE: `state established` omits State col -> Peer is $4!)
        if command -v ss >/dev/null 2>&1 && [ -n "$port" ]; then
            ss -Hnt state established "( sport = :${port} )" 2>/dev/null \
                | awk '{
                    peer = $4
                    sub(/:[^:]+$/, "", peer)
                    gsub(/^\[|\]$/, "", peer)
                    sub(/^::ffff:/, "", peer)
                    if (peer != "" && peer != "127.0.0.1" && peer != "::1") print peer
                }' 2>/dev/null || true
        elif [ -n "$port" ]; then
            # 3. Pure /proc/net/tcp & tcp6 fallback when ss is not installed (bare Alpine)
            local hex_port
            hex_port="$(printf '%04X' "$port")"
            if [ -r /proc/net/tcp ]; then
                awk -v hp="$hex_port" '
                function h2d(s,   i, n, c, d) {
                    n = 0; s = toupper(s)
                    for (i = 1; i <= length(s); i++) {
                        c = substr(s, i, 1)
                        d = index("0123456789ABCDEF", c) - 1
                        if (d < 0) d = 0
                        n = n * 16 + d
                    }
                    return n
                }
                NR>1 && $4=="01" {
                    split($2, l, ":")
                    if (toupper(l[2]) == hp) {
                        split($3, r, ":")
                        h = r[1]
                        ip = sprintf("%d.%d.%d.%d",
                            h2d(substr(h,7,2)), h2d(substr(h,5,2)),
                            h2d(substr(h,3,2)), h2d(substr(h,1,2)))
                        if (ip != "127.0.0.1" && ip != "0.0.0.0") print ip
                    }
                }' /proc/net/tcp 2>/dev/null || true
            fi
        fi
    } | awk 'NF' | sort -u
}

# Temporarily ban an offending excess IP on a node port (auto-expires in 5m)
fw_temp_ban_node_ip() {
    local nid="$1"
    local ip="$2"
    fw_probe_caps 0
    [ "$FW_BACKEND" != "nftables" ] || [ "$CAP_NFT_DYN_SET" -ne 1 ] && return 0

    case "$ip" in
        *:*) nft "add element inet ${LSB_NFT_TABLE} ban6_${nid} { ${ip} timeout 5m }" 2>/dev/null || true ;;
        *)   nft "add element inet ${LSB_NFT_TABLE} ban4_${nid} { ${ip} timeout 5m }" 2>/dev/null || true ;;
    esac
}

# Terminate active conntrack entries for a port (when expiring/disabling/deleting)
fw_kill_port_conns() {
    local port="$1"
    if command -v conntrack >/dev/null 2>&1; then
        conntrack -D -p tcp --dport "$port" >/dev/null 2>&1 || true
        conntrack -D -p udp --dport "$port" >/dev/null 2>&1 || true
    fi
}

# Completely remove ONLY lxc-singbox firewall artifacts (leaves host rules intact)
fw_teardown() {
    if command -v nft >/dev/null 2>&1; then
        nft "delete table inet ${LSB_NFT_TABLE}" >/dev/null 2>&1 || true
    fi
    if command -v iptables >/dev/null 2>&1; then
        iptables -D INPUT -j LSB_IN 2>/dev/null || true
        iptables -D OUTPUT -j LSB_OUT 2>/dev/null || true
        iptables -F LSB_IN 2>/dev/null || true
        iptables -X LSB_IN 2>/dev/null || true
        iptables -F LSB_OUT 2>/dev/null || true
        iptables -X LSB_OUT 2>/dev/null || true
    fi
    if command -v ipset >/dev/null 2>&1; then
        ipset destroy lsb_cn_v4 >/dev/null 2>&1 || true
        ipset destroy lsb_cn_v4_tmp >/dev/null 2>&1 || true
    fi
    rm -f "${LSB_NFT_DIR}/ruleset.nft" "$LSB_CAP_CACHE"
}
