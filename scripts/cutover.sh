#!/usr/bin/env bash
# cutover.sh <edge|central>: send U17's traffic to the given UPF.
#
# This plays the role BGP plays in the full testbed (set-role.sh takeover):
# the gNB's route to the N3 address 10.30.17.1 and the DN's route to the UE
# pool both move to the other UPF in one step. Neither the SMF nor the proxy
# is involved.
source /local/repository/scripts/common.sh
source /local/lab/env

case ${1:-} in
edge) N3=$N3_EDGE_IF; N6=$N6_EDGE_IF ;;
central) N3=$N3_CENTRAL_IF; N6=$N6_CENTRAL_IF ;;
*) echo "usage: $0 <edge|central>" >&2; exit 1 ;;
esac

ip route replace "$N3_UPF/32" dev "$N3"
ip route replace "$UE_POOL" via "$N6_UPF" dev "$N6" onlink
echo "$1" >/local/lab/active
log "traffic now goes to upf-$1 (N3 via $N3, UE pool via $N6)"
