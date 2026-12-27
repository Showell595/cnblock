#!/bin/bash
# Exercise the POSIX menu with fake downloads, package managers and services.
set -eu
cd "$(dirname "$0")/.."
"$BASH" --posix -n install.sh
work=$(mktemp -d ./test-menu.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
sed -e '/^if \[ -t 0 \]/d' \
    -e 's|^manager=.*|manager=./manager|;s|^config=.*|config=./config|' \
    -e 's|/tmp/cnblock-install|./cnblock-install|g;s|/root/cnblock-backup|./backup|g' \
    -e 's|-f /etc/alpine-release|-f ./alpine|;s|-x /sbin/openrc-run|-f ./alpine|' \
    -e 's|/etc/debian_version|./debian|;s|/run/systemd/system|./systemd|' \
    -e 's/apt-get/mock_apt/g;s/ apk / mock_apk /g' install.sh > "$work/menu"
(
cd "$work"
cat >> menu <<'MOCKS'
id() { echo 0; }
mock_apk() { echo "apk $*" >> trace; }
mock_apt() { echo "apt $*" >> trace; }
curl() {
    echo download >> trace
    while [ "$1" != -o ]; do shift; done
    if [ "${BAD_DOWNLOAD:-0}" = 1 ]; then echo error > "$2"; else cp ../cnblock.sh "$2"; fi
}
bash() {
    case "$1" in
        -n) "$BASH" -n "$2" ;;
        *) echo "$2 ${3:-}" >> trace ;;
    esac
}
menu
MOCKS
run_menu() {
    : > trace
    printf '%b' "$1" | "$BASH" --posix ./menu > log 2>&1
}
touch alpine
run_menu '1\n\n'
grep -q '^apk add ' trace
grep -Fxq 'install 8888' trace
echo 'PASS Alpine default install'
rm alpine
mkdir systemd
touch debian
run_menu '1\n8443\n'
grep -q '^apt install ' trace
grep -Fxq 'install 8443' trace
echo 'PASS Debian custom port'
if SSH_CONNECTION='192.0.2.1 12345 192.0.2.2 5522' run_menu '1\n5522\n'; then exit 1; fi
[[ ! -s trace ]]
if run_menu '1\n65536\n'; then exit 1; fi
[[ ! -s trace ]]
if run_menu '2\n'; then exit 1; fi
[[ ! -s trace ]]
echo 'PASS SSH port, invalid port and missing install guarded'
echo old > manager
printf 'PORT=9443\nENABLED=0\n' > config
BAD_DOWNLOAD=1
export BAD_DOWNLOAD
if run_menu '2\n'; then exit 1; fi
[[ "$(grep -c '^install ' trace || :)" == 0 ]]
unset BAD_DOWNLOAD
run_menu '2\n'
grep -Fxq 'install 9443' trace
cmp config ./backup.*/cnblock.conf
cmp manager ./backup.*/cnblock
echo 'PASS invalid download rejected, upgrade backs up both files'
run_menu '3\nno\n'
[[ "$(grep -c '^uninstall' trace || :)" == 0 ]]
run_menu '3\nYES\n'
grep -q '^uninstall' trace
[[ "$(grep -Ec '^(download|apt |apk )' trace || :)" == 0 ]]
echo 'PASS uninstall confirmation without network or package changes'
rm manager
run_menu '0\n'
[[ ! -s trace ]]
echo 'PASS exit without changes'
)
