#!/bin/sh
# Optional IPv4 lease snapshots for the main LAN on Asuswrt-Merlin 3006.102.
# save      capture current times before a planned reboot
# auto      check for changes from cron
# restore   from dnsmasq.postconf before the main daemon starts
# seed      once, only for migration from the old /jffs/dnsmasq.leases link
# check     inspect a saved snapshot without contacting the daemon
# Never source this script. See asus-dhcp-lease.md for setup and limits.
umask 077
export LC_ALL=C
live=/var/lib/misc/dnsmasq.leases
conf=/etc/dnsmasq.conf
pidfile=/var/run/dnsmasq.pid
store=/jffs/merlin-lease-cache
saved=$store/ipv4.snapshot
work=/tmp/merlin-lease-cache.$$
mode=${1:-}
handoff=/var/run/merlin-lease-handoff
transfer=0

note() {
    printf '%s\n' "$*" >&2
    logger -t lease-cache "$*" 2>/dev/null || :
}
fail() { note "$*"; exit 1; }
digest() {
    # A checksum for incomplete writes or accidental corruption.
    sum=$(md5sum < "$1") || return 1
    printf '%s\n' "${sum%% *}"
}
clock() {
    if [ "$(nvram get ntp_ready)" = 1 ]; then date +%s; else echo 0; fi
}

case "$mode" in
    restore)
        # Only the installer can request the one-time handoff. Ordinary
        # restores always leave existing files (including empty files) alone.
        if [ -L "$live" ] && [ -f "$handoff/pid" ]; then
            transfer=1
        else
            [ ! -e "$live" ] && [ ! -L "$live" ] || exit 0
        fi
        [ -f "$saved" ] || exit 0
        ;;
    save|auto|seed|check) ;;
    *) echo "Usage: sh $0 save|auto|restore|seed|check" >&2; exit 2 ;;
esac

