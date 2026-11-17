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

# Set PATH
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# GitHub repository (public)
GITHUB_REPO="IPS1/novacloud-agent-monitoring"

# Branch
BRANCH="main"

# nks-backend mounts the gateway's routes under this prefix on psapi.
# IPS1_GATEWAY_URL holds the host only.
API_PREFIX="/api/v1/monitoring"

# cloud-init runs this once, and a fresh VM can boot before its route to GitHub or
# the gateway is up (firewall rule, DNS), so a download retries rather than failing.
FETCH_ATTEMPTS="${IPS1_FETCH_ATTEMPTS:-10}"
FETCH_RETRY_DELAY_SECS="${IPS1_FETCH_RETRY_DELAY_SECS:-15}"
FETCH_TIMEOUT_SECS=30

download_once() {   # download_once <url> <dest>
	if command -v wget >/dev/null 2>&1; then
		wget -t 1 -T "$FETCH_TIMEOUT_SECS" -qO "$2" "$1"
		return
	fi
	curl -fsSL --max-time "$FETCH_TIMEOUT_SECS" -o "$2" "$1"
}

fetch_file() {   # fetch_file <url> <dest>
	local attempt
	for attempt in $(seq 1 "$FETCH_ATTEMPTS"); do
		download_once "$1" "$2" && return 0
		# wget -O leaves an empty file behind on failure; don't let it pass as a download.
		rm -f "$2"
		[ "$attempt" -lt "$FETCH_ATTEMPTS" ] || break
		echo "IPS1 installer: download of $1 failed (attempt $attempt/$FETCH_ATTEMPTS), retrying in ${FETCH_RETRY_DELAY_SECS}s..." >&2
		sleep "$FETCH_RETRY_DELAY_SECS"
	done
	echo "IPS1 installer: ERROR: could not download $1 after $FETCH_ATTEMPTS attempts." >&2
	return 1
}

# Validate gateway parameters from environment
echo "Validating gateway parameters from environment..."
for var in IPS1_GATEWAY_URL; do
	if [ -z "${!var}" ]; then
		echo "ERROR: environment variable $var is not set."
		exit 1
	fi
done
echo "... done."

# Layout (root owns everything the updater, which runs as root, installs):
#   /etc/ips1              root:ips1 0750  agent, updater, config; ips1 can read, not write
#   /etc/ips1/.d           ips1:ips1 0600  sealed credential store (creds writes it in place)
#   /var/lib/ips1          ips1:ips1 0700  lock, debug log, pending gateway URL
CONF_DIR=/etc/ips1
STATE_DIR=/var/lib/ips1

# Everything below is interpolated into a config file that the agent sources as
# shell, so it is checked against a strict pattern first and the script refuses
# on anything else. This runs before any change to the system.
sed_escape() { printf '%s' "$1" | sed -e 's/[\\|&/]/\\&/g'; }

