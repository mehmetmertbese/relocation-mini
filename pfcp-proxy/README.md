# pfcp-proxy

An N4 (PFCP) proxy that presents **one logical UPF** to the SMF and forwards
sessions to real UPFs behind it, so that sessions can later be moved between
UPFs without the SMF noticing (U17 edge ↔ central relocation).

Built on `github.com/wmnsk/go-pfcp` v0.0.24, the same version
`omec-project/upf` (pfcpiface) uses.

## Status: milestone 1, pass-through

Implemented and tested:

- **Associations and heartbeats end at the proxy.** The SMF sees the proxy's
  Node ID and one Recovery Time Stamp for the proxy's lifetime. The proxy
  associates with each UPF itself and sends heartbeats every 5 s (below
  pfcpiface's 15 s `read_timeout`).
- **SEID translation.** The SMF gets proxy-allocated UP SEIDs; each UPF gets
  the proxy's CP F-SEID, so session reports come back to the proxy.
- **Node ID rewriting** in session messages. Required because pfcpiface
  rejects an Establishment whose Node ID differs from the association's.
- **Pass-through of everything else, byte for byte.** Only Node ID and F-SEID
  IEs are rewritten. Created PDR (UPF-allocated F-TEIDs, UE IPs), usage reports
  and unknown IEs reach the other side unchanged.
- **Per-session journal** of PDR/FAR/QER/URR/BAR state through Create, Update
  (incl. Update Forwarding Parameters) and Remove, plus the F-TEIDs and UE IPs
  the UPF chose.
- **Replay builder.** `Journal.ReplayEstablishment` produces an Establishment
  Request for another UPF with CHOOSE replaced by the learned values, so TEIDs
  and UE IPs stay the same. It's built and tested, but not yet driven by a
  migration.
- **Duplicate detection.** A retransmitted request gets the cached answer
  instead of being forwarded twice. Retransmission (T1 = 3 s, N1 = 3) applies
  to the proxy's own requests.
- **Fan-out.** Modifications and Deletions go to every leg of a session, and
  the active leg's answer goes to the SMF. This is ready for dual-write;
  today every session has one leg.
- **Report filtering.** Session Reports are forwarded only from the active
  leg. Reports from other legs are acknowledged and dropped.

Not yet (milestone 2 and later):

- `POST /v1/migrate`: attach → replay → dual-write → switch active leg → drain.
- Queuing SMF requests for a session while that session is being replayed.
- URR continuity (`URRBase`) across a move.
- Reporting a UPF loss to the SMF (new Recovery Time Stamp or session release)
  when no other leg holds the sessions. Today it is only logged.
- UP Function Features as the intersection of all UPFs. Today the active UPF's
  features are passed through.
- Create Traffic Endpoint, MAR, SRR, TSC bridge IEs: forwarded, but not
  journaled (listed under `unsupported_ie_types` in the status API).
- Session Set Deletion: logged and ignored.

## Build

```
go mod tidy          # fetches go-pfcp v0.0.24 and writes go.sum
go build -o pfcp-proxy ./cmd/pfcp-proxy
go test -race ./...
```

Go ≥ 1.24.

## Run

```
./pfcp-proxy -upf edge=192.168.113.2 -upf central=192.168.123.2
```

| Flag | Default | Meaning |
|---|---|---|
| `-upf name=ip[:port]` | required, repeatable | a UPF behind the proxy (port 8805 if omitted) |
| `-active name` | first `-upf` | the UPF that holds new sessions |
| `-node-ip ip` | detected | proxy Node ID and F-SEID address; default is the source IP of the route toward the active UPF |
| `-listen` | `:8805` | N4 socket, used toward both the SMF and the UPFs |
| `-http` | `:8081` | status API (8081 avoids pfcpiface's 8080 on a shared host) |
| `-hb` | `5s` | heartbeat interval toward UPFs |

The proxy tells the SMF and the UPFs apart by source address: packets from a
configured `-upf` address are UPF side, and everything else is SMF side.

### Wiring it in

1. **SMF:** wherever your SMF configuration names the UPF's N4 address or
   Node ID, put the proxy's address instead. The SMF must never talk to a UPF
   directly.
2. **UPFs (pfcpiface):** let the proxy associate. `cpiface.peers: []` is fine
   (the proxy initiates), or list the proxy's IP. Keep `enable_ue_ip_alloc:
   false` if the SMF allocates UE IPs.
3. **Order:** start BESS and pfcpiface, then the proxy, then the SMF. The
   proxy rejects the SMF's association while the active UPF isn't associated,
   just as pfcpiface does while BESS is down.

### Status API

```
curl -s localhost:8081/v1/upfs
curl -s localhost:8081/v1/sessions
```

`/v1/sessions` lists every session: proxy SEID, SMF SEID, legs (UPF, UPF SEID,
state) and the rules in force, with each PDR's TEID (marked `choose` if the UPF
allocated it), UE IP, FAR/QER/URR IDs and each FAR's apply action, destination
and outer header creation. Compare it with `compare_sessions.py`-style tooling
against pfcpiface's `/v1/sessions` export.

## Layout

```
cmd/pfcp-proxy/main.go   flags, node IP detection, status API
proxy/proxy.go           transactions, association/heartbeat, SEID translation, fan-out
proxy/journal.go         rule journal, CHOOSE learning, replay builder, summaries
proxy/ies.go             raw message/IE helpers (rewrite only what must change)
proxy/status.go          /v1/sessions, /v1/upfs
proxy/proxy_test.go      fake SMF + fake UPF end-to-end test over UDP
```
