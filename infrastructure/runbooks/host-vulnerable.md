# host_vulnerable — a distro advisory (Ubuntu USN, Debian DSA/DLA) against a package on a bare-metal host

**Rule:** `OpsCenter.Monitoring.Rules.HostVulnerable` · **Tier:** notify · **Raised by:** `OpsCenter.Jobs.HostPackageScan`

## What it means

Canonical has published a USN affecting a source package installed on one of
the hosts, and the installed version is older than the version that fixes it.

`service_name` is `host/<server>/<source_package>@<installed_version>`. The
alert metadata carries the USN, the CVE list, the CVSS score and — importantly
— the `pocket`.

## First thing to check: the pocket

    metadata.pocket == "esm_apps"

If the fix ships in **esm-apps** or **esm-infra**, it is an Ubuntu Pro fix.
`apt upgrade` will NOT install it, no matter how many times it is run. The host
needs an attached Pro subscription (`pro attach`, then `pro fix USN-XXXX-Y`).
Reporting these is still correct — the host IS vulnerable — but the remediation
is a procurement decision, not a maintenance task.

As of 2026-09-08 the only outstanding host advisories fleet-wide were exactly
this: `python-pip` on server4 and server5, three ESM USNs each.

## Ordinary (main pocket) advisories

    ssh -p 22 root@<host>
    apt update && apt upgrade
    # verify:
    dpkg-query -W -f='${source:Package}|${source:Version}\n' | grep '^<package>|'

The alert resolves itself on the next `HostPackageScan` run once the installed
version reaches the fixed version. There is no need to acknowledge or clear it
by hand.

## Why the version in the alert may look unfamiliar

The scan reports **source** package names and versions, because that is what
Canonical's advisories name. `dpkg -l` shows BINARY packages — `libssh-4` where
the advisory says `libssh`. Use `${source:Package}` when cross-checking, or the
names will appear not to exist.

## What this does NOT cover

Kernel USNs. They are keyed on the running kernel version rather than a source
package and need a different comparison, so `UbuntuOval.parse/1` counts them
(`kernel_skipped`) rather than dropping them silently. Kernel currency is still
covered by `HostUpdatesPending` and the reboot-required signal.

## If the scan itself is failing

`HostPackageScan` refuses to act on partial data by design. It will log and do
nothing — raising no alerts and resolving none — when:

  * the OVAL feed cannot be fetched or parsed (`{:error, :not_oval}`),
  * a host's inventory RPC fails,
  * a host reports no `VERSION_CODENAME`.

That is deliberate: an empty result must never be mistaken for a clean fleet.
Check the ops_center logs for `HostPackageScan:` warnings.

## Debian hosts (B-2728)

Debian findings come from OSV `Debian:<major>` and name a DSA or DLA (open it
at `https://security-tracker.debian.org/tracker/<id>`). There is no ESM tier:
a fixed version is installable from `<codename>-security` with a plain
`apt upgrade`. A Debian host is only scanned when it reports `name=debian`, a
codename and a version; otherwise the scan holds its alerts.
