# shellcheck shell=bash disable=SC2034
# Shared helpers for the setup scripts. Source this file; don't run it.
set -euo pipefail

REPO=/local/repository
LOG_DIR=/local/logs
mkdir -p "$LOG_DIR"

# Addresses, kept in one place. CloudLab puts the 10.0.4.x and 192.168.x
# addresses on the links (see profile.py); the scripts add the rest.
N4_CP=10.0.4.10
N4_EDGE=10.0.4.20
N4_CENTRAL=10.0.4.21
N3_UPF=10.30.17.1        # U17's N3 address, the same on both UPFs
N3_CP=10.30.17.2         # cp's address on each N3 link (next hop for the UPFs)
N6_UPF=10.106.0.1        # UPF core-side address, the same on both UPFs
N6_CP=10.106.0.2         # cp's address on each N6 link
GNB_IP=10.31.0.1         # gNB GTP-U endpoint (on cp)
DN_IP=10.107.0.1         # data network host (on cp)
UE_POOL=10.100.17.0/28   # U17's UE pool

log() { echo "[$(date '+%F %T')] $*"; }

# iface_by_ip IP: name of the interface carrying IP, waiting up to 5 minutes
# for CloudLab to configure it. VLAN interfaces are reported without "@parent".
iface_by_ip() {
	local ip=$1 name i
	for i in $(seq 60); do
		name=$(ip -o -4 addr show | awk -v ip="$ip" '{split($4, a, "/"); if (a[1] == ip) {sub("@.*", "", $2); print $2; exit}}')
		if [ -n "$name" ]; then
			echo "$name"
			return 0
		fi
		sleep 5
	done
	echo "no interface carries $ip" >&2
	return 1
}

install_base() {
	log "installing base packages"
	export DEBIAN_FRONTEND=noninteractive
	# At boot, unattended-upgrades often holds the dpkg lock. Make every apt
	# call (ours and the Docker install script's) wait for it instead of failing.
	echo 'DPkg::Lock::Timeout "1200";' >/etc/apt/apt.conf.d/99lock-timeout
	apt-get update -q
	apt-get install -y -q git make curl jq tcpdump tshark python3-pip python3-scapy ethtool iproute2 || \
		apt-get install -y -q git make curl jq tcpdump python3-pip python3-scapy ethtool iproute2
	if ! command -v docker >/dev/null; then
		log "installing Docker"
		curl -fsSL https://get.docker.com | sh
	fi
	systemctl enable --now docker
	local user
	user=$(geni-get user_urn 2>/dev/null | awk -F+ '{print $4}') || true
	if [ -n "${user:-}" ]; then
		usermod -aG docker "$user" || true
	fi
}

mark_done() {
	touch /local/setup.done
	log "setup finished"
}
