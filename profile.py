"""Minimal three-node lab for the PFCP proxy and U17 relocation.

* `cp`: pfcpsim (acting as the SMF), the PFCP proxy, the gNB and DN endpoints
  and the cutover switch.
* `upf-edge`, `upf-central`: BESS-UPF (omec-project/upf) in af_packet mode.
  Both own the same N3 address (10.30.17.1).

Instructions:
Setup runs at boot and takes about 30 minutes, mostly building the BESS images.
Watch it with `tail -f /local/logs/setup.log` on each node. When
`/local/setup.done` exists on all three nodes, log in to `cp` and run:

    /local/repository/scripts/sessions.sh create 4
    sudo /local/repository/scripts/probe.py          # GTP-U probe through the active UPF
    sudo /local/repository/scripts/cutover.sh central   # in another shell

`curl -s 10.0.4.10:8081/v1/sessions` shows the proxy's session journal.
See README.md in the repository for addressing and details.
"""

import geni.portal as portal
import geni.rspec.pg as pg

UBUNTU22 = "urn:publicid:IDN+emulab.net+image+emulab-ops//UBUNTU22-64-STD"

pc = portal.Context()
pc.defineParameter(
    "hwtype", "Hardware type (empty for any)", portal.ParameterType.NODETYPE, "",
    longDescription="All three nodes use this type. It needs at least one experiment "
    "port. Any NIC works, because BESS runs in af_packet mode.")
pc.defineParameter(
    "image", "Disk image", portal.ParameterType.IMAGE, UBUNTU22, advanced=True)
pc.defineParameter(
    "upfRef", "omec-project/upf git ref (branch, tag or commit)",
    portal.ParameterType.STRING, "main",
    longDescription="Set this to the commit your SD-Core deployment uses to test that version.")
pc.defineParameter(
    "autoStart", "Build and start everything at boot", portal.ParameterType.BOOLEAN, True,
    longDescription="If false, the nodes only install packages. Run the setup scripts by hand.")
pc.defineParameter(
    "multiplex", "Carry all LANs as VLANs over one port per node",
    portal.ParameterType.BOOLEAN, True, advanced=True,
    longDescription="cp has five links and each UPF has three. With multiplexing, "
    "one physical port per node is enough.")
params = pc.bindParameters()

request = pc.makeRequestRSpec()

# Addressing. These are the addresses CloudLab puts on the links, so the setup
# scripts can find each interface by IP. The scripts then add the
# relocation-specific addresses (10.30.17.1 on both UPFs, and so on).
NETMASK24 = "255.255.255.0"
LANS = {
    # name:      [(node, ip), ...]
    "n4":        [("cp", "10.0.4.10"), ("upf-edge", "10.0.4.20"), ("upf-central", "10.0.4.21")],
    "n3-edge":   [("cp", "192.168.113.1"), ("upf-edge", "192.168.113.2")],
    "n6-edge":   [("cp", "192.168.116.1"), ("upf-edge", "192.168.116.2")],
    "n3-central": [("cp", "192.168.123.1"), ("upf-central", "192.168.123.2")],
    "n6-central": [("cp", "192.168.126.1"), ("upf-central", "192.168.126.2")],
}

nodes = {}
for name, role in [("cp", "cp"), ("upf-edge", "edge"), ("upf-central", "central")]:
    n = request.RawPC(name)
    n.disk_image = params.image
    if params.hwtype:
        n.hardware_type = params.hwtype
    if role == "cp":
        cmd = "sudo bash /local/repository/scripts/setup-cp.sh"
    else:
        cmd = "sudo bash /local/repository/scripts/setup-upf.sh %s %s" % (role, params.upfRef)
    if not params.autoStart:
        cmd = "sudo bash /local/repository/scripts/install-base.sh"
    n.addService(pg.Execute(shell="bash", command=cmd))
    nodes[name] = n

for lan_name, members in LANS.items():
    lan = request.LAN(lan_name) if len(members) > 2 else request.Link(lan_name)
    if params.multiplex:
        lan.link_multiplexing = True
        lan.vlan_tagging = True
        lan.best_effort = True
    for node_name, ip in members:
        iface = nodes[node_name].addInterface("if-" + lan_name)
        iface.addAddress(pg.IPv4Address(ip, NETMASK24))
        lan.addInterface(iface)

pc.printRequestRSpec(request)
