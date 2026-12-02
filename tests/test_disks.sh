#!/usr/bin/env bash
# tests/test_disks.sh — tests for the disk-discovery block of ips1_agent.sh
#
# The code under test is pure parsing plus two thin system calls, so the whole
# suite runs in userspace with no network, no root and no real disks: lsblk/df
# input is fed in as text, and df/timeout are replaced with stub scripts found
# earlier in PATH.
#
# The functions live between the "disk discovery (begin/end)" markers in
# ips1_agent.sh; that block is extracted with sed and sourced — sourcing the
# whole agent would make it try to enroll.
#
# Run: bash tests/test_disks.sh   (exits non-zero if any case fails)

set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
AGENT="$ROOT/ips1_agent.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
SKIP=0

pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP %s (%s)\n' "$1" "$2"; }

# assert_eq NAME EXPECTED ACTUAL
assert_eq() {
	if [ "$2" = "$3" ]; then
		pass "$1"
	else
		fail "$1: expected [$2], got [$3]"
	fi
}

# ---- extract and source the code under test ---------------------------------

if ! sed -n '/# --- disk discovery (begin) ---/,/# --- disk discovery (end) ---/p' \
		"$AGENT" > "$WORK/block.sh" 2>/dev/null || [ ! -s "$WORK/block.sh" ]; then
	fail "extract the disk-discovery block from ips1_agent.sh"
	printf '\npassed: %d  failed: %d  skipped: %d\n' "$PASS" "$FAIL" "$SKIP"
	exit 1
fi
# shellcheck disable=SC1090 # extracted on purpose, never the whole agent
if ! source "$WORK/block.sh"; then
	fail "source the extracted disk-discovery block"
	printf '\npassed: %d  failed: %d  skipped: %d\n' "$PASS" "$FAIL" "$SKIP"
	exit 1
fi

# ---- lp_tag_escape ----------------------------------------------------------

echo '== lp_tag_escape =='

assert_eq 'lp_tag_escape: comma, space and equals are escaped' \
	'a\,b\ c\=d' "$(lp_tag_escape 'a,b c=d')"

# lp_tag_escape must refuse an unsafe value: return 1 and print nothing
refuses() { # NAME VALUE
	local out rc
	out=$(lp_tag_escape "$2" 2>/dev/null)
	rc=$?
	if [ "$rc" -eq 1 ] && [ -z "$out" ]; then
		pass "$1"
	else
		fail "$1: rc=$rc, output=[$out]"
	fi
}

refuses 'lp_tag_escape: empty value is rejected' ''
refuses 'lp_tag_escape: backslash is rejected' 'a\b'
refuses 'lp_tag_escape: tab is rejected' $'a\tb'
refuses 'lp_tag_escape: newline is rejected' $'a\nb'
refuses 'lp_tag_escape: other control character is rejected' $'a\x01b'
refuses 'lp_tag_escape: DEL is rejected' $'a\x7fb'

# ---- df_rows ----------------------------------------------------------------

echo '== df_rows =='

# header only -> nothing
rows=$(df_rows <<'EOF'
Filesystem     Type  1024-blocks      Used Available Capacity Mounted on
EOF
)
assert_eq 'df_rows: header line is skipped' '' "$rows"

# a second header mid-stream is skipped too
rows=$(df_rows <<'EOF'
Filesystem     Type  1024-blocks      Used Available Capacity Mounted on
/dev/sda1      ext4       1000         400       600      40% /
Filesystem     Type  1024-blocks      Used Available Capacity Mounted on
/dev/sda2      ext4       2000        1000      1000      50% /home
EOF
)
assert_eq 'df_rows: second header mid-stream is skipped' \
	$'/\text4\t1000\t400\t600\t/dev/sda1\n/home\text4\t2000\t1000\t1000\t/dev/sda2' "$rows"

rows=$(df_rows <<'EOF'
/dev/sdb1      ext4       2000        1000      1000      50% /mnt/my dir
EOF
)
assert_eq 'df_rows: mountpoint with one internal space is preserved' \
	$'/mnt/my dir\text4\t2000\t1000\t1000\t/dev/sdb1' "$rows"

