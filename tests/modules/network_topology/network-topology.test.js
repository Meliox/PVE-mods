const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

const source = fs.readFileSync(path.join(__dirname, '../../../src/modules/network_topology/files/PveMods_NetworkTopology.js'), 'utf8');
const definitions = {};
vm.runInNewContext(source, {
    Ext: { define: (name, value) => { definitions[name] = value; } },
    gettext: value => value,
});
const model = definitions['PVE.mod.NetworkTopologyModel'];

test('parses bridged guest NICs and associates live addresses by MAC', () => {
    const nics = model.guestNics('qemu', {
        net0: 'virtio=AA:BB:CC:DD:EE:01,bridge=vmbr0,tag=30,firewall=1',
        net1: 'virtio=AA:BB:CC:DD:EE:02',
    });
    assert.equal(nics.length, 1);
    assert.equal(nics[0].bridge, 'vmbr0');
    assert.equal(nics[0].tag, '30');
    assert.equal(nics[0].firewall, true);
    const entries = model.parseGuestIPs({ result: [
        { name: 'eth0', 'hardware-address': 'aa:bb:cc:dd:ee:01', 'ip-addresses': [
            { 'ip-address': '127.0.0.1', prefix: 8 },
            { 'ip-address': '192.0.2.10', prefix: 24 },
        ] },
        { name: 'tun0', 'ip-addresses': [{ 'ip-address': '2001:db8::1', prefix: 64 }] },
    ] });
    const guest = { nics };
    model.applyGuestIPs(guest, entries);
    assert.deepEqual(Array.from(nics[0].ips), ['192.0.2.10/24']);
    assert.deepEqual(Array.from(model.guestIPs(guest)), ['192.0.2.10/24', '2001:db8::1/64']);
});

test('builds and lays out bridge, VLAN and guest paths with escaped SVG', () => {
    const graph = model.build([
        { iface: 'eno1', type: 'eth', active: 1 },
        { iface: 'vmbr0', type: 'bridge', bridge_ports: 'eno1.30', bridge_vlan_aware: 1, active: 1 },
    ], [{
        type: 'qemu', vmid: 100, name: '<guest>', status: 'running',
        nics: model.guestNics('qemu', { net0: 'virtio=AA:BB:CC:DD:EE:01,bridge=vmbr0,tag=30' }),
    }], 'all');
    const size = model.layout(graph);
    assert.equal(graph.nodes.get('h:eno1.30').kind, 'vlan');
    assert.ok(graph.edges.has('h:eno1>h:eno1.30'));
    assert.ok(graph.edges.has('h:eno1.30>h:vmbr0'));
    assert.ok(graph.edges.has('h:vmbr0>g:qemu/100'));
    assert.ok(graph.nodes.get('h:eno1').x < graph.nodes.get('g:qemu/100').x);
    assert.ok(size.width > 0 && size.height > 0);
    const selected = model.vlanSelection(graph, '30');
    assert.ok(selected.edges.has('h:eno1>h:eno1.30'));
    assert.ok(selected.edges.has('h:vmbr0>g:qemu/100'));
    const svg = model.render(graph, size);
    assert.match(svg, /&lt;guest&gt;/);
    assert.doesNotMatch(svg, /<guest>/);
});

test('handles stopped containers, untagged bridges and trunk ranges', () => {
    const nics = model.guestNics('lxc', {
        net0: 'name=eth0,bridge=vmbr0,hwaddr=AA:BB:CC:DD:EE:02,ip=192.0.2.20/24,trunks=10-20',
    });
    const graph = model.build([{ iface: 'vmbr0', type: 'bridge', bridge_vlan_aware: 1 }],
        [{ type: 'lxc', vmid: 101, status: 'stopped', nics }], 'all');
    const edge = graph.edges.get('h:vmbr0>g:lxc/101');
    assert.equal(edge.down, true);
    assert.equal(model.edgeHasVlan(edge, '15'), true);
    assert.equal(model.edgeHasVlan(edge, '21'), false);
    assert.deepEqual(Array.from(model.guestIPs({ nics })), ['192.0.2.20/24']);
    assert.equal(model.build([], [{ type: 'lxc', vmid: 101, status: 'stopped', nics }], 'running').stats.guests, 0);
});
