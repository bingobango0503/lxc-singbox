#!/bin/sh
# Sourced by run_tests.sh. Use synthetic destinations and deterministic local dates.
: "${TEST_ROOT:?Run tests/run_tests.sh}" "${LSB_ACCESS_LOG_DIR:?Run tests/run_tests.sh}"
printf '\n=== Opt-in daily tenant access archive ===\n'
cp "$LSB_DB_FILE" "$TEST_ROOT/pre-archive.json"
assert_eq "$LSB_PROJECT_DIR" "$REPO_DIR" "Checkout uses project root independent of working directory"
(
    unset LSB_ACCESS_LOG_DIR
    LSB_LIB_DIR="$TEST_ROOT/installed/lxc-singbox"
    . "$REPO_DIR/lib/core.sh"
    [ "$LSB_ACCESS_LOG_DIR" = "$LSB_LIB_DIR/logs" ]
) && ok "Install uses project logs directory" || fail "Installed archive path"
db_mutate '.meta.access_log_enabled = "yes"' 2>/dev/null && fail "Accepted invalid archive switch"
db_mutate '.meta.access_log_days = 0' 2>/dev/null && fail "Accepted invalid retention"
db_mutate '.meta.log_level = "disabled"'
printf '%s\n' '+0800 2026-03-30 20:00:00 INFO [1 0ms] inbound/socks[n07]: [name] inbound connection to prior.test:80' > "$LSB_SINGBOX_LOG"
engine_manage_logs
[ ! -d "$LSB_ACCESS_LOG_DIR" ] && ok "No archive or retroactive logging by default" || fail "Default archive not off"
(
    LSB_SINGBOX_BIN=/bin/false engine_access_set true
) >/dev/null 2>&1 && fail "Failed sing-box check enabled logging"
assert_eq "$(db_get '.meta.access_log_enabled // false')" false "Invalid config rolls back access setting"
(
    engine_restart() { touch "$TEST_ROOT/unexpected-restart"; }
    fw_apply() { touch "$TEST_ROOT/unexpected-firewall"; }
    engine_access_set true
) >/dev/null && ok "Enable archive with real sing-box preflight" || fail "Archive config check"
[ ! -e "$TEST_ROOT/unexpected-restart" ] && [ ! -e "$TEST_ROOT/unexpected-firewall" ] &&
    ok "Changing access logging never restarts or reloads firewall" || fail "Unexpected side effect"
jq -e '.log.level == "info" and .log.timestamp == true and .log.disabled == false' "$LSB_CFG_FILE" >/dev/null &&
    ok "Timestamped info logging enabled without clobbering preference" || fail "Log settings"
assert_eq "$(db_get '.meta.log_level')" disabled "Previous log preference preserved"