rows=$(df_rows <<'EOF'
/dev/sdb2      ext4       2000        1000      1000      50% /mnt/a  b
EOF
)
assert_eq 'df_rows: mountpoint with multiple internal spaces is preserved' \
	$'/mnt/a  b\text4\t2000\t1000\t1000\t/dev/sdb2' "$rows"

# btrfs/zfs report "-" for inode counts; those rows must not pass through
rows=$(df_rows <<'EOF'
/dev/sda2      btrfs         -           -         -       - /mnt/vol
tank           zfs           -           -         -       - /tank
/dev/sda3      ext4       3000         100      2900       5% /var
EOF
)
assert_eq 'df_rows: btrfs/zfs "-" inode rows are skipped' \
	$'/var\text4\t3000\t100\t2900\t/dev/sda3' "$rows"

rows=$(df_rows <<'EOF'
tmpfs          tmpfs     999999           0    999999       0% /run
devtmpfs    devtmpfs     999999           0    999999       0% /dev
/dev/sda4      ext4       4000        1000      3000      25% /opt
EOF
)
assert_eq 'df_rows: tmpfs/devtmpfs rows are skipped' \
	$'/opt\text4\t4000\t1000\t3000\t/dev/sda4' "$rows"

# a backslash in the mountpoint cannot be tag-escaped, so the row is dropped
rows=$(df_rows <<'EOF'
/dev/sdc1      ext4         10           5         5      50% /mnt\o
/dev/sdc2      ext4         20          10        10      50% /ok
EOF
)
assert_eq 'df_rows: mountpoint with a backslash is skipped' \
	$'/ok\text4\t20\t10\t10\t/dev/sdc2' "$rows"

# df -P never wraps a long source; the parser must keep it on one row
rows=$(df_rows <<'EOF'
/dev/mapper/vg_a-very--long--name-lv0001 ext4 900000 1 899999 1% /var/lib/data
EOF
)
assert_eq 'df_rows: long /dev/mapper source stays on one row' \
	$'/var/lib/data\text4\t900000\t1\t899999\t/dev/mapper/vg_a-very--long--name-lv0001' "$rows"

# output layout: mountpoint, fstype, size, used, avail, source (6th column)
rows=$(df_rows <<'EOF'
/dev/sdd1      ext4          7           3         4      57% /data
EOF
)
assert_eq 'df_rows: source is the 6th output column' \
	'/dev/sdd1' "$(printf '%s\n' "$rows" | awk -F'\t' '{print $6}')"
assert_eq 'df_rows: row has 6 tab-separated columns' \
	'6' "$(printf '%s\n' "$rows" | awk -F'\t' '{print NF}')"

# df -TiP has the same shape with different numbers and a different header
rows=$(df_rows <<'EOF'
Filesystem Type Inodes IUsed IFree IUse% Mounted on
/dev/sda1      ext4     655360    100000    555360     16% /
EOF
)
assert_eq 'df_rows: df -TiP shaped input is parsed' \
	$'/\text4\t655360\t100000\t555360\t/dev/sda1' "$rows"

# ---- block_devices ----------------------------------------------------------

echo '== block_devices =='

out=$(block_devices <<'EOF'
KNAME="vdb" PKNAME="" TYPE="disk" SIZE="1073741824" FSTYPE="" LABEL="" MOUNTPOINT=""
EOF
)
rc=$?
assert_eq 'block_devices: unformatted unmounted volume -> false false 0' \
	'vdb 1073741824 false false 0' "$out"
assert_eq 'block_devices: reports a reportable disk with rc 0' '0' "$rc"

out=$(block_devices <<'EOF'
KNAME="vdc" PKNAME="" TYPE="disk" SIZE="2147483648" FSTYPE="ext4" LABEL="" MOUNTPOINT=""
EOF
)
assert_eq 'block_devices: whole-disk filesystem, unmounted -> false true 0' \
	'vdc 2147483648 false true 0' "$out"

out=$(block_devices <<'EOF'
KNAME="vdc" PKNAME="" TYPE="disk" SIZE="2147483648" FSTYPE="ext4" LABEL="" MOUNTPOINT="/data"
EOF
)
assert_eq 'block_devices: whole-disk filesystem, mounted -> true true 0' \
	'vdc 2147483648 true true 0' "$out"

