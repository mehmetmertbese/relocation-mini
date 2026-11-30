#!/usr/bin/env bash
# setup-upf.sh <edge|central> [upf-git-ref]
#
# Builds BESS-UPF (omec-project/upf) and starts it in af_packet mode:
#   access (N3) = 10.30.17.1/24  on the n3-<role> link   (same on both UPFs)
#   core   (N6) = 10.106.0.1/24  on the n6-<role> link   (same on both UPFs)
#   N4          = 10.0.4.20/.21  on the shared n4 LAN
# All three interfaces are moved into the "pause" network namespace, as the
# upstream scripts/docker_setup.sh does for af_packet mode. N4 is moved too, so
# pfcpiface is reachable on its own address with no Docker NAT in the path.
source /local/repository/scripts/common.sh
exec > >(tee -a "$LOG_DIR/setup.log") 2>&1

ROLE=${1:?usage: setup-upf.sh <edge|central> [upf-ref]}
REF=${2:-main}
case $ROLE in
edge) N4_IP=$N4_EDGE; N3_LINK_IP=192.168.113.2; N6_LINK_IP=192.168.116.2 ;;
central) N4_IP=$N4_CENTRAL; N3_LINK_IP=192.168.123.2; N6_LINK_IP=192.168.126.2 ;;
*) echo "role must be edge or central" >&2; exit 1 ;;
esac

install_base

log "hugepages"
echo 2048 >/proc/sys/vm/nr_hugepages
grep -q hugetlbfs /proc/mounts || mount -t hugetlbfs nodev /dev/hugepages

RUN=/local/upf-run
mkdir -p "$RUN"
if [ ! -f "$RUN/env" ]; then
	log "finding interfaces"
	N4_IF=$(iface_by_ip "$N4_IP")
	ACCESS_IF=$(iface_by_ip "$N3_LINK_IP")
	CORE_IF=$(iface_by_ip "$N6_LINK_IP")
	cat >"$RUN/env" <<EOF
ROLE=$ROLE
N4_IP=$N4_IP
N4_IF=$N4_IF
N3_LINK_IP=$N3_LINK_IP
N6_LINK_IP=$N6_LINK_IP
ACCESS_IF=$ACCESS_IF
CORE_IF=$CORE_IF
EOF
fi
source "$RUN/env"
log "interfaces: n4=$N4_IF access=$ACCESS_IF core=$CORE_IF"

log "building omec-project/upf at $REF (takes a while; output in $LOG_DIR/upf-build.log)"
if [ ! -d /local/upf ]; then
	git clone https://github.com/omec-project/upf.git /local/upf
fi
git -C /local/upf fetch -q --all --tags || true
git -C /local/upf checkout -q "$REF"
if ! docker image inspect "upf-bess:$(cat /local/upf/VERSION)" >/dev/null 2>&1; then
	(cd /local/upf && make docker-build) >"$LOG_DIR/upf-build.log" 2>&1 || {
		log "image build failed, see $LOG_DIR/upf-build.log"
		exit 1
	}
fi

log "writing configuration"
rm -rf "$RUN/conf"
cp -r /local/upf/conf "$RUN/conf"
python3 - "$RUN/conf/upf.jsonc" "$ACCESS_IF" "$CORE_IF" "$N4_IP" <<'EOF'
import json, sys
path, access, core, n4 = sys.argv[1:]
text = "\n".join(l for l in open(path) if not l.lstrip().startswith("//"))
c = json.loads(text)
c["mode"] = "af_packet"
c["access"] = {"ifname": access}
c["core"] = {"ifname": core}
c["workers"] = 1
c["enable_hbTimer"] = False          # the proxy sends heartbeats
c["n4_addr"] = n4
cp = c.setdefault("cpiface", {})
cp["peers"] = []                     # the proxy associates with us
cp["hostname"] = n4                  # Node ID = N4 address
cp["enable_ue_ip_alloc"] = False     # the SMF (pfcpsim) allocates UE IPs
cp["http_port"] = "8080"
cp.setdefault("dnn", "internet")
json.dump(c, open(path, "w"), indent=2)
EOF

bash "$REPO/scripts/run-upf.sh"
mark_done
