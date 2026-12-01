#!/usr/bin/env bash
# run-upf.sh [start|stop|restart|status]
#
# Starts BESS-UPF the way upstream scripts/docker_setup.sh does in af_packet
# mode: a "pause" container owns the network namespace, the UPF interfaces are
# moved into it, and bess, bess-pfcp and bess-routectl share it.
#
# "stop" moves the interfaces back to the host before removing the namespace.
# Do that rather than "docker rm pause": with link multiplexing the interfaces
# are VLAN devices, and the kernel deletes them along with their namespace
# (a node reboot brings them back).
source /local/repository/scripts/common.sh
source /local/upf-run/env

RUN=/local/upf-run
VERSION=$(cat /local/upf/VERSION)
BESS_IMG=upf-bess:$VERSION
PFCP_IMG=upf-pfcp:$VERSION
NS=pause
IFS_ALL="$N4_IF $ACCESS_IF $CORE_IF"

nsx() { ip netns exec "$NS" "$@"; }

stop() {
	docker rm -f bess-routectl bess-pfcp bess >/dev/null 2>&1 || true
	if [ -e "/var/run/netns/$NS" ]; then
		for i in $IFS_ALL; do
			nsx ip link set "$i" netns 1 2>/dev/null || true
		done
	fi
	docker rm -f "$NS" >/dev/null 2>&1 || true
	rm -f "/var/run/netns/$NS"
	# Put the CloudLab link addresses back.
	for pair in "$N4_IF $N4_IP" "$ACCESS_IF $N3_LINK_IP" "$CORE_IF $N6_LINK_IP"; do
		set -- $pair
		ip link set "$1" up 2>/dev/null || true
		ip addr replace "$2/24" dev "$1" 2>/dev/null || true
	done
	log "UPF stopped"
}

start_netns() {
	# Create the namespace and move the interfaces in, unless that is done.
	if ! { docker inspect -f '{{.State.Running}}' "$NS" 2>/dev/null | grep -q true &&
		[ -e "/var/run/netns/$NS" ] && nsx ip link show "$ACCESS_IF" >/dev/null 2>&1; }; then
		docker rm -f "$NS" >/dev/null 2>&1 || true
		rm -f "/var/run/netns/$NS"
		docker run --name "$NS" -td --restart unless-stopped --hostname "$(hostname -s)" \
			registry.k8s.io/pause:3.9 >/dev/null
		mkdir -p /var/run/netns
		ln -sf "$(docker inspect --format='{{.NetworkSettings.SandboxKey}}' "$NS")" "/var/run/netns/$NS"
		for i in $IFS_ALL; do
			ip addr flush dev "$i"
			ip link set "$i" netns "$NS"
		done
		log "namespace $NS created"
	fi

	# Configure it. Every step is idempotent, so this also repairs a namespace
	# left half-configured by an earlier failed run.
	for i in $IFS_ALL; do
		nsx ip link set "$i" up
		nsx ip link set "$i" promisc off
		nsx ip link set dev "$i" xdp off 2>/dev/null || true
	done
	# The access interface must carry only the N3 address: pfcpiface takes its
	# first address as the N3 address.
	nsx ip addr flush dev "$ACCESS_IF"
	nsx ip addr add "$N3_UPF/24" dev "$ACCESS_IF"
	nsx ip addr replace "$N6_UPF/24" dev "$CORE_IF"
	nsx ip addr replace "$N4_IP/24" dev "$N4_IF"
	# Next hops, as in docker_setup.sh: gNB side via cp on N3, everything else
	# via cp on N6. "replace", because the pause container's Docker network
	# already installed a default route in this namespace.
	nsx ip route replace "$GNB_IP/32" via "$N3_CP" dev "$ACCESS_IF"
	nsx ip route replace default via "$N6_CP" dev "$CORE_IF"
	# The kernel also sees GTP-U in af_packet mode; keep it from answering.
	nsx iptables -C OUTPUT -p icmp --icmp-type port-unreachable -j DROP 2>/dev/null ||
		nsx iptables -I OUTPUT -p icmp --icmp-type port-unreachable -j DROP
	log "namespace $NS configured"
}

start() {
	start_netns
	docker rm -f bess-routectl bess-pfcp bess >/dev/null 2>&1 || true

	docker run --name bess -td --restart unless-stopped \
		--ulimit memlock=-1 -v /dev/hugepages:/dev/hugepages \
		-v "$RUN/conf":/opt/bess/bessctl/conf \
		--net container:"$NS" --cap-add IPC_LOCK --cap-add NET_ADMIN \
		"$BESS_IMG" -grpc-url=0.0.0.0:10514 >/dev/null
	log "waiting for bessd"
	local ok=""
	for _ in $(seq 90); do
		if docker exec bess ./bessctl show version >/dev/null 2>&1; then
			ok=1
			break
		fi
		if ! docker inspect -f '{{.State.Running}}' bess 2>/dev/null | grep -q true; then
			log "bess container exited; last log lines:"
			docker logs --tail 30 bess 2>&1 || true
			exit 1
		fi
		sleep 2
	done
	if [ -z "$ok" ]; then
		log "bessd did not answer within 3 minutes; docker logs bess:"
		docker logs --tail 30 bess 2>&1 || true
		exit 1
	fi
	for attempt in 1 2 3; do
		docker exec bess ./bessctl run up4 && break
		log "bessctl run up4 failed (attempt $attempt)"
		[ "$attempt" = 3 ] && exit 1
		sleep 5
	done
	log "up4 pipeline loaded"

	docker run --name bess-pfcp -td --restart on-failure \
		--net container:"$NS" \
		-v "$RUN/conf/upf.jsonc":/conf/upf.jsonc \
		"$PFCP_IMG" -config /conf/upf.jsonc >/dev/null

	docker run --name bess-routectl -td --restart unless-stopped \
		-v "$RUN/conf/route_control.py":/route_control.py \
		--net container:"$NS" --pid container:bess \
		--entrypoint /route_control.py \
		"$BESS_IMG" -i "$ACCESS_IF" "$CORE_IF" >/dev/null

	# Resolve the next hops now rather than on the first packet.
	nsx ping -c1 -W1 "$N3_CP" >/dev/null 2>&1 || true
	nsx ping -c1 -W1 "$N6_CP" >/dev/null 2>&1 || true
	log "UPF ($ROLE) running: N4 $N4_IP, N3 $N3_UPF on $ACCESS_IF, N6 $N6_UPF on $CORE_IF"
}

status() {
	docker ps --filter name=bess --filter name="$NS" --format '{{.Names}}\t{{.Status}}'
	echo "--- addresses in $NS"
	nsx ip -br addr 2>/dev/null || echo "(no namespace)"
	echo "--- pfcpiface log (last 10 lines)"
	docker logs --tail 10 bess-pfcp 2>&1 || true
}

case ${1:-start} in
start) start ;;
stop) stop ;;
restart) stop; start ;;
status) status ;;
*) echo "usage: $0 [start|stop|restart|status]" >&2; exit 1 ;;
esac