out=$(block_devices <<'EOF'
KNAME="sda" PKNAME="" TYPE="disk" SIZE="107374182400" FSTYPE="" LABEL="" MOUNTPOINT=""
KNAME="sda1" PKNAME="sda" TYPE="part" SIZE="104857600" FSTYPE="ext4" LABEL="" MOUNTPOINT="/boot"
KNAME="sda2" PKNAME="sda" TYPE="part" SIZE="100638724096" FSTYPE="LVM2_member" LABEL="" MOUNTPOINT=""
EOF
)
assert_eq 'block_devices: partitioned root disk counts partitions' \
	'sda 107374182400 true true 2' "$out"

out=$(block_devices <<'EOF'
KNAME="sdb" PKNAME="" TYPE="disk" SIZE="53687091200" FSTYPE="" LABEL="" MOUNTPOINT=""
KNAME="sdb1" PKNAME="sdb" TYPE="part" SIZE="53542246400" FSTYPE="LVM2_member" LABEL="" MOUNTPOINT=""
KNAME="dm-0" PKNAME="sdb1" TYPE="lvm" SIZE="53542246400" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/data"
EOF
)
assert_eq 'block_devices: LVM chain (disk -> part -> dm-0) marks the disk mounted' \
	'sdb 53687091200 true true 1' "$out"

# lsblk lists md0 once per parent; both member disks must be marked mounted
out=$(block_devices <<'EOF'
KNAME="md0" PKNAME="sdc" TYPE="raid1" SIZE="10737418240" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/md"
KNAME="md0" PKNAME="sdd" TYPE="raid1" SIZE="10737418240" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/md"
KNAME="sdc" PKNAME="" TYPE="disk" SIZE="10737418240" FSTYPE="" LABEL="" MOUNTPOINT=""
KNAME="sdd" PKNAME="" TYPE="disk" SIZE="10737418240" FSTYPE="" LABEL="" MOUNTPOINT=""
EOF
)
assert_eq 'block_devices: md RAID marks BOTH member disks mounted' \
	$'sdc 10737418240 true true 0\nsdd 10737418240 true true 0' "$out"

out=$(block_devices <<'EOF'
KNAME="sde" PKNAME="" TYPE="disk" SIZE="10737418240" FSTYPE="" LABEL="" MOUNTPOINT=""
KNAME="sde1" PKNAME="sde" TYPE="part" SIZE="10726932480" FSTYPE="swap" LABEL="" MOUNTPOINT="[SWAP]"
EOF
)
assert_eq 'block_devices: swap partition [SWAP] counts as mounted' \
	'sde 10737418240 true true 1' "$out"

# OpenStack config drives: excluded by LABEL config-2 in any case, or iso9660
out=$(block_devices <<'EOF'
KNAME="vdd" PKNAME="" TYPE="disk" SIZE="104857600" FSTYPE="iso9660" LABEL="config-2" MOUNTPOINT=""
KNAME="vde" PKNAME="" TYPE="disk" SIZE="104857600" FSTYPE="iso9660" LABEL="CONFIG-2" MOUNTPOINT=""
KNAME="vdf" PKNAME="" TYPE="disk" SIZE="104857600" FSTYPE="vfat" LABEL="Config-2" MOUNTPOINT=""
KNAME="vdg" PKNAME="" TYPE="disk" SIZE="104857600" FSTYPE="iso9660" LABEL="backup" MOUNTPOINT="/mnt/cfg"
EOF
)
assert_eq 'block_devices: config drive excluded by LABEL CONFIG-2 (any case) and by iso9660' \
	'' "$out"

out=$(block_devices <<'EOF'
KNAME="loop0" PKNAME="" TYPE="disk" SIZE="104857600" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/loop"
KNAME="sr0" PKNAME="" TYPE="disk" SIZE="1073741824" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/sr"
KNAME="zram0" PKNAME="" TYPE="disk" SIZE="1073741824" FSTYPE="" LABEL="" MOUNTPOINT=""
KNAME="nbd0" PKNAME="" TYPE="disk" SIZE="1073741824" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/nbd"
KNAME="vdh" PKNAME="" TYPE="disk" SIZE="1073741824" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/real"
EOF
)
assert_eq 'block_devices: loop/sr/zram/nbd excluded, real disk kept' \
	'vdh 1073741824 true true 0' "$out"

