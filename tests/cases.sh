#!/bin/bash
# The test cases, run as root inside a test container. Usage: cases.sh [case ...]
set -eu

package=network-console-updater
update=/usr/lib/$package/update
conf=/var/lib/uosserver/server.conf
hooks=/etc/$package/pre-update.d
marker=/var/lib/$package/update-started
deb=/artifacts/${package}_6.0.27-1_all.deb
export DEBIAN_FRONTEND=noninteractive

die() {
    echo "  assertion failed: $*"
    tail -n 30 /tmp/last-output
    exit 1
}

# run EXPECTED_STATUS COMMAND...
run() {
    local expected=$1 status=0
    shift
    "$@" >/tmp/last-output 2>&1 || status=$?
    echo "  exit $status: ${*//\/artifacts\//}"
    [ "$status" = "$expected" ] || die "expected exit $expected"
}

apt_install() { apt-get install -y --allow-downgrades "$@"; }
output_has() { grep -qF -- "$1" /tmp/last-output || die "output lacks '$1'"; }
starts() { if [ -e /fake/installer_starts ]; then wc -l </fake/installer_starts; else echo 0; fi; }
output_lacks() { ! grep -qF -- "$1" /tmp/last-output || die "output has '$1'"; }
assert_starts() { [ "$(starts)" = "$1" ] || die "installer started $(starts) times instead of $1"; }
assert_state() {
    local state
    state=$(dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null || true)
    [ "${state// /}" = "$2" ] || die "$1 is '$state' instead of $2"
}
mode() { echo "$1" >/fake/installer_mode; }

console_is() { # version recorded_image running_image
    printf 'APP_VERSION=%s\nCONTAINER_VERSION=%s\nWEB_PORT=11443\n' "$1" "$2" >"$conf"
    echo "$3" >/fake/running_image
}
old_console() { console_is 6.0.24 aaaaaaaaaaaa aaaaaaaaaaaa; }

# shellcheck disable=SC2016  # the hook expands these itself
add_hook() {
    mkdir -p "$hooks"
    printf '#!/bin/sh\necho "$INSTALLED_VERSION $TARGET_VERSION" >>/fake/hook_runs\n' >"$hooks/backup"
    chmod 0755 "$hooks/backup"
}

reset() {
    touch /fake/installer_may_finish
    [ ! -e /fake/vendor_pid ] || kill "$(cat /fake/vendor_pid)" 2>/dev/null || true
    # A process left behind must not carry over into the next case.
    if [ -e /tmp/left_behind ]; then
        while read -r left_behind; do kill "$left_behind" 2>/dev/null || true; done </tmp/left_behind
    fi
    rm -f /tmp/left_behind /fake/vendor_pid /fake/podman_hangs /fake/podman_leaves_a_process /fake/proxy_log /fake/unanswered_pings
    apt-mark unhold $package >/dev/null 2>&1 || true
    systemctl start uosserver uosserver-updater
    while systemctl is-active --quiet network-console-update; do /usr/bin/sleep 0.2; done
    systemctl reset-failed network-console-update 2>/dev/null || true
    systemctl stop test-apt 2>/dev/null || true
    dpkg --purge $package aaa-bystander zzz-bystander >/dev/null 2>&1 || true
    rm -rf "/etc/${package:?}" "/var/lib/$package" "/var/cache/$package"
    rm -f /fake/installer_starts /fake/installer_may_finish /fake/hook_runs /fake/requests
    cp /artifacts/installer-* /fake/www/
    echo 204 >/fake/ping_status
    echo "127.0.0.1 fw-download.ubnt.com" >/tmp/hosts
    grep -v fw-download /etc/hosts >>/tmp/hosts
    cat /tmp/hosts >/etc/hosts
    old_console
    mode success
    add_hook
}

# A console that already runs the packaged version, with the package installed.
installed_on_current_console() {
    console_is 6.0.27 bbbbbbbbbbbb bbbbbbbbbbbb
    run 0 apt_install "$deb"
}

case_success() {
    run 0 apt_install "$deb"
    assert_state $package ii
    assert_starts 1
    if [ -e $marker ] || [ -e /var/cache/$package/installer ]; then die "marker or download left behind"; fi
    [ "$(cat /fake/hook_runs)" = "6.0.24 6.0.27" ] || die "hook did not see both versions"
}

