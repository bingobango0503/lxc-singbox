#!/bin/sh
# Sourced by run_tests.sh. Compile tiny offline samples with the actual installed sing-box.
: "${TEST_ROOT:?Run tests/run_tests.sh}" "${LSB_GEO_DIR:?Run tests/run_tests.sh}"
printf '\n=== Tenant destination controls, firewall direction and read-only monitoring ===\n'
access_fixture="${TEST_ROOT}/access"
mkdir -p "$access_fixture"
cp "$LSB_DB_FILE" "$access_fixture/original.json"
db_init
cmp -s "$LSB_DB_FILE" "$access_fixture/original.json" && ok "Existing v2 database unchanged" || fail "Unexpected migration"
jq -e '.route.rules == [{action:"resolve",server:"dns-local"},{ip_is_private:true,action:"reject"}] and
    .route.rule_set == null' "$LSB_CFG_FILE" >/dev/null && ok "Legacy routes unchanged" || fail "Unexpected default policy"

printf '%s\n' '{"version":1,"rules":[{"domain_suffix":["cn","baidu.com"]}]}' > "$access_fixture/geosite-cn.json"
printf '%s\n' '{"version":1,"rules":[{"ip_cidr":["114.114.114.0/24","2400:3200::/32"]}]}' > "$access_fixture/geoip-cn.json"
for kind in geosite geoip; do
    "$LSB_SINGBOX_BIN" rule-set compile "$access_fixture/$kind-cn.json" || fail "Compile $kind fixture"
done
assert_eq "$(un_parse_blocked_ports ' 443, 25,0443,65535')" '[25,443,65535]' "Port list normalizes and deduplicates"
assert_eq "$(un_parse_blocked_ports 0)" '[]' "Zero clears port policy"
for bad_ports in '0,443' '80,' '123.5' '-1' '65536' '25;80' 'abc'; do
    un_parse_blocked_ports "$bad_ports" >/dev/null && fail "Accepted invalid port list $bad_ports"
done
db_mutate '.nodes[0].blocked_ports = [99.5]' 2>/dev/null && fail "DB accepted fractional port"
db_mutate '.nodes[0].allow_cn_inbound = "false"' 2>/dev/null && fail "DB accepted non-boolean exception"
db_mutate '.nodes[0].block_cn_outbound = 1' 2>/dev/null && fail "DB accepted non-boolean outbound policy"

# First download failure and a failed sing-box check must not change the live files.
cp "$LSB_CFG_FILE" "$access_fixture/before.json"
(
    http_download() { return 1; }
    node_save_access n01 block_cn_outbound true
) >/dev/null 2>&1 && fail "Policy enabled despite missing rule-sets"
(
    LSB_SINGBOX_BIN=/bin/false
    node_save_access n01 blocked_ports '[443]'
) >/dev/null 2>&1 && fail "Policy enabled despite failed check"
cmp -s "$LSB_DB_FILE" "$access_fixture/original.json" && cmp -s "$LSB_CFG_FILE" "$access_fixture/before.json" &&
    ok "Preflight failures leave tenant data and config untouched" || fail "Rollback changed live files"

(
    http_download() { cp "$access_fixture/${1##*/}" "$2"; }
    fw_apply() { touch "$access_fixture/applied"; }
    engine_restart() { touch "$access_fixture/restarted"; }
    node_save_access n01 block_cn_outbound true &&
        node_save_access n02 blocked_ports '[25,465,587]'
) >/dev/null && ok "Real sing-box accepts per-node local SRS and ports" || fail "Save outbound controls"
[ ! -e "$access_fixture/applied" ] && [ ! -e "$access_fixture/restarted" ] &&
    ok "Saving policies never reloads firewall or restarts sing-box" || fail "Unexpected reload"
jq -e '.route as $r | ($r.rule_set | length) == 2 and all($r.rule_set[]; .type == "local") and
    $r.rules[0] == {inbound:["n02"],port:[25,465,587],action:"reject"} and
    $r.rules[1] == {inbound:["n01"],rule_set:["geosite-cn"],action:"reject"} and
    $r.rules[2].action == "resolve" and $r.rules[2].inbound == null and $r.rules[3].ip_is_private and
    $r.rules[4] == {inbound:["n01"],rule_set:["geoip-cn"],action:"reject"}' "$LSB_CFG_FILE" >/dev/null &&
    ok "Per-node domain check precedes DNS and IP check follows shared SSRF protection" || fail "Scoped rules/order"
assert_eq "$(db_get '.security.cn_block_mode')" "off" "Tenant outbound policy leaves inbound mode untouched"
cp "$LSB_DB_FILE" "$access_fixture/enabled.json"
node_save_access n01 block_cn_outbound false >/dev/null &&
    node_save_access n02 blocked_ports '[]' >/dev/null &&
    cmp -s "$LSB_CFG_FILE" "$access_fixture/before.json" &&
    ok "Disabling all tenant rules restores the original rendered config" || fail "Disabling tenant rules"