out=$(block_devices <<'EOF'
KNAME="vdz" PKNAME="" TYPE="disk" SIZE="0" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/z"
EOF
)
assert_eq 'block_devices: SIZE 0 excluded' '' "$out"

out=$(block_devices <<'EOF'
KNAME="vda" PKNAME="" TYPE="disk" SIZE="1000" FSTYPE="" LABEL="" MOUNTPOINT=""
KNAME="sda" PKNAME="" TYPE="disk" SIZE="2000" FSTYPE="" LABEL="" MOUNTPOINT=""
KNAME="vdb" PKNAME="" TYPE="disk" SIZE="3000" FSTYPE="" LABEL="" MOUNTPOINT=""
EOF
)
assert_eq 'block_devices: output is sorted by kname' \
	$'sda 2000 false false 0\nvda 1000 false false 0\nvdb 3000 false false 0' "$out"

# lsblk too old to show PKNAME: nothing can be attributed
out=$(block_devices <<'EOF'
KNAME="sda" TYPE="disk" SIZE="1073741824" FSTYPE="ext4" LABEL="" MOUNTPOINT="/"
EOF
)
rc=$?
assert_eq 'block_devices: input without PKNAME returns 1' '1' "$rc"
assert_eq 'block_devices: input without PKNAME prints nothing' '' "$out"

out=$(block_devices </dev/null)
assert_eq 'block_devices: empty input produces no lines' '' "$out"

# ---- mount_kname ------------------------------------------------------------

echo '== mount_kname =='

PAIRS_ROOT='KNAME="sda1" PKNAME="sda" TYPE="part" SIZE="1" FSTYPE="ext4" LABEL="" MOUNTPOINT="/"'

# a /dev/* symlink to a real block device resolves through readlink. Use an
# existing stable symlink (/dev/disk/by-uuid, /dev/disk/by-path); the test
# never writes to /dev.
dev=''
for c in /dev/disk/by-uuid/* /dev/disk/by-path/*; do
	if [ -L "$c" ]; then
		real=$(readlink -f "$c" 2>/dev/null)
		if [ -n "$real" ] && [ -b "$real" ]; then
			dev=$c
			break
		fi
	fi
done
if [ -z "$dev" ]; then
	skip 'mount_kname: /dev/* symlink resolves to the real device' \
		'no /dev/disk/by-uuid or /dev/disk/by-path link to a block device on this machine'
else
	real=$(readlink -f "$dev")
	out=$(mount_kname "$dev" "/" "$PAIRS_ROOT")
	assert_eq 'mount_kname: /dev/* symlink to a real block device is resolved' \
		"${real##*/}" "$out"
fi

if [ -b /dev/root ]; then
	skip 'mount_kname: non-existent /dev/root falls back to lsblk KNAME' \
		'this machine has a real /dev/root'
else
	out=$(mount_kname /dev/root / "$PAIRS_ROOT")
	assert_eq 'mount_kname: non-existent /dev/root falls back to the lsblk KNAME by mountpoint' \
		'sda1' "$out"
fi

# lsblk -P escapes unsafe characters as \xHH; \x20 is a space
PAIRS_HEX='KNAME="dm-1" PKNAME="dm-0" TYPE="lvm" SIZE="1" FSTYPE="ext4" LABEL="" MOUNTPOINT="/mnt/my\x20dir"'
out=$(mount_kname 'server:/export' '/mnt/my dir' "$PAIRS_HEX")
assert_eq 'mount_kname: lsblk \x20 mountpoint matches a mountpoint containing a space' \
	'dm-1' "$out"

out=$(mount_kname 'server:/export' '/no/such/mount' "$PAIRS_ROOT")
assert_eq 'mount_kname: no match prints nothing' '' "$out"

# ---- collect_df -------------------------------------------------------------

echo '== collect_df =='

# Stub df and timeout in a temp dir placed earlier in PATH. The local call
# (the one holding -l) succeeds; the network call fails or hangs per
# DF_NET_MODE. Every invocation is logged so the test can check the args.
STUBS="$WORK/stubs"
mkdir -p "$STUBS"
DF_LOG="$WORK/df.log"
export DF_LOG # the stub df runs as a separate process

