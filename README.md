# relocation-mini: three-node CloudLab lab for the PFCP proxy

The smallest setup that exercises the whole path: SMF → proxy → two real
BESS-UPFs, with GTP-U traffic and a cutover between them.

```
                         ┌──────────────────────────── cp ─────────────────────────────┐
                         │ pfcpsim (SMF, 172.30.0.2) ──► pfcp-proxy 10.0.4.10:8805      │
                         │ gNB 10.31.0.1, DN 10.107.0.1 (dummy lab0)   probe.py, cutover │
                         └──┬──────────────┬─────────────┬──────────────┬─────────────┬─┘
                     n4 LAN │       n3-edge│      n6-edge│    n3-central│   n6-central│
                 10.0.4.0/24│              │             │              │             │
          ┌─────────────────┼───────┐      │             │              │             │
     ┌────┴──────── upf-edge ───────┴──────┴─────────────┴┐   ┌─────────┴─ upf-central ┴──┐
     │ N4 10.0.4.20  N3 10.30.17.1  N6 10.106.0.1         │   │ N4 10.0.4.21  N3 10.30.17.1 │
     │ BESS + pfcpiface (af_packet)                       │   │ N6 10.106.0.1 (same as edge)│
     └────────────────────────────────────────────────────┘   └────────────────────────────┘
```

Both UPFs have the **same** N3 and N6 addresses, on separate links. On `cp`, two routes
decide which UPF carries U17's traffic, and `cutover.sh` changes both at once. In
the full testbed, BGP does this.

| Address | Where | Role |
|---|---|---|
| 10.0.4.10 / .20 / .21 | cp / upf-edge / upf-central | N4 |
| 10.30.17.1 | both UPFs, access interface | U17 N3 (in the uplink F-TEID) |
| 10.106.0.1 | both UPFs, core interface | UPF N6 |
| 10.30.17.2, 10.106.0.2 | cp, on each N3 / N6 link (/32) | next hop for the UPFs |
| 10.31.0.1 | cp, `lab0` | gNB GTP-U endpoint |
| 10.107.0.1:9000 | cp, `lab0` | DN UDP echo |
| 10.100.17.0/28 | UE pool (allocated by pfcpsim) | |
| 192.168.1{1,2}{3,6}.0/24 | CloudLab link addresses | used only to find the interfaces |

## Creating the profile

1. Put this directory in a **public** git repository (CloudLab clones it to
   `/local/repository` on every node). `profile.py` must be at the top level.
2. CloudLab → Experiments → Create Experiment Profile → **Git Repo**, and paste
   the repository URL.
3. Instantiate. Parameters:
   - **hwtype:** any type with at least one experiment port. BESS runs in
     af_packet mode, so the NIC doesn't need a DPDK driver (the BCM5709 problem
     doesn't apply).
   - **upfRef:** the omec-project/upf branch, tag or commit to build (default
     `main`). Set it to the commit your SD-Core deployment uses.
   - **autoStart:** off installs packages only.
   - **multiplex** (advanced): on by default, so every LAN is a VLAN over one
     port per node.

## What happens at boot

Everything is logged to `/local/logs/setup.log`. Each node creates
`/local/setup.done` when it has finished.

- **UPF nodes** (`setup-upf.sh`, `run-upf.sh`):
  - install Docker and reserve hugepages
  - build `upf-bess` and `upf-pfcp` from source with `make docker-build`.
    This takes 20–40 minutes and logs to `/local/logs/upf-build.log`.
  - generate `upf.jsonc` (af_packet, `peers: []`, Node ID = N4 IP,
    `enable_ue_ip_alloc: false`)
  - start pause, bess (`bessctl run up4`), bess-pfcp and bess-routectl, the way
    upstream `scripts/docker_setup.sh` does. The N4 interface is moved into the
    UPF's namespace too, so pfcpiface has its own address with no Docker NAT.
- **cp** (`setup-cp.sh`):
  - add the addresses and the edge routes
  - start the DN echo service
  - install Go 1.24, build the proxy from `pfcp-proxy/` and run it as a
    systemd service (`pfcp-proxy.service`)
  - build pfcpsim from source and run it on its own Docker network

## Test 1: pass-through (works with proxy milestone 1)

On `cp`:

```
/local/repository/scripts/sessions.sh create 4      # pfcpsim → proxy → upf-edge
/local/repository/scripts/sessions.sh show          # proxy journal: SEIDs, legs, TEIDs
curl -s 10.0.4.10:8081/v1/sessions | jq .           # full journal
sudo /local/repository/scripts/probe.py             # traffic through upf-edge
```

`probe.py` reads the session's TEID and UE IP from the proxy. It sends GTP-U as
the gNB and prints one line per second, including which link the replies came
back on.

Checks:
- replies arrive via `edge`
- `sessions.sh show` lists every pfcpsim session with an `edge:active` leg
- `journalctl -u pfcp-proxy` shows the UPF and SMF associations and no errors

## Test 2: cutover

```
sudo /local/repository/scripts/probe.py --pps 1000      # shell 1
sudo /local/repository/scripts/cutover.sh central        # shell 2
```

**With proxy milestone 1 this test is expected to fail.** upf-central has no
sessions, so replies stop at the cutover and come back when you run
`cutover.sh edge`. Once the proxy can migrate (replay to central plus
dual-write), the same commands measure the real outage. Run the migration
first, then the cutover. probe.py reports the longest gap and the first
sequence number answered via central.

To try pass-through with central as the active UPF instead, edit `-active` in
`/etc/systemd/system/pfcp-proxy.service`, then run `systemctl daemon-reload &&
systemctl restart pfcp-proxy && sessions.sh reset`, and `cutover.sh central`.

## Operating notes

- **Restarting a UPF:** `sudo /local/repository/scripts/run-upf.sh restart`.
  `status` shows containers, addresses and the pfcpiface log.
- **Do not `docker rm pause` by hand.** With multiplexing, the UPF interfaces
  are VLAN devices, and the kernel deletes them along with the namespace.
  `run-upf.sh stop` moves them back first. If they are lost anyway, reboot the
  node.
- **After the proxy restarts**, pfcpsim still believes it is associated: run
  `sessions.sh reset` before creating sessions again.
- **UE pool limit:** the pool is a /28, so at most 14 sessions.
- **pfcpsim behaviour:** it allocates F-TEIDs itself (explicit TEIDs, no
  CHOOSE), so the proxy's CHOOSE-learning path isn't exercised in this lab. The
  proxy's unit tests cover it.
- **SDF filter:** pfcpsim's sessions use the SDF filter from its README (UE
  port 81), so the probe sends from UE port 81 to the DN echo on port 9000.

## Files

```
profile.py              geni-lib profile: 3 nodes, 5 links
scripts/common.sh       addresses and helpers
scripts/setup-upf.sh    build and configure BESS-UPF
scripts/run-upf.sh      start/stop/restart/status of the UPF containers
scripts/setup-cp.sh     proxy, pfcpsim, gNB/DN endpoints
scripts/cutover.sh      move U17's routes to edge or central
scripts/sessions.sh     pfcpsim wrapper (create/delete/show/reset)
scripts/probe.py        GTP-U probe with per-link accounting
scripts/dn_echo.py      UDP echo on the DN address
pfcp-proxy/             proxy source (milestone 1)
```