expect_refusal_then_recovery() { # description_of_output repair_command
    run 100 apt_install "$deb" /srv/aaa-bystander.deb /srv/zzz-bystander.deb
    output_has "$1"
    assert_state $package iF
    assert_state aaa-bystander ii
    assert_state zzz-bystander ii
    assert_starts 0
    grep -q APP_VERSION=6.0.24 $conf || die "console changed"
    eval "$2"
    run 0 dpkg --configure -a
    assert_state $package ii
    assert_starts 1
}

case_wrong_checksum() {
    local installer
    installer=installer-6.0.27-$(dpkg --print-architecture)
    sed -i '$s/^#/=/' "/fake/www/$installer"
    expect_refusal_then_recovery "SHA-256 of the download is wrong" "cp /artifacts/$installer /fake/www/"
    [ ! -e /var/cache/$package/installer ] || die "download left behind"
}

case_no_network() {
    sed 's/^127.0.0.1 fw-download/127.0.0.2 fw-download/' /etc/hosts >/tmp/hosts
    cat /tmp/hosts >/etc/hosts
    expect_refusal_then_recovery "download failed" \
        "sed 's/^127.0.0.2 fw/127.0.0.1 fw/' /etc/hosts >/tmp/hosts; cat /tmp/hosts >/etc/hosts"
}

case_full_disk() {
    mount -t tmpfs -o size=1m tmpfs /home/uosserver
    expect_refusal_then_recovery "not enough free space" "umount /home/uosserver"
}

case_failing_hook() {
    printf '#!/bin/sh\nexit 1\n' >"$hooks/veto"
    chmod 0755 "$hooks/veto"
    expect_refusal_then_recovery "pre-update script failed" "rm $hooks/veto"
}

case_unhealthy_before() {
    echo 502 >/fake/ping_status
    expect_refusal_then_recovery "not healthy before the update" "echo 204 >/fake/ping_status"
}

case_earlier_marker() {
    mkdir -p "/var/lib/$package"
    echo 6.0.24 >$marker
    expect_refusal_then_recovery "an earlier update did not succeed" "rm $marker"
}

case_vendor_installer_running() {
    bash -c 'exec -a /tmp/next-uos-installer /usr/bin/sleep 600' &
    local vendor_installer=$!
    expect_refusal_then_recovery "own installer is running" "kill $vendor_installer"
}

failing_installer() { # mode
    mode "$1"
    run 100 apt_install "$deb" /srv/aaa-bystander.deb /srv/zzz-bystander.deb
    output_has "NOT successful"
    assert_state $package iF
    assert_state aaa-bystander ii
    assert_state zzz-bystander ii
    [ -e $marker ] || die "marker missing"
    assert_starts 1
    # The retry of the next apt run fails at once and says how to get out.
    run 100 apt-get install -y
    output_has "an earlier update did not succeed"
    output_has --repair
    output_lacks "Nothing was changed"
    assert_starts 1
}

case_installer_error() { failing_installer error; }
# The packaged version is installed, so only the backup and a repair help.
broken_after_update() { # mode
    failing_installer "$1"
    output_has backup
}
case_dead_console() { broken_after_update dead-console; }
case_no_container_left() { broken_after_update no-container; }

# The recorded versions are new, but the previous container still runs. The repair is explicit
# and runs the pre-update scripts first.
case_old_container() {
    failing_installer old-container
    run 1 $update check
    mode success
    add_step veto 'exit 1'
    run 1 $update --repair
    assert_starts 1
    rm "$hooks/veto" /fake/hook_runs
    run 0 $update --repair
    assert_starts 2
    tail -n 1 /fake/installer_starts | grep -q -- --force-install || die "no --force-install"
    [ -s /fake/hook_runs ] || die "repair skipped the pre-update scripts"
    run 0 dpkg --configure -a
    assert_state $package ii
    assert_starts 2
}

