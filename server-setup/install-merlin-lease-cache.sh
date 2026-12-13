#!/bin/sh
# Asuswrt-Merlin main LAN. Run with the matching merlin-lease-cache.sh
# beside this file. Do not source this installer.
set -eu
umask 077
export LC_ALL=C
export PATH=/sbin:/bin:/usr/sbin:/usr/bin
scripts=/jffs/scripts
live=/var/lib/misc/dnsmasq.leases
old=/jffs/dnsmasq.leases
store=/jffs/merlin-lease-cache
snap=$store/ipv4.snapshot
handoff=/var/run/merlin-lease-handoff
pidfile=/var/run/dnsmasq.pid
src=$(dirname "$0")/merlin-lease-cache.sh
helper=$scripts/merlin-lease-cache.sh
runtime=/tmp/merlin-lease-install.$$
tag=HomelabLeases
job="*/5 * * * * sh $helper auto"
restore="sh $helper restore || :"
schedule="cru a $tag \"$job\""
names="merlin-lease-cache.sh services-start dnsmasq.postconf"
backup=
armed=0
changed=0
added_job=0
strategy=save

fail() { echo "Stopped. $*" >&2; exit 1; }
# Merlin's ash omits the optional command builtin. Check the firmware
# directories directly, including symlinks to BusyBox and rc applets.
has_tool() {
    for bin in /sbin /bin /usr/sbin /usr/bin; do
        if [ -f "$bin/$1" ] && [ -x "$bin/$1" ]; then return 0; fi
    done
    return 1
}
regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
legacy() { [ "$(readlink "$live" 2>/dev/null)" = "$old" ] && regular "$old"; }
daemon_pid() {
    read -r p < "$pidfile" || return 1
    case "$p" in ''|*[!0-9]*|0*|1) return 1 ;; esac
    [ "$(cat "/proc/$p/comm" 2>/dev/null)" = dnsmasq ] || return 1
    printf '%s\n' "$p"
}
job_state() {
    # Merlin can return success for an absent crontab.
    table=/var/spool/cron/crontabs/$(nvram get http_username)
    if ! cru l > "$runtime/jobs"; then
        absent "$table" || return 1
    fi
    if ! absent "$table"; then
        regular "$table" && cmp -s "$runtime/jobs" "$table" || return 1
    fi
    awk -v mark="#$tag#" -v expected="$job #$tag#" '
        index($0,mark) || index($0,"merlin-lease-cache.sh") {
            if ($0 != expected || ++count>1) bad=1
        }
        END { if (bad) exit 1; print count+0 }
    ' "$runtime/jobs"
}
verify_pairs() {
    awk '
        $1 ~ /^[0-9]+$/ && NF>=5 {
            id=$2 SUBSEP $3 SUBSEP $5
            if (FILENAME==ARGV[1]) { need[id]=1; n++ }
            else delete need[id]
        }
        END {
            for (id in need) missing++
            if (missing) {
                print missing " previous assignment(s) no longer match."
                exit 1
            }
            print "Verified " (n+0) " original address assignment(s)."
        }
    ' "$1" "$2"
}
# Never undo a completed handoff. The new RAM file may already contain
# assignments newer than the retained flash copy.
rollback() {
    echo "Restoring the previous hooks." >&2
    if [ "$added_job" = 1 ] && [ "$(job_state)" = 1 ]; then cru d "$tag"; fi
    for name in dnsmasq.postconf services-start merlin-lease-cache.sh; do
        dest=$scripts/$name
        [ -f "$runtime/put.$name" ] || continue
        if ! regular "$dest" || ! cmp -s "$dest" "$runtime/$name"; then
            echo "Skipped a concurrent change to $dest. Inspect the backup." >&2
        elif regular "$backup/$name"; then
            cp -p "$backup/$name" "$backup/undo.$name" &&
                mv -f "$backup/undo.$name" "$dest" || echo "Restore $name from $backup." >&2
        else
            # Move aside only a file we created during this attempt.
            mv "$dest" "$backup/unused.$name" || echo "Inspect $dest." >&2
        fi
    done
}
finish() {
    rc=$?
    trap - 0 HUP INT TERM
    set +e
    if [ "$armed" = 1 ]; then
        rm -f "$handoff/pid" "$handoff/before"
        rmdir "$handoff"
    fi
    if [ "$rc" != 0 ]; then
        if [ "$changed" = 1 ]; then
            if [ "$strategy" = save ] || legacy; then
                rollback
            else
                echo "The live path changed. Kept the current leases and hooks. Inspect before retrying." >&2
            fi
        fi
        [ -z "$backup" ] || echo "Retained backup directory: $backup" >&2
    fi
    rm -f "$runtime"/*
    rmdir "$runtime"
    exit "$rc"
}

# Edit only standalone, recognized commands. Refuse ambiguous references.
# Keep the position of an existing command and all other shell lines.
build_hook() {
    kind=$1
    line=$2
    input=$runtime/original.$kind
    if regular "$scripts/$kind"; then
        [ -x "$scripts/$kind" ] || fail "Existing $kind is disabled. Review it before enabling it."
        cp -p "$scripts/$kind" "$input"
        sh -n "$input" || fail "Existing $kind has a syntax error."
    else
        printf '#!/bin/sh\n' > "$input"
    fi
    awk -v kind="$kind" -v line="$line" -v src="$old" -v dest="$live" '
        function stop() { bad=1; exit 1 }
        {
            if (index($0,"\r")) stop()
            rows[NR]=$0
            if (NR==1 && $0 !~ /^#![ \t]*\/bin\/(a)?sh([ \t].*)?$/) stop()
            s=$0
            sub(/^[ \t]+/,"",s)
            if (s ~ /^#/ || !length(s)) next
            last=NR
            sub(/[ \t]+#.*/,"",s)
            sub(/[ \t]+$/,"",s)
            if (s==line) { if (at) stop(); at=NR; next }
            condensed=s
            gsub(/[ \t]+/," ",condensed)
            if (kind=="dnsmasq.postconf" && (condensed=="ln -sf " src " " dest || condensed=="ln -fs " src " " dest)) {
                if (at) stop()
                at=NR; rows[NR]=line; next
            }
            if (s ~ /merlin-lease-cache|HomelabLeases|dnsmasq[.]leases|dhcp-leasefile|leasefile-ro/) stop()
            if (s ~ /^(exit|return|exec)([ \t]|$)/ && !early) early=NR
        }
        END {
            if (bad || !NR) exit 1
            if (!at) {
                if (kind=="services-start") insert=2
                else if (!early) insert=NR+1
                else if (early==last && rows[early] ~ /^exit([ \t]+0)?[ \t]*$/) insert=early
                else exit 1
            } else if (early && early<at) exit 1
            for (i=1;i<=NR+1;i++) {
                if (i==insert) print line
                if (i<=NR) print rows[i]
            }
        }
    ' "$input" > "$runtime/$kind" || fail "Review the nonstandard or conflicting $kind hook. No hooks changed."
    sh -n "$runtime/$kind" || fail "Generated $kind failed the shell syntax check."
}