echo "Validating installer arguments..."
if ! [[ "$IPS1_GATEWAY_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$ ]]; then
	echo "ERROR: IPS1_GATEWAY_URL must be an https:// URL (letters, digits, . - : / _ only); refusing to install." >&2
	exit 1
fi
if ! [[ "$2" =~ ^[A-Za-z0-9_.@,-]*$ ]]; then
	echo "ERROR: CheckServices (second parameter) may only contain letters, digits and _ . @ , - ; refusing to install." >&2
	exit 1
fi
echo "... done."

# Check if install script is run by root
echo "Checking root privileges..."
if [ "$EUID" -ne 0 ]
  then echo "ERROR: Please run the install script as root." >&2
  exit 1
fi
echo "... done."

# The first positional arg (previously "RunAsRoot") is retained only for
# backward compatibility with existing callers so that $2 (CheckServices) and
# $3 (RunningProcesses) keep their positions. It is now ignored — the agent
# always runs as the unprivileged 'ips1' user.
if [ -z "$1" ]
	then echo "ERROR: First parameter (reserved) missing." >&2
	exit 1
fi

# Check if system has crontab and a download tool
echo "Checking for crontab and a download tool (wget or curl)..."
command -v crontab >/dev/null 2>&1 || { echo "ERROR: crontab is required to run this agent." >&2; exit 1; }
{ command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1; } \
	|| { echo "ERROR: wget or curl is required to run this agent." >&2; exit 1; }
echo "... done."

# Honor a customer opt-out set as instance metadata at launch
# (`openstack server create --property ips1_agent=disabled`). Opt-out model:
# install proceeds unless the flag holds an explicit off value. An unreachable
# metadata service or unrecognized value falls through to a normal install, so a
# transient metadata outage never silently skips monitoring. The gateway
# enforces the same flag at enroll time, so a reused volume whose old agent is
# still present is also covered (its next tick self-exits and re-enrollment is
# refused).
echo "Checking instance metadata for monitoring opt-out..."
META_URL="http://169.254.169.254/openstack/latest/meta_data.json"
if command -v curl >/dev/null 2>&1; then
	AGENT_META=$(curl -s --connect-timeout 5 "$META_URL")
else
	AGENT_META=$(wget -t 1 -T 5 -qO- "$META_URL")
fi
AGENT_FLAG=$(printf '%s' "$AGENT_META" | sed -n 's/.*"ips1_agent": *"\([^"]*\)".*/\1/p' | tr 'A-Z' 'a-z' | tr -d '[:space:]')
case "$AGENT_FLAG" in
	off|false|0|no|disabled)
		echo "Monitoring disabled by instance metadata (ips1_agent=$AGENT_FLAG); skipping agent installation."
		exit 0
		;;
esac
echo "... done."

# Remove old agent (if exists). This is also the migration for the old layout,
# where /etc/ips1 belonged to the ips1 user: stop everything that runs as ips1
# first so nothing can write while root deletes, then remove the tree (rm -rf
# never follows symlinks) and build the new layout from scratch. The sealed
# store goes with it, so the host re-enrolls on its first run.
echo "Checking if there's any old IPS1 agent already installed..."
if [ -d "$CONF_DIR" ] || [ -e "$STATE_DIR" ]
then
	echo "Old IPS1 agent found, deleting it..."
	systemctl disable --now ips1-agent.timer >/dev/null 2>&1 || true
	systemctl stop ips1-agent.service >/dev/null 2>&1 || true
	if id -u ips1 >/dev/null 2>&1; then pkill -9 -u "$(id -u ips1)" 2>/dev/null || true; fi
	rm -rf "$CONF_DIR" "$STATE_DIR"
else
	echo "No old IPS1 agent found..."
fi
echo "... done."

# Creating agent folder (root-owned from the start, so nothing fetched into it
# was ever writable by anyone else)
echo "Creating the IPS1 agent folder..."
install -d -m 0755 -o root -g root "$CONF_DIR"
echo "... done."

# Fetching the agent
echo "Fetching the agent..."
fetch_file "https://raw.githubusercontent.com/$GITHUB_REPO/$BRANCH/ips1_agent.sh" "$CONF_DIR/ips1_agent.sh"
echo "... done."

# Fetching the config file
echo "Fetching the config file..."
fetch_file "https://raw.githubusercontent.com/$GITHUB_REPO/$BRANCH/ips1.cfg" "$CONF_DIR/ips1.cfg"
echo "... done."

echo "Fetching the updater..."
fetch_file "https://raw.githubusercontent.com/$GITHUB_REPO/$BRANCH/ips1_update.sh" "$CONF_DIR/ips1_update.sh"
echo "... done."

# Fetch the credential loader binary (pre-built, salt embedded at release time)
echo "Fetching creds..."
fetch_file "$IPS1_GATEWAY_URL$API_PREFIX/downloads/creds-linux-amd64" /usr/local/bin/creds
if [ ! -s /usr/local/bin/creds ]; then
	echo "ERROR: creds download failed or produced an empty file. Check that the gateway server is reachable." >&2
	exit 1
fi
chmod 711 /usr/local/bin/creds
echo "... done."

# Strip Windows line endings (CRLF → LF) if present
echo "Ensuring Unix (LF) line endings..."
sed -i 's/\r$//' "$CONF_DIR/ips1_agent.sh"
sed -i 's/\r$//' "$CONF_DIR/ips1.cfg"
sed -i 's/\r$//' "$CONF_DIR/ips1_update.sh"
echo "... done."

# Check if any services are to be monitored (already validated above; escaped anyway)
echo "Checking if any services should be monitored..."
if [ -n "$2" ] && [ "$2" != "0" ]
then
	echo "Services found, inserting them into the agent config..."
	sed -i "s|^CheckServices=\"\"|CheckServices=\"$(sed_escape "$2")\"|" "$CONF_DIR/ips1.cfg"
fi
echo "... done."

# The third parameter (RunningProcesses) is accepted for backward compatibility
# and ignored: the agent no longer collects a running-process snapshot.

# Killing any running IPS1 agents
echo "Making sure no IPS1 agent scripts are currently running..."
ps aux | grep -ie ips1_agent.sh | awk '{print $2}' | xargs -r kill -9
echo "... done."

# Checking if ips1 user exists
echo "Checking if ips1 user already exists..."
if id -u ips1 >/dev/null 2>&1
then
	echo "The ips1 user already exists, killing its processes..."
	pkill -9 -u `id -u ips1`
	echo "Deleting ips1 user..."
	userdel ips1
fi
echo "Creating the ips1 user..."
useradd ips1 -r -d "$CONF_DIR" -s /bin/false
echo "... done."

# Permissions. ips1 may read and run the agent but owns none of the files the
# root-run updater replaces, and cannot create entries in $CONF_DIR.
echo "Assigning permissions..."
chown root:ips1 "$CONF_DIR"
chmod 0750 "$CONF_DIR"
chown root:ips1 "$CONF_DIR/ips1_agent.sh" "$CONF_DIR/ips1.cfg"
chmod 0750 "$CONF_DIR/ips1_agent.sh"
chmod 0640 "$CONF_DIR/ips1.cfg"
chown root:root "$CONF_DIR/ips1_update.sh"
chmod 0700 "$CONF_DIR/ips1_update.sh"
# creds writes the sealed store in place, so it exists up front, owned by ips1.
install -m 0600 -o ips1 -g ips1 /dev/null "$CONF_DIR/.d"
# Everything the agent itself writes lives here.
install -d -m 0700 -o ips1 -g ips1 "$STATE_DIR"
# Gateway URL for first-run self-enrollment (validated above). The agent removes
# it once enrollment succeeds.
( umask 077; printf '%s\n' "$IPS1_GATEWAY_URL" > "$STATE_DIR/gateway_url" )
chown ips1:ips1 "$STATE_DIR/gateway_url"
echo "... done."

# Removing any old ips1 cronjob (if exists from prior installs)
echo "Removing any old ips1 cronjob, if exists..."
crontab -u root -l 2>/dev/null | grep -v 'ips1_agent.sh' | crontab -u root - >/dev/null 2>&1
crontab -u ips1  -l 2>/dev/null | grep -v 'ips1_agent.sh' | crontab -u ips1  - >/dev/null 2>&1
echo "... done."

# Install systemd service + timer
echo "Installing systemd service and timer..."
# The agent always runs as the unprivileged 'ips1' user (no root option).
SYSTEMD_SERVICE_USER="ips1"

cat > /etc/systemd/system/ips1-agent.service <<EOF
[Unit]
Description=IPS1 Monitoring Agent (single run)
After=network.target

[Service]
Type=oneshot
User=${SYSTEMD_SERVICE_USER}
ExecStart=/bin/bash /etc/ips1/ips1_agent.sh
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/ips1-agent.timer <<EOF
[Unit]
Description=IPS1 Monitoring Agent - run every minute
Requires=ips1-agent.service

[Timer]
OnCalendar=minutely
AccuracySec=1s
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
# The timer is the single scheduler: enable+start it so runs fire every minute
# and catch up after a reboot (Persistent=true). Do NOT enable/--now the service
# itself — letting both the service's own WantedBy and the timer trigger it
# produced redundant, near-simultaneous activations at install/boot, which is a
# race that could double-enroll and strand the gateway token.
systemctl enable --now ips1-agent.timer
# One immediate run so first enrollment starts now instead of waiting up to a
# minute for the first timer tick. Single start — the agent's flock makes this
# safe even if the first timer tick fires at the same moment.
systemctl start ips1-agent.service
echo "... done."

# Cleaning up install file
echo "Cleaning up the installation file..."
# Only remove when $0 is an actual file on disk (not a pipe/process-substitution run)
if [ -f "$0" ]; then
	rm -f "$0"
fi
echo "... done."

# All done
echo "IPS1 agent installation completed."