# network-console-updater

**Unofficial tool, not made by Ubiquiti and not affiliated with Ubiquiti.** It lets apt update an
existing installation of UniFi OS Server, together with the rest of the system. The package
contains nothing from the vendor: it downloads the installer directly from the vendor's server
and checks it against a fixed size and SHA-256. The vendor's terms apply. UniFi is a trademark of
Ubiquiti Inc.

An update cannot be undone with this package. Make a backup first.

## Set up a server

1. Provide at least one script that backs up your console. The package runs it before every
   update and stops if it fails.

       mkdir -p /etc/network-console-updater/pre-update.d
       $EDITOR /etc/network-console-updater/pre-update.d/backup
       chmod 755 /etc/network-console-updater/pre-update.d/backup

   The scripts are run by `run-parts`: they must be executable and their names must not contain a
   dot (`backup`, not `backup.sh`). They get `INSTALLED_VERSION` and `TARGET_VERSION`, have no
   input, and are stopped after 30 minutes. If you want no backup, make that decision visible
   with a script that only says `exit 0`.

2. Add the apt repository. The file contains the address and the signing key.

       curl -fsSL -o /etc/apt/sources.list.d/network-console-updater.sources \
           https://thepumilio.github.io/network-console-updater/network-console-updater.sources
       apt update

3. Install the package. **This is already the update:** if UniFi OS Server is older than the
   package version, it is updated now.

       apt install network-console-updater

The signing key is part of the source file. If it ever has to change, the new file must be downloaded
again; this page will say so.

From then on every `apt upgrade` also updates UniFi OS Server. The package version starts with
the UniFi OS Server version it installs. The update runs at the end, after all other packages are
configured, and the console is unavailable for a few minutes. A newer console is left alone;
nothing is ever downgraded. Removing or purging the package never touches UniFi OS Server or its
data.

The installation needs an existing UniFi OS Server on Debian 13 or Ubuntu 24.04, amd64 or arm64.

## New versions

A workflow asks the vendor's update service several times a day. A new version is offered here
when it has been out for at least 24 hours, has the same version number for both architectures
and passes the automated tests. Those tests use stand-ins for the installer, the console and
podman. **Nobody tries a new version on a real console before it is published here.**

GitHub pauses this check when the repository has had no commit for 60 days.

The repository offers only the newest version. Every package also stays attached to its
[GitHub release](https://github.com/ThePumilio/network-console-updater/releases).

## When an update fails

apt reports an error and the package stays half configured (`iF` in `dpkg -l`). Every further
apt run tries again, but the installer is not started a second time on its own.

An update counts as successful when the container image and the version are the expected ones, the
services `uosserver` and `uosserver-updater` are active and the console answers locally, three
times in a row. This says nothing about the applications inside the console, and later changes to
the console do not change the package state. After a reboot the package gives the console about
five minutes before it judges it.

1. Read the message. `journalctl -u network-console-update` and
   `/var/lib/uosserver/logs/installer.log` show more.
2. Check the current state: `/usr/lib/network-console-updater/update check`
3. Depending on the message:
   - *nothing was changed*: remove the cause, then run `dpkg --configure -a`.
   - *the update was NOT successful* and the console works: delete
     `/var/lib/network-console-updater/update-started`, then run `dpkg --configure -a`.
   - *an earlier update did not succeed* or *left half finished*: check your backup, then run
     `/usr/lib/network-console-updater/update --repair` (it runs the pre-update scripts and
     installs the packaged version again), followed by `dpkg --configure -a`.
   - *the installer is still running*: do not reboot. It is never stopped. When
     `systemctl is-active network-console-update` no longer says `active`, run
     `dpkg --configure -a`.
   - the console stays broken: restore your backup, and disable automatic updates in the console.
     apt configures a half configured package again on every run, and `apt-mark hold` does not
     prevent that. Remove the package instead:
     `apt-get remove --allow-change-held-packages network-console-updater`. If instead you
     restored the whole machine to a state with the previous package version, run
     `apt-mark hold network-console-updater` before the next upgrade.

## Limits

- Updates from 5.x are untested, but not blocked.
- UniFi's own automatic update is not locked out; it could start while this package works.
- The SHA-256 protects against later replacement and transmission errors, not against a file that
  was already forged at the vendor. There is no vendor signature.

## Build and test

    ./build.sh                  # dist/network-console-updater_<version>_all.deb, byte-reproducible
    tests/run.sh                # all cases in rootless podman, no UniFi needed
    tools/generate-release 6.0.28 --limit-rate 3M    # new release file

`generate-release` takes address, size and SHA-256 from the vendor's update service and downloads
each installer once to look up its container image. The file `release` also holds
`package_revision`: raise it when the package changes but the UniFi OS Server version does not.

## License

[MIT](LICENSE), for the code in this repository. UniFi OS Server is under the vendor's terms.
