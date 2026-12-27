#!/bin/bash
# Exercise both installers and uninstallers without touching host services.
set -euo pipefail
set +o posix
cd "$(dirname "$0")/.."
work="$(mktemp -d ./test-services.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
sed -e '/^main "\$@"$/d' \
    -e 's|/etc/|./etc/|g; s|/opt/|./opt/|g; s|/run/|./run/|g' \
    -e 's|/usr/local/sbin/cnblock|./sbin/cnblock|g' \
    -e 's|-x /sbin/openrc-run|-f ./sbin/openrc-run|g' \
    cnblock.sh > "$work/manager.sh"
(
cd "$work"
mkdir -p etc/init.d etc/systemd/system run sbin
source ./manager.sh
require_root() { :; }
check_dependencies() { :; }
chmod() { :; }
table_exists() { return 1; }
systemctl() { echo "systemctl $*" >> trace; }
rc-update() { echo "rc-update $*" >> trace; }
rc-service() {
    echo "rc-service $*" >> trace
    [[ "$*" != "crond status" ]]
}
# Reject any deletion outside the fixture, even if a path is added later.
rm() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            -f|-rf|./etc/*|./sbin/*|./opt/*|./run/*) ;;
            *) exit 99 ;;
        esac
    done
    command rm "$@"
}
if (detect_init) 2>/dev/null; then exit 1; fi
echo 'PASS no supported init detected'

touch ./sbin/openrc-run
echo 'ENABLED=0' > etc/cnblock.conf
main install > log
grep -Fxq 'ENABLED=0' etc/cnblock.conf
grep -Fxq 'rc-update add cnblock default' trace
grep -Fxq 'rc-service cnblock restart' trace
grep -q 'crond 未运行' log
grep -Fxq 'exec ./sbin/cnblock update' "$DAILY_JOB"
grep -Fxq '    after nftables' "$OPENRC_SERVICE"
[[ ! -e "$SYSTEMD_SERVICE" && -s "$MANAGER" ]]
"$BASH" -n "$DAILY_JOB"
"$BASH" -n "$OPENRC_SERVICE"
(
    grep -Fxq '    ./sbin/cnblock boot' "$OPENRC_SERVICE"
    sed 's|\./sbin/cnblock boot|mock_boot boot|' "$OPENRC_SERVICE" > ./mock-service
    source ./mock-service
    ebegin() { :; }
    eend() { return "$1"; }
    mock_boot() { [[ "$1" == boot && "$exit_code" == 0 ]]; }
    exit_code=0
    start
    exit_code=1
    if start; then exit 1; fi
    stop
)
echo 'PASS OpenRC install, daily job, boot success and failure'
main uninstall >> log
grep -Fxq 'rc-update del cnblock default' trace
[[ ! -e "$OPENRC_SERVICE" && ! -e "$DAILY_JOB" && ! -e "$MANAGER" ]]
[[ "$(grep -c '^systemctl' trace || :)" == 0 ]]
echo 'PASS OpenRC uninstall without systemctl'

mkdir -p run/systemd/system
: > trace
if (main install 65536) > log 2>&1; then exit 1; fi
[[ ! -e "$CONFIG_FILE" && ! -e "$MANAGER" ]]
main install 8443 > log
grep -Fxq 'PORT=8443' "$CONFIG_FILE"
main install 8888 >> log
grep -Fxq 'PORT=8443' "$CONFIG_FILE"
echo 'PASS initial port validation and upgrade preservation'
grep -Fxq 'ExecStart=./sbin/cnblock boot' "$SYSTEMD_SERVICE"
grep -Fxq 'ExecStart=./sbin/cnblock update' "$UPDATE_SERVICE"
grep -Fxq 'systemctl restart cnblock.service' trace
grep -Fxq 'systemctl enable --now cnblock-update.timer' trace
[[ -s "$UPDATE_TIMER" && ! -e "$OPENRC_SERVICE" ]]
echo 'PASS systemd install and activation'
main uninstall >> log
[[ ! -e "$SYSTEMD_SERVICE" && ! -e "$UPDATE_SERVICE" && ! -e "$UPDATE_TIMER" ]]
[[ "$(grep -c '^rc-' trace || :)" == 0 ]]
echo 'PASS systemd uninstall without OpenRC'
)
