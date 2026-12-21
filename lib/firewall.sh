#!/bin/sh
# lxc-singbox - firewall.sh
# Kernel-space traffic accounting, hard quota cutoff, rate limiting, connection/IP slot limits,
# China IP direct-connection blocking (IPv4+IPv6), and UID-scoped outbound anti-abuse.
# Primary: nftables (atomic delete+recreate of ONLY `table inet lsb`, NEVER touches host tables).
# Fallback: iptables + ip6tables + ipset -> graceful proxy-only mode on locked LXC.

FW_BACKEND="none"
CAP_NFT_BASE=0
CAP_NFT_COUNTER=0
CAP_NFT_QUOTA=0
CAP_NFT_LIMIT=0
CAP_NFT_CT_COUNT=0
CAP_NFT_DYN_SET=0
CAP_NFT_SKUID=0
CAP_IPT_BASE=0

fw_probe_caps() {
    local force="${1:-0}"
    if [ "$force" != "1" ] && [ -r "$LSB_CAP_CACHE" ]; then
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
                    && nft "add rule inet ${pt} inp tcp dport 65530 ct status assured update @s1 { ip saddr timeout 45s }" >/dev/null 2>&1 \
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

# Strictly filter IPv4 CIDRs (strips CR, validates octets 0..255 and prefix 0..32)
fw_filter_valid_v4_cidrs() {
    LC_ALL=C awk '{
        sub(/\r$/, "")
        s = $1
        n = split(s, p, "/")
        if (n > 2) next
        if (n == 2 && (p[2] !~ /^[0-9]+$/ || p[2]+0 < 0 || p[2]+0 > 32)) next
        m = split(p[1], o, ".")
        if (m != 4) next
        ok = 1
        for (i = 1; i <= 4; i++) {
            if (o[i] !~ /^[0-9]+$/ || length(o[i]) > 3 || o[i]+0 < 0 || o[i]+0 > 255) { ok = 0; break }
        }
        if (ok) print s
    }' | sort -u
}

# Strictly filter IPv6 CIDRs (strips CR, validates hex groups & prefix 0..128)
fw_filter_valid_v6_cidrs() {
    LC_ALL=C awk '{
        sub(/\r$/, "")
        s = $1
        n = split(s, p, "/")
        if (n != 2) next
        if (p[2] !~ /^[0-9]+$/ || p[2]+0 < 0 || p[2]+0 > 128) next
        addr = p[1]
        if (addr == "" || index(addr, ":") == 0 || addr ~ /:::/ || addr ~ /[^0-9A-Fa-f:]/) next
        tmp = addr
        if (gsub(/::/, "::", tmp) > 1) next
        print s
    }' | sort -u
}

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
            fw_filter_valid_v4_cidrs < "$v4_tmp" > "$v4_clean"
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
            fw_filter_valid_v6_cidrs < "$v6_tmp" > "$v6_clean"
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

# Stream CIDR file into multi-line nftables elements block (zero large shell var buffering -> 65MB LXC safe!)
fw_stream_cidr_elements() {
    local f="$1"
    [ ! -s "$f" ] && return 0
    awk 'BEGIN { printf "        elements = {\n            " }
         NR > 1 { if ((NR - 1) % 8 == 0) printf ",\n            "; else printf ", " }
         { printf "%s", $1 }
         END { printf "\n        }\n" }' "$f"
}

fw_proto_l4() {
    case "$1" in
        vless-reality|anytls|trojan) echo "tcp" ;;
        hysteria2|tuic)              echo "udp" ;;
        ss-2022|socks5)              echo "both" ;;
        *)                           echo "both" ;;
    esac
}

