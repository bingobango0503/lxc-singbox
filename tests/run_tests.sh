#!/bin/sh
# lxc-singbox automated test suite
# Runs under both Debian dash and Alpine BusyBox ash.

set -u

REPO_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1" >&2; }

assert_eq() {
    if [ "$1" = "$2" ]; then
        ok "$3"
    else
        fail "$3 (expected: '$2', got: '$1')"
    fi
}

assert_contains() {
    case "$1" in
        *"$2"*) ok "$3" ;;
        *)      fail "$3 (missing '$2')" ;;
    esac
}

assert_not_contains() {
    case "$1" in
        *"$2"*) fail "$3 (unexpectedly contained '$2')" ;;
        *)      ok "$3" ;;
    esac
}

printf '=== [1/7] Syntax Checks across sh / dash / busybox ash ===\n'
ALL_SCRIPTS="${REPO_DIR}/install.sh ${REPO_DIR}/bin/lsb"
for f in "${REPO_DIR}"/lib/*.sh "${REPO_DIR}"/tests/*.sh; do
    ALL_SCRIPTS="${ALL_SCRIPTS} ${f}"
done

for shbin in sh dash "busybox sh"; do
    cmd_first="${shbin%% *}"
    if ! command -v "$cmd_first" >/dev/null 2>&1; then
        continue
    fi
    sh_ok=1
    for s in $ALL_SCRIPTS; do
        if ! $shbin -n "$s" 2>/dev/null; then
            fail "Syntax check ($shbin -n): $s"
            sh_ok=0
        fi
    done
    [ "$sh_ok" -eq 1 ] && ok "All scripts pass syntax check under: $shbin"
done

# Prepare isolated test sandbox paths
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT INT TERM

export LSB_SKIP_ROOT=1
export NO_COLOR=1
export LSB_ETC_DIR="${TEST_ROOT}/etc"
export LSB_LIB_DIR="${REPO_DIR}/lib"
export LSB_BIN_PATH="${REPO_DIR}/bin/lsb"
export LSB_LOG_DIR="${TEST_ROOT}/log"
export LSB_ACCESS_LOG_DIR="${TEST_ROOT}/project/logs"
export LSB_RUN_DIR="${TEST_ROOT}/run"

# Allow passing external test sing-box binary via TEST_SINGBOX_BIN
# Load modules
. "${REPO_DIR}/lib/core.sh"
. "${REPO_DIR}/lib/os.sh"
. "${REPO_DIR}/lib/db.sh"
. "${REPO_DIR}/lib/firewall.sh"
. "${REPO_DIR}/lib/engine.sh"
. "${REPO_DIR}/lib/protocol.sh"
. "${REPO_DIR}/lib/quota.sh"
. "${REPO_DIR}/lib/backup.sh"
. "${REPO_DIR}/lib/user_node.sh"
. "${REPO_DIR}/lib/menu.sh"

# Never install a real service, create OS users or probe the host firewall during tests.
engine_install_service() { return 0; }
fw_probe_caps() { return 0; }

if [ -n "${TEST_SINGBOX_BIN:-}" ] && [ -x "${TEST_SINGBOX_BIN:-}" ]; then
    LSB_SINGBOX_BIN="$TEST_SINGBOX_BIN"
fi

printf '\n=== [2/7] Core & OS Utility Tests ===\n'
. "${REPO_DIR}/tests/package_tests.sh"
version_ge "1.14.7" "1.12.0" && ok "version_ge 1.14.7 >= 1.12.0" || fail "version_ge 1.14.7 >= 1.12.0"
version_ge "1.11.9" "1.12.0" && fail "version_ge 1.11.9 < 1.12.0" || ok "version_ge 1.11.9 < 1.12.0"
assert_eq "$(format_bytes 0)" "0 B" "format_bytes 0"
assert_eq "$(format_bytes 1073741824)" "1.00 GB" "format_bytes 1 GiB"
assert_eq "$(gb_to_bytes 100)" "107374182400" "gb_to_bytes 100"
assert_eq "$(b64_encode "user:pass")" "dXNlcjpwYXNz" "b64_encode without line wrap"
assert_eq "$(pad_right "用户ID" 8)" "用户ID  " "pad_right CJK works without %*s (mawk/BusyBox 1.37 safe)"
assert_eq "$(pad_right "abc" 6)" "abc   " "pad_right ASCII works cleanly"
assert_eq "$(pad_right "$(printf '\033[31mab\033[0m')" 4)" "ab  " "pad_right strips control/CSI sequences safely"
assert_contains "$(url_encode "中文 节点:1")" "%20" "url_encode encodes space & UTF-8"
assert_contains "$(url_encode 'a\b')" "%5C" "url_encode preserves literal backslash (ENVIRON safe)"
assert_not_contains "$(url_encode "a+b:c/d")" ":" "url_encode escapes colon"
assert_eq "$(norm_uint "08")" "8" "norm_uint strips leading zero (no octal crash on 08)"
assert_eq "$(norm_uint "000")" "0" "norm_uint normalizes 000 -> 0"
assert_eq "$(norm_float "08.5")" "8.5" "norm_float normalizes 08.5 -> 8.5"
assert_eq "$(num_sub 100 30)" "70" "num_sub 100 - 30 = 70"
assert_eq "$(num_sub 30 100)" "0" "num_sub clamps negative to 0"
num_gt "10000000000000" "9999999999999" && ok "num_gt handles >32-bit 64-bit byte counts" || fail "num_gt 64-bit"

# Regression C1/C2: prompt_input injection safety & un_prompt_max_conns / un_prompt_max_ips
inj_file="${TEST_ROOT}/inj_marker"
inj_out=""
prompt_input inj_out "Test" "" <<EOF
\$(touch ${inj_file}) 'a' "b" \\c
EOF
[ ! -e "$inj_file" ] && ok "prompt_input never executes command substitution" || fail "prompt_input executed injection!"
assert_contains "$inj_out" 'touch' "prompt_input preserves literal input string safely"
un_prompt_max_conns "0" <<'EOF'
abc
120
EOF
assert_eq "$LSB_PROMPT_RES" "120" "un_prompt_max_conns retries on invalid input and returns entered value"
un_prompt_max_ips "0" <<'EOF'
xyz
2
EOF
assert_eq "$LSB_PROMPT_RES" "2" "un_prompt_max_ips retries on invalid input and returns entered value"
assert_eq "$(un_parse_expire_input "30")" "$(un_parse_expire_input "+30")" "un_parse_expire_input accepts plain days '30' identically to '+30'"
un_parse_expire_input "not-a-date" >/dev/null 2>&1 && fail "un_parse_expire_input accepted invalid date!" || ok "un_parse_expire_input rejects invalid date string"

is_valid_date "2026-02-28" && ok "is_valid_date accepts 2026-02-28" || fail "is_valid_date 2026-02-28"
is_valid_date "2026-02-29" && fail "is_valid_date rejects non-leap 2026-02-29" || ok "is_valid_date rejects non-leap 2026-02-29"
is_valid_date "2028-02-29" && ok "is_valid_date accepts leap 2028-02-29" || fail "is_valid_date 2028-02-29"
is_valid_date "$(date_add_days 30)" && ok "date_add_days 30 produces valid ISO date" || fail "date_add_days 30"
is_valid_date "$(date_add_days 08)" && ok "date_add_days 08 handles leading zero safely" || fail "date_add_days 08"
date_is_expired "2020-01-01" && ok "date_is_expired detects past date" || fail "date_is_expired past"
date_is_expired "2099-01-01" && fail "date_is_expired rejects future date" || ok "date_is_expired future"
is_valid_ip_or_cidr "1.2.3.4/24" && ok "is_valid_ip_or_cidr IPv4 CIDR" || fail "is_valid_ip_or_cidr IPv4 CIDR"
is_valid_ip_or_cidr "2001:db8::/32" && ok "is_valid_ip_or_cidr IPv6 CIDR" || fail "is_valid_ip_or_cidr IPv6 CIDR"
is_valid_ip_or_cidr "::1" && ok "is_valid_ip_or_cidr accepts ::1" || fail "is_valid_ip_or_cidr ::1"
is_valid_ip_or_cidr "999.1.1.1" && fail "is_valid_ip_or_cidr rejects 999.1.1.1" || ok "is_valid_ip_or_cidr rejects bad IP"
is_valid_ip_or_cidr ":" && fail "is_valid_ip_or_cidr rejects lone colon ':'" || ok "is_valid_ip_or_cidr rejects ':'"
is_valid_ip_or_cidr ":::" && fail "is_valid_ip_or_cidr rejects ':::'" || ok "is_valid_ip_or_cidr rejects ':::'"
is_valid_ip_or_cidr "1::2::3" && fail "is_valid_ip_or_cidr rejects double '::'" || ok "is_valid_ip_or_cidr rejects 1::2::3"
is_valid_ip_or_cidr "deadbeef::1" && fail "is_valid_ip_or_cidr rejects >4 hex digits" || ok "is_valid_ip_or_cidr rejects deadbeef::1"

# RAM profile tests across 65MB LXC -> 2GB+ KVM
assert_eq "$(os_ram_profile_params 65)" "ultra 35MiB 20 1" "RAM profile 65MB LXC (ultra)"
assert_eq "$(os_ram_profile_params 128)" "standard 74MiB 30 2" "RAM profile 128MB LXC (standard)"
assert_eq "$(os_ram_profile_params 512)" "comfort 332MiB 50 0" "RAM profile 512MB LXC (comfort)"
assert_eq "$(os_ram_profile_params 1024)" "performance 716MiB 100 0" "RAM profile 1024MB KVM (performance)"
assert_eq "$(os_ram_profile_params 4096)" "performance 1024MiB 100 0" "RAM profile 4096MB KVM capped at 1024MiB"

# Virtualization label & adaptive network tuning (LXC vs KVM)
assert_eq "$(os_virt_label lxc)" "LXC 容器" "os_virt_label lxc"
assert_eq "$(os_virt_label kvm)" "KVM 虚拟机" "os_virt_label kvm"
assert_eq "$(os_virt_label baremetal)" "物理机 (独立内核)" "os_virt_label baremetal"
assert_contains "$(os_tcp_net_summary)" "/" "os_tcp_net_summary formats cc / qdisc"
LSB_IS_LXC=1 LSB_VIRT="lxc" tune_lxc="$(os_apply_net_tuning 0)"
assert_contains "$tune_lxc" "LXC 温和模式" "os_apply_net_tuning selects LXC conservative mode"
assert_contains "$tune_lxc" "tcp_congestion_control" "os_apply_net_tuning probes BBR on LXC"
LSB_IS_LXC=0 LSB_VIRT="kvm" tune_kvm="$(os_apply_net_tuning 0)"
assert_contains "$tune_kvm" "KVM / 独立内核高性能模式" "os_apply_net_tuning selects KVM high-performance mode"
assert_contains "$tune_kvm" "default_qdisc" "os_apply_net_tuning probes FQ on KVM"

# Lock + stale PID recovery
mkdir -p "$LSB_LOCK_DIR"
printf '999999\n' > "${LSB_LOCK_DIR}/pid"
lsb_lock_acquire 3 && ok "Lock recovers from stale dead PID" || fail "Lock stale PID recovery"
lsb_lock_release

# Path traversal & symlink protection in safe_tar_extract
mkdir -p "${TEST_ROOT}/tar_bad/sub"
printf 'x\n' > "${TEST_ROOT}/tar_bad/ok.txt"
tar -czf "${TEST_ROOT}/good.tar.gz" -C "${TEST_ROOT}/tar_bad" ok.txt
safe_tar_extract "${TEST_ROOT}/good.tar.gz" "${TEST_ROOT}/tar_out" && ok "safe_tar_extract extracts valid tar.gz" || fail "safe_tar_extract valid"
ln -s /etc/passwd "${TEST_ROOT}/tar_bad/evil_link"
tar -czf "${TEST_ROOT}/symlink.tar.gz" -C "${TEST_ROOT}/tar_bad" evil_link
safe_tar_extract "${TEST_ROOT}/symlink.tar.gz" "${TEST_ROOT}/tar_out_bad" 2>/dev/null && fail "safe_tar_extract allowed symlink!" || ok "safe_tar_extract rejects symlink archive"

printf '\n=== [3/7] Database, All 7 Protocols, Compact IDs (n01), & Real sing-box v1.14 Check ===\n'
os_detect
db_init
db_mutate '.meta.ipv4 = "203.0.113.10" | .meta.ipv6 = "2001:db8::10" | .meta.host_monthly_quota_gb = 500'

first_nid="$(db_next_id nodes n)"
assert_eq "$first_nid" "n01" "db_next_id nodes -> compact n01"

# Verify CN-accessible Reality SNI candidate probe returns 10 entries with zero GFW-blocked domains
sni_list="$(proto_probe_reality_snis)"
sni_cnt="$(printf '%s\n' "$sni_list" | wc -l | tr -d ' ')"
assert_eq "$sni_cnt" "10" "proto_probe_reality_snis returns Top 10 candidates"
assert_not_contains "$sni_list" "google.com" "Reality SNI pool excludes GFW-blocked google.com"

if [ -x "$LSB_SINGBOX_BIN" ]; then
    engine_ensure_self_cert && ok "sing-box generate tls-keypair creates self.cer/self.key" || fail "self-signed cert generation"

    # Empty inbounds check first
    engine_render_config && ok "sing-box check passes with empty inbounds []" || fail "sing-box check empty inbounds"

    # Add all 7 protocols using compact IDs n01..n07!
    port=30001
    for proto in vless-reality ss-2022 hysteria2 tuic anytls trojan socks5; do
        nid="$(db_next_id nodes n)"
        pjson="$(proto_gen_params_json "$proto")" || { fail "proto_gen_params_json $proto"; continue; }
        pub_port=$((port + 10000))
        db_mutate \
            --arg id "$nid" \
            --arg proto "$proto" \
            --argjson lp "$port" \
            --argjson pp "$pub_port" \
            --arg pname "HK-${proto}" \
            --arg lnote "绝密客户备注-${proto}" \
            --argjson params "$pjson" \
            '.nodes += [{
                id:$id, protocol:$proto,
                listen_port:$lp, public_port:$pp,
                public_name:$pname, local_note:$lnote,
                enabled:true, status:"active", status_reason:"",
                created_at:1700000000, expire_date:"2099-12-31",
                reset_day:1, last_reset_ym:"2026-12",
                quota_bytes:107374182400, billing_mode:"both", rate_multiplier:1.0,
                used_up_bytes:0, used_down_bytes:0, last_kernel_up:0, last_kernel_down:0,
                speed_limit_mbps:50, max_conns:100, max_ips:3,
                params:$params
            }]'
        port=$((port + 1))
    done

    assert_eq "$(db_resolve_node_id "1")" "n01" "db_resolve_node_id resolves shorthand '1' -> n01"
    assert_eq "$(db_resolve_node_id "007")" "n07" "db_resolve_node_id resolves '007' -> n07"
    assert_eq "$(db_resolve_node_id "n07")" "n07" "db_resolve_node_id resolves 'n07' -> n07"

    # Validate ALL 7 protocols simultaneously with real sing-box check!
    engine_render_config && ok "sing-box check passes with ALL 7 protocols combined!" || fail "sing-box check all 7 protocols"

    # Regression C5: Verify SSRF protection resolves domains before ip_is_private reject
    cfg_txt="$(cat "$LSB_CFG_FILE")"
    assert_contains "$cfg_txt" '"action": "resolve"' "config.json resolves domains before SSRF private-IP check"
    assert_contains "$cfg_txt" '"ip_is_private": true' "config.json includes ip_is_private reject rule"

    # Regression C3: Verify boolean false toggles actually disable SSRF & SMTP rules (no jq false // true bug)
    db_mutate '.security.block_private_ssrf = false | .security.block_smtp_outbound = false'
    engine_render_config && ok "sing-box check passes with SSRF=false & SMTP=false" || fail "sing-box check SSRF/SMTP false"
    cfg_off="$(cat "$LSB_CFG_FILE")"
    assert_not_contains "$cfg_off" '"ip_is_private": true' "block_private_ssrf=false disables ip_is_private rule"
    assert_not_contains "$cfg_off" '25,' "block_smtp_outbound=false disables SMTP port reject"
    db_mutate '.security.block_private_ssrf = true | .security.block_smtp_outbound = true'
    engine_render_config >/dev/null 2>&1

    # Also test ipv4_only outbound strategy
    db_mutate '.meta.outbound_strategy = "ipv4_only"'
    engine_render_config && ok "sing-box check passes with outbound_strategy=ipv4_only" || fail "sing-box check ipv4_only"
    db_mutate '.meta.outbound_strategy = "auto"'

    printf '\n=== [4/7] Share URI Generation & Local-Remark Privacy Isolation ===\n'
    idx=1
    for expected_prefix in "vless://" "ss://" "hysteria2://" "tuic://" "anytls://" "trojan://" "socks://"; do
        nid="$(printf 'n%02d' "$idx")"
        uri="$(proto_build_uri "$nid")"
        assert_contains "$uri" "$expected_prefix" "URI ${nid} starts with ${expected_prefix}"
        assert_contains "$uri" ":$((40000 + idx))" "URI ${nid} uses NAT public_port ($((40000 + idx)))"
        assert_not_contains "$uri" "绝密客户备注" "URI ${nid} NEVER leaks local_note"
        idx=$((idx + 1))
    done

    # Regression H12: SIP022 SS-2022 URI uses literal colon between method and urlencoded password
    uri_ss2022="$(proto_build_uri "n02")"
    assert_contains "$uri_ss2022" "ss://2022-blake3-aes-256-gcm:" "SS-2022 URI complies with SIP022 (literal colon after method)"
    assert_not_contains "$uri_ss2022" "2022-blake3-aes-256-gcm%3A" "SS-2022 URI does NOT percent-encode method:pass delimiter"

    # Test IPv6 bracket formatting in URI
    uri_v6="$(proto_build_uri "n01" "2001:db8::10")"
    assert_contains "$uri_v6" "@[2001:db8::10]:40001" "IPv6 host properly wrapped in brackets"

    # Test classic AEAD Shadowsocks (aes-256-gcm) + SS-2022 256-bit (default) + UI tables
    ss_aead="$(proto_gen_params_json "ss-2022" "aes-256-gcm")"
    assert_contains "$ss_aead" "aes-256-gcm" "SS classic AEAD aes-256-gcm generated"
    ss_256="$(proto_gen_params_json "ss-2022" "2022-blake3-aes-256-gcm")"
    assert_contains "$ss_256" "2022-blake3-aes-256-gcm" "SS-2022 256-bit generated"
    db_mutate --argjson p "$ss_aead" '.nodes += [{id:"n08", protocol:"ss-2022", listen_port:30099, public_port:30099, public_name:"SS-AEAD", local_note:"经典AEAD", enabled:true, status:"active", status_reason:"", created_at:1, expire_date:"", reset_day:0, last_reset_ym:"2026-12", quota_bytes:0, billing_mode:"both", rate_multiplier:1.0, used_up_bytes:0, used_down_bytes:0, last_kernel_up:0, last_kernel_down:0, speed_limit_mbps:0, max_conns:0, max_ips:0, params:$p}]'
    assert_eq "$(db_resolve_node_id "08")" "n08" "db_resolve_node_id resolves '08' -> n08 (base-10, no octal crash)"
    engine_render_config && ok "sing-box check passes with classic AEAD + SS-2022 256-bit" || fail "sing-box check with AEAD SS"
    uri_aead="$(proto_build_uri "n08")"
    assert_contains "$uri_aead" "ss://" "Classic AEAD SS URI generated cleanly"
    assert_not_contains "$uri_aead" "aes-256-gcm%3A" "Classic AEAD SS URI uses base64url, not SIP022 URL-encoding"
    tbl_out="$(node_list_table)"
    assert_contains "$tbl_out" "到期日" "node_list_table has dedicated Expiry Date column"
    assert_contains "$tbl_out" "2099-12-31" "node_list_table displays expiry date"
    assert_contains "$tbl_out" "永久" "node_list_table displays 永久 for non-expiring node"
    dashboard_show_oversell >/dev/null && ok "dashboard_show_oversell renders cleanly" || fail "dashboard_show_oversell error"
    un_print_host_quota_hint >/dev/null && ok "un_print_host_quota_hint renders cleanly" || fail "un_print_host_quota_hint error"

    . "${REPO_DIR}/tests/access_tests.sh"
    . "${REPO_DIR}/tests/log_tests.sh"
else
    fail "TEST_SINGBOX_BIN not provided/executable; skipping live sing-box check"
fi

printf '\n=== [5/7] nftables Ruleset Rendering (CN Block, Whitelist, Quotas, Limits, Observation) ===\n'
CAP_NFT_BASE=1; CAP_NFT_COUNTER=1; CAP_NFT_QUOTA=1; CAP_NFT_LIMIT=1
CAP_NFT_CT_COUNT=1; CAP_NFT_DYN_SET=1; CAP_NFT_SKUID=1
FW_BACKEND="nftables"

mkdir -p "$LSB_GEO_DIR"
printf '1.0.1.0/24\n114.114.114.0/24\n' > "${LSB_GEO_DIR}/cn_v4.txt"
printf '2400:3200::/32\n' > "${LSB_GEO_DIR}/cn_v6.txt"
db_mutate '.security.cn_block_mode = "blacklist" | .security.whitelist_ips = ["8.8.8.8", "2606:4700::1"] | .security.ssh_ports = [22, 2222]'
# Make n02 out_only billing and n07 disabled; n08 has max_ips=0 (observation-only tracking!)
db_mutate '(.nodes[] | select(.id == "n02")).billing_mode = "out_only" | (.nodes[] | select(.id == "n07")).enabled = false'

nft_out="$(fw_render_nft_ruleset)"
assert_not_contains "$nft_out" "flush ruleset" "nftables NEVER flushes host ruleset"
assert_contains "$nft_out" "delete table inet lsb" "nftables atomically recreates ONLY owned table inet lsb (prevents counter/set staleness)"
assert_contains "$nft_out" "tcp dport { 22, 2222 } accept" "nftables protects SSH ports before proxy rules"
assert_contains "$nft_out" "chain cn_check {" "nftables emits isolated cn_check chain (avoids duplicate ip saddr)"
assert_contains "$nft_out" "ip saddr @whitelist_v4 return" "cn_check honors IPv4 whitelist cleanly via return"
assert_contains "$nft_out" 'ip saddr @cn_v4 counter name "cnt_cn_drop" drop' "cn_check counts and blocks CN IPv4"
assert_contains "$nft_out" 'ip6 saddr @cn_v6 counter name "cnt_cn_drop" drop' "cn_check counts and blocks CN IPv6"
assert_contains "$nft_out" "tcp dport 30001 jump cn_check" "proxy port jumps to cn_check"
assert_contains "$nft_out" "counter name \"cnt_n01_in\"" "nftables emits per-node input counter"
assert_contains "$nft_out" "quota name \"q_n01\" drop" "nftables emits per-node hard quota"
assert_contains "$nft_out" "limit rate over 6250 kbytes/second" "nftables emits 50Mbps (6250 KB/s) rate limit"
assert_contains "$nft_out" "limit rate over 6900 kbytes/second" "nftables gives Hysteria2 +10% headroom (6900 KB/s)"
assert_contains "$nft_out" "ct state new ct count over 100 drop" "nftables emits concurrent connection limit"
assert_contains "$nft_out" "set ips4_n01 { type ipv4_addr; flags dynamic, timeout; timeout 45s; size 3; }" "nftables sizes dynamic IP slot set to exact max_ips"
assert_contains "$nft_out" "chain ipchk_out_n01 {" "nftables emits output-side per-node ipchk_out chain (scanner/ping.pe immune)"
assert_contains "$nft_out" "meta length > 128 update @ips4_n01 { ip daddr timeout 45s }" "nftables only registers IPs after authenticated >128B proxy response"
assert_contains "$nft_out" 'meta length > 128 ip daddr != @ips4_n01 counter name "cnt_n01_ipdrop" drop' "nftables drops extra IPs on output with drop counter"
assert_contains "$nft_out" "tcp sport 30001 jump ipchk_out_n01" "output chain jumps to ipchk_out_n01 before billing"
assert_not_contains "$nft_out" "tcp dport 30001 jump ipchk" "input chain does NOT run ipchk on unauthenticated handshakes"
assert_contains "$nft_out" "set ips4_n08 { type ipv4_addr; flags dynamic, timeout; timeout 120s; size 64; }" "max_ips=0 node still gets observation-only IP tracking set"
assert_contains "$nft_out" "meta length > 128 update @ips4_n08 { ip daddr timeout 120s }" "max_ips=0 node tracks only authenticated >128B active client IPs"
assert_contains "$nft_out" "quota q_n07 { over 0 bytes }" "disabled node gets over 0 bytes hard block"

# Regression H5: Verify limit -> quota -> counter order in input AND ipchk_out -> limit -> quota -> counter in output
n01_in_order="$(printf '%s\n' "$nft_out" | awk '/tcp dport 30001 / && /limit rate|quota name|counter name/ { if (/limit rate/) print "L"; else if (/quota name/) print "Q"; else if (/counter name/) print "C" }' | tr -d '\n')"
assert_eq "$n01_in_order" "LQC" "nftables enforces limit -> quota -> counter order in input (no billing dropped packets)"
n01_out_order="$(printf '%s\n' "$nft_out" | awk '/tcp sport 30001 / && /jump ipchk_out_|limit rate|quota name|counter name/ { if (/jump ipchk_out_/) print "I"; else if (/limit rate/) print "L"; else if (/quota name/) print "Q"; else if (/counter name/) print "C" }' | tr -d '\n')"
assert_eq "$n01_out_order" "ILQC" "nftables enforces ipchk_out -> limit -> quota -> counter order in output"

# Clean up temporary n08 before quota stats check
db_mutate '.nodes = [.nodes[] | select(.id != "n08")]'

# Whitelist-only mode check
db_mutate '.security.cn_block_mode = "whitelist"'
nft_wl="$(fw_render_nft_ruleset)"
assert_contains "$nft_wl" "chain wl_check {" "whitelist mode emits dedicated wl_check chain"
assert_contains "$nft_wl" "tcp dport 30001 jump wl_check" "whitelist mode jumps proxy port to wl_check"

printf '\n=== [6/7] Quota Accounting, Reboot Delta, Monthly Reset, Expiry & Oversell ===\n'
# Mock fw_read_counters_json for deterministic delta testing
fw_read_counters_json() {
    printf '{"n01":{"in":1000,"out":2000},"n02":{"in":500,"out":1500}}\n'
}
quota_sync_counters
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .used_up_bytes')" "1000" "First sync records up=1000"
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .used_down_bytes')" "2000" "First sync records down=2000"

# Incremental increase
fw_read_counters_json() {
    printf '{"n01":{"in":1500,"out":3500}}\n'
}
quota_sync_counters
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .used_up_bytes')" "1500" "Second sync adds delta +500 -> 1500"
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .used_down_bytes')" "3500" "Second sync adds delta +1500 -> 3500"

# Simulated reboot (kernel counter drops back to 400 < 1500) -> adds full 400 without losing prior 1500!
fw_read_counters_json() {
    printf '{"n01":{"in":400,"out":600}}\n'
}
quota_sync_counters
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .used_up_bytes')" "1900" "Post-reboot sync preserves totals (1500+400=1900)"
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .used_down_bytes')" "4100" "Post-reboot sync preserves totals (3500+600=4100)"

# Quota exceeded & Expiry state transitions
db_mutate '(.nodes[] | select(.id == "n01")).quota_bytes = 5000 | (.nodes[] | select(.id == "n03")).expire_date = "2020-01-01"'
quota_evaluate_states && ok "quota_evaluate_states detects quota & expiry transitions" || fail "quota_evaluate_states"
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .status')" "quota_exceeded" "n01 marked quota_exceeded"
assert_eq "$(db_get '.nodes[] | select(.id == "n03") | .status')" "expired" "n03 marked expired"

# Monthly reset restores quota_exceeded node
db_mutate '(.nodes[] | select(.id == "n01")).last_reset_ym = "2020-01" | (.nodes[] | select(.id == "n01")).reset_day = 1'
quota_process_monthly_resets && ok "quota_process_monthly_resets triggers on new month" || fail "monthly reset"
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .used_up_bytes')" "0" "monthly reset zeroes used_up_bytes"
assert_eq "$(db_get '.nodes[] | select(.id == "n01") | .status')" "active" "monthly reset re-activates quota_exceeded node"

# Oversell stats check (7 nodes * 100GB minus n_001=5000B -> 600GB+ vs 500GB host quota)
oversell_json="$(db_oversell_stats_json)"
assert_eq "$(printf '%s' "$oversell_json" | jq -r '.node_total')" "7" "Oversell stats reports 7 nodes"
assert_eq "$(printf '%s' "$oversell_json" | jq -r '.node_expired')" "1" "Oversell stats reports 1 expired node"

printf '\n=== [7/7] Backup & Migration Integrity + Validation + Secret Leak Audit ===\n'
db_validate_file "$LSB_DB_FILE" && ok "db_validate_file accepts valid db.json" || fail "db_validate_file valid"
bad_db="${TEST_ROOT}/bad_db.json"
printf '{"meta":{},"security":{},"nodes":[{"id":"n01;drop","protocol":"vless-reality","listen_port":99999}]}\n' > "$bad_db"
db_validate_file "$bad_db" && fail "db_validate_file accepted malicious ID/port!" || ok "db_validate_file rejects malicious ID & out-of-range port"

backup_create && ok "backup_create produces tar.gz archive" || fail "backup_create"
bk_file="$(ls "${LSB_BACKUP_DIR}"/lsb-backup-*.tar.gz | head -n 1)"
tar -tzf "$bk_file" | grep -qx "db.json" && ok "Backup contains db.json" || fail "Backup missing db.json"
tar -tzf "$bk_file" | grep -q "cert/self.cer" && ok "Backup contains cert/self.cer" || fail "Backup missing cert"

# Regression C4: Craft malicious backup with injected nftables syntax in geo/cn_v4.txt
mal_stage="${TEST_ROOT}/mal_bk"
mkdir -p "${mal_stage}/geo"
cp "$LSB_DB_FILE" "${mal_stage}/db.json"
printf '1.1.1.0/24\n2.2.2.2 }; flush ruleset; {\n' > "${mal_stage}/geo/cn_v4.txt"
tar -czf "${TEST_ROOT}/mal_bk.tar.gz" -C "$mal_stage" db.json geo
engine_apply_all() { return 0; }
backup_restore "${TEST_ROOT}/mal_bk.tar.gz" <<'EOF' && ok "backup_restore succeeds while sanitizing geo/cn_v4.txt" || fail "backup_restore failed on valid db"
y
EOF
cn_restored="$(cat "${LSB_GEO_DIR}/cn_v4.txt")"
assert_contains "$cn_restored" "1.1.1.0/24" "backup_restore preserves valid CIDR"
assert_not_contains "$cn_restored" "flush ruleset" "backup_restore strips injected nftables syntax from geo/cn_v4.txt"

# Verify .gitignore excludes link.md and zero tokens exist in tracked codebase
grep -Fxq "link.md" "${REPO_DIR}/.gitignore" && ok ".gitignore explicitly ignores link.md" || fail ".gitignore missing link.md"
if grep -rnE --exclude="link.md" "github""_pat_[A-Za-z0-9_]{10,}" "${REPO_DIR}/install.sh" "${REPO_DIR}/README.md" "${REPO_DIR}/bin" "${REPO_DIR}/lib" >/dev/null 2>&1; then
    fail "Secret leak detected in codebase!"
else
    ok "Zero token strings found in codebase"
fi

printf '\n========================================\n'
printf 'TEST SUMMARY: %d passed, %d failed\n' "$PASS" "$FAIL"
printf '========================================\n'
[ "$FAIL" -eq 0 ]
