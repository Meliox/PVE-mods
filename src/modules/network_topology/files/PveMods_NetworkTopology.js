Ext.define('PVE.mod.NetworkTopologyModel', {
    singleton: true,

    nodeWidth: 196,
    nodeHeight: 58,
    gapX: 150,
    maxGapX: 700,
    gapY: 14,
    padding: 24,
    legendHeight: 34,
    cacheTTL: 120000,
    ipCacheTTL: 60000,
    maxIPLines: 6,
    lineHeight: 14,

    kinds: {
        eth: { label: 'Physical NIC', color: '#43a047' },
        bond: { label: 'Bond', color: '#8e24aa' },
        vlan: { label: 'VLAN', color: '#fb8c00' },
        bridge: { label: 'Bridge', color: '#1e88e5' },
        port: { label: 'OVS port', color: '#00897b' },
        vnet: { label: 'SDN vnet / unknown bridge', color: '#00acc1' },
        qemu: { label: 'Virtual machine', color: '#546e7a' },
        lxc: { label: 'Container', color: '#8d6e63' },
        other: { label: 'Other', color: '#757575' },
    },

    typeNames: {
        eth: 'Network Device',
        bridge: 'Linux Bridge',
        bond: 'Linux Bond',
        vlan: 'Linux VLAN',
        OVSBridge: 'OVS Bridge',
        OVSBond: 'OVS Bond',
        OVSPort: 'OVS Port',
        OVSIntPort: 'OVS IntPort',
        vnet: 'SDN vnet',
        vrf: 'VRF',
        alias: 'Alias',
    },

    kindOf: function (type) {
        return {
            eth: 'eth', alias: 'eth', bond: 'bond', OVSBond: 'bond', vlan: 'vlan',
            bridge: 'bridge', OVSBridge: 'bridge', OVSPort: 'port', OVSIntPort: 'port',
            vnet: 'vnet',
        }[type] || 'other';
    },

    esc: function (value) {
        return String(value ?? '').replace(/[&<>"']/g, c => ({
            '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
        })[c]);
    },

    text: function (value) {
        return typeof gettext === 'function' ? gettext(value) : value;
    },

    firstLine: function (value) {
        return String(value ?? '').split('\n').map(line => line.replace(/^[#>*\s]+/, '').trim()).find(Boolean) || '';
    },

    split: function (value) {
        return String(value ?? '').split(/[\s,]+/).filter(item => item && item !== 'none');
    },

    parseNic: function (type, key, value) {
        const nic = { id: key, firewall: false, linkDown: false, ips: [], configIps: [] };
        String(value ?? '').split(',').forEach((part, index) => {
            const match = part.trim().match(/^([^=]+)=(.*)$/);
            if (!match) {
                return;
            }
            const [, name, setting] = match;
            if (['bridge', 'tag', 'trunks', 'rate'].includes(name)) {
                nic[name] = setting;
            } else if (name === 'firewall') {
                nic.firewall = setting === '1';
            } else if (name === 'link_down') {
                nic.linkDown = setting === '1';
            } else if (name === 'hwaddr') {
                nic.mac = setting;
            } else if ((name === 'ip' || name === 'ip6') && type === 'lxc') {
                if (/^[0-9a-f:.]+\/\d+$/i.test(setting)) {
                    nic.configIps.push(setting);
                }
            } else if (name === 'name' && type === 'lxc') {
                nic.ifname = setting;
            } else if (type === 'qemu' && index === 0) {
                nic.model = name;
                if (/^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/i.test(setting)) {
                    nic.mac = setting;
                }
            }
        });
        return nic;
    },

    // Only NICs attached to a bridge/vnet can be placed in the topology.
    guestNics: function (type, config) {
        return Object.keys(config || {})
            .filter(key => /^net\d+$/.test(key))
            .sort((a, b) => parseInt(a.slice(3), 10) - parseInt(b.slice(3), 10))
            .map(key => this.parseNic(type, key, config[key]))
            .filter(nic => nic.bridge);
    },

    usableIP: function (address) {
        const ip = String(address ?? '').split('/')[0].split('%')[0].toLowerCase();
        return !!ip && !ip.startsWith('127.') && !ip.startsWith('169.254.') && !ip.startsWith('fe80:')
            && ip !== '::1' && ip !== '::' && ip !== '0.0.0.0';
    },

    // LXC /interfaces returns an array, the QEMU agent returns { result: [...] }.
    // Result: [{ name, mac, ips }] for every interface that has a usable address.
    parseGuestIPs: function (data) {
        const me = this;
        const list = Array.isArray(data) ? data : (data && data.result) || [];
        const entries = [];
        list.forEach(entry => {
            const found = Array.isArray(entry['ip-addresses'])
                ? entry['ip-addresses'].map(item => (item['ip-address'] === undefined ? '' : String(item['ip-address'])
                    .split('%')[0] + (item.prefix === undefined ? '' : `/${item.prefix}`)))
                : [entry.inet, entry.inet6];
            const ips = found.filter(ip => me.usableIP(ip))
                .sort((a, b) => (a.includes(':') ? 1 : 0) - (b.includes(':') ? 1 : 0));
            if (ips.length) {
                entries.push({
                    name: entry.name || '',
                    mac: String(entry['hardware-address'] || entry.hwaddr || '').toLowerCase(),
                    ips,
                });
            }
        });
        return entries;
    },

    // IPs on an interface matching a NIC MAC go to that NIC (VLAN sub-interfaces share the MAC);
    // the rest (tunnels, PPPoE, docker bridges, ...) belong to the guest as a whole.
    applyGuestIPs: function (guest, entries) {
        const macs = new Set(guest.nics.map(nic => (nic.mac || '').toLowerCase()).filter(Boolean));
        guest.nics.forEach(nic => {
            const mac = (nic.mac || '').toLowerCase();
            nic.ips = mac ? [].concat(...entries.filter(entry => entry.mac === mac).map(entry => entry.ips)) : [];
        });
        guest.otherIps = [].concat(...entries.filter(entry => !macs.has(entry.mac))
            .map(entry => entry.ips.map(ip => ({ name: entry.name, ip }))));
    },

    guestIPs: function (guest) {
        const all = [].concat(...(guest.nics || []).map(nic => this.nicIPs(nic)),
            (guest.otherIps || []).map(item => item.ip));
        return [...new Set(all)];
    },

    nicIPs: function (nic) {
        return nic.ips && nic.ips.length ? nic.ips : (nic.configIps || []);
    },

    // ifaces: /nodes/{node}/network data; guests: [{ type, vmid, name, status, nics }]
    build: function (ifaces, guests, guestMode) {
        const me = this;
        const nodes = new Map();
        const edges = new Map();
        const stats = { guests: 0, hiddenGuests: 0 };

        const addNode = function (id, props) {
            if (!nodes.has(id)) {
                nodes.set(id, Object.assign({ id, details: [], active: null }, props));
            }
            return nodes.get(id);
        };
        const addEdge = function (from, to, props) {
            const key = `${from}>${to}`;
            let edge = edges.get(key);
            if (!edge) {
                edge = { id: key, from, to, labels: [], tags: [], trunks: [], untagged: false, down: true };
                edges.set(key, edge);
            }
            (props.labels || []).forEach(label => {
                if (label && !edge.labels.includes(label)) {
                    edge.labels.push(label);
                }
            });
            (props.tags || []).forEach(tag => {
                if (!edge.tags.includes(String(tag))) {
                    edge.tags.push(String(tag));
                }
            });
            (props.trunks || []).forEach(trunk => edge.trunks.push(trunk));
            edge.untagged = edge.untagged || !!props.untagged;
            if (props.up !== false) {
                edge.down = false;
            }
            return edge;
        };
        const hostId = name => `h:${name}`;

        // Interfaces referenced as ports/slaves but not listed by the API (e.g. eno1.10).
        const hostNode = function (name) {
            const id = hostId(name);
            if (nodes.has(id)) {
                return nodes.get(id);
            }
            const vlan = name.match(/^(.+)\.(\d+)$/);
            const node = addNode(id, {
                kind: vlan ? 'vlan' : 'other', label: name, host: true, synthetic: true,
                subtitle: vlan ? `VLAN ${vlan[2]} ${me.text('on')} ${vlan[1]}` : me.text('Not configured'),
            });
            if (vlan) {
                node.vlanId = vlan[2];
                addEdge(hostNode(vlan[1]).id, id, { labels: [`VLAN ${vlan[2]}`], tags: [vlan[2]] });
            }
            return node;
        };

        (ifaces || []).forEach(iface => {
            const addresses = [iface.cidr, iface.cidr6].filter(Boolean);
            const typeName = me.typeNames[iface.type] || iface.type;
            const details = [`${me.text('Type')}: ${typeName}`];
            addresses.forEach(address => details.push(`${me.text('Address')}: ${address}`));
            [iface.gateway, iface.gateway6].filter(Boolean)
                .forEach(gateway => details.push(`${me.text('Gateway')}: ${gateway}`));
            if (iface.bond_mode) {
                details.push(`${me.text('Bond mode')}: ${iface.bond_mode}`);
            }
            if (iface.bridge_vlan_aware) {
                details.push(`${me.text('VLAN aware')}: ${iface.bridge_vids || ''}`.trim());
            }
            if (iface.comments) {
                details.push(String(iface.comments).trim());
            }
            addNode(hostId(iface.iface), {
                kind: me.kindOf(iface.type), label: iface.iface, host: true, synthetic: false,
                active: !!iface.active, subtitle: me.firstLine(iface.comments),
                address: addresses.join(', ')
                    || (iface.method === 'dhcp' || iface.method6 === 'dhcp' ? 'DHCP' : '')
                    || (iface.bridge_vlan_aware ? `VLANs ${iface.bridge_vids || '2-4094'}` : ''),
                vlanAware: !!iface.bridge_vlan_aware, details,
            });
        });

        (ifaces || []).forEach(iface => {
            const id = hostId(iface.iface);
            me.split(iface.bridge_ports || iface.ovs_ports).forEach(port => {
                addEdge(hostNode(port).id, id, {});
            });
            me.split(iface.slaves || iface.ovs_bonds).forEach(slave => {
                addEdge(hostNode(slave).id, id, {});
            });
            if (iface.ovs_bridge) {
                addEdge(id, hostNode(iface.ovs_bridge).id, {});
                if (iface.ovs_tag) {
                    nodes.get(id).details.push(`VLAN: ${iface.ovs_tag}`);
                }
            }
            if (me.kindOf(iface.type) === 'vlan') {
                const match = iface.iface.match(/^(.+)\.(\d+)$/);
                const raw = iface['vlan-raw-device'] || (match && match[1]);
                const tag = iface['vlan-id'] || (match && match[2]);
                if (raw) {
                    addEdge(hostNode(raw).id, id, { labels: tag ? [`VLAN ${tag}`] : [], tags: tag ? [tag] : [] });
                }
                if (tag) {
                    const vlanNode = nodes.get(id);
                    vlanNode.vlanId = String(tag);
                    vlanNode.details.push(`VLAN: ${tag}`);
                    vlanNode.subtitle = vlanNode.subtitle
                        || `VLAN ${tag}${raw ? ` ${me.text('on')} ${raw}` : ''}`;
                }
            }
        });

        (guests || []).forEach(guest => {
            if (guestMode === 'none' || (guestMode === 'running' && guest.status !== 'running')) {
                return;
            }
            const nics = guest.nics || [];
            if (!nics.length) {
                stats.hiddenGuests++;
                return;
            }
            stats.guests++;
            const running = guest.status === 'running';
            const id = `g:${guest.type}/${guest.vmid}`;
            const guestLines = function () {
                const ips = me.guestIPs(guest);
                if (!ips.length) {
                    return [nics.length === 1
                        ? (nics[0].mac || nics[0].id) : `${nics.length} ${me.text('network devices')}`];
                }
                return ips.length > me.maxIPLines
                    ? [...ips.slice(0, me.maxIPLines - 1), `+${ips.length - me.maxIPLines + 1} ${me.text('more')}`]
                    : ips;
            };
            const details = [
                `${guest.type === 'qemu' ? me.text('Virtual Machine') : me.text('LXC Container')} ${guest.vmid}`,
                `${me.text('Status')}: ${guest.status}`,
            ];
            nics.forEach(nic => {
                details.push([
                    nic.id, nic.model || nic.ifname, nic.mac, `${me.text('Bridge')} ${nic.bridge}`,
                    me.nicIPs(nic).join(', '),
                    nic.tag && `VLAN ${nic.tag}`, nic.trunks && `trunks ${nic.trunks}`,
                    nic.rate && `rate ${nic.rate}`, nic.firewall && me.text('firewall'),
                    nic.linkDown && me.text('link down'),
                ].filter(Boolean).join(' · '));
            });
            addNode(id, {
                kind: guest.type, guest: true, vmid: guest.vmid, guestType: guest.type,
                label: `${guest.vmid}${guest.name ? ` ${guest.name}` : ''}`,
                subtitle: '',
                lines: guestLines(),
                active: running, details,
            });
            (guest.otherIps || []).forEach(item => {
                details.push(`${item.name}: ${item.ip}`);
            });
            nics.forEach(nic => {
                const bridge = hostNode(nic.bridge);
                if (bridge.synthetic && bridge.kind === 'other') {
                    bridge.kind = 'vnet';
                    bridge.subtitle = me.text('SDN vnet or unknown bridge');
                    bridge.details.push(bridge.subtitle);
                }
                const untagged = !!bridge.vlanAware && !nic.tag;
                const label = [nic.id, nic.tag && `VLAN ${nic.tag}`, nic.trunks && `trunks ${nic.trunks}`,
                    untagged && !nic.trunks && me.text('untagged')].filter(Boolean).join(' ');
                const edge = addEdge(bridge.id, id, {
                    labels: [label], up: running && !nic.linkDown, untagged,
                    tags: nic.tag ? [nic.tag] : [], trunks: nic.trunks ? [nic.trunks] : [],
                });
                edge.firewall = edge.firewall || nic.firewall;
            });
        });

        return { nodes, edges, stats };
    },

    // Assigns layer/x/y to every node and returns the canvas size.
    layout: function (graph, gapX) {
        const me = this;
        gapX = gapX ?? me.gapX;
        const nodes = [...graph.nodes.values()];
        const preds = new Map(nodes.map(node => [node.id, []]));
        const succs = new Map(nodes.map(node => [node.id, []]));
        graph.edges.forEach(edge => {
            succs.get(edge.from).push(edge.to);
            preds.get(edge.to).push(edge.from);
        });

        const depth = new Map();
        const visiting = new Set();
        const layerOf = function (id) {
            if (depth.has(id)) {
                return depth.get(id);
            }
            if (visiting.has(id)) {
                return 0;
            }
            visiting.add(id);
            let value = 0;
            preds.get(id).forEach(pred => { value = Math.max(value, layerOf(pred) + 1); });
            visiting.delete(id);
            depth.set(id, value);
            return value;
        };
        nodes.forEach(node => { node.layer = layerOf(node.id); });

        // Bridges form one hub column so guests only connect to the adjacent column.
        const byId = id => graph.nodes.get(id);
        const isBridge = node => node.kind === 'bridge' || node.kind === 'vnet';
        const hubs = nodes.filter(node => !node.guest && isBridge(node)
            && !preds.get(node.id).some(id => isBridge(byId(id))));
        const hubLayer = Math.max(0, ...hubs.map(node => node.layer));
        hubs.forEach(node => { node.layer = hubLayer; });
        for (let pass = 0; pass < nodes.length; pass++) {
            let moved = false;
            graph.edges.forEach(edge => {
                if (byId(edge.to).layer <= byId(edge.from).layer && !byId(edge.to).guest) {
                    byId(edge.to).layer = byId(edge.from).layer + 1;
                    moved = true;
                }
            });
            if (!moved) {
                break;
            }
        }
        // Pull the remaining nodes next to what they feed so edges stay short.
        nodes.filter(node => !node.guest && !hubs.includes(node))
            .sort((a, b) => b.layer - a.layer)
            .forEach(node => {
                const next = succs.get(node.id).filter(id => !byId(id).guest).map(id => byId(id).layer);
                if (next.length && Math.min(...next) - 1 > node.layer) {
                    node.layer = Math.min(...next) - 1;
                }
            });

        // All guests share the last column.
        const hostMax = Math.max(-1, ...nodes.filter(node => !node.guest).map(node => node.layer));
        nodes.filter(node => node.guest).forEach(node => { node.layer = hostMax + 1; });

        const used = [...new Set(nodes.map(node => node.layer))].sort((a, b) => a - b);
        const columns = used.map(layer => nodes.filter(node => node.layer === layer));
        columns.forEach((column, index) => column.forEach(node => { node.layer = index; }));

        const compare = (a, b) => (a.guest && b.guest
            ? a.vmid - b.vmid
            : a.label.localeCompare(b.label, undefined, { numeric: true }));
        columns.forEach(column => column.sort(compare));

        // Barycenter sweeps reduce edge crossings.
        const rank = new Map();
        const reindex = () => columns.forEach(column => column.forEach((node, index) => {
            rank.set(node.id, (index + 0.5) / column.length);
        }));
        const sweep = function (column, neighbours) {
            const keyed = column.map((node, index) => {
                const links = neighbours.get(node.id);
                const key = links.length
                    ? links.reduce((sum, id) => sum + rank.get(id), 0) / links.length
                    : rank.get(node.id);
                return { node, key, index };
            });
            keyed.sort((a, b) => a.key - b.key || a.index - b.index);
            keyed.forEach((item, index) => { column[index] = item.node; });
            reindex();
        };
        reindex();
        for (let pass = 0; pass < 6; pass++) {
            for (let i = 1; i < columns.length; i++) { sweep(columns[i], preds); }
            for (let i = columns.length - 2; i >= 0; i--) { sweep(columns[i], succs); }
        }

        nodes.forEach(node => {
            node.lines = node.lines || [node.address || ''];
            node.h = me.nodeHeight + (node.lines.length - 1) * me.lineHeight;
        });
        const heightOf = column => column.reduce((sum, node) => sum + node.h + me.gapY, -me.gapY);
        const tallest = Math.max(0, ...columns.map(heightOf));
        columns.forEach((column, index) => {
            let y = me.padding + me.legendHeight + (tallest - heightOf(column)) / 2;
            column.forEach(node => {
                node.x = me.padding + index * (me.nodeWidth + gapX);
                node.y = y;
                y += node.h + me.gapY;
            });
        });

        graph.columns = columns;
        graph.preds = preds;
        graph.succs = succs;
        return {
            width: 2 * me.padding + Math.max(1, columns.length) * me.nodeWidth
                + Math.max(0, columns.length - 1) * gapX,
            height: 2 * me.padding + me.legendHeight + tallest,
        };
    },

    // Every node and edge on a path through the given node (upstream and downstream).
    // The node, everything directly connected to it, and the links between them.
    neighbours: function (graph, id) {
        const nodes = new Set([id]);
        const edges = new Set();
        graph.preds.get(id).forEach(other => {
            nodes.add(other);
            edges.add(`${other}>${id}`);
        });
        graph.succs.get(id).forEach(other => {
            nodes.add(other);
            edges.add(`${id}>${other}`);
        });
        return { nodes, edges };
    },

    // The node and everything upstream of it (towards the physical NICs).
    upstream: function (graph, id) {
        const nodes = new Set([id]);
        const edges = new Set();
        const stack = [id];
        while (stack.length) {
            const current = stack.pop();
            graph.preds.get(current).forEach(other => {
                edges.add(`${other}>${current}`);
                if (!nodes.has(other)) {
                    nodes.add(other);
                    stack.push(other);
                }
            });
        }
        return { nodes, edges };
    },

    edgeHasVlan: function (edge, vlan) {
        if (vlan === 'untagged') {
            return edge.untagged;
        }
        const id = parseInt(vlan, 10);
        return edge.tags.includes(String(vlan)) || edge.trunks.some(trunk => String(trunk).split(';').some(part => {
            const [from, to] = part.split('-').map(Number);
            return id >= from && id <= (to === undefined ? from : to);
        }));
    },

    // VLAN ids seen on edges, sorted, with 'untagged' last when a VLAN-aware bridge has untagged ports.
    vlanList: function (graph) {
        const ids = new Set();
        let untagged = false;
        graph.edges.forEach(edge => {
            edge.tags.forEach(tag => ids.add(tag));
            edge.trunks.forEach(trunk => String(trunk).split(';').forEach(part => {
                const [from, to] = part.split('-').map(Number);
                if (to === undefined && Number.isFinite(from)) {
                    ids.add(String(from));
                }
            }));
            untagged = untagged || edge.untagged;
        });
        const list = [...ids].sort((a, b) => a - b);
        return untagged ? [...list, 'untagged'] : list;
    },

    // Edges carrying the VLAN plus everything upstream of them (their physical path).
    vlanSelection: function (graph, vlan) {
        const nodes = new Set();
        const edges = new Set();
        graph.edges.forEach(edge => {
            if (!this.edgeHasVlan(edge, vlan)) {
                return;
            }
            edges.add(edge.id);
            nodes.add(edge.from);
            nodes.add(edge.to);
            const up = this.upstream(graph, edge.from);
            up.nodes.forEach(id => nodes.add(id));
            up.edges.forEach(id => edges.add(id));
        });
        return { nodes, edges };
    },

    truncate: function (value, max) {
        value = String(value ?? '');
        return value.length > max ? `${value.slice(0, max - 1)}…` : value;
    },

    render: function (graph, size, options) {
        const me = this;
        const bg = (options && options.background) || '#ffffff';
        const W = me.nodeWidth;
        const esc = me.esc;
        const out = [];

        // Spread edge attachment points so edges sharing a node do not overlap.
        const offsets = new Map();
        const spread = function (key, list, otherY) {
            list.sort((a, b) => otherY(a) - otherY(b)).forEach((edge, index) => {
                offsets.set(`${key}:${edge.id}`, (index - (list.length - 1) / 2) * 7);
            });
        };
        const edgeList = [...graph.edges.values()];
        graph.nodes.forEach(node => {
            spread(`out:${node.id}`, edgeList.filter(edge => edge.from === node.id),
                edge => graph.nodes.get(edge.to).y);
            spread(`in:${node.id}`, edgeList.filter(edge => edge.to === node.id),
                edge => graph.nodes.get(edge.from).y);
        });

        out.push(`<svg class="pm-topo" xmlns="http://www.w3.org/2000/svg" width="${size.width}" `
            + `height="${size.height}" viewBox="0 0 ${size.width} ${size.height}" role="img">`);

        let lx = me.padding;
        Object.keys(me.kinds)
            .filter(kind => [...graph.nodes.values()].some(node => node.kind === kind))
            .forEach(kind => {
                const label = me.text(me.kinds[kind].label);
                out.push(`<g class="pm-legend"><rect x="${lx}" y="${me.padding - 4}" width="12" `
                    + `height="12" rx="3" fill="${me.kinds[kind].color}"/><text x="${lx + 18}" `
                    + `y="${me.padding + 6}">${esc(label)}</text></g>`);
                lx += 18 + label.length * 6.4 + 22;
            });

        const labels = [];
        edgeList.forEach(edge => {
            const from = graph.nodes.get(edge.from);
            const to = graph.nodes.get(edge.to);
            const x1 = from.x + W;
            const y1 = from.y + from.h / 2 + offsets.get(`out:${from.id}:${edge.id}`);
            const x2 = to.x;
            const y2 = to.y + to.h / 2 + offsets.get(`in:${to.id}:${edge.id}`);
            const dx = Math.max(40, (x2 - x1) / 2);
            const color = me.kinds[to.guest ? from.kind : to.kind].color;
            out.push(`<g class="pm-edge${edge.down && to.guest ? ' pm-down' : ''}" `
                + `data-edge="${esc(edge.id)}"><path d="M${x1},${y1} C${x1 + dx},${y1} `
                + `${x2 - dx},${y2} ${x2},${y2}" stroke="${color}"/></g>`);
            if (edge.labels.length) {
                labels.push({ edge, x: (x1 + x2) / 2, y: (y1 + y2) / 2 });
            }
        });
        labels.forEach(({ edge, x, y }) => {
            const full = edge.labels.join(', ') + (edge.firewall ? ` · ${me.text('firewall')}` : '');
            out.push(`<g class="pm-edge pm-elabel" data-edge="${esc(edge.id)}"><title>${esc(full)}`
                + `</title><text x="${x}" y="${y + 3}" text-anchor="middle" stroke="${bg}">`
                + `${esc(me.truncate(edge.labels.join(', '), 24))}${edge.firewall ? ' · FW' : ''}`
                + '</text></g>');
        });

        graph.nodes.forEach(node => {
            const color = me.kinds[node.kind].color;
            let status = '#9e9e9e';
            if (node.active) {
                status = '#43a047';
            } else if (node.active === false && !node.guest) {
                status = '#e53935';
            }
            const inactive = !node.guest && node.active === false;
            const H = node.h;
            out.push(`<g class="pm-node${node.guest ? ' pm-guest' : ''}${inactive ? ' pm-inactive' : ''}" `
                + `data-id="${esc(node.id)}"${node.guest
                    ? ` data-type="${esc(node.guestType)}" data-vmid="${esc(node.vmid)}"` : ''} `
                + `transform="translate(${node.x},${node.y})"><title>${esc(node.label)}\n`
                + `${esc(node.details.join('\n'))}</title>`
                + `<rect width="${W}" height="${H}" rx="6" fill="${bg}"/>`
                + `<rect width="${W}" height="${H}" rx="6" fill="${color}" fill-opacity="0.12" `
                + `stroke="${color}" stroke-width="1.4"/>`
                + `<rect width="6" height="${H}" rx="3" fill="${color}"/>`
                + `<circle cx="${W - 14}" cy="16" r="5" fill="${status}"/>`
                + `<text class="pm-t1" x="16" y="21">${esc(me.truncate(node.label, 22))}</text>`
                + `<text class="pm-t2" x="16" y="37">${esc(me.truncate(node.subtitle, 30))}</text>`
                + node.lines.map((line, index) => `<text class="pm-t3" x="16" y="${51 + index * me.lineHeight}">`
                    + `${esc(me.truncate(line, 32))}</text>`).join('')
                + '</g>');
        });

        out.push('</svg>');
        return out.join('');
    },

    css: '.pm-topo{font-family:-apple-system,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;'
        + 'user-select:none;display:block}'
        + '.pm-topo text{fill:currentColor;font-size:11px}'
        + '.pm-topo .pm-t1{font-size:13px;font-weight:600}'
        + '.pm-topo .pm-t2,.pm-topo .pm-t3{opacity:.75}'
        + '.pm-topo .pm-edge path{fill:none;stroke-width:1.7;opacity:.85}'
        + '.pm-topo .pm-edge.pm-down path{stroke-dasharray:6 4;opacity:.5}'
        + '.pm-topo .pm-elabel text{font-size:10px;paint-order:stroke;stroke-width:4px;opacity:.9}'
        + '.pm-topo .pm-node.pm-inactive{opacity:.65}'
        + '.pm-topo .pm-node.pm-guest{cursor:pointer}'
        + '.pm-topo.pm-hl .pm-node,.pm-topo.pm-hl .pm-edge{opacity:.15}'
        + '.pm-topo.pm-hl .pm-on{opacity:1}'
        + '.pm-topo-message{padding:20px}',
});

Ext.define('PVE.node.PVEModsNetworkTopology', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveModsNetworkTopology',

    scrollable: true,
    guestMode: 'all',
    zoom: 1,
    fitMode: true,
    maxFitZoom: 2,
    minZoom: 0.1,
    refreshInterval: 30000,
    maxConcurrent: 4,

    statics: {
        cssAdded: false,
    },

    initComponent: function () {
        const me = this;
        if (!me.nodename) {
            throw 'no node name specified';
        }
        if (!PVE.node.PVEModsNetworkTopology.cssAdded) {
            Ext.util.CSS.createStyleSheet(PVE.mod.NetworkTopologyModel.css, 'pve-mods-network-topology');
            PVE.node.PVEModsNetworkTopology.cssAdded = true;
        }

        me.configCache = new Map();
        me.ipCache = new Map();
        me.loadToken = 0;

        const guestItem = (text, mode) => ({
            text, xtype: 'menucheckitem', group: 'pm-topo-guests', checked: mode === me.guestMode,
            handler: () => { me.guestMode = mode; me.load(); },
        });

        Ext.apply(me, {
            tbar: [
                {
                    text: gettext('Reload'),
                    iconCls: 'fa fa-refresh',
                    handler: () => me.load(true),
                },
                {
                    text: gettext('Guests'),
                    iconCls: 'fa fa-desktop',
                    menu: {
                        items: [
                            guestItem(gettext('All guests'), 'all'),
                            guestItem(gettext('Running guests'), 'running'),
                            guestItem(gettext('Hide guests'), 'none'),
                        ],
                    },
                },
                {
                    text: gettext('VLAN'),
                    iconCls: 'fa fa-tags',
                    itemId: 'vlans',
                    disabled: true,
                    menu: { items: [] },
                },
                '-',
                {
                    iconCls: 'fa fa-search-minus',
                    tooltip: gettext('Zoom out'),
                    handler: () => me.setZoom(me.zoom / 1.2, true),
                },
                {
                    iconCls: 'fa fa-search-plus',
                    tooltip: gettext('Zoom in'),
                    handler: () => me.setZoom(me.zoom * 1.2, true),
                },
                { text: '100%', handler: () => me.setZoom(1, true) },
                {
                    text: gettext('Fit'),
                    itemId: 'fit',
                    enableToggle: true,
                    pressed: me.fitMode,
                    tooltip: gettext('Scale the topology to the window'),
                    toggleHandler: (button, pressed) => {
                        me.fitMode = pressed;
                        if (pressed) {
                            me.fit();
                        } else {
                            me.size = PVE.mod.NetworkTopologyModel.layout(me.graph);
                            me.renderCanvas();
                        }
                    },
                },
                '->',
                {
                    xtype: 'tbtext',
                    text: gettext('Hover a node to highlight what it connects to'),
                    style: 'opacity: 0.7',
                },
                '-',
                { xtype: 'tbtext', itemId: 'info', text: '' },
            ],
            items: [{ xtype: 'component', itemId: 'canvas', html: '' }],
            listeners: {
                afterrender: () => {
                    me.bindEvents();
                    me.load();
                },
                show: () => me.load(),
                resize: { fn: () => { if (me.fitMode) { me.fit(); } }, buffer: 100 },
                destroy: () => clearTimeout(me.timer),
            },
        });

        me.callParent();
    },

    bindEvents: function () {
        const me = this;
        const dom = me.down('#canvas').el.dom;
        const target = event => event.target.closest && event.target.closest('.pm-node');
        dom.addEventListener('mouseover', event => {
            const node = target(event);
            if (node && node !== me.hovered) {
                me.highlight(node.getAttribute('data-id'));
            }
        });
        dom.addEventListener('mouseout', event => {
            const next = event.relatedTarget;
            if (!next || !next.closest || !next.closest('.pm-node')) {
                me.highlight(null);
            }
        });
        dom.addEventListener('dblclick', event => {
            const node = target(event);
            if (node && node.getAttribute('data-vmid')) {
                me.openGuest(node.getAttribute('data-type'), node.getAttribute('data-vmid'));
            }
        });
    },

    highlight: function (id) {
        const me = this;
        const svg = me.down('#canvas').el.dom.querySelector('svg.pm-topo');
        me.hovered = null;
        if (!svg || !me.graph) {
            return;
        }
        const model = PVE.mod.NetworkTopologyModel;
        if (id) {
            me.hovered = svg.querySelector(`.pm-node[data-id="${CSS.escape(id)}"]`);
            me.markSelection(model.neighbours(me.graph, id));
        } else if (me.vlan) {
            me.markSelection(model.vlanSelection(me.graph, me.vlan));
        } else {
            me.markSelection(null);
        }
    },

    markSelection: function (selection) {
        const svg = this.down('#canvas').el.dom.querySelector('svg.pm-topo');
        if (!svg) {
            return;
        }
        svg.classList.toggle('pm-hl', !!selection);
        svg.querySelectorAll('.pm-node').forEach(el => {
            el.classList.toggle('pm-on', !!selection && selection.nodes.has(el.getAttribute('data-id')));
        });
        svg.querySelectorAll('.pm-edge').forEach(el => {
            el.classList.toggle('pm-on', !!selection && selection.edges.has(el.getAttribute('data-edge')));
        });
    },

    updateVlanMenu: function () {
        const me = this;
        const button = me.down('#vlans');
        const list = PVE.mod.NetworkTopologyModel.vlanList(me.graph);
        if (me.vlan && !list.includes(me.vlan)) {
            me.vlan = null;
        }
        const item = (text, value) => ({
            text, xtype: 'menucheckitem', group: 'pm-topo-vlan', checked: value === me.vlan,
            handler: () => { me.vlan = value; me.highlight(null); button.setText(value ? `VLAN ${text}` : gettext('VLAN')); },
        });
        button.menu.removeAll();
        button.menu.add([item(gettext('All'), null), ...list.map(vlan => item(vlan, vlan))]);
        button.setDisabled(!list.length);
        button.setText(me.vlan ? `VLAN ${me.vlan}` : gettext('VLAN'));
    },

    openGuest: function (type, vmid) {
        const provider = Ext.state.Manager.getProvider();
        if (!provider || !provider.encodeHToken) {
            return;
        }
        Ext.History.add(provider.encodeHToken(Object.assign({}, provider.UIState, {
            view: 'server', rid: `${type}/${vmid}`, ltab: 'tasks',
        })));
    },

    renderCanvas: function () {
        const me = this;
        me.hovered = null;
        me.down('#canvas').update(PVE.mod.NetworkTopologyModel.render(
            me.graph, me.size, { background: me.backgroundColor() }));
        me.applyZoom();
        me.highlight(null);
    },

    // Manual zoom leaves fit mode; fit mode follows window and diagram size.
    setZoom: function (zoom, manual) {
        const me = this;
        me.zoom = Math.min(3, Math.max(me.minZoom, zoom));
        if (manual && me.fitMode) {
            me.fitMode = false;
            me.down('#fit').toggle(false, true);
            me.size = PVE.mod.NetworkTopologyModel.layout(me.graph);
            me.renderCanvas();
        }
        me.applyZoom();
    },

    // Scales to the window and, when the window is wider than the diagram, widens the
    // gaps between columns so the whole area is used.
    fit: function () {
        const me = this;
        const model = PVE.mod.NetworkTopologyModel;
        if (!me.graph || !me.body) {
            return;
        }
        const width = me.body.getWidth() - 2;
        const height = me.body.getHeight() - 2;
        if (width <= 0 || height <= 0) {
            return;
        }
        const scaleFor = size => Math.min(me.maxFitZoom, width / size.width, height / size.height);
        let size = model.layout(me.graph);
        let zoom = scaleFor(size);
        const gaps = me.graph.columns.length - 1;
        if (gaps > 0 && size.width * zoom < width) {
            size = model.layout(me.graph, Math.min(model.maxGapX, model.gapX + (width / zoom - size.width) / gaps));
            zoom = scaleFor(size);
        }
        me.size = size;
        me.zoom = Math.max(me.minZoom, zoom);
        me.renderCanvas();
    },

    applyZoom: function () {
        const me = this;
        const svg = me.down('#canvas').el.dom.querySelector('svg.pm-topo');
        if (svg && me.size) {
            svg.setAttribute('width', Math.round(me.size.width * me.zoom));
            svg.setAttribute('height', Math.round(me.size.height * me.zoom));
        }
    },

    backgroundColor: function () {
        let dom = this.body.dom;
        while (dom && dom.nodeType === 1) {
            const color = getComputedStyle(dom).backgroundColor;
            if (color && !/^rgba\(.*,\s*0\)$|^transparent$/.test(color)) {
                return color;
            }
            dom = dom.parentNode;
        }
        return '#ffffff';
    },

    request: function (url, params) {
        return new Promise((resolve, reject) => Proxmox.Utils.API2Request({
            url, params, method: 'GET',
            success: response => resolve(response.result),
            failure: response => reject(response),
        }));
    },

    loadGuestNics: async function (guests, force) {
        const me = this;
        const model = PVE.mod.NetworkTopologyModel;
        const now = Date.now();
        const queue = guests.filter(guest => {
            const cached = me.configCache.get(`${guest.type}/${guest.vmid}`);
            if (!force && cached && now - cached.time < model.cacheTTL) {
                guest.nics = cached.nics;
                guest.agent = cached.agent;
                return false;
            }
            return true;
        });
        const worker = async function () {
            while (queue.length) {
                const guest = queue.shift();
                try {
                    const result = await me.request(
                        `/nodes/${me.nodename}/${guest.type}/${guest.vmid}/config`, { current: 1 });
                    guest.nics = model.guestNics(guest.type, result.data);
                    guest.agent = String((result.data || {}).agent ?? '').split(',')
                        .some(part => part === '1' || part === 'enabled=1');
                    me.configCache.set(`${guest.type}/${guest.vmid}`,
                        { time: Date.now(), nics: guest.nics, agent: guest.agent });
                } catch (error) {
                    guest.nics = [];
                }
            }
        };
        await Promise.all(Array.from({ length: me.maxConcurrent }, worker));
    },

    applyCachedIPs: function (guests) {
        const me = this;
        guests.forEach(guest => {
            const cached = me.ipCache.get(`${guest.type}/${guest.vmid}`);
            if (cached && cached.entries && guest.status === 'running') {
                PVE.mod.NetworkTopologyModel.applyGuestIPs(guest, cached.entries);
            }
        });
    },

    // Runtime IPs: LXC interfaces endpoint, or the QEMU guest agent (best effort).
    loadGuestIPs: async function (guests, force) {
        const me = this;
        const model = PVE.mod.NetworkTopologyModel;
        const now = Date.now();
        let changed = false;
        const queue = guests.filter(guest => {
            const cached = me.ipCache.get(`${guest.type}/${guest.vmid}`);
            return guest.status === 'running' && guest.nics.length && (guest.type === 'lxc' || guest.agent)
                && (force || !cached || now - cached.time >= model.ipCacheTTL);
        });
        const worker = async function () {
            while (queue.length) {
                const guest = queue.shift();
                const key = `${guest.type}/${guest.vmid}`;
                const url = `/nodes/${me.nodename}/${guest.type}/${guest.vmid}/`
                    + (guest.type === 'lxc' ? 'interfaces' : 'agent/network-get-interfaces');
                const previous = me.ipCache.get(key);
                me.ipCache.set(key, { time: Date.now(), entries: previous && previous.entries });
                try {
                    const result = await me.request(url);
                    const entries = model.parseGuestIPs(result.data);
                    changed = changed || JSON.stringify(entries) !== JSON.stringify(previous && previous.entries);
                    me.ipCache.set(key, { time: Date.now(), entries });
                    model.applyGuestIPs(guest, entries);
                } catch (error) {
                    // agent not running or unsupported: keep configured addresses only
                }
            }
        };
        await Promise.all(Array.from({ length: me.maxConcurrent }, worker));
        return changed;
    },

    load: async function (force) {
        const me = this;
        if (me.destroyed || !me.rendered) {
            return;
        }
        clearTimeout(me.timer);
        const token = ++me.loadToken;
        if (!me.graph) {
            me.down('#info').setText(gettext('Loading...'));
        }
        try {
            const none = () => ({ data: [] });
            const [network, qemu, lxc] = await Promise.all([
                me.request(`/nodes/${me.nodename}/network`),
                me.request(`/nodes/${me.nodename}/qemu`).catch(none),
                me.request(`/nodes/${me.nodename}/lxc`).catch(none),
            ]);
            const guests = [
                ...(qemu.data || []).map(item => Object.assign({ type: 'qemu' }, item)),
                ...(lxc.data || []).map(item => Object.assign({ type: 'lxc' }, item)),
            ].filter(item => !item.template).map(item => ({
                type: item.type, vmid: item.vmid, name: item.name, status: item.status, nics: [],
            }));
            if (me.guestMode !== 'none') {
                await me.loadGuestNics(
                    guests.filter(guest => me.guestMode === 'all' || guest.status === 'running'), force);
            }
            if (token !== me.loadToken || me.destroyed) {
                return;
            }
            me.applyCachedIPs(guests);
            me.draw(network.data || [], guests, !!network.changes);
            if (me.guestMode !== 'none' && await me.loadGuestIPs(guests, force)
                && token === me.loadToken && !me.destroyed) {
                me.draw(network.data || [], guests, !!network.changes);
            }
        } catch (error) {
            if (token !== me.loadToken || me.destroyed) {
                return;
            }
            me.graph = null;
            me.down('#canvas').update(`<div class="pm-topo-message">${
                (error && error.htmlStatus) || Ext.htmlEncode(String(error))}</div>`);
            me.down('#info').setText('');
        }
        if (token === me.loadToken && !me.destroyed) {
            me.timer = setTimeout(() => (me.isVisible(true) ? me.load() : undefined), me.refreshInterval);
        }
    },

    draw: function (ifaces, guests, pending) {
        const me = this;
        const model = PVE.mod.NetworkTopologyModel;
        const graph = model.build(ifaces, guests, me.guestMode);
        me.graph = graph;
        me.size = model.layout(graph);
        me.renderCanvas();
        if (me.fitMode) {
            me.fit();
        }
        me.updateVlanMenu();
        me.highlight(null);
        const parts = [`${ifaces.length} ${gettext('interfaces')}`];
        if (me.guestMode !== 'none') {
            parts.push(`${graph.stats.guests} ${gettext('guests')}`);
        }
        if (graph.stats.hiddenGuests) {
            parts.push(Ext.htmlEncode(`${graph.stats.hiddenGuests} ${gettext('guests not shown (no bridged network device or no access)')}`));
        }
        if (pending) {
            parts.push(`<b>${gettext('Pending network changes')}</b>`);
        }
        me.down('#info').setText(parts.join(' · '));
    },
});