for cmd in nvram cru flock awk cmp readlink service md5sum df sort sync; do
    has_tool "$cmd" || fail "Cannot find an executable $cmd in $PATH."
done
awk '/^Uid:/ && $3=="0" { root=1 } END { if (!root) exit 1 }' /proc/self/status ||
    fail "Use the router administrator SSH account."
[ "$(nvram get jffs2_scripts)" = 1 ] || fail "Enable JFFS custom scripts and configs under Administration > System."
awk '$2=="/jffs" && $4 ~ /(^|,)rw(,|$)/ { ok=1 } END { if (!ok) exit 1 }' /proc/mounts ||
    fail "A writable /jffs mount is required."
regular "$src" && sh -n "$src" || fail "Missing or invalid companion merlin-lease-cache.sh."
exec 8>/var/run/merlin-lease-install.lock
flock -n 8 || fail "Another installer is active."
mkdir "$runtime" || fail "Cannot create private workspace."
trap finish 0
trap 'exit 1' HUP INT TERM
for path in "$scripts" "$store"; do
    absent "$path" || { [ -d "$path" ] && [ ! -L "$path" ]; } || fail "Unexpected directory or link: $path"
done
for path in "$helper" "$scripts/dnsmasq.postconf" "$scripts/services-start" "$snap"; do
    absent "$path" || regular "$path" || fail "Unexpected file or link: $path"
done
absent "$handoff" || fail "A previous handoff marker remains. Inspect $handoff first."
if [ -L "$live" ]; then
    legacy || fail "The live link is broken, chained or managed by a different setup."
    strategy=seed
    source_table=$old
    echo "Found the original /jffs/dnsmasq.leases link."
elif regular "$live"; then
    source_table=$live
    echo "Found an existing RAM lease file. No service restart needed."
else
    fail "No active main LAN lease file. Confirm the router is serving DHCP."
fi
first_pid=$(daemon_pid) || fail "Main dnsmasq is not running."
if regular "$helper" && ! cmp -s "$helper" "$src"; then
    # Accept the first published helper, never replace an unknown edit.
    digest=$(openssl dgst -sha256 < "$helper") || fail "Cannot identify existing helper."
    [ "${digest##* }" = 8a408c87f6abeff4f55db72edd086d8c1467a3ba1d8cde19cccf38ee0af06585 ] ||
        fail "Unknown existing helper. Inspect $helper first."