start_blocked_update() {
    mode blocked
    systemd-run --quiet --wait --collect --unit=test-apt --setenv=DEBIAN_FRONTEND=noninteractive \
        --property=StandardOutput=file:/tmp/apt-output --property=StandardError=file:/tmp/apt-output \
        apt-get install -y "$deb" &
    apt_runner=$!
    for _ in $(seq 300); do
        [ "$(starts)" = 1 ] && return
        /usr/bin/sleep 0.1
    done
    die "installer never started"
}

case_apt_killed() {
    start_blocked_update
    systemctl kill --signal=KILL test-apt
    wait "$apt_runner" || true
    systemctl is-active --quiet network-console-update || die "installer died with apt"
    (/usr/bin/sleep 2 && touch /fake/installer_may_finish) &
    run 0 dpkg --configure -a
    output_has "started earlier"
    assert_state $package ii
    assert_starts 1
}

case_installer_outlasts_the_wait() {
    start_blocked_update
    local status=0
    wait "$apt_runner" || status=$?
    cp /tmp/apt-output /tmp/last-output
    echo "  exit $status: apt-get install with an installer that does not end"
    [ "$status" = 100 ] || die "expected exit 100"
    output_has "was not stopped"
    systemctl is-active --quiet network-console-update || die "installer was stopped"
    run 100 apt-get remove -y $package
    output_has "still running"
    touch /fake/installer_may_finish
    run 0 dpkg --configure -a
    assert_state $package ii
    assert_starts 1
}

case_nothing_to_do() {
    console_is 6.1.0 cccccccccccc cccccccccccc
    run 0 apt_install "$deb"
    run 0 apt_install --reinstall "$deb"
    run 0 apt_install "${deb/-1_/-2_}"
    assert_state $package ii
    assert_starts 0
}

case_newer_but_half_finished() {
    console_is 6.1.0 cccccccccccc aaaaaaaaaaaa
    run 100 apt_install "$deb"
    run 1 $update --repair
    output_has "never downgrades"
    assert_starts 0
}

case_console_restored_to_old_version() {
    installed_on_current_console
    old_console
    run 1 $update check
    run 0 apt_install --reinstall "$deb"
    run 0 $update check
    assert_starts 1
}

case_first_installation_refused() {
    rm $conf
    run 100 apt_install "$deb"
    output_has "is not installed"
    old_console
    mv "$hooks/backup" "$hooks/backup.sh"
    run 100 apt_install "$deb"
    output_has "executable backup script"
    case $(dpkg-query -W -f='${db:Status-Abbrev}' $package 2>/dev/null || true) in
        "" | ?n*) ;;
        *) die "package was installed" ;;
    esac
    [ -z "$(dpkg --audit)" ] || die "dpkg --audit is not empty"
    assert_starts 0
}

case_remove_and_purge() {
    run 0 apt_install "$deb"
    echo data >/home/uosserver/data
    local before
    before=$(find /var/lib/uosserver /home/uosserver -type f -exec sha256sum {} + | sort)
    run 0 apt-get remove -y $package
    run 0 apt-get purge -y $package
    [ "$before" = "$(find /var/lib/uosserver /home/uosserver -type f -exec sha256sum {} + | sort)" ] ||
        die "UniFi files changed"
    if [ -e /var/lib/$package ] || [ -e /var/cache/$package ]; then die "own directories left"; fi
    [ -x "$hooks/backup" ] || die "the administrator's script was deleted"
    systemctl is-active --quiet uosserver || die "UniFi was stopped"
}

# add_step NAME SHELL_LINE...: one more pre-update script, run after the backup.
add_step() {
    printf '%s\n' '#!/bin/bash' "${@:2}" >"$hooks/$1"
    chmod 0755 "$hooks/$1"
}

hook_processes() { grep -la 'sleep.[6]00' /proc/[0-9]*/cmdline 2>/dev/null | wc -l; }

# shellcheck disable=SC2016  # the pre-update script expands these itself
start_vendor_installer='(exec -a /tmp/next-uos-installer /usr/bin/sleep 60) >/dev/null 2>&1 & echo $! >/fake/vendor_pid'
newer_console='printf "APP_VERSION=6.1.0\nCONTAINER_VERSION=cccccccccccc\n" >/var/lib/uosserver/server.conf
echo cccccccccccc >/fake/running_image'