[ ! -L "$store" ] && [ ! -L "$saved" ] || fail "Unexpected snapshot link."
[ ! -e "$saved" ] || [ -f "$saved" ] || fail "Unexpected snapshot path."
mkdir "$work" || fail "Cannot stage in RAM."
pending=
cleanup() {
    if [ -n "$pending" ]; then
        rm -f "$pending/new"
        rmdir "$pending"
    fi
    rm -f "$work"/*
    rmdir "$work"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

# Use only the standard LAN pool. Reject alternate lease writers or external
# host lists that could change without changing the generated configuration.
scope() {
    gateway=$(nvram get lan_ipaddr) || return 1
    [ -n "$gateway" ] || return 1
    printf '%s\n' "$gateway" > "$work/scope" || return 1
    awk '
      /^[ \t]*(conf-file|conf-dir|dhcp-hostsfile|dhcp-hostsdir|read-ethers|dhcp-leasefile|leasefile-ro)([= \t]|$)/ { bad=1 }
      /^dhcp-range=lan,[0-9]+\./ { pools++; print }
      /^[ \t]*(dhcp-host|dhcp-lease-max)[ \t]*=/ { print }
      END { if (pools!=1 || bad) exit 1 }
    ' "$conf" >> "$work/scope" || return 1
    digest "$work/scope"
}
key=$(scope) || fail "Need one standard Merlin IPv4 LAN pool and the default lease path."

# Keep only complete in-pool Ethernet/IPv4 rows, including the client ID.
# Ignore IPv6, supplemental records, other pools and addresses reserved by
# direct dhcp-host entries. Those addresses already have persistent owners.
filter_rows() {
    awk -v age="$1" '
      function ip(s, a,n,i,x) {
        n=split(s,a,"[.]")
        if (n!=4) return -1
        x=0
        for (i=1;i<=4;i++) {
          if (a[i] !~ /^[0-9]+$/ || length(a[i])>3 || a[i]+0>255) return -1
          x=x*256+a[i]
        }
        return x
      }
      function bytes(s) { return s ~ /^[0-9a-fA-F][0-9a-fA-F](:[0-9a-fA-F][0-9a-fA-F])*$/ }
      FILENAME==ARGV[1] {
        if (FNR==1) router=ip($1)
        if (/^dhcp-range=/) {
          split($0,r,","); first=ip(r[2]); last=ip(r[3])
        }
        if (/^[ \t]*dhcp-host[ \t]*=/) {
          sub(/^[^=]*=/,"")
          n=split($0,f,",")
          for (i=1;i<=n;i++) if (ip(f[i])>=0) {
            reserved[f[i]]=1
            for (j=1;j<=n;j++) if (bytes(f[j]) && length(f[j])==17) fixed[tolower(f[j])]=1
          }
        }
        next
      }
      /^(duid|vendorclass|agent-info) / || $3 ~ /:/ { next }
      {
        address=ip($3)
        if (NF!=5 || $1 !~ /^[0-9]+$/ || $1+0>31536000 || address<0 ||
            !bytes($2) || length($2)!=17 || length($4)>255 ||
            ($5!="*" && (!bytes($5) || length($5)>764))) exit 1
        if (address<first || address>last || address==router || ($3 in reserved) || (tolower($2) in fixed)) next
        if (used[$3]++) exit 1
        if ($1!=0 && $1<=age) next
        printf "%.0f %s %s %s %s\n", ($1==0 ? 0 : $1-age), $2, $3, $4, $5
      }
      END { if (router<0 || !first || first<0 || last<first) exit 1 }
    ' "$work/scope" "$2"
}

read_snapshot() {
    [ -f "$saved" ] || return 1
    # Read through a single descriptor even if a save completes concurrently.
    { read -r expected && cat > "$work/body"; } < "$saved" || return 1
    [ "$(digest "$work/body")" = "$expected" ] || return 1
    { read -r format oldkey stamp && cat > "$work/old"; } < "$work/body" || return 1
    [ "$format" = m4v1 ] && [ "$oldkey" = "$key" ] || return 1
    case "$stamp" in ''|*[!0-9]*) return 1 ;; esac
}

# Allow new arrivals and timer changes, but check the original hardware
# address (or IAID), IP and client ID together throughout the handoff.
contains_assignments() {
    awk '
        $1 ~ /^[0-9]+$/ && NF >= 5 {
            id=$2 SUBSEP $3 SUBSEP $5
            if (FILENAME==ARGV[1]) need[id]=1
            else delete need[id]
        }
        END { for (id in need) exit 1 }
    ' "$1" "$2"
}

if [ "$mode" = restore ] || [ "$mode" = check ]; then
    read_snapshot || fail "No usable snapshot for this LAN. Check the checksum and DHCP configuration."
    if [ "$transfer" = 1 ]; then
        # Merlin blocks here after stopping the old daemon and before opening
        # the new lease file. Use the FINAL full table, not the filtered cache.
        old=/jffs/dnsmasq.leases
        [ ! -L "$handoff" ] && [ ! -L "$old" ] && [ -f "$old" ] &&
            [ "$(readlink "$live")" = "$old" ] || fail "Unexpected migration link."
        read -r previous owner < "$handoff/pid" || fail "No migration PID."
        case "$previous" in ''|*[!0-9]*|0*|1) fail "Bad migration PID." ;; esac
        case "$owner" in ''|*[!0-9]*|0*|1) fail "Bad installer PID." ;; esac
        [ -d "/proc/$owner" ] || fail "Installer no longer running. Leaving the link intact."
        # A stopped process can still be waiting for init to reap it. A
        # dropped-privilege daemon may also leave its own stale PID file.
        { grep -q '^State:.*Z' "/proc/$previous/status" 2>/dev/null || [ ! -d "/proc/$previous" ]; } &&
            { [ ! -s "$pidfile" ] || [ "$(cat "$pidfile")" = "$previous" ]; } ||
            fail "Main dnsmasq has not stopped. Leaving the link intact."
        dir=${live%/*}/.lease-transfer.$$
        mkdir "$dir" || fail "Cannot stage lease handoff in RAM."
        pending=$dir
        cp -p "$old" "$dir/new" && cmp -s "$dir/new" "$old" ||
            fail "Full lease copy failed. Leaving the link intact."
        contains_assignments "$handoff/before" "$dir/new" ||
            fail "Assignments changed during migration. Leaving the link intact."
        [ "$(readlink "$live")" = "$old" ] && mv -f "$dir/new" "$live" ||
            fail "Could not replace the original lease link."
        note "Copied the complete final lease table to RAM."
        exit 0
    fi
    now=$(clock) || exit 1
    age=0
    if [ "$stamp" -gt 0 ] && [ "$now" -ge "$stamp" ]; then
        age=$((now-stamp))
    else
        note "Clock not verified. Reusing saved lease durations without subtracting downtime."
    fi
    filter_rows "$age" "$work/old" > "$work/ready" || fail "Invalid snapshot rows."
    count=$(wc -l < "$work/ready")
    if [ "$mode" = check ]; then
        printf 'Valid snapshot. %s eligible dynamic IPv4 leases. Saved Unix time %s (0 if unsynced).\n' "$count" "$stamp"
        exit 0
    fi
    [ -s "$work/ready" ] || exit 0
    [ ! -e "$live" ] && [ ! -L "$live" ] || exit 0
    # Publish a complete file without replacing anything created in the meantime.
    dir=${live%/*}/.lease-restore.$$
    mkdir "$dir" || fail "Runtime lease directory unavailable."
    pending=$dir
    cp "$work/ready" "$dir/new" && ln "$dir/new" "$live" || fail "Could not seed empty RAM path."
    note "Restored dynamic IPv4 leases before dnsmasq startup. Count $count."
    exit 0
fi

exec 9>/var/run/merlin-lease-cache.lock
flock -n 9 || fail "Snapshot lock unavailable."
if [ "$mode" = seed ]; then
    [ "$(readlink "$live")" = /jffs/dnsmasq.leases ] && [ ! -L /jffs/dnsmasq.leases ] ||
        fail "Seed is only for the original guide's link."
else
    [ ! -L "$live" ] || fail "Live leases are linked. See migration instructions."
fi
[ -f "$live" ] || fail "Main lease table missing."
if [ "$mode" = seed ]; then
    filter_rows 0 "$live" >/dev/null || fail "Unexpected live lease format. No refresh requested."
fi
read -r pid < "$pidfile" || fail "No main dnsmasq PID."
case "$pid" in ''|*[!0-9]*|0*|1) fail "Invalid dnsmasq PID." ;; esac
[ "$(cat "/proc/$pid/comm")" = dnsmasq ] || fail "Main dnsmasq is not running."
# Same refresh that Merlin requests when opening the DHCP lease page, main PID only.
kill -USR2 "$pid" || fail "Lease refresh failed."
sleep 1
now=$(clock) || exit 1
cp "$live" "$work/raw" || fail "Cannot read RAM leases."
sleep 1
cmp -s "$live" "$work/raw" && [ "$(cat "$pidfile")" = "$pid" ] &&
    [ "$(scope)" = "$key" ] || fail "Leases or settings changed during capture. Retry later."
if [ -f "$handoff/pid" ]; then
    contains_assignments /jffs/dnsmasq.leases "$work/raw" ||
        fail "Some assignments changed during restart. Initial snapshot retained."
fi
filter_rows 0 "$work/raw" > "$work/filtered" || fail "Unexpected lease format. Previous snapshot retained."
sort "$work/filtered" > "$work/rows" || fail "Cannot sort leases."

# Skip countdown-only changes. Refresh nonempty snapshots every six hours
# if synchronized, since the next boot may have no clock. Manual saves
# always capture current durations, even when no assignments changed.
if [ "$mode" = auto ] && read_snapshot && awk -v a="$stamp" -v b="$now" '
    BEGIN { if ((a==0)!=(b==0)) exit 1 }
    FILENAME==ARGV[1] { old[$3]=$0; n++; next }
    {
      if (b<a || b-a>=21600) exit 1
      if (!($3 in old)) exit 1
      split(old[$3],r)
      if (r[2]!=$2 || r[4]!=$4 || r[5]!=$5 || (r[1]==0)!=($1==0)) exit 1
      d=(r[1]+a)-($1+b)
      if ($1 && a && (d>90 || d< -90)) exit 1
      n--
    }
    END { if (n) exit 1 }
' "$work/old" "$work/rows"; then
    echo "Snapshot unchanged."
    exit 0
fi

{ printf 'm4v1 %s %s\n' "$key" "$now" && cat "$work/rows"; } > "$work/body" ||
    fail "Cannot assemble snapshot."
hash=$(digest "$work/body") || fail "Cannot checksum snapshot."
{ echo "$hash" && cat "$work/body"; } > "$work/image" || fail "Cannot stage snapshot."
mkdir -p "$store" || fail "JFFS unavailable."
dir=$store/.stage.$$
mkdir "$dir" || fail "Cannot stage on JFFS."
pending=$dir
cp "$work/image" "$dir/new" && cmp -s "$dir/new" "$work/image" &&
    sync && mv -f "$dir/new" "$saved" && sync || fail "Could not commit snapshot. Run check."
printf 'Saved dynamic IPv4 leases. Count %s.\n' "$(wc -l < "$work/rows")"
