#!/bin/sh
# lxc-singbox - db.sh
# Atomic, lock-protected JSON database (/etc/lxc-singbox/db.json, schema v2)
# with one-time migration, compact n01 IDs, snapshot rollback, and oversell analytics.

db_init() {
    mkdir -p "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_GEO_DIR" "$LSB_NFT_DIR" "$LSB_BACKUP_DIR" "$LSB_LOG_DIR"
    # Keep the service user's directory access across menu launches and rule-set reloads.
    chmod 700 "$LSB_BACKUP_DIR" 2>/dev/null || true
    if id "$LSB_SVC_USER" >/dev/null 2>&1 &&
        chown root:"$LSB_SVC_USER" "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_GEO_DIR" 2>/dev/null; then
        chmod 750 "$LSB_ETC_DIR" "$LSB_CERT_DIR" "$LSB_GEO_DIR" 2>/dev/null || true
    else
        chmod 700 "$LSB_ETC_DIR" "$LSB_CERT_DIR" 2>/dev/null || true
    fi

    if [ -f "$LSB_DB_FILE" ] && jq -e '.schema_version' "$LSB_DB_FILE" >/dev/null 2>&1; then
        local sv
        sv="$(jq -r '.schema_version // 1' "$LSB_DB_FILE" 2>/dev/null || echo 1)"
        # One-time migration from v1 -> v2 (never re-runs or overwrites user edits on subsequent launches!)
        if is_uint "$sv" && [ "$sv" -lt 2 ]; then
            db_mutate '
                .schema_version = 2 |
                .meta.server_name //= "" |
                .meta.max_port_mappings //= 0 |
                .meta.host_bandwidth_mbps //= 0 |
                .meta.host_reset_day //= 0 |
                .meta.lxc_tcp_tune //= false |
                .meta.initialized //= false |
                ((.users // []) | map({(.id): .}) | add // {}) as $umap |
                .nodes = [
                    (.nodes // [])[] |
                    ($umap[.user_id // ""] // null) as $u |
                    (if ((.local_note // "") == "" and $u != null) then
                        .local_note = (if ($u.local_note // "") != "" then $u.local_note else ($u.name // "") end)
                     else . end) |
                    (if ($u != null and $u.enabled == false) then .enabled = false else . end) |
                    del(.user_id)
                ] |
                .users = []
            ' >/dev/null 2>&1 || true
        fi
        return 0
    fi

    local now ram_mb ssh_ports_json host_name
    now="$(date +%s)"
    ram_mb="$(os_detect_ram_mb)"
    host_name="$(hostname 2>/dev/null || echo "lxc-node")"
    ssh_ports_json="$(os_detect_ssh_ports | jq -R 'split(" ") | map(tonumber)')"
    [ -z "$ssh_ports_json" ] && ssh_ports_json='[22]'

    local default_log="error"
    [ "$ram_mb" -le 96 ] && default_log="disabled"

    lsb_lock_acquire 10 || return 1
    jq -n \
        --argjson now "$now" \
        --argjson ram "$ram_mb" \
        --arg hname "$host_name" \
        --arg log_level "$default_log" \
        --argjson ssh_ports "$ssh_ports_json" \
        '{
            schema_version: 2,
            meta: {
                server_name: $hname,
                public_host: "",
                ipv4: "",
                ipv6: "",
                outbound_strategy: "auto",
                ram_profile: "auto",
                ram_mb: $ram,
                max_port_mappings: 0,
                host_monthly_quota_gb: 0,
                host_bandwidth_mbps: 0,
                host_reset_day: 0,
                lxc_tcp_tune: false,
                initialized: false,
                log_level: $log_level,
                access_log_enabled: false,
                access_log_days: 7,
                created_at: $now
            },
            security: {
                cn_block_mode: "off",
                cn_updated_at: 0,
                cn_auto_update: true,
                whitelist_ips: [],
                block_private_ssrf: true,
                block_smtp_outbound: true,
                block_cn_outbound: false,
                ssh_ports: $ssh_ports
            },
            users: [],
            nodes: []
        }' | atomic_write_file "$LSB_DB_FILE" 600
    local rc=$?
    lsb_lock_release
    return "$rc"
}

db_repair_orphan_nodes() { return 1; }

# Validate db.json structural and security invariants (used by db_mutate and backup_restore)
db_validate_file() {
    local f="$1"
    jq -e '
        (.schema_version | type == "number") and
        (.nodes | type == "array") and
        (.security | type == "object") and
        (.meta.access_log_enabled == null or (.meta.access_log_enabled | type == "boolean")) and
        (.meta.access_log_days == null or (.meta.access_log_days |
            type == "number" and . == floor and . >= 1 and . <= 365)) and
        all(.nodes[]?;
            (.id | type == "string" and test("^[A-Za-z0-9_]+$")) and
            (.listen_port | type == "number" and . >= 1 and . <= 65535) and
            (.allow_cn_inbound == null or (.allow_cn_inbound | type == "boolean")) and
            (.block_cn_outbound == null or (.block_cn_outbound | type == "boolean")) and
            (.blocked_ports == null or (.blocked_ports | type == "array" and
                all(.[]; type == "number" and . == floor and . >= 1 and . <= 65535)))
        ) and
        all((.security.ssh_ports // [])[]; type == "number" and . >= 1 and . <= 65535)
    ' "$f" >/dev/null 2>&1
}

db_get() {
    jq -r "$@" "$LSB_DB_FILE"
}

# Lock-protected atomic mutation: db_mutate [jq args...] '<filter>'
db_mutate() {
    local dir tmp rc=0
    lsb_lock_acquire 10 || return 1
    dir="$(dirname "$LSB_DB_FILE")"
    tmp="$(mktemp "${dir}/.db.tmp.XXXXXX")" || { lsb_lock_release; return 1; }
    if ! jq "$@" "$LSB_DB_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        lsb_lock_release
        return 1
    fi
    if ! db_validate_file "$tmp"; then
        rm -f "$tmp"
        lsb_lock_release
        log_err "数据库写入校验失败，已自动放弃本次变更。"
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$LSB_DB_FILE" || rc=1
    lsb_lock_release
    return "$rc"
}

# Generate next compact node ID: n01, n02, ... (compatible with legacy n_001 numbering)
db_next_id() {
    local array_key="${1:-nodes}"
    local prefix="${2:-n}"
    local max_num
    max_num="$(jq -r --arg k "$array_key" '.[$k][]?.id // empty' "$LSB_DB_FILE" 2>/dev/null \
        | sed 's/^[^0-9]*//' \
        | awk 'BEGIN{m=0} /^[0-9]+$/{v=$1+0; if(v>m) m=v} END{print m}')"
    printf '%s%02d\n' "$prefix" "$((max_num + 1))"
}

# Resolve shorthand node selector: accepts "n01", "N01", "1", "01", "010" (base-10 safe!), or legacy "n_001"
db_resolve_node_id() {
    local inp="$1"
    [ -z "$inp" ] && return 1
    if jq -e --arg id "$inp" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE" >/dev/null 2>&1; then
        printf '%s\n' "$inp"
        return 0
    fi
    local raw_num num
    raw_num="$(printf '%s' "$inp" | sed 's/^[nN]_\{0,1\}//')"
    num="$(norm_uint "$raw_num" 2>/dev/null || true)"
    if [ -n "$num" ] && [ "$num" -ge 1 ]; then
        local c1 c2
        c1="$(printf 'n%02d' "$num")"
        c2="$(printf 'n_%03d' "$num")"
        if jq -e --arg id "$c1" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE" >/dev/null 2>&1; then
            printf '%s\n' "$c1"
            return 0
        fi
        if jq -e --arg id "$c2" '.nodes[]? | select(.id == $id)' "$LSB_DB_FILE" >/dev/null 2>&1; then
            printf '%s\n' "$c2"
            return 0
        fi
    fi
    return 1
}

db_snapshot_create() {
    local snap
    snap="$(mktemp "${LSB_ETC_DIR}/.snap.XXXXXX")" || return 1
    cp -p "$LSB_DB_FILE" "$snap" || { rm -f "$snap"; return 1; }
    printf '%s\n' "$snap"
}

db_snapshot_restore() {
    local snap="$1"
    if [ -n "$snap" ] && [ -f "$snap" ]; then
        chmod 600 "$snap" 2>/dev/null || true
        mv -f "$snap" "$LSB_DB_FILE"
    fi
}

db_snapshot_discard() {
    local snap="$1"
    [ -n "$snap" ] && rm -f "$snap"
}

db_effective_host() {
    jq -r '
        if (.meta.public_host // "") != "" then .meta.public_host
        elif (.meta.ipv4 // "") != "" then .meta.ipv4
        elif (.meta.ipv6 // "") != "" then .meta.ipv6
        else "YOUR_SERVER_IP"
        end
    ' "$LSB_DB_FILE"
}

db_oversell_stats_json() {
    jq '
        def billed:
            (if (.billing_mode // "both") == "out_only" then (.used_down_bytes // 0)
             else ((.used_up_bytes // 0) + (.used_down_bytes // 0)) end)
            * (.rate_multiplier // 1.0);
        {
            node_total: (.nodes | length),
            node_active: ([.nodes[] | select(.enabled == true and (.status // "active") == "active")] | length),
            node_disabled: ([.nodes[] | select(.enabled != true or (.status // "active") != "active")] | length),
            node_expired: ([.nodes[] | select((.status // "") == "expired")] | length),
            node_over_quota: ([.nodes[] | select((.status // "") == "quota_exceeded")] | length),
            unlimited_nodes: ([.nodes[] | select((.quota_bytes // 0) <= 0)] | length),
            allocated_quota_bytes: ([.nodes[] | select((.quota_bytes // 0) > 0) | .quota_bytes] | add // 0),
            host_monthly_quota_bytes: (((.meta.host_monthly_quota_gb // 0) * 1073741824) | floor),
            max_port_mappings: (.meta.max_port_mappings // 0),
            host_bandwidth_mbps: (.meta.host_bandwidth_mbps // 0),
            allocated_speed_mbps: ([.nodes[] | (.speed_limit_mbps // 0)] | add // 0),
            host_reset_day: (.meta.host_reset_day // 0),
            total_up_bytes: ([.nodes[] | (.used_up_bytes // 0)] | add // 0),
            total_down_bytes: ([.nodes[] | (.used_down_bytes // 0)] | add // 0),
            total_billed_bytes: ([.nodes[] | billed] | add // 0 | floor)
        }
    ' "$LSB_DB_FILE"
}
