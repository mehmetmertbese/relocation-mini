#!/usr/bin/env bash
# setup-cp.sh: the control and endpoint node.
#
#   pfcpsim (as the SMF) ─N4─► pfcp-proxy (10.0.4.10) ─N4─► upf-edge / upf-central
#   gNB endpoint 10.31.0.1 and DN host 10.107.0.1 live on a dummy interface.
#   Which UPF gets the traffic is decided by two routes (see cutover.sh):
#     10.30.17.1/32    dev <n3 link of the active UPF>              (uplink GTP-U)
#     10.100.17.0/28   via 10.106.0.1 dev <n6 link of the active UPF> (downlink)
source /local/repository/scripts/common.sh
exec > >(tee -a "$LOG_DIR/setup.log") 2>&1

LAB=/local/lab
mkdir -p "$LAB"
install_base

# ---------------------------------------------------------------- interfaces
if [ ! -f "$LAB/env" ]; then
	log "finding interfaces"
	cat >"$LAB/env" <<EOF
N4_IF=$(iface_by_ip "$N4_CP")
N3_EDGE_IF=$(iface_by_ip 192.168.113.1)
N6_EDGE_IF=$(iface_by_ip 192.168.116.1)
N3_CENTRAL_IF=$(iface_by_ip 192.168.123.1)
N6_CENTRAL_IF=$(iface_by_ip 192.168.126.1)
EOF
fi
source "$LAB/env"
log "interfaces: n4=$N4_IF n3-edge=$N3_EDGE_IF n6-edge=$N6_EDGE_IF n3-central=$N3_CENTRAL_IF n6-central=$N6_CENTRAL_IF"

log "addressing"
# The UPFs use cp as next hop on both sides. /32s, so the same address on two
# links does not create competing connected routes.
for i in "$N3_EDGE_IF" "$N3_CENTRAL_IF"; do ip addr replace "$N3_CP/32" dev "$i"; done
for i in "$N6_EDGE_IF" "$N6_CENTRAL_IF"; do ip addr replace "$N6_CP/32" dev "$i"; done
ip link add lab0 type dummy 2>/dev/null || true
ip link set lab0 up
ip addr replace "$GNB_IP/32" dev lab0
ip addr replace "$DN_IP/32" dev lab0
# Replies can arrive on the link that is no longer active while a cutover
# drains; strict reverse-path filtering would drop them.
sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
for i in "$N3_EDGE_IF" "$N3_CENTRAL_IF" "$N6_EDGE_IF" "$N6_CENTRAL_IF" lab0; do
	sysctl -qw "net.ipv4.conf.$i.rp_filter=0"
done
bash "$REPO/scripts/cutover.sh" edge

# ---------------------------------------------------------------- DN echo
log "DN echo service"
cat >/etc/systemd/system/dn-echo.service <<EOF
[Unit]
Description=UDP echo on the DN address (for probe.py)
After=network-online.target

[Service]
ExecStart=/usr/bin/python3 $REPO/scripts/dn_echo.py --bind $DN_IP --port 9000
Restart=always

[Install]
WantedBy=multi-user.target
EOF

# ---------------------------------------------------------------- proxy
log "installing Go and building pfcp-proxy"
GO_VERSION=1.24.0
if ! /usr/local/go/bin/go version 2>/dev/null | grep -q "go$GO_VERSION"; then
	curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-amd64.tar.gz" | tar -C /usr/local -xz
fi
export PATH=/usr/local/go/bin:$PATH GOTOOLCHAIN=local GOPATH=/root/go
(cd "$REPO/pfcp-proxy" && go mod tidy && go build -o /usr/local/bin/pfcp-proxy ./cmd/pfcp-proxy)
grep -q /usr/local/go/bin /etc/profile.d/go.sh 2>/dev/null || echo 'export PATH=$PATH:/usr/local/go/bin' >/etc/profile.d/go.sh

cat >/etc/systemd/system/pfcp-proxy.service <<EOF
[Unit]
Description=PFCP (N4) proxy
After=network-online.target

[Service]
ExecStart=/usr/local/bin/pfcp-proxy -listen $N4_CP:8805 -node-ip $N4_CP -http :8081 \\
    -upf edge=$N4_EDGE -upf central=$N4_CENTRAL -active edge
Restart=always

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now dn-echo pfcp-proxy

# ---------------------------------------------------------------- pfcpsim
# pfcpsim binds port 8805 itself, so it gets its own address on a Docker
# network. Traffic to the proxy on the same host is not NATed.
log "building pfcpsim (output in $LOG_DIR/pfcpsim-build.log)"
if [ ! -d /local/pfcpsim ]; then
	git clone https://github.com/omec-project/pfcpsim.git /local/pfcpsim
fi
if ! docker image inspect pfcpsim:local >/dev/null 2>&1; then
	docker build -t pfcpsim:local /local/pfcpsim >"$LOG_DIR/pfcpsim-build.log" 2>&1
fi
docker network inspect smf >/dev/null 2>&1 || docker network create --subnet 172.30.0.0/24 smf >/dev/null
docker rm -f pfcpsim >/dev/null 2>&1 || true
docker run -d --name pfcpsim --network smf --ip 172.30.0.2 --restart unless-stopped \
	pfcpsim:local -p 12345 --interface eth0 >/dev/null

mark_done
