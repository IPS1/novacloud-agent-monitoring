#!/bin/bash
#
#
#	IPS1 Server Monitoring Agent - Install Script
#	Copyright 2025 - 2026 @  IPS1
#	For support, please open a ticket on our website https://www.ipserverone.com/
#
#
#		DISCLAIMER OF WARRANTY
#
#	The Software is provided "AS IS" and "WITH ALL FAULTS," without warranty of any kind, 
#	including without limitation the warranties of merchantability, fitness for a particular purpose and non-infringement. 
#	IPS1 makes no warranty that the Software is free of defects or is suitable for any particular purpose. 
#	In no event shall IPS1 be responsible for loss or damages arising from the installation or use of the Software, 
#	including but not limited to any indirect, punitive, special, incidental or consequential damages of any character including, 
#	without limitation, damages for loss of goodwill, work stoppage, computer failure or malfunction, or any and all other commercial damages or losses. 
#	The entire risk as to the quality and performance of the Software is borne by you, the user.
#
#

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

GITHUB_REPO="${IPS1_GITHUB_REPO:-IPS1/novacloud-agent-monitoring}"
BRANCH="${IPS1_AGENT_BRANCH:-main}"
INSTALL_DIR="${IPS1_INSTALL_DIR:-/etc/ips1}"
# What the unprivileged ips1 user may write (lock, debug log, pending gateway URL).
STATE_DIR="${IPS1_STATE_DIR:-/var/lib/ips1}"
# Root-only; the old backups lived inside the ips1-owned install dir.
BACKUP_ROOT="${IPS1_BACKUP_DIR:-/var/backups/ips1}"
BASE_URL="${IPS1_AGENT_BASE_URL:-https://raw.githubusercontent.com/$GITHUB_REPO/$BRANCH}"
AGENT_USER=ips1

# This script runs as root and writes into $INSTALL_DIR, which the agent (running
# as ips1) can read but must never be able to write: if ips1 could replace a
# file here, or swap it for a symlink, the next update would run its code or
# overwrite an arbitrary file as root. Hence the rules below:
#   * install_file never writes through a path, it renames a fresh file over it;
#   * a symlink at a target is refused, never followed;
#   * owner and mode are given explicitly, never copied from a file on disk.

fail() {
	echo "ERROR: $*" >&2
	exit 1
}

fetch_file() {
	local source_url="$1"
	local destination="$2"

	if command -v wget >/dev/null 2>&1; then
		wget -t 1 -T 30 -qO "$destination" "$source_url"
	elif command -v curl >/dev/null 2>&1; then
		curl -fsSL --connect-timeout 30 "$source_url" -o "$destination"
	else
		fail "wget or curl is required to download updates."
	fi
}

read_version() {
	sed -n 's/^Version="\([^"]*\)".*/\1/p' "$1" | head -n 1
}

# install_file <src> <dest> <owner> <group> <mode>
# Atomically replaces dest with a copy of src. The temporary file is created
# (O_EXCL, 0600) in dest's own directory so the final rename stays on one
# filesystem, then chown/chmod'ed before it becomes visible. An empty owner
# skips the chown (tests, non-root). Returns non-zero, leaving dest untouched,
# if dest is a symlink or exists as anything but a regular file.
install_file() {
	local src="$1" dest="$2" owner="$3" group="$4" mode="$5" tmp
	if [ -L "$dest" ]; then
		echo "ERROR: refusing to install over symlink $dest" >&2
		return 1
	fi
	if [ -e "$dest" ] && [ ! -f "$dest" ]; then
		echo "ERROR: refusing to install over non-regular file $dest" >&2
		return 1
	fi
	tmp="$(mktemp "$(dirname "$dest")/.ips1-new.XXXXXX")" || return 1
	if cat -- "$src" > "$tmp" \
		&& { [ -z "$owner" ] || chown "$owner:$group" "$tmp"; } \
		&& chmod "$mode" "$tmp" \
		&& mv -fT -- "$tmp" "$dest"; then
		return 0
	fi
	rm -f -- "$tmp"
	echo "ERROR: failed to install $dest" >&2
	return 1
}

