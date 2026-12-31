#!/bin/sh
# Runs all cases on every supported system in rootless podman. No real UniFi involved.
# Usage: tests/run.sh [case ...]
# The test images are kept as a cache; remove them with: podman rmi $(podman images -q ncu-test-*)
set -eu

tests=$(cd "$(dirname "$0")" && pwd)
repository=$(dirname "$tests")
work=$(mktemp -d)
containers=
# shellcheck disable=SC2317,SC2086  # called by the trap; $containers is a list
cleanup() {
    for container in $containers; do
        podman rm --force --ignore --time 0 "$container" >/dev/null
    done
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

artifacts=$work/artifacts
mkdir -p "$artifacts"

# The test packages differ from the shipped one only in their release file.
# make_release VERSION IMAGE [PACKAGE_REVISION]
make_release() {
    printf "version=%s\npackage_revision=%s\n" "$1" "${3:-1}" >"$artifacts/release-$1"
    for architecture in amd64 arm64; do
        download=$artifacts/installer-$1-$architecture
        sed "s/@VERSION@/$1/; s/@IMAGE@/$2/" "$tests/fakes/installer" >"$download"
        echo "# $architecture" >>"$download"
        cat >>"$artifacts/release-$1" <<RELEASE
${architecture}_url=https://fw-download.ubnt.com/data/test/installer-$1-$architecture
${architecture}_size=$(stat -c %s "$download")
${architecture}_sha256=$(sha256sum "$download" | cut -d ' ' -f 1)
${architecture}_image=$2
RELEASE
    done
    "$repository/build.sh" "$artifacts/release-$1" "$artifacts" >/dev/null
}
make_release 6.0.27 bbbbbbbbbbbb
make_release 6.0.28 eeeeeeeeeeee
make_release 6.0.27 bbbbbbbbbbbb 2
"$repository/build.sh" "$repository/release" "$artifacts/shipped" >/dev/null
# A second build from another directory and umask has to be byte-identical.
cp -r "$repository" "$work/copy"
(umask 077 && SOURCE_DATE_EPOCH=$(git -C "$repository" log -1 --format=%ct -- \
    src debian release LICENSE build.sh) \
    "$work/copy/build.sh" "$repository/release" "$work/second" >/dev/null)
cmp "$artifacts"/shipped/*.deb "$work"/second/*.deb
echo "PASS reproducible build"

# The images are built one after the other, the cases then run on all systems at once.
runs=
for base in docker.io/library/debian:trixie docker.io/library/ubuntu:24.04; do
    system=$(echo "${base##*/}" | tr ':.' '--')
    image=localhost/ncu-test-$system
    podman build --build-arg "BASE=$base" --tag "$image" --file "$tests/Containerfile" "$tests" >"$work/build.log" 2>&1 || {
        cat "$work/build.log"
        exit 1
    }
    container=ncu-test-$system
    containers="$containers $container"
    # SYS_ADMIN (inside the user namespace) to mount a tiny file system for the full disk case.
    podman run --detach --systemd=always --name "$container" --cap-add SYS_ADMIN \
        --add-host fw-download.ubnt.com:127.0.0.1 \
        --volume "$repository/tests:/tests:ro" --volume "$artifacts:/artifacts:ro" "$image" >/dev/null
    podman exec "$container" bash /tests/cases.sh "$@" >"$work/$container.log" 2>&1 &
    runs="$runs $container:$!"
done

failed=0
for run in $runs; do
    wait "${run#*:}" || failed=1
    echo "== ${run%:*}"
    cat "$work/${run%:*}.log"
done
exit $failed
