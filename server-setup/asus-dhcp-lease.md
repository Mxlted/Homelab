# Keep DHCP addresses after an ASUS router reboot

Use **DHCP reservations** for devices that need the same IPv4 address every time. For everyone else, an optional Asuswrt-Merlin script keeps the live lease table in RAM and saves a copy to JFFS. After a reboot or power outage, the router can recover those assignments before dnsmasq starts.

> [!IMPORTANT]
> **Already using the old `/jffs/dnsmasq.leases` symlink?** Go straight to [One-paste setup](#one-paste-setup). Leave the link and its target in place. Do not run the old uninstall commands.

| What you need | Where to start |
| --- | --- |
| Fixed addresses for servers, printers or other known devices | [Reserve an address](#reserve-an-address) |
| Install snapshots or migrate the old symlink automatically | [One-paste setup](#one-paste-setup) |
| Upload and edit the scripts yourself | [Prepare the router](#prepare-the-router), then [Fresh install](#fresh-install) or [Migrate from the old symlink](#migrate-from-the-old-symlink) |
| Check the result or go back to standard DHCP | [Verify recovery](#verify-recovery) or [Remove the snapshot helper](#remove-the-snapshot-helper) |

This guide assumes the ASUS router serves DHCP on the main LAN. On Windows, run `ipconfig /all` and check **DHCP Server** for your active adapter. If another device serves DHCP, configure reservations there. This guide covers LAN IPv4 addresses only.

## One-paste setup

Use this for a fresh install, an upgrade from the previous snapshot helper, or the original symlink. It assumes **Asuswrt-Merlin**, one standard main LAN IPv4 pool and the default lease path. Keep the old link and both lease files in place.

1. Back up the router settings and [JFFS partition](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/wiki/JFFS#backing-up-the-jffs-partition). Under **Administration → System**, enable **JFFS custom scripts and configs** and set SSH to **LAN only**. Leave **Format JFFS partition at next boot** set to **No**.
2. Connect as the router administrator, for example with `ssh admin@192.168.1.1`. Use your own username and LAN IP. If the old link is active, expect a brief pause in DNS and DHCP while dnsmasq restarts. Leave the SSH session open.
3. Paste the entire block into the **router's SSH prompt**. It downloads the [installer](./scripts/install-merlin-lease-cache.sh) and [helper](./scripts/merlin-lease-cache.sh) from a specific commit and checks both SHA-256 hashes before running them. The router needs HTTPS access to GitHub, `curl` and `openssl`.

```sh
sh <<'MERLIN_DHCP'
set -eu
umask 077
d=/tmp/merlin-dhcp.$$
mkdir "$d"
trap 'rm -f "$d/merlin-lease-cache.sh" "$d/install-merlin-lease-cache.sh"; rmdir "$d"' 0
base=https://raw.githubusercontent.com/Mxlted/Homelab/609182d193288eb1201eb771cb48ac8560c3c0f8/server-setup/scripts
fetch() {
    curl -q -fsSL --proto '=https' --max-time 45 "$base/$1" -o "$d/$1"
    hash=$(openssl dgst -sha256 < "$d/$1")
    [ "${hash##* }" = "$2" ] || { echo "Checksum failed for $1"; exit 1; }
}
fetch merlin-lease-cache.sh 545fa52b3d70f942db2059deab916f58302f58ed9f348a3c91513a5e41cd4785
fetch install-merlin-lease-cache.sh bf8efcd87cbbc38b3600b6942b73b7efff2db87dcf823b02f6129b568daf4e49
sh "$d/install-merlin-lease-cache.sh"
MERLIN_DHCP
```

| What the installer finds | What happens |
| --- | --- |
| Original link to `/jffs/dnsmasq.leases` | Backs up the leases and hooks, seeds a snapshot and restarts dnsmasq once. [Before the new daemon starts](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/rc/services.c#L2342-L2368), it compares a full RAM copy with the final JFFS file byte for byte and replaces the link. The original JFFS file stays in place. |
| Regular RAM lease file | Installs or updates the helper and hooks without restarting dnsmasq. On a repeat run it checks the current setup and ensures one scheduled job. |
| Broken or unfamiliar link, conflicting job or unrecognized hook command involving leases | Stops for review. Keep the original files and resolve the reported conflict before trying again. |

Wait for **Success** or **Already installed**. The snapshot count can be lower than the live count. During migration the installer checks each original address and client ID, including reserved entries. Later snapshots cover only [eligible dynamic IPv4 leases](#how-snapshots-work). A client can still release a lease or let it expire.

**No router reboot is required for installation.** Skip the manual setup sections. To test a future reboot, note an unreserved wired client's MAC and IP, disconnect it without releasing the lease, reboot normally and [verify recovery](#verify-recovery) before reconnecting it. Disable SSH when finished.

<details>
<summary>If installation stops</summary>

**Saw `command: not found` followed by `Required command unavailable: nvram`?** The first installer relied on a shell feature [disabled in Merlin's BusyBox configuration](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/busybox/config_base#L1024-L1035). It stopped before changing any leases or hooks. Leave the old link in place and copy the updated block above. A saved copy of the old block still downloads the old installer.

Keep the private backup directory printed during setup (`/jffs/merlin-lease-cache/backup-…`) and the original `/jffs/dnsmasq.leases`. The backup contains the initial raw lease table and copies of the files being replaced. A download or checksum failure stops before installation.

If the original link is still active after a failed migration, the installer tries to restore its hook and cron changes. If the switch already happened, it leaves the new RAM file and hooks in place because clients may already have joined. Check `ls -l /var/lib/misc/dnsmasq.leases`, `cru l` and **System Log → General Log** for `lease-cache` messages. Avoid copying an older backup over a running lease table.

</details>

## Reserve an address

1. Open **LAN → DHCP Server** on the main router. Set **Enable Manual Assignment** to **Yes**.
2. Select the device, verify its MAC address, and keep its current IP if it is in the DHCP pool. Click **+**, then **Apply**.
3. Reload the page and confirm the entry is saved. Reconnect the client and check its address. A saved rule still applies when the active lease list is empty. [ASUS instructions](https://www.asus.com/support/faq/1000906/)

For a bridged VM or LXC, use the MAC the router sees for that guest. Leave hosts with manually configured static addresses outside the dynamic pool. On Wi-Fi, a fixed private MAC works. A rotating MAC can make the same device look like a new client.

The [default 24-hour lease](https://www.asus.com/support/faq/1011703/) is a reasonable starting point. Extending it cannot recover a lost lease table. If reservations cover all the devices you care about, you can stop here. Existing symlink users can [switch to reservations alone](#switch-to-reservations-alone).

<details>
<summary>Optional shortcut for many reservations</summary>

[Merlin 3006.102.8](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/Changelog-3006.txt#L84-L100) added CSV import and export to this firmware family. Use the steps below if your DHCP page has these controls.

**If you use VPN Fusion per-device policies, add reservations individually.** In 3006.102.9, [importing a CSV](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/www/Advanced_DHCP_Content.asp#L769-L881) replaces the list and clears VPN fields. [Applying the changes](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/www/Advanced_DHCP_Content.asp#L420-L436) can then rewrite those policies.

1. Export your current reservations and keep the original CSV as a backup.
2. Open [merlin-reservations.html](./scripts/merlin-reservations.html) on GitHub, choose **Download raw file**, and open the saved HTML file in your browser. It runs locally.
3. With LAN-only SSH enabled, run `cat /var/lib/misc/dnsmasq.leases` on the router and paste only its output into the tool. Keep lease files and exports private.
4. Load the original CSV or confirm that the list is empty. Enter the router IP, pool and rule limit shown on the router. Select recognized devices with stable MACs. Resolve conflicts before importing.
5. Download the merged CSV. Check that it includes every original entry you want to keep. In **LAN → DHCP Server**, enable manual assignment, import it, review the complete list, then click **Apply**.

</details>

## How snapshots work

| Location | Purpose |
| --- | --- |
| `/var/lib/misc/dnsmasq.leases` | Regular RAM file used by dnsmasq and the ASUS lease viewer |
| `/jffs/merlin-lease-cache/ipv4.snapshot` | Checked copy of eligible dynamic IPv4 leases |
| `/jffs/scripts/merlin-lease-cache.sh` | Helper used by two Merlin hooks |

Every five minutes, the helper refreshes the live table and checks for changes. It normally skips writes when only the countdowns change. It writes a new snapshot to a temporary file on JFFS, checks the copy, then renames it into place. At startup it checks the saved data and LAN settings and restores only if the live path is missing. Even an empty RAM file is left alone.

- **Sudden power loss** can lose changes since the last successful save. With a working schedule, that is usually up to five minutes. A failed save extends the window. Use reservations wherever that would cause a problem.
- **Lease timing** depends on the clock. Merlin stores [remaining seconds](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/dnsmasq/src/lease.c#L150-L164). The helper subtracts elapsed time when both timestamps are trustworthy. Before time sync, it reuses the saved durations and logs a warning. This can hold addresses longer than intended. With a synced clock it refreshes nonempty snapshots about every six hours even when assignments stay the same.
- **Compatibility** requires one standard main LAN `dhcp-range=lan` IPv4 pool and the default lease path. The helper skips reserved addresses, IPv6 and separate guest or SDN lease files. It rejects custom lease paths, external DHCP host lists and configuration includes.

## Prepare the router

**Manual setup only.** Skip these steps if you used [One-paste setup](#one-paste-setup). The manual migration leaves the link active until a full router reboot and restores eligible dynamic IPv4 rows from the snapshot.

1. Back up the router settings and [JFFS partition](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/wiki/JFFS#backing-up-the-jffs-partition) under **Administration → Restore/Save/Upload Setting**.
2. Under **Administration → System**, enable **JFFS custom scripts and configs** and set SSH to **LAN only**. Leave **Format JFFS partition at next boot** set to **No**.
3. From your PC, connect using your router's username and LAN IP, for example `ssh admin@192.168.1.1`. Run these checks on the router.

```sh
df -k /jffs
mkdir -p /jffs/scripts
ls -l /var/lib/misc/dnsmasq.leases
ls -ld /jffs/scripts/dnsmasq.postconf /jffs/scripts/services-start
ls -ld /jffs/scripts/merlin-lease-cache.sh /jffs/merlin-lease-cache
cru l
```

Confirm JFFS is mounted with free space. Missing hooks or helper files are normal on a first install. If a hook is a symlink, an add-on manages it, or the helper paths or `HomelabLeases` job already exist, review that setup before changing anything.

4. Open [merlin-lease-cache.sh](./scripts/merlin-lease-cache.sh) on GitHub and select **Download raw file**. Keep Unix LF line endings. From a **second terminal on your PC**, in the download directory, upload the file. Substitute your username and IP. The [`-O` option](https://man.openbsd.org/scp#O) works with modern OpenSSH clients on routers without SFTP.

```powershell
scp -O .\merlin-lease-cache.sh admin@192.168.1.1:/jffs/scripts/merlin-lease-cache.sh
```

5. Back in the **router SSH session**, check the script.

```sh
sh -n /jffs/scripts/merlin-lease-cache.sh &&
    chmod 700 /jffs/scripts/merlin-lease-cache.sh
```

Choose one path below. For a reboot test, note the MAC and IP of an unreserved wired client now. Unplug its network cable without releasing the lease and keep it offline until verification.

## Fresh install

Use this path if `/var/lib/misc/dnsmasq.leases` is a regular file. If it is missing, confirm DHCP is enabled and connect a client first. If `ls -l` shows an arrow, check the [migration instructions](#migrate-from-the-old-symlink).

```sh
sh /jffs/scripts/merlin-lease-cache.sh save &&
    sh /jffs/scripts/merlin-lease-cache.sh check
```

Look for `Valid snapshot` and a plausible lease count. Zero is expected if all clients are reserved. If either command fails, resolve the error before proceeding. Continue to [Install the hooks](#install-the-hooks).

## Migrate from the old symlink

1. Complete [Prepare the router](#prepare-the-router). **Skip the fresh install commands.** In the router SSH session, confirm where the link points and inspect the existing hook.

```sh
readlink /var/lib/misc/dnsmasq.leases
ls -l /jffs/dnsmasq.leases
cat /jffs/scripts/dnsmasq.postconf
```

2. The first command should print `/jffs/dnsmasq.leases`. The target must be a regular file. If the target is missing or the link points elsewhere, stop and inspect the existing setup. If the live file is already regular, use [Fresh install](#fresh-install) and remove any leftover link command when editing the hook.
3. While the original link is still active, use `seed` to create the new snapshot from the current leases.

```sh
sh /jffs/scripts/merlin-lease-cache.sh seed &&
    sh /jffs/scripts/merlin-lease-cache.sh check
```

4. Confirm `Valid snapshot` and the expected number of unreserved leases. If the check fails, leave the old hook and files in place. If it passes, [install both hooks](#install-the-hooks) and reboot normally. **Keep the live symlink and `/jffs/dnsmasq.leases` intact.** Only the command that creates the link changes before reboot.

## Install the hooks

Use `vi` or your preferred editor. Start a new hook with `#!/bin/sh` on the first line. In existing hooks, keep all unrelated commands. Add each line once, before any final `exit`.

### 1. Restore before dnsmasq starts

Open `vi /jffs/scripts/dnsmasq.postconf`. If migrating, find this **old line** and replace only that line. Do not run it.

```text
ln -sf /jffs/dnsmasq.leases /var/lib/misc/dnsmasq.leases
```

Use the following line for both setups. Place it after any commands that adjust the DHCP configuration. Keep it in the foreground so [Merlin waits for the restore](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/wiki/Custom-config-files#postconf-scripts) before starting dnsmasq. The hook continues if a snapshot is missing or invalid.

```sh
sh /jffs/scripts/merlin-lease-cache.sh restore || :
```

### 2. Schedule saves at boot

Open `vi /jffs/scripts/services-start`. Add this line to register the [cron job](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/others/cru#L8-L27) each time the router starts.

```sh
cru a HomelabLeases "*/5 * * * * sh /jffs/scripts/merlin-lease-cache.sh auto"
```

### 3. Check both hooks and reboot

```sh
sh -n /jffs/scripts/dnsmasq.postconf &&
    sh -n /jffs/scripts/services-start &&
    chmod u+x /jffs/scripts/dnsmasq.postconf /jffs/scripts/services-start &&
    echo "Both hooks passed the syntax check"
```

Wait for the success message. If you delayed the reboot or changed LAN settings, repeat the initial `seed` or `save` and `check` commands for your path. Then **reboot the router from the web interface**. A full reboot clears the old RAM symlink and runs `services-start`. Restarting only dnsmasq can leave the symlink in place.

## Verify recovery

Reconnect from another device while the test client is still offline.

```sh
live=/var/lib/misc/dnsmasq.leases
ls -l "$live"
[ -f "$live" ] && [ ! -L "$live" ] && echo "Regular RAM file"
cru l | grep HomelabLeases
sh /jffs/scripts/merlin-lease-cache.sh check
cat "$live"
```

- Expect `Regular RAM file`, one `HomelabLeases` job and `Valid snapshot`. If you still see an arrow to JFFS, leave the target in place and check for another command recreating the link.
- Find the offline client's MAC and IP in the **live file** before reconnecting it. This shows the router recovered the lease. Seeing the same IP only after reconnecting could also mean the router assigned it again.
- Reconnect the client and confirm it gets a lease. Check a reserved device separately. For errors, look for `lease-cache` in **System Log → General Log**.
- **After migration**, archive the old `/jffs/dnsmasq.leases` only after the checks pass. The new snapshot is `/jffs/merlin-lease-cache/ipv4.snapshot`.

Before future planned reboots or after changing the DHCP pool, gateway or reservations, save a fresh copy. The helper ignores snapshots that no longer match the LAN configuration.

```sh
sh /jffs/scripts/merlin-lease-cache.sh save &&
    sh /jffs/scripts/merlin-lease-cache.sh check
```

Disable SSH when you are finished if you normally keep it off.

## Remove the snapshot helper

1. Run `cru d HomelabLeases`. Remove only the `cru a HomelabLeases` line from `services-start` and the helper's `restore` line from `dnsmasq.postconf`.
2. Check both hooks with `sh -n` and confirm `cru l` no longer lists the job. Leave the live RAM lease file alone.
3. Once any running save has finished, archive the helper and snapshot. The next reboot starts with ordinary dynamic DHCP. Your manual reservations remain in effect.

### Switch to reservations alone

If you still use the original symlink and want to skip snapshots, save your reservations and back up JFFS. Remove only the old `ln -sf` line shown above from `/jffs/scripts/dnsmasq.postconf`. Run `sh -n /jffs/scripts/dnsmasq.postconf`, then reboot normally. The dynamic table starts fresh. Confirm the live path is a regular file and your reservations work before archiving `/jffs/dnsmasq.leases`.

## Why keep the live file in RAM?

The [ASUS lease viewer](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/httpd/web.c#L7968-L7996) reads a fixed path. The old symlink preserved that path, but every live rewrite went to flash. Dnsmasq [truncates the file](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/dnsmasq/src/lease.c#L304-L338) before [flushing the replacement data](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/dnsmasq/src/lease.c#L441-L446). A power cut in between can leave an incomplete file. The snapshot method keeps the previous copy in place while it prepares the next one.

The reference model is the [GT-AXE16000 running Merlin 3006.102.9](https://sourceforge.net/projects/asuswrt-merlin/files/GT-AXE16000/Release/). The installer and helper were tested in an isolated Linux network with BusyBox clients, simulated NVRAM and service control, and the release's dnsmasq 2.93 built with [Merlin's lease timer options](https://github.com/Asuswrt-Merlin/asuswrt-merlin.ng/blob/69838e4a60564e5550e97f11d8a8cf2c6260c4f0/release/src/router/Makefile#L4218-L4228). Tests included an active symlink, a client joining during migration, a repeat run, a skipped hook and simulated loss of RAM. Physical router startup and power loss have not been tested.