case_vendor_installer_starts_during_hook() {
    add_step vendor "$start_vendor_installer"
    run 100 apt_install "$deb"
    output_has "own installer is running"
    assert_starts 0
}

case_version_changes_during_hook() {
    add_step vendor "$newer_console"
    run 100 apt_install "$deb"
    output_has "changed from 6.0.24 to 6.1.0"
    assert_starts 0
    console_is 6.0.27 bbbbbbbbbbbb aaaaaaaaaaaa
    run 1 $update --repair
    output_has "changed from 6.0.27 to 6.1.0"
    assert_starts 0
}

case_repair_while_apt_updates() {
    start_blocked_update
    run 1 $update --repair
    output_has "already in progress"
    touch /fake/installer_may_finish
    wait "$apt_runner" || die "the apt run failed"
    assert_starts 1
}

case_hook_without_input() {
    # shellcheck disable=SC2016  # the pre-update script expands this itself
    add_step stdin '[ "$(readlink /proc/self/fd/0)" = /dev/null ]'
    run 0 apt_install "$deb" < <(/usr/bin/sleep 20)
}

case_hanging_hook() {
    add_step hang 'exec /usr/bin/sleep 600'
    run 100 /usr/bin/timeout 90 apt-get install -y "$deb"
    output_has "timed out"
    assert_starts 0
    [ "$(hook_processes)" = 0 ] || die "the script is still running"
    $update >/tmp/last-output 2>&1 &
    local update_pid=$!
    for _ in $(seq 100); do
        [ "$(hook_processes)" = 0 ] || break
        /usr/bin/sleep 0.1
    done
    kill -TERM "$update_pid"
    wait "$update_pid" || true
    /usr/bin/sleep 0.5
    [ "$(hook_processes)" = 0 ] || die "the script outlived the interrupted update"
}

case_hanging_podman() {
    installed_on_current_console
    touch /fake/podman_hangs
    run 1 /usr/bin/timeout 90 $update check
}

case_podman_leaves_a_process() {
    installed_on_current_console
    touch /fake/podman_leaves_a_process
    run 0 $update
    run 0 $update
}

case_console_ready_late() {
    local version image
    for console in "6.0.24 aaaaaaaaaaaa" "6.0.27 bbbbbbbbbbbb"; do
        read -r version image <<<"$console"
        dpkg --purge $package >/dev/null 2>&1
        add_hook
        console_is "$version" "$image" "$image"
        echo 3 >/fake/unanswered_pings
        run 0 apt_install "$deb"
    done
    assert_starts 1
    # A backup script that restarts the console.
    dpkg --purge $package >/dev/null 2>&1
    old_console
    add_hook
    add_step restart 'echo 3 >/fake/unanswered_pings'
    run 0 apt_install "$deb"
    assert_starts 2
}

case_service_inactive() {
    systemctl stop uosserver-updater
    run 100 apt_install "$deb"
    output_has "service uosserver-updater is not active"
    output_lacks --repair
    console_is 6.0.27 bbbbbbbbbbbb bbbbbbbbbbbb
    run 100 apt-get install -y
    output_has "service uosserver-updater is not active"
    output_lacks --repair
    systemctl start uosserver-updater
    run 0 dpkg --configure -a
    assert_starts 0
}

# The wait ran out, then a newer package arrives, before or after the installer has ended.
new_package_after_the_wait() { # running | finished
    start_blocked_update
    wait "$apt_runner" && die "apt succeeded"
    if [ "$1" = finished ]; then
        touch /fake/installer_may_finish
        while systemctl is-active --quiet network-console-update; do /usr/bin/sleep 0.2; done
    else
        (/usr/bin/sleep 2 && touch /fake/installer_may_finish) &
    fi
    run 0 apt_install "${deb/6.0.27/6.0.28}"
    assert_state $package ii
    assert_starts 2
    grep -q APP_VERSION=6.0.28 $conf || die "the newer version was not installed"
}
case_new_package_while_installer_runs() { new_package_after_the_wait running; }
case_new_package_after_installer_ended() { new_package_after_the_wait finished; }