# merge_missing_config_keys <default cfg> <cfg being edited>
# The edited file is always a private copy, never the installed config itself.
merge_missing_config_keys() {
	local default_config="$1"
	local installed_config="$2"
	local added_header=0
	local line key

	while IFS= read -r line; do
		case "$line" in
			""|\#*) continue ;;
		esac

		if [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
			key="${line%%=*}"
			if ! grep -qE "^[[:space:]]*$key=" "$installed_config"; then
				if [ "$added_header" -eq 0 ]; then
					printf '\n# Added by ips1_update.sh from the default config on %s\n' "$(date +%Y-%m-%d)" >> "$installed_config"
					added_header=1
				fi
				printf '%s\n' "$line" >> "$installed_config"
			fi
		fi
	done < "$default_config"
}

stop_running_agents() {
	# Stop via systemd first if the service is currently running
	if systemctl is-active --quiet ips1-agent.service 2>/dev/null; then
		systemctl stop ips1-agent.service 2>/dev/null || true
		sleep 1
	fi

	# Fallback: kill any stray processes not managed by systemd
	local pids pid
	pids=$(pgrep -f "$INSTALL_DIR/ips1_agent.sh" 2>/dev/null || true)
	[ -z "$pids" ] && return

	for pid in $pids; do
		[ "$pid" != "$$" ] && kill "$pid" 2>/dev/null || true
	done

	sleep 2

	for pid in $pids; do
		kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
	done
}

# migrate_layout moves an install made by the old installer, where all of
# $INSTALL_DIR belonged to ips1, to the current one, and is a no-op on a host
# that is already migrated. The directory is taken away from ips1 FIRST so it
# can no longer add or swap entries; only then is anything inside it touched,
# and nothing is chown'ed or chmod'ed through a path ips1 could have pointed
# elsewhere (symlinks are removed, regular files are re-created by rename).
migrate_layout() {
	local entry name

	[ ! -L "$INSTALL_DIR" ] || fail "$INSTALL_DIR is a symlink; refusing to continue."
	id -u "$AGENT_USER" >/dev/null 2>&1 || fail "user $AGENT_USER does not exist. Run ips1_install.sh first."

	# Anything still running as ips1 could write into the old directory.
	pkill -KILL -u "$AGENT_USER" 2>/dev/null || true

	chown root:"$AGENT_USER" "$INSTALL_DIR" && chmod 0750 "$INSTALL_DIR" || fail "could not secure $INSTALL_DIR."

	shopt -s dotglob nullglob
	for entry in "$INSTALL_DIR"/*; do
		name="$(basename "$entry")"
		case "$name" in
			# Transient state the agent used to keep here, and the old in-place backups.
			.lock|debug.log|running_proc.txt|ips1_cron.log|backups|.ips1-new.*)
				rm -rf -- "$entry"
				;;
			.d|ips1_agent.sh|ips1_update.sh|ips1.cfg)
				# Replaced or fixed up below.
				[ ! -L "$entry" ] || rm -f -- "$entry"
				;;
			*)
				if [ -L "$entry" ]; then
					rm -f -- "$entry"
				elif [ -f "$entry" ]; then
					# Customer files such as custom_variables.json: new inode, root-owned, readable by ips1.
					install_file "$entry" "$entry" root "$AGENT_USER" 0640 || fail "could not secure $entry."
				fi
				;;
		esac
	done
	shopt -u dotglob nullglob

	# The sealed store stays ips1's: creds writes it in place and ips1 cannot
	# unlink it from a root-owned directory.
	if [ -f "$INSTALL_DIR/.d" ]; then
		chown -h "$AGENT_USER:$AGENT_USER" "$INSTALL_DIR/.d" && chmod 600 "$INSTALL_DIR/.d" || fail "could not secure $INSTALL_DIR/.d."
	else
		install -m 0600 -o "$AGENT_USER" -g "$AGENT_USER" /dev/null "$INSTALL_DIR/.d" || fail "could not create $INSTALL_DIR/.d."
	fi

	[ ! -L "$STATE_DIR" ] || fail "$STATE_DIR is a symlink; refusing to continue."
	install -d -m 0700 -o "$AGENT_USER" -g "$AGENT_USER" "$STATE_DIR" || fail "could not create $STATE_DIR."
}

main() {
	echo "Checking root privileges..."
	[ "$EUID" -eq 0 ] || fail "Please run this update script as root."
	echo "... done."

	echo "Checking current IPS1 installation..."
	[ -d "$INSTALL_DIR" ] || fail "$INSTALL_DIR does not exist. Run ips1_install.sh first."
	[ -f "$INSTALL_DIR/ips1.cfg" ] && [ ! -L "$INSTALL_DIR/ips1.cfg" ] || fail "$INSTALL_DIR/ips1.cfg is missing. Run ips1_install.sh first."
	[ -f "$INSTALL_DIR/.d" ] || fail "$INSTALL_DIR/.d credential store is missing. Run ips1_install.sh first."
	echo "... done."

	CURRENT_VERSION="$(read_version "$INSTALL_DIR/ips1_agent.sh")"
	[ -n "$CURRENT_VERSION" ] || CURRENT_VERSION="unknown"

	TMP_DIR="$(mktemp -d)"
	BACKUP_DIR="$BACKUP_ROOT/update-$(date +%Y%m%d%H%M%S)"
	trap 'rm -rf "$TMP_DIR"' EXIT

	echo "Downloading latest agent files from $GITHUB_REPO/$BRANCH..."
	fetch_file "$BASE_URL/ips1_agent.sh" "$TMP_DIR/ips1_agent.sh" || fail "Failed to download ips1_agent.sh."
	fetch_file "$BASE_URL/ips1.cfg" "$TMP_DIR/ips1.cfg" || fail "Failed to download ips1.cfg."
	fetch_file "$BASE_URL/ips1_update.sh" "$TMP_DIR/ips1_update.sh" || fail "Failed to download ips1_update.sh."
	echo "... done."

	echo "Validating downloaded scripts..."
	sed -i 's/\r$//' "$TMP_DIR/ips1_agent.sh" "$TMP_DIR/ips1.cfg" "$TMP_DIR/ips1_update.sh"
	bash -n "$TMP_DIR/ips1_agent.sh" || fail "Downloaded ips1_agent.sh failed bash syntax validation."
	bash -n "$TMP_DIR/ips1_update.sh" || fail "Downloaded ips1_update.sh failed bash syntax validation."
	NEW_VERSION="$(read_version "$TMP_DIR/ips1_agent.sh")"
	[ -n "$NEW_VERSION" ] || NEW_VERSION="unknown"
	echo "... done."

	echo "Stopping running IPS1 agent processes..."
	stop_running_agents
	echo "... done."

	echo "Securing the install layout..."
	migrate_layout
	echo "... done."

	echo "Backing up current installation files..."
	install -d -m 0700 -o root -g root "$BACKUP_ROOT" || fail "Failed to create backup directory $BACKUP_ROOT."
	mkdir -m 0700 "$BACKUP_DIR" || fail "Failed to create backup directory $BACKUP_DIR."
	local f
	for f in ips1_agent.sh ips1.cfg ips1_update.sh; do
		# Only plain files; migrate_layout already removed any symlink.
		if [ -f "$INSTALL_DIR/$f" ] && [ ! -L "$INSTALL_DIR/$f" ]; then
			cp -p -- "$INSTALL_DIR/$f" "$BACKUP_DIR/$f" || true
		fi
	done
	echo "... done."

	echo "Installing updated agent files..."
	# The config keeps the customer's values; new keys are merged into a private copy.
	cp -- "$INSTALL_DIR/ips1.cfg" "$TMP_DIR/ips1.cfg.merged" || fail "Failed to read installed ips1.cfg."
	merge_missing_config_keys "$TMP_DIR/ips1.cfg" "$TMP_DIR/ips1.cfg.merged"
	install_file "$TMP_DIR/ips1_agent.sh" "$INSTALL_DIR/ips1_agent.sh" root "$AGENT_USER" 0750 || fail "Failed to install ips1_agent.sh."
	install_file "$TMP_DIR/ips1.cfg.merged" "$INSTALL_DIR/ips1.cfg" root "$AGENT_USER" 0640 || fail "Failed to install ips1.cfg."
	# Last: this is the file that is running now, and rename leaves it intact.
	install_file "$TMP_DIR/ips1_update.sh" "$INSTALL_DIR/ips1_update.sh" root root 0700 || fail "Failed to install ips1_update.sh."
	echo "... done."

	echo "Checking systemd timer configuration..."
	if systemctl is-active --quiet ips1-agent.timer 2>/dev/null; then
		echo "ips1-agent.timer is active."
		systemctl daemon-reload
		systemctl restart ips1-agent.timer
	else
		echo "WARNING: ips1-agent.timer is not active. Run ips1_install.sh to reconfigure scheduling."
	fi
	echo "... done."

	echo "IPS1 agent update completed: $CURRENT_VERSION -> $NEW_VERSION"
	echo "Backup saved to: $BACKUP_DIR"
}

# Sourced (by the tests) rather than executed: define the functions only.
(return 0 2>/dev/null) || main "$@"