cat >>"$LSB_SINGBOX_LOG" <<'LOGS'
+0800 2026-03-31 23:59:55 INFO [10 1ms] inbound/vless[n01]: inbound connection from 192.0.2.200:3123
+0800 2026-03-31 23:59:55 INFO [10 2ms] inbound/vless[n01]: [n01] inbound connection to WWW.Example.Test:443
+0800 2026-03-31 23:59:55 INFO [10 3ms] outbound/direct[direct]: outbound connection to www.example.test:443
+0800 2026-03-31 23:59:58 INFO [11 0ms] inbound/shadowsocks[n02]: inbound packet connection to 192.0.2.8:53
+0800 2026-04-01 00:00:00 INFO [12 0ms] inbound/hysteria2[n03]: [n03] inbound packet connection to [2001:db8::8]:443
+0800 2026-04-01 00:00:01 INFO [13 1.2s] inbound/tuic[n04]: [n04] inbound connection to tuic.test:443
+0800 2026-04-01 00:00:02 INFO inbound/anytls[n05]: [n05] inbound connection to any.test:443
+0800 2026-04-01 00:00:03 INFO [14 3ms] inbound/trojan[n06]: [n06] inbound connection to trojan.test:80
+0800 2026-04-01 00:00:04 INFO [15 0ms] inbound/socks[n07]: [hidden-user] inbound connection to socks.test:8443
+0800 2026-04-01 00:00:05 ERROR [16 0ms] inbound/socks[n07]: authentication failed, username=hidden-user, password=redact-me
+0800 2026-04-01 00:00:06 INFO [17 0ms] inbound/socks[n07]: [hidden-user] inbound connection to www.example.test/path?param=redact-me:443
+0800 2026-04-01 00:00:07 INFO [18 0ms] inbound/socks[n07]: inbound connection to invalid.test:65536
+0800 ../../logs 00:00:08 INFO [19 0ms] inbound/socks[n07]: inbound connection to invalid.test:123
LOGS
archive_sync_test() (
    today_ymd() { echo 2026-04-01; }
    engine_manage_logs
)
(
    today_ymd() { echo 2026-04-01; }
    os_detect() { :; }
    quota_sync_counters() { :; }
    quota_process_monthly_resets() { return 1; }
    quota_evaluate_states() { return 1; }
    quota_run_cron
) && ok "Existing cron hook imports requests automatically" || fail "Archive cron hook"
d1="$LSB_ACCESS_LOG_DIR/access-2026-03-31.log"
d2="$LSB_ACCESS_LOG_DIR/access-2026-04-01.log"
assert_eq "$(stat -c %a "$LSB_ACCESS_LOG_DIR")" 700 "Archive directory admin-only"
assert_eq "$(stat -c %a "$d1")" 600 "Daily records admin-only"
assert_eq "$(stat -c %a "$LSB_ACCESS_CURSOR")" 600 "Cursor admin-only"
assert_eq "$(awk 'END{print NR}' "$d1")" 2 "Previous day records filed by event date, without duplicates"
assert_eq "$(awk 'END{print NR}' "$d2")" 5 "Midnight split and seven protocols"
assert_eq "$(head -n 1 "$d1")" "$(printf '2026-03-31T23:59:55+0800\tn01\tvless\ttcp\twww.example.test\t443')" "Node, protocol, destination and port"
assert_eq "$(head -n 1 "$d2")" "$(printf '2026-04-01T00:00:00+0800\tn03\thysteria2\tudp\t2001:db8::8\t443')" "Bracketed IPv6 UDP parsed"
if grep -Eq 'redact-me|hidden-user|192\.0\.2\.200|prior\.test|invalid\.test|password=' "$LSB_ACCESS_LOG_DIR"/*.log; then
    fail "Unrelated or sensitive text reached daily logs"
else
    ok "No client source, credentials, URL paths or historical requests archived"
fi
archive_sync_test
assert_eq "$(awk 'END{print NR}' "$d2")" 5 "Repeated sync is idempotent"
output="$(menu_access_view <<'FILTER'
2026-04-01
7
FILTER
)"
assert_contains "$output" 'socks.test' "Daily viewer resolves node shortcuts"
assert_not_contains "$output" 'tuic.test' "Daily viewer excludes other tenants"
printf '%s' '+0800 2026-04-01 00:00:08 INFO [20 1ms] inbound/vless[n01]: [n01] inbound connection to split.test:4' >> "$LSB_SINGBOX_LOG"
archive_sync_test
assert_eq "$(awk 'END{print NR}' "$d2")" 5 "Partial line retained until next sync"
printf '43\n' >> "$LSB_SINGBOX_LOG"
archive_sync_test
assert_eq "$(grep -c split.test "$d2")" 1 "Split record imported once"
mv "$LSB_SINGBOX_LOG" "$TEST_ROOT/old-runtime"
printf '%s\n' '+0800 2026-04-01 00:00:09 INFO [21 0ms] inbound/socks[n07]: inbound connection to rotated.test:8443' > "$LSB_SINGBOX_LOG"
archive_sync_test
assert_eq "$(grep -c rotated.test "$d2")" 1 "New log inode resets cursor"
awk 'BEGIN {for (i=0;i<24000;i++) print "+0800 2026-04-01 00:00:10 INFO [22 0ms] inbound/socks[n07]: inbound connection to trim.test:443"}' > "$LSB_SINGBOX_LOG"
archive_sync_test && archive_sync_test
assert_eq "$(grep -c trim.test "$d2")" 24000 "Copy-truncate and 2 MiB log trimming never replay old tail"
assert_eq "$(awk 'END{print NR}' "$LSB_SINGBOX_LOG")" 200 "Existing operational log limit retained"
# Keep all events appended while a large previously processed prefix is being archived.
awk 'BEGIN {for (i=0;i<25000;i++) print "INFO..............................................................already processed..........."}' > "$LSB_SINGBOX_LOG"
engine_access_mark
boundary="$(stat -c %s "$LSB_SINGBOX_LOG")"
awk 'BEGIN {for (i=0;i<300;i++) print "+0800 2026-04-01 00:01:00 INFO [31 0ms] inbound/socks[n07]: inbound connection to late.test:443"}' >> "$LSB_SINGBOX_LOG"
engine_trim_log "$boundary"
archive_sync_test && archive_sync_test
assert_eq "$(grep -c late.test "$d2")" 300 "Trimming preserves more than 200 newly appended requests"

touch "$LSB_ACCESS_LOG_DIR/access-2026-03-25.log" "$LSB_ACCESS_LOG_DIR/access-2026-03-26.log" "$LSB_ACCESS_LOG_DIR/other.log"
archive_sync_test
[ ! -e "$LSB_ACCESS_LOG_DIR/access-2026-03-25.log" ] && [ -f "$LSB_ACCESS_LOG_DIR/access-2026-03-26.log" ] &&
    [ -f "$LSB_ACCESS_LOG_DIR/other.log" ] && ok "Retention keeps seven calendar days and unrelated files" || fail "Retention boundary"
printf 'unchanged\n' > "$TEST_ROOT/sentinel"
ln -s "$TEST_ROOT/sentinel" "$LSB_ACCESS_LOG_DIR/access-2026-04-02.log"
printf '%s\n' '+0800 2026-04-02 00:01:00 INFO [30 0ms] inbound/socks[n07]: inbound connection to safe.test:80' >> "$LSB_SINGBOX_LOG"
archive_sync_test >/dev/null 2>&1 && fail "Followed symlink in daily logs"
assert_eq "$(cat "$TEST_ROOT/sentinel")" unchanged "Daily file symlink rejected"
rm -f "$LSB_ACCESS_LOG_DIR/access-2026-04-02.log"
archive_sync_test
assert_eq "$(grep -c safe.test "$LSB_ACCESS_LOG_DIR/access-2026-04-02.log")" 1 "Retry after filesystem failure preserves pending request"
(
    today_ymd() { echo 2026-04-01; }
    engine_access_set false
) >/dev/null && ok "Disable archive" || fail "Unable to disable archive"
assert_eq "$(jq -r '.log.disabled' "$LSB_CFG_FILE")" true "Disabling restores previous log level"
printf '%s\n' '+0800 2026-04-01 00:00:10 INFO inbound/socks[n07]: inbound connection to after-off.test:443' >> "$LSB_SINGBOX_LOG"
archive_sync_test
assert_not_contains "$(tail -n1 "$d2")" after-off.test "Disabled archive ignores subsequent requests"
cp "$TEST_ROOT/pre-archive.json" "$LSB_DB_FILE"
engine_render_config || fail "Restore pre-archive config"