cp "$access_fixture/enabled.json" "$LSB_DB_FILE"
db_mutate '.nodes[2].block_cn_outbound = true | .nodes[3].block_cn_outbound = true |
    .nodes[3].status = "expired" | .nodes[1].enabled = false | .security.block_private_ssrf = false |
    .meta.outbound_strategy = "ipv6_only"'
engine_render_config && jq -e '(.route.rules|length) == 3 and
    all(.route.rules[]; .inbound == ["n01","n03"]) and .route.rules[1].action == "resolve" and
    .route.rules[1].strategy == "ipv6_only"' "$LSB_CFG_FILE" >/dev/null &&
    ok "With SSRF off, only selected active nodes resolve and inactive policies vanish" || fail "Scoped DNS"
(
    http_download() {
        case "$1" in
            *geosite-cn.srs) cp "$access_fixture/geosite-cn.srs" "$2" ;;
            *) printf 'invalid\n' > "$2" ;;
        esac
    }
    engine_update_cn_rules
) >/dev/null 2>&1 && fail "Invalid GeoIP refresh accepted"
cmp -s "$LSB_GEO_DIR/geoip-cn.srs" "$access_fixture/geoip-cn.srs" &&
    ok "Failed rule update preserves last good files" || fail "Failed rule update damaged data"

# The weekly maintenance path must work on proxy-only hosts, with no global CN filter.
db_mutate '.security.cn_rules_updated_at = 0'
(
    os_detect() { :; }
    quota_sync_counters() { :; }
    quota_process_monthly_resets() { return 1; }
    quota_evaluate_states() { return 1; }
    engine_apply_all() { touch "$access_fixture/restarted"; }
    fw_apply() { touch "$access_fixture/applied"; }
    http_download() {
        [ "$LSB_LOCK_DEPTH" -eq 0 ] || return 1
        printf 'download\n' >> "$access_fixture/requests"
        cp "$access_fixture/${1##*/}" "$2"
    }
    quota_run_cron
    quota_run_cron
    db_mutate '.security.cn_updated_at = 0 | .security.cn_block_mode = "blacklist"'
    fw_update_cn_lists() { return 0; }
    quota_run_cron
) >/dev/null
assert_eq "$(grep -c download "$access_fixture/requests")" 2 "Weekly rule refresh runs once and outside the DB lock"
[ -e "$access_fixture/applied" ] && [ ! -e "$access_fixture/restarted" ] &&
    ok "List-only refresh does not restart sing-box" || fail "Weekly update unexpectedly restarted service"

# Restore is tested with a missing rule file, then with both validated files.
mkdir -p "$access_fixture/geo"
cp "$LSB_DB_FILE" "$access_fixture/db.json"
tar -czf "$access_fixture/missing.tar.gz" -C "$access_fixture" db.json
db_mutate '.nodes[0].local_note = "must survive"'
backup_restore "$access_fixture/missing.tar.gz" </dev/null >/dev/null 2>&1 && fail "Restored missing rules"
assert_eq "$(db_get '.nodes[0].local_note')" "must survive" "Incomplete policy backup refused before overwriting db"
cp "$access_fixture/"*.srs "$access_fixture/geo/"
tar -czf "$access_fixture/rules.tar.gz" -C "$access_fixture" db.json geo
rm -f "$LSB_GEO_DIR/"*.srs
(
    engine_apply_all() { engine_render_config; }
    backup_restore "$access_fixture/rules.tar.gz" <<'ANSWERS'
y
n
ANSWERS
) >/dev/null && engine_cn_rules_valid "$LSB_GEO_DIR" && ok "Backup restores both local rules offline" || fail "Policy restore"

cp "$access_fixture/original.json" "$LSB_DB_FILE"
db_mutate '.security.cn_block_mode = "blacklist" | .security.block_cn_outbound = true |
    .nodes[1].allow_cn_inbound = true | .nodes[2].allow_cn_inbound = true | .nodes[2].enabled = false'
