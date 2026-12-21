#!/bin/sh
# Sourced by run_tests.sh. Exercise the streamed installer with an isolated
# PATH. The downloaded db stub stops execution before any service setup.
: "${TEST_ROOT:?Run tests/run_tests.sh}" "${REPO_DIR:?Run tests/run_tests.sh}"
printf '\n=== Installer dependency checks ===\n'
pkg_test="$TEST_ROOT/packages"
mkdir -p "$pkg_test/bin" "$pkg_test/alpine" "$pkg_test/source/lib"
for tool in sh mkdir dirname mktemp chmod cp mv touch grep sed rm; do
    ln -s "$(command -v "$tool")" "$pkg_test/bin/$tool"
done
cp "$REPO_DIR/lib/core.sh" "$REPO_DIR/lib/os.sh" "$pkg_test/source/lib/"
cat >>"$pkg_test/source/lib/os.sh" <<'EOF'
os_detect() { LSB_PKG_MGR="$PKG_MGR"; LSB_OS=debian; }
os_detect_ram_mb() { echo 965; }
EOF
cat >"$pkg_test/source/lib/db.sh" <<'EOF'
db_init() { echo 'Reached db_init'; exit 0; }
EOF
cat >"$pkg_test/mock" <<'EOF'
#!/bin/sh
set -u
case "${0##*/}" in
    id) echo 0 ;;
    dpkg-query)
        for p do :; done
        case "$p" in
            ca-certificates) echo 'hold ok installed' ;;
            grub-pc) [ -f "$state/pending" ] || exit 1; echo 'install ok half-configured' ;;
            *) [ -f "$state/pkg-$p" ] || exit 1; echo 'install ok installed' ;;
        esac ;;
    apk)
        case "$1" in
            info) [ "$3" = ca-certificates ] || [ -f "$state/pkg-$3" ] ;;
            add)
                shift 2
                for p do touch "$state/pkg-$p" "$state/bin-$p"; done ;;
        esac ;;
    apt-get)
        echo "$*" >>"$state/apt"
        [ "$1" = install ] || exit 0
        for p do
            case "$p" in -*) continue ;; esac
            [ "$scenario" = missing ] || touch "$state/pkg-$p"
            [ "$scenario" = missing ] || [ "$scenario" = broken ] || touch "$state/bin-$p"
        done
        [ "$scenario" = clean ] && exit 0
        touch "$state/pending"
        echo 'dpkg: error processing package grub-pc (--configure)' >&2
        exit 100 ;;
    jq) [ -f "$state/bin-jq" ] ;;
    nft) [ -f "$state/bin-nftables" ] ;;
    curl)
        [ -f "$state/bin-curl" ] || exit 1
        [ "$1" = --version ] && exit 0
        while [ "$1" != -o ]; do shift; done
        src="${3#"$LSB_RAW_BASE"/}"
        if [ -f "$LSB_RAW_BASE/$src" ]; then
            cp "$LSB_RAW_BASE/$src" "$2"
        else
            echo ':' >"$2"
        fi ;;
esac
EOF
chmod +x "$pkg_test/mock"
for tool in id dpkg-query apt-get jq nft curl; do
    ln -s ../mock "$pkg_test/bin/$tool"
done
ln -s ../mock "$pkg_test/alpine/apk"

test_install() (
    export scenario="$1" state="$pkg_test/$1"
    export LSB_ETC_DIR="$state/etc" LSB_LIB_DIR="$state/lib" LSB_BIN_PATH="$state/lsb"
    export LSB_RAW_BASE="$pkg_test/source"
    mkdir -p "$LSB_ETC_DIR" "$LSB_LIB_DIR"
    chmod 750 "$LSB_ETC_DIR"
    echo previous >"$LSB_LIB_DIR/core.sh"
    echo previous >"$LSB_BIN_PATH"
    : >"$state/apt"
    case "$scenario" in downloader|alpine) ;; *) touch "$state/bin-curl" ;; esac
    case "$scenario" in
        downloader) touch "$state/bin-jq" ;;
        ready) touch "$state/bin-jq" "$state/pending" ;;
    esac
    export PATH="$pkg_test/bin"
    if [ "$scenario" = alpine ]; then PATH="$pkg_test/alpine:$PATH"; fi
    . "$REPO_DIR/install.sh"
)

for scenario in ready partial downloader clean missing broken alpine; do
    state="$pkg_test/$scenario"
    rc=0
    test_install "$scenario" >"$state.out" 2>&1 || rc=$?
    out="$(cat "$state.out")"
    case "$scenario" in
        missing|broken)
            assert_eq "$rc" 1 "Abort if jq is still unusable ($scenario)"
            assert_contains "$out" "依赖为 jq" "Identify the unavailable dependency ($scenario)"
            assert_eq "$(cat "$state/lib/core.sh" "$state/lsb" | tr '\n' ' ')" 'previous previous ' "Keep installed files on dependency failure ($scenario)"
            assert_eq "$(stat -c %a "$state/etc")" 750 "Keep service access on dependency failure ($scenario)"
            continue ;;
    esac
    assert_eq "$rc" 0 "Installer succeeds ($scenario)"
    assert_contains "$out" 'Reached db_init' "Installer proceeds to database ($scenario)"
    case "$scenario" in
        ready)
            assert_eq "$(cat "$state/apt")" '' "Usable external jq and pending grub-pc need no APT calls"
            [ ! -e "$state/etc/.installed_pkgs" ] && ok "External binaries stay untracked" || fail "Tracked external binary"
            assert_contains "$out" '跳过可选的 nftables' "Warn about unavailable optional firewall tools" ;;
        partial|downloader)
            pkg=jq
            [ "$scenario" = downloader ] && pkg=curl
            assert_eq "$(grep '^install ' "$state/apt")" "install -y --no-install-recommends $pkg" "Only one APT install for $pkg"
            assert_contains "$out" 'dpkg: error processing package grub-pc' "Show original APT diagnostics ($pkg)"
            assert_contains "$out" 'dpkg --audit' "Warn about pending packages ($pkg)"
            assert_eq "$(cat "$state/etc/.installed_pkgs")" "$pkg" "Track newly installed $pkg even when APT failed" ;;
        clean)
            assert_eq "$(tr '\n' ' ' <"$state/etc/.installed_pkgs")" 'jq nftables ' "Normal installs still include the preferred firewall" ;;
        alpine)
            assert_eq "$(cat "$state/apt")" '' "Alpine installer avoids APT"
            assert_eq "$(tr '\n' ' ' <"$state/etc/.installed_pkgs")" 'curl jq nftables ' "Alpine tracks only newly installed packages" ;;
    esac
done