case_proxy_in_environment() {
    export https_proxy=http://127.0.0.1:3128 CONTAINER_HOST=tcp://127.0.0.1:1
    run 0 apt_install "$deb"
    [ "$(cat /fake/proxy_log)" = fw-download.ubnt.com:443 ] || die "proxy saw: $(cat /fake/proxy_log)"
    assert_starts 1
}

# What the README advises when the console stays broken.
case_removal_stops_the_retries() {
    mode error
    run 100 apt_install "$deb"
    apt-mark hold $package >/dev/null
    run 100 apt-get install -y
    output_has "$package: ERROR"
    run 0 apt-get remove -y --allow-change-held-packages $package
    run 0 apt-get install -y
    output_lacks "$package: ERROR"
    assert_starts 1
}

case_hold_after_restoring_the_machine() {
    installed_on_current_console
    old_console
    apt-mark hold $package >/dev/null
    local repository newer=${deb/-1_/-2_} options
    repository=$(mktemp -d)
    cp "$newer" "$repository/"
    {
        dpkg-deb -f "$newer"
        echo "Filename: ./${newer##*/}"
        echo "Size: $(stat -c %s "$newer")"
        echo "SHA256: $(sha256sum "$newer" | cut -d ' ' -f 1)"
    } >"$repository/Packages"
    echo "deb [trusted=yes] file:$repository ./" >"$repository/sources.list"
    chmod -R a+rX "$repository"
    options=(-o "Dir::Etc::sourcelist=$repository/sources.list" -o Dir::Etc::sourceparts=-)
    run 0 apt-get "${options[@]}" update
    run 0 apt-get "${options[@]}" upgrade -y
    assert_starts 0
    [ "$(dpkg-query -W -f='${Version}' $package)" = 6.0.27-1 ] || die "the held package was upgraded"
}

# shellcheck disable=SC2016  # the wrapper expands these itself
fake_architecture() {
    printf '#!/bin/sh\n[ "$1" = --print-architecture ] && exec echo %s\nexec /usr/bin/dpkg "$@"\n' "$1" >/usr/local/bin/dpkg
    chmod 0755 /usr/local/bin/dpkg
}

case_arm64() {
    installed_on_current_console
    old_console
    fake_architecture arm64
    run 0 $update
    rm /usr/local/bin/dpkg
    [ "$(cat /fake/requests)" = /data/test/installer-6.0.27-arm64 ] || die "wrong download"
    assert_starts 1
}

# The shipped release file: its image tag is accepted and its address used.
case_shipped_release() {
    local shipped
    shipped=$(echo /artifacts/shipped/*.deb)
    local release version image
    release=$(dpkg-deb --fsys-tarfile "$shipped" | tar -xO ./usr/share/$package/release)
    version=$(sed -n 's/^version=//p' <<<"$release")
    image=$(sed -n "s/^$(dpkg --print-architecture)_image=//p" <<<"$release")
    console_is "$version" "$image" "$image"
    run 0 apt_install "$shipped"
    assert_starts 0
    old_console
    local architecture address
    for architecture in amd64 arm64; do
        fake_architecture $architecture
        rm -f /fake/requests
        run 1 $update
        address=$(sed -n "s/^${architecture}_url=//p" /usr/share/$package/release)
        [ "https://fw-download.ubnt.com$(cat /fake/requests)" = "$address" ] || die "wrong $architecture address"
        output_has "SHA-256 of the download is wrong"
    done
    rm /usr/local/bin/dpkg
    assert_starts 0
}

for _ in $(seq 100); do
    curl --silent --insecure --output /dev/null https://127.0.0.1:11443/api/system && break
    /usr/bin/sleep 0.2
done
cases=("$@")
[ $# -gt 0 ] || mapfile -t cases < <(declare -F | sed -n 's/^declare -f case_//p')
failures=0
for name in "${cases[@]}"; do
    echo "case $name"
    started=$SECONDS
    # Each case in its own shell, so that the first failed assertion ends only this case.
    if (reset >/dev/null && "case_$name"); then
        echo "PASS $name ($((SECONDS - started)) s)"
    else
        echo "FAIL $name"
        failures=$((failures + 1))
    fi
done
reset >/dev/null
echo "$failures failed of ${#cases[@]}"
[ $failures = 0 ]