cat > "$STUBS/timeout" <<'STUB'
#!/bin/bash
# stub timeout: kill the command after $1 seconds if it is still running.
# The watchdog's own sleep is reaped too, so nothing outlives the call.
dur=$1
shift
"$@" &
pid=$!
( sleep "$dur" && kill -9 "$pid" ) >/dev/null 2>&1 &
watchdog=$!
wait "$pid"
rc=$?
kill "$watchdog" 2>/dev/null
pkill -P "$watchdog" 2>/dev/null
wait 2>/dev/null
exit $rc
STUB

cat > "$STUBS/df" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$DF_LOG"
for a in "$@"; do
	if [ "$a" = "-l" ]; then
		printf '%s\n' "/dev/sda1 ext4 1000 400 600 40% /"
		exit 0
	fi
done
case "${DF_NET_MODE:-fail}" in
	# exec so the stub timeout's kill terminates the sleep itself and no
	# orphaned child is left behind
	hang) exec sleep 30 ;;
esac
echo "df: /mnt/nfs: Stale file handle" >&2
exit 1
STUB
chmod +x "$STUBS/timeout" "$STUBS/df"

collect_df_run() { # sets RUN_OUT to `collect_df -TPB1 | df_rows` with the stubs
	rm -f "$DF_LOG"
	local saved_path=$PATH
	PATH="$STUBS:$PATH"
	RUN_OUT=$(collect_df -TPB1 | df_rows)
	PATH=$saved_path
}

# args_has "arg list" ARG — true when ARG appears as a whole word
args_has() {
	local a
	for a in $1; do
		[ "$a" = "$2" ] && return 0
	done
	return 1
}

export DF_NET_MODE=fail
collect_df_run
assert_eq 'collect_df: local rows still come out when the network df call fails' \
	$'/\text4\t1000\t400\t600\t/dev/sda1' "$RUN_OUT"

# inspect the logged df invocations: local must pass -l, the network must not
local_ok=0
net_ok=0
while IFS= read -r inv; do
	[ -n "$inv" ] || continue
	if args_has "$inv" -l; then
		local_ok=$((local_ok + 1))
		if args_has "$inv" -TPB1 && args_has "$inv" -x && args_has "$inv" tmpfs \
			&& args_has "$inv" devtmpfs; then
			pass "collect_df: local df args are -l + passthrough + -x tmpfs -x devtmpfs [$inv]"
		else
			fail "collect_df: unexpected local df args [$inv]"
		fi
	else
		net_ok=$((net_ok + 1))
		if args_has "$inv" -t && args_has "$inv" nfs; then
			pass "collect_df: network df args select network filesystems, no -l [$inv]"
		else
			fail "collect_df: unexpected network df args [$inv]"
		fi
	fi
done < "$DF_LOG"
[ "$local_ok" -ge 1 ] \
	&& pass 'collect_df: the local call passes -l' \
	|| fail 'collect_df: the local call passes -l'
[ "$net_ok" -ge 1 ] \
	&& pass 'collect_df: the network call does not pass -l' \
	|| fail 'collect_df: the network call does not pass -l'

# a hung network df (killed by the stubbed timeout) must not take the local
# rows with it
export DF_NET_MODE=hang
collect_df_run
assert_eq 'collect_df: local rows still come out when the network df call hangs' \
	$'/\text4\t1000\t400\t600\t/dev/sda1' "$RUN_OUT"

# ---- static checks ----------------------------------------------------------

echo '== static checks =='

if bash -n "$AGENT" 2> "$WORK/syntax.err"; then
	pass 'bash -n ips1_agent.sh passes'
else
	fail "bash -n ips1_agent.sh: $(cat "$WORK/syntax.err")"
fi

if grep -Eq 'disk_device,[^" ]* size_bytes=\$\{[A-Za-z_]+\}i,mounted=\$[A-Za-z_]+,formatted=\$[A-Za-z_]+,partitions=\$\{[A-Za-z_]+\}i \$TIMESTAMP"' "$AGENT"; then
	pass 'disk_device line-protocol field set is exactly size_bytes/mounted/formatted/partitions'
else
	fail 'disk_device line-protocol field set is not exactly size_bytes=...i,mounted=...,formatted=...,partitions=...i'
fi

# ---- summary ----------------------------------------------------------------

printf '\npassed: %d  failed: %d  skipped: %d\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
	exit 1
fi
exit 0
