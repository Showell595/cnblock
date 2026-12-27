#!/bin/bash
# Run with bash tests/boot.sh. No root, network or live nftables required.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d ./test-cnblock.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
"$BASH" -n cnblock.sh
grep -Fxq 'ExecStart=${MANAGER} boot' cnblock.sh
sed -e '/^main "\$@"$/d' \
    -e 's|/opt/cnblock|./state|g; s|/etc/cnblock.conf|./config|g' \
    -e 's|/run/cnblock.lock|./lock|g; s|/tmp/cnblock-rules|./cnblock-rules|g' \
    cnblock.sh > "$work/test.sh"
(
cd "$work"
cat >> test.sh <<'MOCKS'
require_root() { :; }
check_dependencies() { :; }
chmod() { :; }
flock() { [[ "${BUSY:-0}" == 0 ]]; }
download_apnic() {
    echo download >> trace
    [[ "${OFFLINE:-1}" == 0 ]] || return 1
    cp fixture "$1"
}
nft() {
    echo "$*" >> trace
    case "$1" in
        list) return 1 ;; # simulate an empty kernel after reboot
        add*|flush*|-c) return 0 ;;
        -f)
            [[ "${FAIL_APPLY:-0}" == 0 ]] || return 1
            cat "$2" >> applied ;;
        *) return 2 ;;
    esac
}
main "$@"
MOCKS
mkdir -p state/data
cache=state/data/delegated-apnic-latest
for ((i=0; i<128; i++)); do
    printf 'apnic|CN|ipv4|10.%d.0.0|256|20260101|allocated\n' "$i"
    printf 'apnic|CN|ipv6|2001:db8:%x::|48|20260101|allocated\n' "$((2*i))"
done > fixture
run_case() {
    : > trace
    : > applied
    "$BASH" test.sh "$@" > log 2>&1
}
expect_failure() {
    if run_case "$@"; then echo "unexpected success: $*"; exit 1; fi
    if grep -Eq '恢复完成|CNBlock 已开启' log; then exit 1; fi
    [[ ! -s applied ]]
}
check_rules() {
    grep -q '^add element .* cn_ipv4 ' applied
    grep -q '^add element .* cn_ipv6 ' applied
    for chain in input forward; do
        for family in 'ip saddr @cn_ipv4' 'ip6 saddr @cn_ipv6'; do
            grep -Fxq "add rule inet cnblock $chain tcp dport 8443 $family counter drop" applied
        done
    done
    [[ "$(grep -c '^add rule ' applied)" == 4 ]]
}
printf 'ENABLED=1\nPORT=8443\nBLOCK_TCP=1\nBLOCK_UDP=0\n' > config
cp fixture "$cache"
run_case boot
check_rules
[[ "$(grep -c '^download' trace || :)" == 0 ]]
echo 'PASS offline boot with valid cache'
echo 'ENABLED=0' >> config
run_case boot
grep -Fxq 'flush chain inet cnblock input' trace
grep -Fxq 'flush chain inet cnblock forward' trace
[[ ! -s applied && "$(grep -c '^download' trace || :)" == 0 ]]
echo 'PASS disabled stays disabled'
run_case on
check_rules
echo 'PASS on restores both sets from disk'
FAIL_APPLY=1 expect_failure boot
echo 'PASS nft failure propagated'
rm "$cache"
expect_failure boot
expect_failure on
echo 'PASS missing cache and offline'
echo invalid > "$cache"
OFFLINE=0 run_case boot
check_rules
cmp fixture "$cache"
echo 'PASS repair invalid cache from download'
rm "$cache"
BUSY=1 OFFLINE=0 expect_failure boot
echo 'PASS lock failure propagated'
printf 'ENABLED=1\nPORT=9443\nBLOCK_TCP=0\nBLOCK_UDP=1\n' > config
OFFLINE=0 run_case boot
grep -Fxq 'download' trace
grep -Fxq 'add rule inet cnblock forward udp dport 9443 ip6 saddr @cn_ipv6 counter drop' applied
[[ "$(grep -c '^add rule ' applied)" == 4 ]]
echo 'PASS missing cache with download and UDP-only policy'
OFFLINE=0 run_case update
grep -q '^add element ' applied
[[ "$(grep -c '^add rule ' applied || :)" == 0 ]]
echo 'PASS regular update leaves rules alone'
)
