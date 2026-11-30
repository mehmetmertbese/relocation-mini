#!/usr/bin/env bash
# sessions.sh create <count> [baseID] | delete <count> [baseID] | show | raw <pfcpctl args...>
#
# Drives pfcpsim, which plays the SMF and talks only to the proxy.
#   UE pool: 10.100.17.0/28 (at most 14 sessions)
#   gNB:     10.31.0.1
#   N3:      10.30.17.1 (pfcpsim puts it in the uplink F-TEID)
# The SDF filter is the one from pfcpsim's README: it matches UE port 81, so
# probe.py sends from UE port 81.
source /local/repository/scripts/common.sh

ctl() { docker exec pfcpsim pfcpctl -s localhost:12345 "$@"; }
FLAG=/local/lab/associated

associate() {
	[ -f "$FLAG" ] && return
	ctl service configure --n3-addr "$N3_UPF" --remote-peer-addr "$N4_CP"
	ctl service associate
	touch "$FLAG"
}

case ${1:-} in
create)
	associate
	ctl session create --count "${2:-1}" --baseID "${3:-2}" --ue-pool "$UE_POOL" \
		--gnb-addr "$GNB_IP" --sdf-filter 'permit out ip from 0.0.0.0/0 to assigned 81-81'
	;;
delete)
	ctl session delete --count "${2:-1}" --baseID "${3:-2}"
	;;
show)
	curl -s "http://$N4_CP:8081/v1/sessions" |
		jq -r '.[]? | [.proxy_seid, (.legs | map(.upf + ":" + .state) | join(",")),
			(.rules.pdrs[] | select(.source == "access") | "ul-teid=\(.teid) ue=\(.ue_ip)")] | @tsv'
	;;
reset)
	# Forget the association, e.g. after the proxy restarted.
	ctl service disassociate || true
	rm -f "$FLAG"
	;;
raw)
	shift
	ctl "$@"
	;;
*)
	echo "usage: $0 create <count> [baseID] | delete <count> [baseID] | show | reset | raw <args>" >&2
	exit 1
	;;
esac