printf '114.114.114.0/24\n' > "$LSB_GEO_DIR/cn_v4.txt"
printf '2400:3200::/32\n' > "$LSB_GEO_DIR/cn_v6.txt"
access_nft="$(
    id() { echo 999; }
    CAP_NFT_SKUID=1 CAP_NFT_COUNTER=1 fw_render_nft_ruleset
)"
assert_contains "$access_nft" 'meta skuid 999 ct direction original ip daddr @cn_v4 counter name "cnt_cn_out_drop" drop' "IPv4 UID block excludes replies"
assert_contains "$access_nft" 'meta skuid 999 ct direction original ip6 daddr @cn_v6 counter name "cnt_cn_out_drop" drop' "IPv6 UID block excludes replies"
assert_contains "$access_nft" 'ct direction original tcp dport { 25, 465, 587 }' "SMTP excludes replies"
assert_not_contains "$access_nft" 'ct direction reply accept' "No early reply accept bypasses quota"
assert_contains "$access_nft" 'elements = { 30002 }' "Only active exempt node uses its internal port"
assert_contains "$access_nft" 'tcp dport @cn_exempt_ports return' "Exemption returns to regular TCP checks"
assert_contains "$access_nft" 'udp dport @cn_exempt_ports return' "Exemption returns to regular UDP checks"
access_ipt="$(
    iptables() { printf '%s\n' "$*"; }
    ipset() { return 0; }
    fw_apply_iptables_family iptables v4 blacklist
)"
assert_not_contains "$access_ipt" '--dport 30002 -m set' "iptables exempts selected port"
assert_contains "$access_ipt" '--dport 30001 -m set' "iptables keeps other ports behind blacklist"
assert_contains "$access_ipt" '--dport 30003 -j DROP' "Exempt disabled nodes stay blocked"
access_update="$(
    nft() { [ "$1" != -f ] || cat; }
    FW_BACKEND=nftables fw_apply_cn_exceptions
)"
assert_contains "$access_update" 'add element inet lsb cn_exempt_ports { 30002 }' "Live nft update touches only exception set"
assert_not_contains "$access_update" 'delete table' "Live update preserves other tenants' counters"
db_mutate '.security.block_cn_outbound = false'
legacy_update="$(
    nft() {
        case "$*" in
            'list set '*) return 1 ;;
            'list chain '*) return 0 ;;
            '-f -') cat ;;
        esac
    }
    FW_BACKEND=nftables fw_apply_cn_exceptions
)"
assert_contains "$legacy_update" 'insert rule inet lsb cn_check udp dport @cn_exempt_ports return' "Upgrade old blacklist without reloading tenant counters"
db_mutate '.security.block_cn_outbound = true'
(
    nft() { [ "$1" != -f ]; }
    FW_BACKEND=nftables node_save_access n01 allow_cn_inbound true
) >/dev/null 2>&1 && fail "Saved exception despite nft failure"
assert_eq "$(db_get '.nodes[0].allow_cn_inbound // false')" false "Failed live nft change rolls back the exception"
db_mutate '.security.cn_block_mode = "whitelist"'
node_save_access n01 allow_cn_inbound true >/dev/null 2>&1 && fail "New exemption allowed while using whitelist"
access_wl="$(fw_render_nft_ruleset)"
assert_not_contains "$access_wl" 'cn_exempt_ports' "Whitelist cannot be bypassed by saved exception"
assert_contains "$access_wl" 'udp dport 30002 jump wl_check' "Whitelist still protects previously exempt port"

db_mutate --arg soon "$(date_add_days 7)" '.nodes[0] |= (.quota_bytes=1000 | .billing_mode="out_only" |
    .used_up_bytes=900 | .used_down_bytes=400 | .rate_multiplier=2 | .expire_date=$soon)'
cp "$LSB_DB_FILE" "$access_fixture/monitor.json"
report="$(
    fw_tcp_counts_json() { echo '{"30001":100}'; }
    nft() { echo '{"nftables":[{"counter":{"name":"cnt_n01_ipdrop","packets":3}},{"counter":{"name":"cnt_cn_out_drop","packets":0}}]}'; }
    dashboard_show_access
)"
assert_contains "$report" '配额 80%' "Monitor respects out-only billing and multiplier"
assert_contains "$report" '配额将尽 / 7 天内到期 / 有超 IP 拦截 / TCP 已达上限' "Monitor displays threshold warnings"
assert_contains "$report" '大陆出站 0  SMTP -' "Unavailable drop count is distinct from zero"
count="$(
    nft() {
        [ "$*" = "-j list counter inet lsb cnt_cn_drop" ] || return 1
        printf '%s\n' '{"nftables":[{"counter":{"packets":5}}]}'
    }
    FW_BACKEND=nftables CAP_NFT_COUNTER=1 fw_get_counter_packets cnt_cn_drop
)"
assert_eq "$count" "5" "Single-counter diagnostic uses nft list counter inet syntax"
assert_not_contains "$report" '绝密客户备注' "Monitoring omits private notes"
cmp -s "$LSB_DB_FILE" "$access_fixture/monitor.json" && ok "Monitoring is read-only" || fail "Monitor changed DB"
cp "$access_fixture/original.json" "$LSB_DB_FILE"
engine_render_config || fail "Restore original test config"
