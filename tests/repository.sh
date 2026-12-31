#!/bin/sh
# Reads the package from an apt repository as a server does and compares it with the built one.
# For a throwaway Debian or Ubuntu container, as root.
# Usage: repository.sh ADDRESS PACKAGE
set -eu

address=$1
package=$2
name=network-console-updater

apt-get update -q
apt-get install -y -q --no-install-recommends curl ca-certificates
curl --fail --silent --show-error --retry 10 --retry-all-errors --output /etc/apt/sources.list.d/$name.sources \
    "$address/$name.sources"

# A fresh publication takes a moment to reach every server of the web host.
version=$(dpkg-deb --field "$package" Version)
attempt=0
until apt-get update -q --error-on=any && [ "$(apt-cache policy $name | sed -n 's/^  Candidate: //p')" = "$version" ]; do
    attempt=$((attempt + 1))
    [ $attempt -lt 20 ] || { echo "FAIL: $address does not offer $version" >&2; exit 1; }
    sleep 15
done

downloads=$(mktemp -d)
chmod 755 "$downloads"
(cd "$downloads" && apt-get download -q $name)
cmp "$downloads"/*.deb "$package"
apt-get install -y -q --simulate $name >/dev/null
echo "PASS $address offers $version"