# Read ONLY named counters (~500 bytes JSON, NOT the 1.2MB full table with CN CIDRs -> 65MB LXC safe!)
fw_read_counters_json() {
    fw_probe_caps 0
    if [ "$FW_BACKEND" = "nftables" ] && [ "$CAP_NFT_COUNTER" -eq 1 ]; then
        local raw
        raw="$(nft -j list counters table inet "$LSB_NFT_TABLE" 2>/dev/null)" || { echo "{}"; return 0; }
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
        {
            iptables -L LSB_IN -nvx 2>/dev/null || true
            iptables -L LSB_OUT -nvx 2>/dev/null || true
            ip6tables -L LSB_IN -nvx 2>/dev/null || true
            ip6tables -L LSB_OUT -nvx 2>/dev/null || true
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

# Read only counters, never expand CIDR sets or dump connections into the dashboard.
fw_drop_packets_json() {
    nft -j list counters table inet "$LSB_NFT_TABLE" 2>/dev/null | jq -cn '
        reduce (inputs.nftables[]?.counter | select(.name? | strings | endswith("_ipdrop") or endswith("_drop")))
        as $c ({}; .[$c.name] = $c.packets)
    ' 2>/dev/null || echo '{}'
}

# One pass over both TCP tables. Only return counts for managed local ports.
fw_tcp_counts_json() {
    local file
    set --
    for file in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$file" ] && set -- "$@" "$file"
    done
    [ "$#" -gt 0 ] || { echo null; return; }
    db_get '.nodes[]?.listen_port' | LC_ALL=C awk '
        FILENAME == "-" { ports[sprintf("%04X", $1)] = $1; next }
        $4 == "01" {
            split($2, a, ":")
            if (a[2] in ports) counts[ports[a[2]]]++
        }
        END {
            printf "{"
            for (p in counts) { printf "%s\"%s\":%d", sep, p, counts[p]; sep = "," }
            print "}"
        }
    ' - "$@"
}

# An unavailable counter is different from zero dropped packets.
fw_get_counter_packets() {
    local cname="$1"
    fw_probe_caps 0
    if [ "$FW_BACKEND" = "nftables" ] && [ "$CAP_NFT_COUNTER" -eq 1 ]; then
        nft -j list counter inet "$LSB_NFT_TABLE" "$cname" 2>/dev/null \
            | jq -nr 'first(inputs.nftables[]?.counter.packets | numbers) // "暂无数据"' 2>/dev/null && return 0
    fi
    echo "暂无数据"
}

fw_has_uid_filter() {
    fw_probe_caps 0
    [ "$FW_BACKEND" = "nftables" ] && [ "$CAP_NFT_SKUID" -eq 1 ] &&
        [ "$(id -u "$LSB_SVC_USER" 2>/dev/null || echo 0)" -gt 0 ]
}

fw_cn_exception_ports() {
    db_get '[.nodes[]? | select(.allow_cn_inbound == true and .enabled == true and
        (.status // "active") == "active") | .listen_port] | unique | map(tostring) | join(", ")'
}

# Refresh only the exception set. Leave counters, IP slots, quotas and sessions intact.
fw_cn_exception_method() {
    if [ "$FW_BACKEND" = nftables ]; then
        if nft list set inet "$LSB_NFT_TABLE" cn_exempt_ports >/dev/null 2>&1; then
            echo update
            return
        fi
        # Older tables can gain the set in place unless the old UID rule would block replies.
        if [ "$(db_get '.security.block_cn_outbound == true')" = false ] &&
            nft list chain inet "$LSB_NFT_TABLE" cn_check >/dev/null 2>&1; then
            echo attach
            return
        fi
    fi
    echo rebuild
}

fw_apply_cn_exceptions() {
    local ports method
    fw_probe_caps 0
    if [ "$FW_BACKEND" = none ]; then
        log_err "没有防火墙权限，无法应用入站例外。"
        return 1
    fi
    method="$(fw_cn_exception_method)"
    if [ "$method" = rebuild ]; then
        fw_apply
        return $?
    fi
    ports="$(fw_cn_exception_ports)" || return 1
    {
        if [ "$method" = attach ]; then
            printf 'add set inet %s cn_exempt_ports { type inet_service; }\n' "$LSB_NFT_TABLE"
            printf 'insert rule inet %s cn_check tcp dport @cn_exempt_ports return\n' "$LSB_NFT_TABLE"
            printf 'insert rule inet %s cn_check udp dport @cn_exempt_ports return\n' "$LSB_NFT_TABLE"
        else
            printf 'flush set inet %s cn_exempt_ports\n' "$LSB_NFT_TABLE"
        fi
        if [ -n "$ports" ]; then
            printf 'add element inet %s cn_exempt_ports { %s }\n' "$LSB_NFT_TABLE" "$ports"
        fi
    } | nft -f -
}

# Render isolated `table inet lsb` nftables ruleset.
# Uses atomic `add table + delete table + table { ... }` so named counters, quotas, and sets
# ALWAYS reset cleanly on reload (fixes double-counting, stale whitelists, and File exists errors!).
fw_render_nft_ruleset() {
    local cn_mode blk_smtp blk_cn_out ssh_ports wl_v4 wl_v6
    cn_mode="$(db_get '.security.cn_block_mode // "off"')"
    blk_smtp="$(db_get 'if .security.block_smtp_outbound == null then true else .security.block_smtp_outbound end')"
    blk_cn_out="$(db_get 'if .security.block_cn_outbound == null then false else .security.block_cn_outbound end')"
    ssh_ports="$(db_get '(.security.ssh_ports // [22]) | map(tostring) | join(", ")')"
    [ -z "$ssh_ports" ] && ssh_ports="22"

    wl_v4="$(db_get '[.security.whitelist_ips[]? | select(contains(":") | not)] | join(", ")')"
    wl_v6="$(db_get '[.security.whitelist_ips[]? | select(contains(":"))] | join(", ")')"

    local need_cn=0 has_cn_v4=0 has_cn_v6=0
    if [ "$cn_mode" = "blacklist" ] || [ "$blk_cn_out" = "true" ]; then
        need_cn=1
        [ -s "${LSB_GEO_DIR}/cn_v4.txt" ] && has_cn_v4=1
        [ -s "${LSB_GEO_DIR}/cn_v6.txt" ] && has_cn_v6=1
    fi

    # Atomic table-scoped recreate (NEVER `flush ruleset`! Resets counters, quotas & sets cleanly!)
    printf 'add table inet %s\n' "$LSB_NFT_TABLE"
    printf 'delete table inet %s\n\n' "$LSB_NFT_TABLE"
    printf 'table inet %s {\n' "$LSB_NFT_TABLE"

    printf '    set whitelist_v4 {\n        type ipv4_addr\n        flags interval\n        auto-merge\n'
    [ -n "$wl_v4" ] && printf '        elements = { %s }\n' "$wl_v4"
    printf '    }\n'
    printf '    set whitelist_v6 {\n        type ipv6_addr\n        flags interval\n        auto-merge\n'
    [ -n "$wl_v6" ] && printf '        elements = { %s }\n' "$wl_v6"
    printf '    }\n'

    if [ "$need_cn" -eq 1 ]; then
        printf '    set cn_v4 {\n        type ipv4_addr\n        flags interval\n        auto-merge\n'
        [ "$has_cn_v4" -eq 1 ] && fw_stream_cidr_elements "${LSB_GEO_DIR}/cn_v4.txt"
        printf '    }\n'
        printf '    set cn_v6 {\n        type ipv6_addr\n        flags interval\n        auto-merge\n'
        [ "$has_cn_v6" -eq 1 ] && fw_stream_cidr_elements "${LSB_GEO_DIR}/cn_v6.txt"
        printf '    }\n'
    fi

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

    if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
        [ "$cn_mode" = "blacklist" ] && printf '    counter cnt_cn_drop {}\n'
        [ "$cn_mode" = "whitelist" ] && printf '    counter cnt_wl_drop {}\n'
    fi

    local nid proto port active rem_raw bmode speed mconns mips
    while IFS='	' read -r nid proto port active rem_raw bmode speed mconns mips; do
        [ -z "$nid" ] && continue
        if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
            printf '    counter cnt_%s_in {}\n' "$nid"
            printf '    counter cnt_%s_out {}\n' "$nid"
            if [ "$active" = "1" ] && [ "$CAP_NFT_DYN_SET" -eq 1 ] && [ "$mips" -gt 0 ]; then
                printf '    counter cnt_%s_ipdrop {}\n' "$nid"
            fi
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
                printf '    set ips4_%s { type ipv4_addr; flags dynamic, timeout; timeout 120s; size 64; }\n' "$nid"
                printf '    set ips6_%s { type ipv6_addr; flags dynamic, timeout; timeout 120s; size 64; }\n' "$nid"
            fi
        fi
    done <<EOF
$node_lines
EOF

    local cn_drop_act="drop" wl_drop_act="drop"
    if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
        cn_drop_act='counter name "cnt_cn_drop" drop'
        wl_drop_act='counter name "cnt_wl_drop" drop'
    fi

    if [ "$cn_mode" = "whitelist" ]; then
        printf '\n    chain wl_check {\n'
        printf '        ip saddr @whitelist_v4 return\n'
        printf '        ip6 saddr @whitelist_v6 return\n'
        printf '        %s\n' "$wl_drop_act"
        printf '    }\n'
    elif [ "$cn_mode" = "blacklist" ]; then
        local exempt_ports
        exempt_ports="$(fw_cn_exception_ports)" || return 1
        printf '\n    set cn_exempt_ports {\n        type inet_service\n'
        [ -n "$exempt_ports" ] && printf '        elements = { %s }\n' "$exempt_ports"
        printf '    }\n'
        printf '\n    chain cn_check {\n'
        printf '        tcp dport @cn_exempt_ports return\n'
        printf '        udp dport @cn_exempt_ports return\n'
        [ -n "$wl_v4" ] && printf '        ip saddr @whitelist_v4 return\n'
        [ -n "$wl_v6" ] && printf '        ip6 saddr @whitelist_v6 return\n'
        [ "$has_cn_v4" -eq 1 ] && printf '        ip saddr @cn_v4 %s\n' "$cn_drop_act"
        [ "$has_cn_v6" -eq 1 ] && printf '        ip6 saddr @cn_v6 %s\n' "$cn_drop_act"
        printf '    }\n'
    fi

    # Per-node real-time IP tracking / 0ms slot limiting on OUTPUT payload packets (meta length > 128).
    # Why OUTPUT + meta length > 128?
    # Bare TCP handshakes/teardowns (SYN-ACK 60B, FIN/RST 52B) from port scanners or tcp.ping.pe NEVER exceed 128B,
    # and unauthenticated SS-2022/SOCKS5/QUIC probes receive 0B application payload — so scanners can NEVER hijack
    # max_ips slots or pollute online IP lists! Only real authenticated proxy traffic (>128B reply) claims a slot,
    # and any (max_ips+1)-th shared user has all response data dropped immediately BEFORE quota/billing counters!
    while IFS='	' read -r nid proto port active rem_raw bmode speed mconns mips; do
        [ -z "$nid" ] && continue
        if [ "$active" = "1" ] && [ "$CAP_NFT_DYN_SET" -eq 1 ]; then
            printf '\n    chain ipchk_out_%s {\n' "$nid"
            if [ "$mips" -gt 0 ]; then
                local ip_drop_act="drop"
                [ "$CAP_NFT_COUNTER" -eq 1 ] && ip_drop_act="counter name \"cnt_${nid}_ipdrop\" drop"
                [ -n "$wl_v4" ] && printf '        ip daddr @whitelist_v4 return\n'
                [ -n "$wl_v6" ] && printf '        ip6 daddr @whitelist_v6 return\n'
                printf '        meta length > 128 update @ips4_%s { ip daddr timeout 45s }\n' "$nid"
                printf '        meta length > 128 ip daddr != @ips4_%s %s\n' "$nid" "$ip_drop_act"
                printf '        meta length > 128 update @ips6_%s { ip6 daddr timeout 45s }\n' "$nid"
                printf '        meta length > 128 ip6 daddr != @ips6_%s %s\n' "$nid" "$ip_drop_act"
            else
                printf '        meta length > 128 update @ips4_%s { ip daddr timeout 120s }\n' "$nid"
                printf '        meta length > 128 update @ips6_%s { ip6 daddr timeout 120s }\n' "$nid"
            fi
            printf '    }\n'
        fi
    done <<EOF
$node_lines
EOF

    # INPUT chain: ordering ensures rate-limited/over-quota dropped packets are NEVER counted/billed!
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
            if [ "$active" = "0" ]; then
                printf '        %s dport %s drop\n' "$p4" "$port"
                continue
            fi

            if [ "$cn_mode" = "whitelist" ]; then
                printf '        %s dport %s jump wl_check\n' "$p4" "$port"
            elif [ "$cn_mode" = "blacklist" ]; then
                printf '        %s dport %s jump cn_check\n' "$p4" "$port"
            fi

            if [ "$CAP_NFT_CT_COUNT" -eq 1 ] && [ "$mconns" -gt 0 ]; then
                printf '        %s dport %s ct state new ct count over %s drop\n' "$p4" "$port" "$mconns"
            fi

            # 1) Rate limit BEFORE quota & counter so dropped packets are never billed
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

            # 2) Hard traffic quota BEFORE counter so post-quota dropped packets don't inflate counters
            if [ "$CAP_NFT_QUOTA" -eq 1 ] && [ "$rem_raw" -ge 0 ] && [ "$bmode" != "out_only" ]; then
                printf '        %s dport %s quota name "q_%s" drop\n' "$p4" "$port" "$nid"
            fi

            # 3) Byte counter (counts ONLY accepted traffic!)
            if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
                printf '        %s dport %s counter name "cnt_%s_in"\n' "$p4" "$port" "$nid"
            fi
        done
    done <<EOF
$node_lines
EOF
    printf '    }\n'

    # A reply to a mainland client must still pass through IP slots, quota and billing.
    # Constrain only the UID drop rules to the original direction, never accept replies early.
    local uid_num="" cn_out_act="drop" smtp_act="drop"
    if [ "$CAP_NFT_SKUID" -eq 1 ]; then
        uid_num="$(id -u "$LSB_SVC_USER" 2>/dev/null || true)"
    fi
    if is_uint "$uid_num" && [ "$uid_num" -gt 0 ] && [ "$CAP_NFT_COUNTER" -eq 1 ]; then
        if [ "$blk_cn_out" = "true" ] && { [ "$has_cn_v4" -eq 1 ] || [ "$has_cn_v6" -eq 1 ]; }; then
            printf '    counter cnt_cn_out_drop {}\n'
            cn_out_act='counter name "cnt_cn_out_drop" drop'
        fi
        if [ "$blk_smtp" = "true" ]; then
            printf '    counter cnt_smtp_drop {}\n'
            smtp_act='counter name "cnt_smtp_drop" drop'
        fi
    fi

    printf '\n    chain output {\n'
    printf '        type filter hook output priority filter - 10; policy accept;\n'
    printf '        oifname "lo" accept\n'

    if is_uint "$uid_num" && [ "$uid_num" -gt 0 ]; then
        if [ "$blk_smtp" = "true" ]; then
            printf '        meta skuid %s ct direction original tcp dport { 25, 465, 587 } %s\n' "$uid_num" "$smtp_act"
        fi
        if [ "$blk_cn_out" = "true" ]; then
            [ "$has_cn_v4" -eq 1 ] && printf '        meta skuid %s ct direction original ip daddr @cn_v4 %s\n' "$uid_num" "$cn_out_act"
            [ "$has_cn_v6" -eq 1 ] && printf '        meta skuid %s ct direction original ip6 daddr @cn_v6 %s\n' "$uid_num" "$cn_out_act"
        fi
    fi

    while IFS='	' read -r nid proto port active rem_raw bmode speed mconns mips; do
        [ -z "$nid" ] && continue
        [ "$active" = "0" ] && continue
        local l4 protos p4 kb burst
        l4="$(fw_proto_l4 "$proto")"
        [ "$l4" = "both" ] && protos="tcp udp" || protos="$l4"

        for p4 in $protos; do
            # 0) Authenticated-payload IP limit BEFORE limit/quota/counter (immune to port scanners & tcp.ping.pe!)
            if [ "$CAP_NFT_DYN_SET" -eq 1 ]; then
                printf '        %s sport %s jump ipchk_out_%s\n' "$p4" "$port" "$nid"
            fi
            # 1) Downlink rate limit (with +10% headroom for Hysteria2 native pacing)
            if [ "$CAP_NFT_LIMIT" -eq 1 ] && [ "$speed" -gt 0 ]; then
                if [ "$proto" = "hysteria2" ]; then
                    kb=$((speed * 138))
                else
                    kb=$((speed * 125))
                fi
                burst=$((kb / 2))
                [ "$burst" -lt 64 ] && burst=64
                printf '        %s sport %s limit rate over %s kbytes/second burst %s kbytes drop\n' "$p4" "$port" "$kb" "$burst"
            fi
            # 2) Hard quota
            if [ "$CAP_NFT_QUOTA" -eq 1 ] && [ "$rem_raw" -ge 0 ]; then
                printf '        %s sport %s quota name "q_%s" drop\n' "$p4" "$port" "$nid"
            fi
            # 3) Byte counter
            if [ "$CAP_NFT_COUNTER" -eq 1 ]; then
                printf '        %s sport %s counter name "cnt_%s_out"\n' "$p4" "$port" "$nid"
            fi
        done
    done <<EOF
$node_lines
EOF
    printf '    }\n'
    printf '}\n'
}

# Hardened iptables/ip6tables fallback (enforces whitelist mode, whitelist exemptions, IPv6, and targetless counters!)
fw_apply_iptables_family() {
    local ipt="$1" fam="$2" cn_mode="$3"
    command -v "$ipt" >/dev/null 2>&1 || return 0
    "$ipt" -L INPUT -n >/dev/null 2>&1 || return 0

    "$ipt" -N LSB_IN 2>/dev/null || "$ipt" -F LSB_IN
    "$ipt" -N LSB_OUT 2>/dev/null || "$ipt" -F LSB_OUT
    "$ipt" -C INPUT -j LSB_IN 2>/dev/null || "$ipt" -I INPUT 1 -j LSB_IN
    "$ipt" -C OUTPUT -j LSB_OUT 2>/dev/null || "$ipt" -I OUTPUT 1 -j LSB_OUT

    local ipset_name=""
    if [ "$cn_mode" = "blacklist" ] && command -v ipset >/dev/null 2>&1; then
        local cidr_file ipset_fam
        if [ "$fam" = "v6" ]; then
            cidr_file="${LSB_GEO_DIR}/cn_v6.txt"
            ipset_name="lsb_cn_v6"
            ipset_fam="inet6"
        else
            cidr_file="${LSB_GEO_DIR}/cn_v4.txt"
            ipset_name="lsb_cn_v4"
            ipset_fam="inet"
        fi
        if [ -s "$cidr_file" ]; then
            ipset create "${ipset_name}_tmp" hash:net family "$ipset_fam" maxelem 70000 2>/dev/null || ipset flush "${ipset_name}_tmp"
            awk -v s="${ipset_name}_tmp" '{print "add " s " " $1}' "$cidr_file" | ipset restore -! 2>/dev/null || true
            if ipset list "$ipset_name" >/dev/null 2>&1; then
                ipset swap "${ipset_name}_tmp" "$ipset_name" 2>/dev/null || true
                ipset destroy "${ipset_name}_tmp" 2>/dev/null || true
            else
                ipset rename "${ipset_name}_tmp" "$ipset_name" 2>/dev/null || true
            fi
        fi
    fi

    # Protect SSH ports first
    local sp
    for sp in $(db_get '(.security.ssh_ports // [22])[]?'); do
        "$ipt" -A LSB_IN -p tcp --dport "$sp" -j RETURN 2>/dev/null || true
    done

    local wl_ips
    if [ "$fam" = "v6" ]; then
        wl_ips="$(db_get '.security.whitelist_ips[]? | select(contains(":"))')"
    else
        wl_ips="$(db_get '.security.whitelist_ips[]? | select(contains(":") | not)')"
    fi

    local node_lines nid proto port active allow_cn
    node_lines="$(jq -r '
        .nodes[]? |
        [ .id, .protocol, (.listen_port|tostring),
          (if (.enabled == true and (.status // "active") == "active") then "1" else "0" end),
          (.allow_cn_inbound == true | tostring)
        ] | join("\t")
    ' "$LSB_DB_FILE")"

    while IFS='	' read -r nid proto port active allow_cn; do
        [ -z "$nid" ] && continue
        local l4 protos p4 wip
        l4="$(fw_proto_l4 "$proto")"
        [ "$l4" = "both" ] && protos="tcp udp" || protos="$l4"
        for p4 in $protos; do
            if [ "$active" = "0" ]; then
                "$ipt" -A LSB_IN -p "$p4" --dport "$port" -j DROP
                continue
            fi
            if [ "$cn_mode" = "whitelist" ]; then
                for wip in $wl_ips; do
                    "$ipt" -A LSB_IN -p "$p4" --dport "$port" -s "$wip" -m comment --comment "lsb:${nid}:in" -j RETURN 2>/dev/null \
                        || "$ipt" -A LSB_IN -p "$p4" --dport "$port" -s "$wip" -j RETURN 2>/dev/null || true
                done
                "$ipt" -A LSB_IN -p "$p4" --dport "$port" -j DROP
            else
                if [ "$cn_mode" = "blacklist" ] && [ "$allow_cn" != "true" ] && [ -n "$ipset_name" ] && ipset list "$ipset_name" >/dev/null 2>&1; then
                    for wip in $wl_ips; do
                        "$ipt" -A LSB_IN -p "$p4" --dport "$port" -s "$wip" -m comment --comment "lsb:${nid}:in" -j RETURN 2>/dev/null || true
                    done
                    "$ipt" -A LSB_IN -p "$p4" --dport "$port" -m set --match-set "$ipset_name" src -j DROP
                fi
                # Targetless counting rule (does NOT bypass host UFW/fail2ban rules!)
                "$ipt" -A LSB_IN -p "$p4" --dport "$port" -m comment --comment "lsb:${nid}:in" 2>/dev/null || true
            fi
            "$ipt" -A LSB_OUT -p "$p4" --sport "$port" -m comment --comment "lsb:${nid}:out" 2>/dev/null || true
        done
    done <<EOF
$node_lines
EOF
}

fw_apply_iptables() {
    local cn_mode
    cn_mode="$(db_get '.security.cn_block_mode // "off"')"
    if [ "$cn_mode" = "blacklist" ] && ! command -v ipset >/dev/null 2>&1; then
        log_warn "iptables 降级模式下未安装 ipset，中国 IP 黑名单暂无法生效（建议安装 nftables）。"
    fi
    fw_apply_iptables_family iptables v4 "$cn_mode"
    fw_apply_iptables_family ip6tables v6 "$cn_mode"
}

fw_apply() {
    fw_probe_caps 0
    [ "$FW_BACKEND" = "none" ] && return 0

    lsb_lock_acquire 10 || return 1

    # Sync existing kernel counters into db.json BEFORE recreating table
    if command -v quota_sync_counters >/dev/null 2>&1; then
        quota_sync_counters >/dev/null 2>&1 || true
    fi

    if [ "$FW_BACKEND" = "nftables" ]; then
        mkdir -p "$LSB_NFT_DIR"
        local tmp_nft
        tmp_nft="$(mktemp "${LSB_NFT_DIR}/.rules.XXXXXX")" || { lsb_lock_release; return 1; }
        if ! fw_render_nft_ruleset > "$tmp_nft"; then
            rm -f "$tmp_nft"
            lsb_lock_release
            return 1
        fi

        if ! nft --check -f "$tmp_nft" >/dev/null 2>&1; then
            log_err "nftables 规则预检失败，已保持原有规则不变。"
            nft --check -f "$tmp_nft" >&2 || true
            rm -f "$tmp_nft"
            lsb_lock_release
            return 1
        fi

        chmod 600 "$tmp_nft"
        mv -f "$tmp_nft" "${LSB_NFT_DIR}/ruleset.nft"
        if ! nft -f "${LSB_NFT_DIR}/ruleset.nft"; then
            log_err "加载 nftables 规则失败。"
            lsb_lock_release
            return 1
        fi
    elif [ "$FW_BACKEND" = "iptables" ]; then
        fw_apply_iptables
    fi

    # Table was cleanly recreated (all counters reset to 0) -> zero baselines
    if [ -f "$LSB_DB_FILE" ]; then
        db_mutate '.nodes = [.nodes[] | .last_kernel_up = 0 | .last_kernel_down = 0]' >/dev/null 2>&1 || true
    fi
    lsb_lock_release
    return 0
}

# List distinct online source IPs (nftables dynamic sets + ss $4 + /proc/net/tcp & tcp6 fallback)
fw_list_node_online_ips() {
    local nid="$1"
    local port="${2:-}"
    fw_probe_caps 0

    {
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
            # Also decode /proc/net/tcp6 (dual-stack "::" sockets record IPv4-mapped peers here!)
            if [ -r /proc/net/tcp6 ]; then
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
                        h = toupper(r[1])
                        if (substr(h, 1, 24) == "0000000000000000FFFF0000") {
                            ip = sprintf("%d.%d.%d.%d",
                                h2d(substr(h,31,2)), h2d(substr(h,29,2)),
                                h2d(substr(h,27,2)), h2d(substr(h,25,2)))
                            if (ip != "127.0.0.1" && ip != "0.0.0.0") print ip
                        } else if (h != "00000000000000000000000001000000") {
                            # Decode 4 little-endian 32-bit words into standard IPv6 hex groups
                            out = ""
                            for (w = 0; w < 4; w++) {
                                seg = substr(h, w*8 + 1, 8)
                                g1 = substr(seg, 7, 2) substr(seg, 5, 2)
                                g2 = substr(seg, 3, 2) substr(seg, 1, 2)
                                out = out (w > 0 ? ":" : "") tolower(g1) ":" tolower(g2)
                            }
                            print out
                        }
                    }
                }' /proc/net/tcp6 2>/dev/null || true
            fi
        fi
    } | awk 'NF' | sort -u
}

fw_kill_port_conns() {
    local port="$1"
    if command -v conntrack >/dev/null 2>&1; then
        conntrack -D -p tcp --dport "$port" >/dev/null 2>&1 || true
        conntrack -D -p udp --dport "$port" >/dev/null 2>&1 || true
    fi
}

fw_teardown() {
    if command -v nft >/dev/null 2>&1; then
        nft "delete table inet ${LSB_NFT_TABLE}" >/dev/null 2>&1 || true
    fi
    local ipt
    for ipt in iptables ip6tables; do
        if command -v "$ipt" >/dev/null 2>&1; then
            "$ipt" -D INPUT -j LSB_IN 2>/dev/null || true
            "$ipt" -D OUTPUT -j LSB_OUT 2>/dev/null || true
            "$ipt" -F LSB_IN 2>/dev/null || true
            "$ipt" -X LSB_IN 2>/dev/null || true
            "$ipt" -F LSB_OUT 2>/dev/null || true
            "$ipt" -X LSB_OUT 2>/dev/null || true
        fi
    done
    if command -v ipset >/dev/null 2>&1; then
        ipset destroy lsb_cn_v4 >/dev/null 2>&1 || true
        ipset destroy lsb_cn_v4_tmp >/dev/null 2>&1 || true
        ipset destroy lsb_cn_v6 >/dev/null 2>&1 || true
        ipset destroy lsb_cn_v6_tmp >/dev/null 2>&1 || true
    fi
    rm -f "${LSB_NFT_DIR}/ruleset.nft" "$LSB_CAP_CACHE"
}
