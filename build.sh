#!/bin/sh
# Builds the package. The same package sources yield a byte-identical file.
# Usage: ./build.sh [release-file [output-directory]]
set -eu
umask 022

source_directory=$(cd "$(dirname "$0")" && pwd)
release_file=${1:-$source_directory/release}
output_directory=${2:-$source_directory/dist}
SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$source_directory" log -1 --format=%ct -- \
    src debian release LICENSE build.sh)}
export SOURCE_DATE_EPOCH

version=$(sed -n 's/^version=//p' "$release_file")
package_revision=$(sed -n 's/^package_revision=//p' "$release_file")
if [ -z "$version" ] || [ -z "$package_revision" ]; then
    echo "build.sh: no version or package_revision in $release_file" >&2
    exit 1
fi
package_version=$version-$package_revision

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
root=$staging/root

install -D -m 0755 "$source_directory/src/update" "$root/usr/lib/network-console-updater/update"
install -D -m 0644 "$release_file" "$root/usr/share/network-console-updater/release"
install -D -m 0644 "$source_directory/LICENSE" "$root/usr/share/doc/network-console-updater/copyright"
install -d -m 0755 "$root/etc/network-console-updater/pre-update.d"
for script in preinst postinst prerm postrm; do
    install -D -m 0755 "$source_directory/debian/$script" "$root/DEBIAN/$script"
done
install -m 0644 "$source_directory/debian/triggers" "$root/DEBIAN/triggers"
sed "s/@VERSION@/$package_version/" "$source_directory/debian/control" >"$root/DEBIAN/control"
(cd "$root" && find usr -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum) >"$root/DEBIAN/md5sums"
chmod 0644 "$root/DEBIAN/control" "$root/DEBIAN/md5sums"
find "$root" -exec touch --no-dereference --date="@$SOURCE_DATE_EPOCH" {} +

mkdir -p "$output_directory"
dpkg-deb --root-owner-group -Zxz --build "$root" \
    "$output_directory/network-console-updater_${package_version}_all.deb"