fi
was_job=$(job_state) || fail "Conflicting cron entry or unreadable crontab."
build_hook dnsmasq.postconf "$restore"
build_hook services-start "$schedule"
cp "$src" "$runtime/merlin-lease-cache.sh"
same=1
for name in $names; do
    dest=$scripts/$name
    if ! regular "$dest" || ! cmp -s "$runtime/$name" "$dest" || [ ! -x "$dest" ]; then same=0; fi
done
if [ "$same" = 1 ] && [ "$strategy" = save ]; then
    sh "$helper" auto
    sh "$helper" check
    if [ "$was_job" = 0 ]; then cru a "$tag" "$job"; fi
    [ "$(job_state)" = 1 ] || fail "Could not verify the cron job."
    echo "Already installed. Verified the RAM setup and one five-minute job."
    exit 0
fi

# Allow room for both generations, staged scripts and a complete raw backup.
size=$(wc -c < "$source_table")
free=$(df -k /jffs | awk '$NF=="/jffs" { print $(NF-2) }')
case "$free" in ''|*[!0-9]*) fail "Cannot measure JFFS free space." ;; esac
[ "$free" -gt $((size*5/1024+128)) ] || fail "Insufficient free space on JFFS."
mkdir -p "$scripts" "$store"
dir=$store/backup-$(date +%Y%m%d-%H%M%S)-$$
mkdir "$dir"
backup=$dir
echo "Private backup: $backup"
for name in $names; do
    dest=$scripts/$name
    if regular "$dest"; then cp -p "$dest" "$backup/$name"; fi
    if [ "$name" != merlin-lease-cache.sh ] && regular "$dest"; then
        cmp -s "$dest" "$runtime/original.$name" || fail "Hook changed during setup."
        cp -p "$dest" "$backup/new.$name"
    fi
    cat "$runtime/$name" > "$backup/new.$name"
    chmod u+x "$backup/new.$name"
    cmp -s "$runtime/$name" "$backup/new.$name" && sh -n "$backup/new.$name" ||
        fail "Failed to stage $name."
done
if regular "$snap"; then cp -p "$snap" "$backup/ipv4.snapshot"; fi
cp "$source_table" "$backup/dnsmasq.leases"
sleep 1
cmp -s "$source_table" "$backup/dnsmasq.leases" || fail "The lease table changed during backup. Retry when quiet."
sync
sh "$src" "$strategy"
sh "$src" check
verify_pairs "$backup/dnsmasq.leases" "$live" || fail "Client list changed. Kept the existing hooks."
[ "$(daemon_pid)" = "$first_pid" ] || fail "dnsmasq restarted during setup."
[ "$(job_state)" = "$was_job" ] || fail "Cron changed during setup."
if [ "$strategy" = seed ]; then
    legacy || fail "Original link changed during setup."
    mkdir "$handoff"
    armed=1
    cp "$backup/dnsmasq.leases" "$handoff/before"
    printf '%s %s\n' "$first_pid" "$$" > "$handoff/pid"
fi
changed=1
for name in $names; do
    dest=$scripts/$name
    if regular "$backup/$name"; then
        regular "$dest" && cmp -s "$dest" "$backup/$name" || fail "$name changed during setup."
    else
        absent "$dest" || fail "$name appeared during setup."
    fi
    mv -f "$backup/new.$name" "$dest"
    : > "$runtime/put.$name"
done
if [ "$was_job" = 0 ]; then
    added_job=1
    cru a "$tag" "$job"
fi
[ "$(job_state)" = 1 ] || fail "Could not verify the scheduled job."
sync
if [ "$strategy" = seed ]; then
    echo "Restarting dnsmasq once. DNS and DHCP may pause briefly."
    service restart_dnsmasq || echo "Checking whether the requested restart completed." >&2
    tries=0
    while [ "$tries" -lt 45 ]; do
        current=$(daemon_pid 2>/dev/null || :)
        if [ -n "$current" ] && [ "$current" != "$first_pid" ]; then break; fi
        tries=$((tries+1))
        sleep 1
    done
    [ -n "$current" ] && [ "$current" != "$first_pid" ] || fail "Could not confirm a new dnsmasq PID. Check the router log."
    regular "$live" || fail "The handoff did not run. Check the lease-cache log."
    sleep 1
    [ "$(daemon_pid)" = "$current" ] || fail "The new daemon did not stay up. Check the router log."
    sh "$helper" save
    sh "$helper" check
    verify_pairs "$old" "$live" || fail "Some final assignments changed. Inspect the retained files."
fi
regular "$live" && verify_pairs "$backup/dnsmasq.leases" "$live" ||
    fail "The final table changed. Inspect the retained files."
[ "$(job_state)" = 1 ] || fail "The scheduled job changed."
echo "Success. Verified RAM leases, snapshot and one five-minute job. No router reboot required."
if [ "$strategy" = seed ]; then echo "Original file retained at $old."; fi
