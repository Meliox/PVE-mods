const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const test = require('node:test');

const source = fs.readFileSync(`${__dirname}/../../../src/modules/ups/files/PveMods_UPS.js`, 'utf8');

function setup(confirmAnswer = 'yes', user = 'root@pam', capability = user === 'root@pam') {
    const definitions = {};
    const requests = [];
    const created = [];
    const alerts = [];
    const confirmations = [];
    const timers = new Map();
    const timeouts = new Map();
    let timerId = 0;
    const encode = value => String(value).replace(/[&<>"']/g, char => ({
        '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
    })[char]);
    const context = {
        gettext: value => value,
        setInterval: (callback, interval) => { timers.set(++timerId, { callback, interval }); return timerId; },
        clearInterval: id => timers.delete(id),
        setTimeout: (callback, delay) => { timeouts.set(++timerId, { callback, delay }); return timerId; },
        clearTimeout: id => timeouts.delete(id),
        Proxmox: { UserName: user, Utils: { API2Request: request => {
            if (request.url.endsWith('/pve-mods-ups-capability') && capability !== null) {
                request.success({ result: { data: { manage: capability } } });
            } else {
                requests.push(request);
            }
        } } },
        Ext: {
            ClassManager: { get: name => definitions[name] },
            define: (name, definition) => { definitions[name] = definition; },
            apply: Object.assign,
            htmlEncode: encode,
            Msg: {
                alert(title, text) { alerts.push({ title, text }); },
                confirm(title, text, callback) {
                    confirmations.push({ title, text });
                    const answer = typeof confirmAnswer === 'function' ? confirmAnswer(title, callback) : confirmAnswer;
                    if (answer !== undefined) { callback(answer); }
                },
            },
            create: (type, options) => {
                if (type === 'Ext.data.Store') {
                    return {
                        data: [],
                        loadData(data) { this.data = data; },
                        removeAll() { this.data = []; },
                    };
                }
                if (type === 'Ext.toolbar.TextItem') {
                    return { ...options, setText(value) { this.text = value; } };
                }
                if (type.startsWith('Ext.form.field.')) {
                    const listeners = {};
                    return {
                        ...options,
                        value: options.value ?? '',
                        originalValue: options.value ?? '',
                        disabled: !!options.disabled,
                        getValue() { return this.value; },
                        setValue(value) {
                            const old = this.value;
                            this.value = value;
                            if (value !== old) {
                                options.listeners?.change?.(this, value, old);
                                (listeners.change || []).forEach(callback => callback(this, value, old));
                            }
                        },
                        on(event, callback) { (listeners[event] ||= []).push(callback); },
                        fire(event) { (listeners[event] || []).forEach(callback => callback(this)); },
                        setDisabled(value) { this.disabled = value; },
                        setVisible(value) { this.visible = value; },
                        resetOriginalValue() { this.originalValue = this.value; },
                        isDirty() { return type !== 'Ext.form.field.Display' && this.value !== this.originalValue; },
                    };
                }
                if (type === 'Ext.form.Panel') {
                    const form = {
                        ...options,
                        getForm() {
                            return {
                                isValid: () => form.valid !== false,
                                isDirty: () => options.items.some(item => item.isDirty?.()),
                                getValues: () => Object.fromEntries(options.items.filter(item => item.name && !item.disabled && item.xtype !== 'displayfield').map(item => [item.name, item.value || ''])),
                                findField: name => ({
                                    setValue(value) { options.items.find(item => item.name === name).value = value; },
                                    setDisabled(value) { options.items.find(item => item.name === name).disabled = value; },
                                }),
                            };
                        },
                    };
                    created.push(form);
                    return form;
                }
                if (type === 'Ext.tab.Panel') {
                    const classNames = {
                        pveModsUPSOptions: 'PVE.node.PVEModsUPSOptions',
                        pveModsUPSMonitors: 'PVE.node.PVEModsUPSMonitors',
                    };
                    const items = options.items.map(item => {
                        if (!classNames[item.xtype]) { return item; }
                        const component = { ...item, callParent() {}, setLoading() {},
                            setDisabled(value) { this.disabled = value; } };
                        definitions[classNames[item.xtype]].initComponent.call(component);
                        return component;
                    });
                    items.each = callback => items.forEach(callback);
                    return { ...options, items, activeTab: items[0], getActiveTab() { return this.activeTab; } };
                }
                if (type === 'PVE.node.PVEModsUPSServices') {
                    const component = { ...options, callParent() {}, setLoading() {} };
                    definitions[type].initComponent.call(component);
                    return component;
                }
                if (type === 'Ext.window.Window') {
                    const window = { ...options, show() {}, close() { this.closed = true; } };
                    created.push(window);
                    return window;
                }
                if (type === 'Proxmox.window.TaskViewer') {
                    const status = { destroy() { this.destroyed = true; } };
                    const items = [{ title: 'Output' }, status];
                    items.getAt = index => items[index];
                    const tabs = { items, remove(item, destroy) {
                        assert.equal(destroy, false);
                        items.splice(items.indexOf(item), 1);
                    } };
                    const task = { ...options, type, status, tabs,
                        down: () => tabs, on(event, handler) { this[event] = handler; }, show() { this.shown = true; } };
                    created.push(task);
                    return task;
                }
                if (type === 'Proxmox.window.TaskProgress') {
                    const task = { ...options, type, show() {} };
                    created.push(task);
                    return task;
                }
                if (type === 'PVE.node.PVEModsUPSConfig') {
                    const window = { ...options, on(event, handler) { this[event] = handler; }, show() {} };
                    created.push(window);
                    return window;
                }
                if (['PVE.node.PVEModsUPSBasic', 'PVE.node.PVEModsUPSOptions',
                    'PVE.node.PVEModsUPSMonitors', 'PVE.node.PVEModsUPSUsers', 'PVE.node.PVEModsUPSDevice'].includes(type)) {
                    const window = { ...options, show() {} };
                    created.push(window);
                    return window;
                }
                throw new Error(`Unexpected component ${type}`);
            },
        },
    };
    vm.runInNewContext(source, context);
    const panel = { nodename: 'node 1', isVisible: () => true, callParent() {},
        down(selector) {
            const item = [...this.columns, ...this.tbar].find(entry => entry.itemId === selector.slice(1));
            if (item) {
                item.setDisabled = value => { item.disabled = value; };
                item.setHidden = value => { item.hidden = value; };
            }
            return item;
        },
    };
    definitions['PVE.node.PVEModsUPS'].initComponent.call(panel);
    const runTimeouts = () => {
        const scheduled = [...timeouts.values()];
        timeouts.clear();
        scheduled.forEach(item => item.callback());
    };
    return { panel, requests, timers, timeouts, runTimeouts, definitions, created, alerts, confirmations };
}

test('polls the selected node and displays returned local devices', () => {
    const { panel, requests, timers } = setup();
    panel.listeners.afterrender();
    assert.equal(requests[0].url, '/nodes/node%201/pve-mods-ups');
    assert.equal(timers.size, 2);
    const timer = [...timers.values()][0];
    assert.equal(timer.interval, 3000);
    timer.callback();
    assert.equal(requests.length, 2, 'does not overlap an in-flight status request');
    requests[0].success({ result: { data: {
        devices: [{ name: 'rack', driver: 'usbhid-ups', values: {
            'device.model': '<test>', 'battery.charge': '0', 'ups.status': 'OL CHRG',
            'battery.runtime': '1216', 'ups.realpower': '0', 'ups.realpower.nominal': '300',
        } }],
        errors: ['<warning>'],
    } } });
    assert.equal(panel.store.data[0].charge, '0');
    assert.equal(panel.columns.find(column => column.dataIndex === 'model').renderer(panel.store.data[0].model), '&lt;test&gt;');
    assert.equal(panel.columns.find(column => column.dataIndex === 'status').renderer(panel.store.data[0].status), 'Online - Charging');
    assert.equal(panel.columns.find(column => column.dataIndex === 'status').renderer('OB <unknown>'), 'On battery - &lt;unknown&gt;');
    assert.equal(panel.columns.find(column => column.dataIndex === 'runtime').renderer(panel.store.data[0].runtime), '00:20:16');
    assert.equal(panel.store.data[0].power, '0');
    assert.equal(panel.tbar[0].text, 'Configuration');
    assert.equal(panel.tbar[1].text, '&lt;warning&gt;');
    timer.callback();
    assert.equal(requests.length, 3, 'automatically refreshes after a completed request');
    panel.listeners.hide();
    assert.equal(timers.size, 0);
});

test('UPS grid columns have usable minimum widths', () => {
    const { panel } = setup();
    assert.ok(panel.columns.every(column => column.minWidth >= 100));
    assert.ok(panel.columns.find(column => column.dataIndex === 'model').minWidth >= 160);
    assert.ok(panel.columns.find(column => column.dataIndex === 'status').minWidth >= 140);
    assert.ok(panel.columns.every(column => !column.width || column.width >= column.minWidth));
});

test('configuration stays visible but disabled for non-root users', () => {
    const { panel, requests, timers } = setup('yes', 'admin@pve');
    assert.notEqual(panel.tbar[0].hidden, true);
    assert.equal(panel.tbar[0].disabled, true);
    assert.equal(panel.columns.find(column => column.header === 'Overall status').hidden, true);
    panel.listeners.afterrender();
    assert.equal(requests.length, 1);
    assert.equal(requests[0].url, '/nodes/node%201/pve-mods-ups');
    assert.equal(timers.size, 2);
    panel.listeners.destroy();
    const root = setup();
    assert.equal(root.panel.tbar[0].disabled, true);
    root.panel.listeners.afterrender();
    assert.equal(root.panel.tbar[0].disabled, false);
});

test('delegated capability controls management and is revoked on failure', () => {
    const { panel, requests, timers } = setup('yes', 'operator@oidc', null);
    panel.listeners.afterrender();
    assert.equal(panel.tbar[0].disabled, true);
    const capability = requests[1];
    assert.equal(capability.url, '/nodes/node%201/pve-mods-ups-capability');
    capability.success({ result: { data: { manage: 1 } } });
    assert.equal(panel.tbar[0].disabled, false);
    assert.equal(panel.columns[0].hidden, false);
    assert.equal(requests[2].url, '/nodes/node%201/pve-mods-ups-services');
    [...timers.values()].find(timer => timer.interval === 30000).callback();
    requests[3].failure({ message: 'access <failed>' });
    assert.equal(panel.tbar[0].disabled, true);
    assert.equal(panel.columns[0].hidden, true);
    assert.equal(panel.tbar[2].text, 'access &lt;failed&gt;');
    requests[2].success({ result: { data: { units: [] } } });
    assert.equal(requests.length, 4, 'ignores stale overall-status response');
});

test('ignores a stale capability response after hiding', () => {
    const { panel, requests } = setup('yes', 'operator@oidc', null);
    panel.listeners.afterrender();
    panel.listeners.hide();
    requests[1].success({ result: { data: { manage: 1 } } });
    assert.equal(panel.tbar[0].disabled, true);
    assert.equal(panel.columns[0].hidden, true);
    assert.equal(requests.length, 2);
});

test('basic configuration stages edits to existing settings and protects drafts', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    assert.equal(requests[0].url, '/nodes/node%201/pve-mods-ups-basic');
    assert.equal(requests[1].url, '/nodes/node%201/pve-mods-ups-services');
    assert.equal(requests[2].url, '/nodes/node%201/pve-mods-ups-version');
    requests[1].success({ result: { data: { units: [] } } });
    requests[2].success({ result: { data: { client: 'upsc 2.8.4', server: 'upsd <test>', tested: true, errors: [] } } });
    requests[0].success({ result: { data: {
        mode: 'netserver', devices: [{ name: 'ups', driver: 'usbhid-ups', port: 'auto' }],
        nut_digest: 'nut-hash', ups_digest: 'ups-hash', staged: true, conflict: false,
    } } });
    const common = dialog.items[0].items[0];
    const deviceFields = dialog.items[0].items[1].items[0].items;
    const nameSelector = deviceFields.find(field => field.fieldLabel === 'Select UPS');
    assert.ok(deviceFields.find(field => field.name === 'new_name'));
    assert.equal(nameSelector.visible, false);
    assert.deepEqual(Array.from(dialog.buttons, button => button.text), ['Apply staged changes', 'Advanced', 'Close']);
    const fields = common.items[0].items;
    assert.equal(fields[0].getValue(), 'Client: upsc 2.8.4; Server: upsd &lt;test&gt;');
    assert.match(fields[1].getValue(), /Valid edits are staged automatically.*Apply staged changes/);
    assert.doesNotMatch(fields[1].getValue(), /Changes are staged, but not applied/);
    assert.equal(fields[2].getValue(), '');
    assert.equal(fields[2].visible, false, 'empty status does not leave a blank row');
    assert.match(fields[3].value, /Changing mode does not configure service dependencies/);
    assert.equal(fields[4].name, 'mode');
    assert.equal(fields.some(field => ['name', 'driver', 'port'].includes(field.name)), false);
    fields.find(field => field.name === 'mode').setValue('standalone');
    runTimeouts();
    assert.equal(requests[6].method, 'PUT');
    assert.equal(requests[6].params.mode, 'standalone');
    assert.equal('driver' in requests[6].params, false);
    assert.equal(requests[6].params.nut_digest, 'nut-hash');
    requests[6].success({ result: { data: null } });
    assert.equal(requests[7].method, 'GET');
    requests[7].success({ result: { data: {
        mode: 'netserver', devices: [{ name: 'ups', driver: 'nutdrv_qx', port: 'auto' }],
        nut_digest: 'nut-hash', ups_digest: 'ups-hash', staged: false, conflict: false,
    } } });
    assert.doesNotMatch(fields[1].getValue(), /Changes are staged/);
    common.loadSettings();
    requests[8].success({ result: { data: {
        mode: 'netserver', devices: [], nut_digest: 'nut-hash', ups_digest: 'ups-hash',
        staged: true, conflict: true,
    } } });
    assert.equal(fields[2].visible, true);
    assert.match(fields[2].getValue(), /Configuration changed on disk/);
});

test('advanced opens from a clean configuration and protects unstaged drafts', () => {
    const { requests, definitions, created, alerts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender(dialog);
    requests[0].success({ result: { data: {
        mode: 'netserver', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: true, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const mode = dialog.items[0].items[0].items[0].items.find(field => field.name === 'mode');
    mode.setValue('standalone');
    dialog.buttons.find(button => button.text === 'Advanced').handler();
    assert.equal(alerts.at(-1).title, 'Unsaved changes');
    assert.equal(dialog.closed, undefined);
    mode.setValue('netserver');
    dialog.buttons.find(button => button.text === 'Advanced').handler();
    assert.equal(dialog.closed, undefined, 'keeps the main configuration open');
    const advanced = created.at(-1);
    assert.equal(advanced.nodename, 'node 1');
    advanced.destroy();
    assert.equal(requests[6].url, '/nodes/node%201/pve-mods-ups-basic');
    assert.equal(requests[7].url, '/nodes/node%201/pve-mods-ups-services');
    requests[6].success({ result: { data: {
        mode: 'standalone', devices: [], nut_digest: 'new-nut', ups_digest: 'new-ups', staged: false, conflict: false,
    } } });
    assert.equal(mode.getValue(), 'standalone', 'refreshes configuration after Advanced closes');
});

test('returning from Advanced refreshes the selected device tab', () => {
    const { requests, definitions, created } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'netserver', devices: [{ name: 'staged-name' }], nut_digest: 'nut', ups_digest: 'ups',
        staged: true, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const tabs = dialog.items[0];
    tabs.activeTab = tabs.items[1];
    tabs.activeTab.deviceName = 'staged-name';
    dialog.buttons.find(button => button.text === 'Advanced').handler();
    created.at(-1).destroy();
    requests[6].success({ result: { data: {
        mode: 'netserver', devices: [{ name: 'live-name' }], nut_digest: 'nut', ups_digest: 'ups',
        staged: false, conflict: false,
    } } });
    assert.equal(tabs.activeTab.deviceName, 'live-name');
    assert.equal(requests[8].params.name, 'live-name', 'loads the restored selected device');
});

test('closing an unstaged Advanced window returns to Configuration without a task', () => {
    const { requests, definitions, created, confirmations } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'netserver', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    dialog.buttons.find(button => button.text === 'Advanced').handler();
    const advanced = created.at(-1);
    advanced.callParent = () => {};
    advanced.setLoading = () => {};
    advanced.close = function () {
        if (this.listeners.beforeclose() !== false) {
            this.destroyed = true;
            this.destroy();
        }
    };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(advanced);
    advanced.listeners.afterrender();
    requests[6].success({ result: { data: { text: 'live text', digest: 'abc', staged: false, conflict: false } } });
    advanced.buttons.find(button => button.text === 'Close').handler();
    assert.equal(requests[7].url, '/nodes/node%201/pve-mods-ups-pending');
    requests[7].success({ result: { data: { staged: 0 } } });
    assert.equal(advanced.destroyed, true);
    assert.equal(dialog.closed, undefined, 'the main window stays open');
    assert.equal(confirmations.length, 0);
    assert.equal(requests[8].url, '/nodes/node%201/pve-mods-ups-basic');
    assert.equal(requests[9].url, '/nodes/node%201/pve-mods-ups-services');
    assert.equal(created.some(item => item.upid), false, 'no task is opened');
});

test('NUT version failures are displayed without blocking common settings', () => {
    const { requests, definitions } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[2].failure({ message: 'tool <missing>' });
    assert.match(dialog.items[0].items[0].items[0].items[0].getValue(),
        /Unable to load NUT versions: tool &lt;missing&gt;/);
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [{ name: 'ups', driver: 'usbhid-ups', port: 'auto' }],
        nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    assert.equal(dialog.items[0].items[0].items[0].items.find(field => field.name === 'mode').getValue(), 'standalone');
});

test('overall status requires running services, a reachable UPS, and configured shutdown', () => {
    const { requests, definitions } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[1].success({ result: { data: { units: [
        { unit: 'nut-monitor.service', active: 'active' },
        { unit: 'nut-server.service', active: 'active' },
        { unit: 'nut-driver.target', active: 'active' },
    ] } } });
    const status = dialog.items[0].items[0].items[0].items.find(field => field.fieldLabel === 'Overall status');
    assert.match(status.getValue(), /^Active: <i class="fa fa-exclamation-circle warning" aria-hidden="true"><\/i> Unknown/);
    requests[3].success({ result: { data: { text: 'MODE=netserver\n', staged: false } } });
    requests[4].success({ result: { data: { staged: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' }, { key: 'SHUTDOWNCMD', value: '/sbin/shutdown -h now' },
    ] } } });
    requests[5].success({ result: { data: { devices: [{ values: { 'ups.status': 'OL' } }], errors: [] } } });
    assert.match(status.getValue(), /^Active: <i class="fa fa-check-circle good" aria-hidden="true"><\/i> Yes/);
    for (const label of ['Required NUT services running', 'UPS reachable', 'Node shutdown configured']) {
        assert.ok(status.getValue().includes(`${label}: <i class="fa fa-check-circle good" aria-hidden="true"></i> Yes`));
    }
    assert.match(status.getValue(), /not a guarantee/);
    assert.match(status.getValue(), /Monitor authentication and battery health are not checked/);
    const previous = status.getValue();
    dialog.items[0].items[0].items[1].loadSettings();
    requests[6].success({ result: { data: { units: [
        { unit: 'nut-monitor.service', active: 'active' },
        { unit: 'nut-server.service', active: 'active' },
        { unit: 'nut-driver.target', active: 'active' },
    ] } } });
    assert.equal(status.getValue(), previous, 'refresh does not clear a complete status');
    requests[7].success({ result: { data: { text: 'MODE=netserver', staged: false } } });
    requests[8].success({ result: { data: { staged: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' }, { key: 'SHUTDOWNCMD', value: '/sbin/shutdown' },
    ] } } });
    assert.equal(status.getValue(), previous, 'partial refresh results do not replace the complete status');
    requests[9].failure({ message: 'status unavailable' });
    assert.match(status.getValue(), /^Active: <i class="fa fa-exclamation-circle warning" aria-hidden="true"><\/i> Unknown/);
    assert.match(status.getValue(), /status unavailable/, 'a completed failed refresh is still shown');
});

test('overall status does not treat staged or failed checks as live success', () => {
    const { requests, definitions } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[1].success({ result: { data: { units: [
        { unit: 'nut-monitor.service', active: 'active' },
    ] } } });
    const common = dialog.items[0].items[0];
    const status = common.items[0].items.find(field => field.fieldLabel === 'Overall status');
    requests[3].success({ result: { data: { text: 'MODE=netclient\n', staged: false } } });
    requests[4].success({ result: { data: { staged: true, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' }, { key: 'SHUTDOWNCMD', value: '/sbin/shutdown' },
    ] } } });
    requests[5].failure({ message: 'connection <failed>' });
    assert.match(status.getValue(), /^Active: <i class="fa fa-exclamation-circle warning" aria-hidden="true"><\/i> Unknown/);
    assert.ok(status.getValue().includes('Required NUT services running: <i class="fa fa-check-circle good" aria-hidden="true"></i> Yes'));
    assert.ok(status.getValue().includes('Node shutdown configured: <i class="fa fa-exclamation-circle warning" aria-hidden="true"></i> Unknown'));
    assert.match(status.getValue(), /staged changes/);
    assert.match(status.getValue(), /connection &lt;failed&gt;/);
    common.items[1].loadSettings();
    requests[6].success({ result: { data: { units: [
        { unit: 'nut-monitor.service', active: 'active' },
    ] } } });
    requests[7].success({ result: { data: { text: 'MODE=netclient\n', staged: false } } });
    requests[8].success({ result: { data: { staged: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' }, { key: 'SHUTDOWNCMD', value: '/bin/true' },
    ] } } });
    requests[9].success({ result: { data: { devices: [{ values: { 'ups.status': 'OL' } }], errors: [] } } });
    assert.match(status.getValue(), /^Active: <i class="fa fa-times-circle critical" aria-hidden="true"><\/i> No/);
    assert.ok(status.getValue().includes('Node shutdown configured: <i class="fa fa-times-circle critical" aria-hidden="true"></i> No'));
});

test('overall status reports stopped services and ignores stale check responses', () => {
    const { requests, definitions } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[1].success({ result: { data: { units: [{ unit: 'nut-monitor.service', active: 'active' }] } } });
    const common = dialog.items[0].items[0];
    const status = common.items[0].items.find(field => field.fieldLabel === 'Overall status');
    common.items[1].loadSettings();
    requests[6].success({ result: { data: { units: [{ unit: 'nut-monitor.service', active: 'inactive' }] } } });
    requests[7].success({ result: { data: { text: 'MODE=netclient', staged: false } } });
    requests[8].success({ result: { data: { staged: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' }, { key: 'SHUTDOWNCMD', value: '/sbin/shutdown' },
    ] } } });
    requests[9].success({ result: { data: { devices: [], errors: [] } } });
    assert.match(status.getValue(), /^Active: <i class="fa fa-times-circle critical" aria-hidden="true"><\/i> No/);
    assert.ok(status.getValue().includes('Required NUT services running: <i class="fa fa-times-circle critical" aria-hidden="true"></i> No'));
    assert.ok(status.getValue().includes('UPS reachable: <i class="fa fa-times-circle critical" aria-hidden="true"></i> No'));
    requests[5].success({ result: { data: { devices: [{ values: { 'ups.status': 'OL' } }], errors: [] } } });
    assert.ok(status.getValue().includes('UPS reachable: <i class="fa fa-times-circle critical" aria-hidden="true"></i> No'));
});

test('settings tabs protect drafts and load polling for the selected UPS', () => {
    const { requests, definitions, alerts, runTimeouts } = setup('no');
    const dialog = { nodename: 'node 1', rendered: true, callParent() {}, setLoading() {}, close() { this.closed = true; } };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    const tabs = dialog.items[0];
    const common = tabs.items[0];
    const polling = tabs.items.find(item => item.group === 'device');
    assert.deepEqual(Array.from(tabs.items, item => item.title), [
        'Common', 'UPS device', 'Server', 'Monitor', 'Shutdown triggers', 'Shutdown timing',
        'Node shutdown', 'UPS shutdown', 'UPS polling', 'Notifications',
    ]);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [{ name: 'rack', driver: 'usbhid-ups', port: 'auto' }],
        nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    common.items[0].items.find(field => field.name === 'mode').setValue('netserver');
    assert.equal(tabs.listeners.beforetabchange(tabs, polling, common), false);
    assert.equal(alerts[0].title, 'Unsaved changes');
    common.items[0].items.find(field => field.name === 'mode').setValue('standalone');
    assert.notEqual(tabs.listeners.beforetabchange(tabs, polling, common), false);
    tabs.activeTab = polling;
    tabs.listeners.tabchange(tabs, polling);
    assert.equal(requests[6].params.group, 'device');
    assert.equal(requests[6].params.name, 'rack');
    requests[6].success({ result: { data: { digest: 'abc', staged: false, conflict: false, fields: [
        { key: 'pollinterval', value: '2' }, { key: 'pollfreq', value: '' },
    ] } } });
    polling.items[0].items.find(item => item.name === 'pollinterval').setValue(3);
    assert.equal(tabs.listeners.beforetabchange(tabs, common, polling), false);
    assert.equal(dialog.listeners.beforeclose(), false);
    runTimeouts();
    assert.equal(requests[7].method, 'PUT');
    assert.equal(tabs.listeners.beforetabchange(tabs, common, polling), false);
    requests[7].success({ result: { data: null } });
    requests[8].success({ result: { data: { digest: 'new', staged: true, conflict: false, fields: [
        { key: 'pollinterval', value: '3' }, { key: 'pollfreq', value: '' },
    ] } } });
    assert.notEqual(tabs.listeners.beforetabchange(tabs, common, polling), false);
    tabs.activeTab = common;
    tabs.listeners.tabchange(tabs, common);
    assert.equal(requests[9].url, '/nodes/node%201/pve-mods-ups-basic');
    assert.equal(requests[10].url, '/nodes/node%201/pve-mods-ups-services');
});

test('mode controls applicable tabs and stages client mode without a local UPS', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'netclient', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const tabs = dialog.items[0].items;
    const common = tabs[0];
    const fields = common.items[0].items;
    assert.equal(fields.find(field => field.name === 'mode').disabled, false);
    assert.equal(tabs[1].items[0].items.find(field => field.fieldLabel === 'Select UPS').disabled, true);
    assert.deepEqual(Array.from(tabs.slice(1), item => item.disabled),
        [true, true, false, true, false, false, true, true, false]);
    fields.find(field => field.name === 'mode').setValue('none');
    runTimeouts();
    assert.equal(requests[6].params.mode, 'none');
    assert.equal('name' in requests[6].params, false);
    requests[6].success({ result: { data: null } });
    requests[7].success({ result: { data: {
        mode: 'none', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    assert.ok(tabs.slice(1).every(item => item.disabled));
    const mode = fields.find(field => field.name === 'mode');
    mode.setValue('netserver');
    mode.listeners.change();
    assert.ok(tabs.slice(1).every(item => !item.disabled));
});

test('multiple existing local UPS devices require advanced resolution', () => {
    const { requests, definitions, alerts } = setup();
    const dialog = { nodename: 'node 1', rendered: true, callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [
            { name: 'first', driver: 'usbhid-ups', port: 'auto' },
            { name: 'second', driver: 'nutdrv_qx', port: '/dev/ttyS0' },
        ], nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const tabs = dialog.items[0];
    const device = tabs.items[1];
    assert.equal(tabs.listeners.beforetabchange(tabs, device, tabs.items[0]), false);
    assert.match(alerts[0].text, /Only one local UPS/);
    assert.equal(requests.length, 6, 'does not modify an existing multiple-device configuration');
});

test('a single scanned device stays visible until explicitly used', () => {
    const { requests, definitions, confirmations } = setup();
    let result;
    const dialog = {
        nodename: 'node 1', autoScan: true, callParent() {}, setLoading() {},
        close() { this.closed = true; },
        onDiscovered(device, warnings) { result = { device, warnings }; },
    };
    definitions['PVE.node.PVEModsUPSDevice'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { devices: [
        { name: 'first', driver: 'usbhid-ups', port: 'auto', vendorid: '051D', serial: '123' },
    ], warnings: ['Cannot load IPMI library (libfreeipmi.so.17.2.13) : file not found. IPMI search disabled.',
        'USB warning'] } } });
    assert.equal(dialog.closed, undefined);
    assert.equal(result, undefined);
    assert.ok(dialog.items[0].items.some(item => item.getValue?.().includes?.('USB vendor ID: 051D')));
    assert.notEqual(dialog.listeners.beforeclose(), false, 'a scan selection is not an unsaved configuration');
    assert.equal(confirmations.length, 1, 'closing the scan does not prompt about changes');
    dialog.buttons.find(button => button.text === 'Use selected device').handler();
    assert.equal(dialog.closed, true);
    assert.equal(result.device.vendorid, '051D');
    assert.deepEqual(Array.from(result.warnings), ['USB warning']);
    assert.equal(requests.length, 1, 'does not stage the discovered device');
});

test('multiple existing-device scan results wait for explicit confirmation', () => {
    const { requests, definitions } = setup();
    let result;
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; },
        onDiscovered(device) { result = device; } };
    definitions['PVE.node.PVEModsUPSDevice'].initComponent.call(dialog);
    dialog.buttons.find(button => button.text === 'Scan USB').handler();
    requests[0].success({ result: { data: { devices: [
        { name: 'first', driver: 'usbhid-ups', port: 'auto' },
        { name: 'second', driver: 'nutdrv_qx', port: 'auto' },
    ], warnings: [] } } });
    const combo = dialog.items[0].items.find(item => item.fieldLabel === 'Discovered USB UPS');
    combo.setValue('second');
    combo.listeners.select(combo, { get: () => 'second' });
    assert.equal(result, undefined);
    assert.equal(dialog.closed, undefined);
    dialog.buttons.find(button => button.text === 'Use selected device').handler();
    assert.equal(result.name, 'second');
    assert.equal(dialog.closed, true);
});

test('existing UPS editing does not expose an add button', () => {
    const { requests, definitions } = setup();
    const dialog = { nodename: 'node 1', rendered: true, callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [{ name: 'rack', driver: 'usbhid-ups', port: 'auto' }],
        nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const tabs = dialog.items[0];
    const common = tabs.items[0];
    const device = tabs.items[1];
    assert.ok(!common.buttons?.some(button => button.text === 'Add UPS'));
    assert.notEqual(tabs.listeners.beforetabchange(tabs, device, common), false);
    tabs.activeTab = device;
    tabs.listeners.tabchange(tabs, device);
    const keys = ['new_name', 'driver', 'port', 'desc', 'vendorid', 'productid', 'serial', 'vendor', 'product',
        'OTHER_OVERRIDES', 'pollonly', 'lbrb_log_delay_sec', 'lbrb_log_delay_without_calibrating',
        'onlinedischarge_calibration', 'override.battery.mfr.date'];
    requests[6].success({ result: { data: { digest: 'abc', conflict: false, staged: false,
        fields: keys.map(key => ({ key, value: key === 'new_name' ? 'rack' : key === 'driver' ? 'usbhid-ups'
            : key === 'port' ? 'auto' : ['pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(key) ? '0' : '' })),
    } } });
    assert.ok(!device.buttons.some(button => button.text === 'Add UPS'));
});

test('device tab stages a new UPS inline and preserves edits through a reload failure', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', rendered: true, callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [], nut_digest: 'nut-old', ups_digest: 'ups-old', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const tabs = dialog.items[0];
    const common = tabs.items[0];
    const device = tabs.items[1];
    assert.notEqual(tabs.listeners.beforetabchange(tabs, device, common), false);
    tabs.activeTab = device;
    tabs.listeners.tabchange(tabs, device);
    assert.equal(requests.length, 6, 'does not query device options when no device exists');
    const fields = device.items[0].items;
    assert.equal(fields.find(item => item.name === 'desc').disabled, false);
    fields.find(item => item.name === 'new_name').setValue('new-ups');
    fields.find(item => item.name === 'driver').setValue('usbhid-ups');
    fields.find(item => item.name === 'port').setValue('auto');
    fields.find(item => item.name === 'desc').setValue('Example UPS');
    runTimeouts();
    assert.equal(requests[6].url, '/nodes/node%201/pve-mods-ups-basic');
    requests[6].success({ result: { data: {
        mode: 'standalone', devices: [], nut_digest: 'nut-fresh', ups_digest: 'ups-fresh', staged: false, conflict: false,
    } } });
    assert.equal(requests[7].url, '/nodes/node%201/pve-mods-ups-options');
    assert.equal(requests[7].method, 'PUT');
    assert.equal(requests[7].params.create, 1);
    assert.equal(requests[7].params.digest, 'ups-fresh');
    assert.equal(JSON.parse(requests[7].params.values).desc, 'Example UPS');
    fields.find(item => item.name === 'desc').setValue('Edited while staging');
    requests[7].success({ result: { data: null } });
    const keys = ['new_name', 'driver', 'port', 'desc', 'vendorid', 'productid', 'serial', 'vendor', 'product',
        'OTHER_OVERRIDES', 'pollonly', 'lbrb_log_delay_sec', 'lbrb_log_delay_without_calibrating',
        'onlinedischarge_calibration', 'override.battery.mfr.date'];
    const options = { digest: 'options', monitor_digest: 'monitor', conflict: false, fields: keys.map(key => ({
        key, value: key === 'new_name' ? 'new-ups' : key === 'driver' ? 'usbhid-ups' : key === 'port' ? 'auto'
            : ['pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(key) ? '0' : '',
    })) };
    options.fields.find(item => item.key === 'desc').value = 'Example UPS';
    requests[8].failure({ message: 'reload failed' });
    for (const key of ['new_name', 'driver', 'port', 'desc']) {
        fields.find(item => item.name === key).setValue('');
    }
    assert.equal(device.hasDraft(), true, 'a failed reload remains protected even if fields match their old values');
    fields.find(item => item.name === 'new_name').setValue('new-ups');
    fields.find(item => item.name === 'driver').setValue('usbhid-ups');
    fields.find(item => item.name === 'port').setValue('auto');
    fields.find(item => item.name === 'desc').setValue('Edited while staging');
    let flushed = false;
    device.flush(() => { flushed = true; });
    assert.equal(requests[9].method, 'GET', 'retry reloads the already-created device instead of creating it again');
    requests[9].success({ result: { data: options } });
    assert.equal(device.hasDraft(), true, 'preserves changes made while creation was in flight');
    assert.equal(requests[10].method, 'PUT');
    assert.equal(requests[10].params.name, 'new-ups');
    assert.equal(JSON.parse(requests[10].params.values).desc, 'Edited while staging');
    requests[10].success({ result: { data: null } });
    options.fields.find(item => item.key === 'desc').value = 'Edited while staging';
    requests[11].success({ result: { data: options } });
    assert.equal(device.hasDraft(), false);
    assert.equal(flushed, true);
    assert.equal(requests.filter(request => request.method === 'POST' && request.params.action === 'apply').length, 0,
        'creation is staged and never applied automatically');
});

test('failed inline UPS creation retains the draft and prevents apply', () => {
    const { requests, definitions, runTimeouts, alerts } = setup();
    const dialog = { nodename: 'node 1', rendered: true, callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const tabs = dialog.items[0];
    const device = tabs.items[1];
    tabs.listeners.beforetabchange(tabs, device, tabs.items[0]);
    tabs.activeTab = device;
    tabs.listeners.tabchange(tabs, device);
    const fields = device.items[0].items;
    fields.find(item => item.name === 'new_name').setValue('ups');
    fields.find(item => item.name === 'driver').setValue('usbhid-ups');
    fields.find(item => item.name === 'port').setValue('auto');
    runTimeouts();
    requests[6].success({ result: { data: {
        mode: 'standalone', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    dialog.buttons.find(button => button.text === 'Apply staged changes').handler();
    requests[7].failure({ message: 'creation failed' });
    assert.equal(device.hasDraft(), true);
    assert.match(alerts.at(-1).text, /creation failed/);
    assert.equal(requests.filter(request => request.params?.action === 'apply').length, 0);
    assert.equal(requests.filter(request => request.method === 'POST' && request.url.endsWith('pve-mods-ups-devices')).length, 0);
});

test('UPS device settings expose flags and stage them without changing thresholds', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', group: 'device_setup', deviceName: 'rack', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    dialog.loadSettings();
    const keys = ['new_name', 'driver', 'port', 'desc', 'vendorid', 'productid', 'serial', 'vendor', 'product', 'OTHER_OVERRIDES', 'pollonly', 'lbrb_log_delay_sec',
        'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration', 'override.battery.mfr.date'];
    requests[0].success({ result: { data: {
        digest: 'abc', staged: false, conflict: false,
        fields: keys.map(key => ({ key, value: key === 'new_name' ? 'rack' : key === 'driver' ? 'usbhid-ups' : key === 'port' ? 'auto' : key === 'pollonly' ? '1'
            : ['lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(key) ? '0' : '' })),
    } } });
    const fields = dialog.items[0].items;
    assert.equal(fields.find(item => item.name === 'pollonly').getValue(), true);
    fields.find(item => item.name === 'onlinedischarge_calibration').setValue(true);
    fields.find(item => item.name === 'override.battery.mfr.date').setValue('2025/09/05');
    fields.find(item => item.name === 'driver').setValue('nutdrv_qx');
    fields.find(item => item.name === 'OTHER_OVERRIDES').setValue('override.device.model = test');
    dialog.buttons.find(button => button.text === 'Scan USB').handler();
    assert.equal(requests.length, 1, 'does not scan while device edits are unstaged');
    runTimeouts();
    const values = JSON.parse(requests[1].params.values);
    assert.equal(values.pollonly, '1');
    assert.equal(values.driver, 'nutdrv_qx');
    assert.equal(values.port, 'auto');
    assert.equal(values.onlinedischarge_calibration, '1');
    assert.equal(values['override.battery.mfr.date'], '2025/09/05');
    assert.equal(values.OTHER_OVERRIDES, 'override.device.model = test');
    assert.equal('override.battery.charge.low' in values, false);
});

test('discovery fills device and connection settings without staging', () => {
    const { requests, definitions } = setup();
    let callback;
    const dialog = {
        nodename: 'node 1', group: 'device_setup', deviceName: 'rack', callParent() {}, setLoading() {},
        scanUSB: selected => { callback = selected; },
    };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    dialog.loadSettings();
    const keys = ['new_name', 'driver', 'port', 'desc', 'vendorid', 'productid', 'serial', 'vendor', 'product', 'OTHER_OVERRIDES', 'pollonly',
        'lbrb_log_delay_sec', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration', 'override.battery.mfr.date'];
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false,
        fields: keys.map(key => ({ key, value: key === 'new_name' ? 'rack' : key === 'driver' ? 'old-driver' : key === 'port' ? '/dev/ttyS0' : key === 'serial' ? 'existing-serial'
            : ['pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(key) ? '0' : '' })),
    } } });
    dialog.buttons.find(button => button.text === 'Scan USB').handler();
    callback({ driver: 'usbhid-ups', port: 'auto', desc: 'Found UPS', vendorid: '051D', productid: '0002', serial: '', vendor: '', product: '' },
        ['USB detail']);
    const fields = dialog.items[0].items;
    assert.equal(fields.find(item => item.name === 'desc').getValue(), 'Found UPS');
    assert.equal(fields.find(item => item.name === 'vendorid').getValue(), '051D');
    assert.equal(fields.find(item => item.name === 'serial').getValue(), 'existing-serial');
    assert.equal(fields.find(item => item.name === 'driver').getValue(), 'usbhid-ups');
    assert.equal(fields.find(item => item.name === 'port').getValue(), 'auto');
    assert.ok(fields.some(item => item.getValue?.().includes?.('USB detail')));
    assert.equal(requests.length, 1, 'discovery does not stage or apply settings');
});

test('shutdown triggers retain the low-battery source and stage selected thresholds', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', group: 'thresholds', deviceName: 'rack', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    dialog.loadSettings();
    assert.equal(requests[0].params.name, 'rack');
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false, fields: [
        { key: 'ignorelb', value: '0' }, { key: 'override.battery.charge.low', value: '50' },
        { key: 'override.battery.runtime.low', value: '' },
    ] } } });
    const fields = dialog.items[0].items;
    assert.equal(fields.find(item => item.name === 'ignorelb').getValue(), '0');
    fields.find(item => item.name === 'ignorelb').setValue('1');
    fields.find(item => item.name === 'override.battery.runtime.low').setValue(600);
    runTimeouts();
    const values = JSON.parse(requests[1].params.values);
    assert.equal(values.ignorelb, '1');
    assert.equal(values['override.battery.charge.low'], '50');
    assert.equal(values['override.battery.runtime.low'], '600');
});

test('shutdown action fields stage edits without executing a shutdown', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', group: 'shutdown_host', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    dialog.loadSettings();
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' },
        { key: 'SHUTDOWNCMD', value: '/sbin/shutdown -h now' },
        { key: 'POWERDOWNFLAG', value: '/etc/killpower' },
    ] } } });
    const fields = dialog.items[0].items;
    const enabled = fields.find(item => item.name === 'LOCAL_SHUTDOWN');
    assert.equal(enabled.fieldLabel, 'Node shutdown enabled');
    assert.equal(enabled.getValue(), true);
    enabled.setValue(false);
    fields.find(item => item.name === 'SHUTDOWNCMD').setValue('/sbin/shutdown -h +1');
    runTimeouts();
    assert.equal(requests[1].method, 'PUT');
    assert.equal(JSON.parse(requests[1].params.values).SHUTDOWNCMD, '/sbin/shutdown -h +1');
    assert.equal(JSON.parse(requests[1].params.values).LOCAL_SHUTDOWN, '0');
    assert.ok(fields.some(item => item.value?.includes('not a full dry run')));
    assert.equal(requests.length, 2);
    requests[1].success({ result: { data: null } });
    requests[2].success({ result: { data: { digest: 'def', staged: true, conflict: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '0' },
        { key: 'SHUTDOWNCMD', value: '/sbin/shutdown -h +1' },
        { key: 'POWERDOWNFLAG', value: '/etc/killpower' },
    ] } } });
    assert.equal(enabled.getValue(), false);
    enabled.setValue(true);
    runTimeouts();
    assert.equal(JSON.parse(requests[3].params.values).LOCAL_SHUTDOWN, '1');
});

test('rejects missing node shutdown setting instead of showing an unchecked box', () => {
    const { requests, definitions, alerts } = setup();
    const dialog = { nodename: 'node 1', group: 'shutdown_host', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    dialog.loadSettings();
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false, fields: [
        { key: 'SHUTDOWNCMD', value: '/sbin/shutdown -h now' },
        { key: 'POWERDOWNFLAG', value: '/etc/killpower' },
    ] } } });
    assert.equal(alerts[0].title, 'Error');
    assert.equal(dialog.items[0].items.find(item => item.name === 'LOCAL_SHUTDOWN').disabled, true);
    assert.equal(requests.length, 1);
});

test('structured settings stage values and report drafts', () => {
    const { requests, definitions, created, alerts, runTimeouts } = setup('no');
    const dialog = { nodename: 'node 1', group: 'server', callParent() {}, setLoading() {}, close() {} };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    dialog.loadSettings();
    assert.equal(requests[0].params.group, 'server');
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false, fields: [
        { key: 'MAXAGE', value: '15' }, { key: 'MAXCONN', value: '' }, { key: 'LISTEN', value: '127.0.0.1 3493' },
    ] } } });
    const maxage = dialog.items[0].items.find(item => item.name === 'MAXAGE');
    maxage.setValue(20);
    assert.equal(dialog.hasDraft(), true);
    dialog.buttons[0].handler();
    assert.equal(alerts[0].title, 'Unsaved changes');
    maxage.setValue('15');
    dialog.buttons[0].handler();
    assert.equal(created.at(-1).nodename, 'node 1');
    maxage.setValue(20);
    runTimeouts();
    assert.equal(requests[1].method, 'PUT');
    assert.equal(requests[1].params.digest, 'abc');
    assert.equal(JSON.parse(requests[1].params.values).MAXAGE, '20');
});

test('server users stage monitoring and control permissions without returning passwords', () => {
    const { requests, definitions, alerts, runTimeouts } = setup('no');
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() {} };
    definitions['PVE.node.PVEModsUPSUsers'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    assert.equal(requests[0].url, '/nodes/node%201/pve-mods-ups-users');
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false, users: [
        { username: 'monitor', role: 'primary', allow_set: 0, allow_fsd: 0, commands: '' },
    ] } } });
    const fields = dialog.items[0].items;
    const field = name => fields.find(item => item.name === name);
    assert.equal(field('password').inputType, 'password');
    assert.equal(field('password').getValue(), '');
    dialog.buttons[0].handler();
    field('username').setValue('admin');
    dialog.buttons[1].handler();
    assert.match(alerts[0].text, /password is required/);
    field('password').setValue('new-secret');
    field('role').setValue('secondary');
    field('allow_set').setValue(true);
    field('allow_fsd').setValue(true);
    field('commands').setValue('test.panel.start\nshutdown.return');
    dialog.buttons[1].handler();
    assert.equal(requests[1].method, 'POST');
    assert.equal(requests[1].params.create, 1);
    assert.equal(requests[1].params.allow_set, 1);
    assert.equal(requests[1].params.allow_fsd, 1);
    assert.equal(requests[1].params.password, 'new-secret');
    requests[1].success({ result: { data: null } });
    requests[2].success({ result: { data: { digest: 'def', staged: true, conflict: false, users: [
        { username: 'admin', role: 'secondary', allow_set: 1, allow_fsd: 1, commands: 'test.panel.start\nshutdown.return' },
    ] } } });
    assert.equal(field('password').getValue(), '');
    field('allow_fsd').setValue(false);
    runTimeouts();
    assert.equal(requests[3].params.create, 0);
    assert.equal(requests[3].params.allow_fsd, 0);
    assert.equal('password' in requests[3].params, false);
});

test('monitor edits omit a blank password and retain connection fields', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() {} };
    definitions['PVE.node.PVEModsUPSMonitors'].initComponent.call(dialog);
    dialog.loadSettings();
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false,
        monitors: [{ system: 'ups@localhost', username: 'mon', role: 'primary', power: 1 }] } } });
    dialog.items[0].items.find(item => item.name === 'username').setValue('newmon');
    runTimeouts();
    assert.equal(requests[1].params.username, 'newmon');
    assert.equal(requests[1].params.system, 'ups@localhost');
    assert.equal('password' in requests[1].params, false);
    assert.equal(requests[1].params.digest, 'abc');
});

test('automatic staging serializes edits, preserves in-flight changes, and reports failures', () => {
    const { requests, definitions, runTimeouts, alerts } = setup();
    const dialog = { nodename: 'node 1', group: 'timing', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    const data = (digest, poll) => ({ digest, staged: true, conflict: false, fields: [
        { key: 'MINSUPPLIES', value: '' }, { key: 'POLLFREQ', value: poll },
        { key: 'POLLFREQALERT', value: '' }, { key: 'DEADTIME', value: '' },
        { key: 'FINALDELAY', value: '' }, { key: 'HOSTSYNC', value: '' },
    ] });
    dialog.loadSettings();
    requests[0].success({ result: { data: data('first', '5') } });
    const form = dialog.items[0];
    const poll = form.items.find(item => item.name === 'POLLFREQ');
    poll.setValue('6');
    form.valid = false;
    runTimeouts();
    assert.equal(requests.length, 1, 'invalid forms are not staged');
    form.valid = true;
    poll.setValue('7');
    runTimeouts();
    assert.equal(JSON.parse(requests[1].params.values).POLLFREQ, '7');
    poll.setValue('8');
    runTimeouts();
    assert.equal(requests.length, 2, 'does not overlap requests');
    requests[1].success({ result: { data: null } });
    requests[2].success({ result: { data: data('second', '7') } });
    assert.equal(poll.getValue(), '8', 'reload preserves a newer edit');
    runTimeouts();
    assert.equal(requests[3].params.digest, 'second');
    assert.equal(JSON.parse(requests[3].params.values).POLLFREQ, '8');
    requests[3].failure({ message: 'stale configuration' });
    assert.equal(alerts.at(-1).title, 'Error');
    assert.equal(dialog.hasDraft(), true);
    runTimeouts();
    assert.equal(requests.length, 4, 'does not silently retry a failed request');
});

test('UPS name edits stage a rename and continue using the new name', () => {
    const { requests, definitions, runTimeouts } = setup();
    const renamed = [];
    const dialog = { nodename: 'node 1', group: 'device_setup', deviceName: 'old', callParent() {}, setLoading() {},
        onRenamed: (oldName, newName) => renamed.push([oldName, newName]) };
    definitions['PVE.node.PVEModsUPSOptions'].initComponent.call(dialog);
    const keys = ['new_name', 'driver', 'port', 'desc', 'vendorid', 'productid', 'serial', 'vendor', 'product',
        'OTHER_OVERRIDES', 'pollonly', 'lbrb_log_delay_sec', 'lbrb_log_delay_without_calibrating',
        'onlinedischarge_calibration', 'override.battery.mfr.date'];
    const data = (name, digest) => ({ digest, monitor_digest: 'monitor-digest', conflict: false, staged: true,
        fields: keys.map(key => ({ key, value: key === 'new_name' ? name : key === 'driver' ? 'usbhid-ups'
            : key === 'port' ? 'auto' : ['pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(key) ? '0' : '' })),
    });
    dialog.loadSettings();
    requests[0].success({ result: { data: data('old', 'old-digest') } });
    const name = dialog.items[0].items.find(item => item.name === 'new_name');
    name.setValue('new');
    runTimeouts();
    assert.equal(requests[1].params.name, 'old');
    const values = JSON.parse(requests[1].params.values);
    assert.equal(values.new_name, 'new');
    assert.equal(values.monitor_digest, 'monitor-digest');
    requests[1].success({ result: { data: null } });
    assert.equal(requests[2].params.name, 'new');
    requests[2].success({ result: { data: data('new', 'new-digest') } });
    assert.deepEqual(renamed, [['old', 'new']]);
    assert.equal(dialog.hasDraft(), false);
});

test('apply waits for staged edits and opens a persistent task viewer', () => {
    const { requests, definitions, confirmations, created } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const mode = dialog.items[0].items[0].items[0].items.find(item => item.name === 'mode');
    mode.setValue('netserver');
    dialog.buttons[0].handler();
    assert.equal(requests[6].method, 'PUT');
    assert.equal(confirmations.length, 0);
    mode.setValue('netclient');
    requests[6].success({ result: { data: null } });
    requests[7].success({ result: { data: {
        mode: 'netserver', devices: [], nut_digest: 'new-nut', ups_digest: 'ups', staged: true, conflict: false,
    } } });
    assert.equal(requests[8].params.mode, 'netclient');
    requests[8].failure({ message: 'failed to stage' });
    assert.equal(confirmations.length, 0);
    assert.equal(requests.length, 9);
    assert.equal(mode.getValue(), 'netclient');
    dialog.buttons[0].handler();
    assert.equal(requests[9].params.mode, 'netclient');
    requests[9].success({ result: { data: null } });
    requests[10].success({ result: { data: {
        mode: 'netclient', devices: [], nut_digest: 'last-nut', ups_digest: 'ups', staged: true, conflict: false,
    } } });
    assert.equal(requests[11].url, '/nodes/node%201/pve-mods-ups-version');
    assert.equal(confirmations.length, 0);
    requests[11].success({ result: { data: { client: 'upsc 2.8.4', server: 'upsd 2.8.4',
        tested: true, digest: 'a'.repeat(64), errors: [] } } });
    assert.equal(confirmations.length, 1);
    assert.match(confirmations[0].text, /not rolled back if Apply fails/);
    assert.equal(requests[12].params.action, 'apply');
    assert.equal(requests[12].params.version_ack, undefined, 'tested versions need no version acknowledgment');
    requests[12].success({ result: { data: 'UPID:apply' } });
    const task = created.find(item => item.upid === 'UPID:apply');
    assert.equal(task.type, 'Proxmox.window.TaskViewer');
    assert.equal(task.shown, true);
    assert.equal(task.tabs.items.length, 1, 'only the output tab remains visible');
    assert.equal(task.tabs.items[0].title, 'Output');
    assert.equal(task.status.destroyed, undefined, 'task tracking remains alive until the viewer closes');
    task.taskDone(true);
    assert.equal(requests[13].url, '/nodes/node%201/pve-mods-ups-basic');
    task.destroy();
    assert.equal(task.status.destroyed, true);
});

test('untested NUT versions require confirmation of the displayed snapshot', () => {
    let answer = 'no';
    const { requests, definitions, confirmations } = setup(() => answer);
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { text: 'port = auto', digest: 'abc', staged: true, conflict: false } } });
    const versions = { client: 'upsc 2.8.4', server: 'upsd 2.8.5', tested: false, digest: 'b'.repeat(64), errors: [] };
    dialog.buttons[0].handler();
    requests[1].success({ result: { data: versions } });
    assert.match(confirmations[0].text, /not rolled back if Apply fails/);
    assert.match(confirmations[0].text, /current NUT versions are not in the list of tested versions/);
    assert.match(confirmations[0].text, /Current client version: upsc 2\.8\.4/);
    assert.match(confirmations[0].text, /Current server version: upsd 2\.8\.5/);
    assert.match(confirmations[0].text, /Tested NUT version: 2\.8\.4/);
    assert.equal(requests.length, 2, 'declining leaves changes staged');
    answer = 'yes';
    dialog.buttons[0].handler();
    requests[2].success({ result: { data: versions } });
    assert.equal(requests[3].params.action, 'apply');
    assert.equal(requests[3].params.version_ack, 1);
    assert.equal(requests[3].params.version_digest, 'b'.repeat(64));
});

test('basic apply warns for an unreadable tool and protects edits during the check', () => {
    const { requests, definitions, confirmations } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [], nut_digest: 'nut', ups_digest: 'ups', staged: true, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [] } } });
    const mode = dialog.items[0].items[0].items[0].items.find(item => item.name === 'mode');
    const versions = { client: 'upsc 2.8.4', server: '', tested: 0,
        digest: 'c'.repeat(64), errors: ['server: command failed'] };
    dialog.buttons[0].handler();
    mode.setValue('netserver');
    requests[6].success({ result: { data: versions } });
    assert.equal(confirmations.length, 0, 'does not apply if edits appeared during the version check');
    mode.setValue('standalone');
    dialog.buttons[0].handler();
    requests[7].success({ result: { data: versions } });
    assert.match(confirmations[0].text, /current NUT versions could not be verified/);
    assert.match(confirmations[0].text, /Current server version: Unavailable/);
    assert.match(confirmations[0].text, /Tested NUT version: 2\.8\.4/);
    assert.match(confirmations[0].text, /server: command failed/);
    assert.equal(requests[8].params.version_ack, 1);
    assert.equal(requests[8].params.version_digest, 'c'.repeat(64));
});

test('an unavailable version check requires explicit acknowledgment before apply', () => {
    const { requests, definitions, confirmations } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { text: 'port = auto', digest: 'abc', staged: true, conflict: false } } });
    dialog.buttons[0].handler();
    requests[1].failure({ message: 'version service <unavailable>' });
    assert.match(confirmations[0].text, /current NUT versions could not be verified/);
    assert.match(confirmations[0].text, /Current NUT versions: Unavailable/);
    assert.match(confirmations[0].text, /Tested NUT version: 2\.8\.4/);
    assert.match(confirmations[0].text, /version service &lt;unavailable&gt;/);
    assert.equal(requests[2].params.action, 'apply');
    assert.equal(requests[2].params.version_ack, 1);
    assert.equal(requests[2].params.version_unknown, 1);
});

test('existing account passwords stage on blur and new connections require an explicit add', () => {
    const { requests, definitions, runTimeouts } = setup();
    const users = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSUsers'].initComponent.call(users);
    users.listeners.afterrender();
    requests[0].success({ result: { data: { digest: 'abc', staged: false, conflict: false, users: [
        { username: 'mon', role: 'primary', allow_set: 0, allow_fsd: 0, commands: '' },
    ] } } });
    const userFields = users.items[0].items;
    const password = userFields.find(item => item.name === 'password');
    password.setValue('new-password');
    userFields.find(item => item.name === 'allow_set').setValue(true);
    runTimeouts();
    assert.equal(requests.length, 1, 'does not stage a partly entered password');
    password.fire('blur');
    runTimeouts();
    assert.equal(requests[1].params.password, 'new-password');

    const monitors = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSMonitors'].initComponent.call(monitors);
    monitors.loadSettings();
    requests[2].success({ result: { data: { digest: 'def', staged: false, conflict: false, monitors: [] } } });
    const fields = monitors.items[0].items;
    fields.find(item => item.name === 'system').setValue('ups@localhost');
    fields.find(item => item.name === 'username').setValue('mon');
    const secret = fields.find(item => item.name === 'password');
    secret.setValue('secret');
    secret.fire('blur');
    runTimeouts();
    assert.equal(requests.length, 3, 'does not create a partially entered connection');
    monitors.buttons.find(button => button.text === 'Add connection').handler();
    assert.equal(requests[3].params.system, 'ups@localhost');
});

test('service actions need confirmation and use task progress', () => {
    const { requests, definitions, confirmations, created } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() {} };
    definitions['PVE.node.PVEModsUPSServices'].initComponent.call(dialog);
    dialog.loadSettings();
    requests[0].success({ result: { data: { units: [{ unit: 'nut-monitor.service', active: 'active', enabled: 'enabled' }] } } });
    const controls = dialog.items[0].items[2].items;
    assert.deepEqual(Array.from(controls.slice(1), button => button.text), ['Start', 'Stop', 'Refresh']);
    controls[2].handler();
    assert.match(confirmations[0].text, /shutdown/);
    assert.equal(requests[1].params.action, 'stop');
    assert.equal(requests[1].params.confirm, 1);
    requests[1].success({ result: { data: 'UPID:service' } });
    created.find(item => item.upid === 'UPID:service').taskDone();
    assert.equal(requests[2].method, 'GET');
});

test('common shows every service state and protects configuration drafts', () => {
    const { requests, definitions, alerts, confirmations } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSBasic'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: {
        mode: 'standalone', devices: [{ name: 'ups', driver: 'usbhid-ups', port: 'auto' }],
        nut_digest: 'nut', ups_digest: 'ups', staged: false, conflict: false,
    } } });
    requests[1].success({ result: { data: { units: [
        { unit: 'nut.target', active: 'active', enabled: 'enabled' },
        { unit: 'nut-driver.target', active: 'inactive', enabled: 'disabled' },
        { unit: 'nut-server.service', active: 'failed', enabled: 'enabled' },
        { unit: 'nut-monitor.service', active: 'activating', enabled: '<unknown>' },
    ] } } });
    const common = dialog.items[0].items[0];
    const services = common.items[1];
    const fields = services.items[0].items;
    const state = fields[1];
    assert.match(state.getValue(), /nut.target: Running \(active, enabled\)/);
    assert.match(state.getValue(), /nut-driver.target: Not running \(inactive, disabled\)/);
    assert.match(state.getValue(), /nut-server.service: Not running \(failed, enabled\)/);
    assert.match(state.getValue(), /nut-monitor.service: activating \(activating, &lt;unknown&gt;\)/);
    assert.equal(state.htmlEncode, false, 'pre-escaped status lines render as HTML');
    const controls = fields[2].items;
    controls[0].setValue('nut-monitor.service');
    assert.equal(common.hasDraft(), false, 'service selection is not a configuration draft');
    common.items[0].items.find(field => field.name === 'mode').setValue('netserver');
    controls[2].handler();
    assert.equal(confirmations.length, 0);
    assert.equal(alerts[0].title, 'Unsaved changes');
    controls[3].handler();
    requests[6].failure({ message: 'unavailable' });
    assert.match(state.getValue(), /Unable to load/);
    assert.equal(controls[0].getValue(), '');
    assert.equal(common.hasDraft(), true, 'refresh preserves unsaved common edits');
});

test('advanced editor immediately shows and stages complete content', () => {
    const { requests, definitions, confirmations, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender(dialog);
    assert.equal(confirmations.length, 0);
    assert.equal(requests[0].params.raw, 1);
    const content = '# existing comment\nunsupported = value\npassword = secret\n';
    requests[0].success({ result: { data: { text: content, digest: 'abc', staged: true, conflict: false } } });
    assert.equal(dialog.items[0].items[2].getValue(), content);
    assert.equal(dialog.items[0].items[2].isDirty(), false);
    assert.notEqual(dialog.items[0].items[0].listeners.beforeselect(), false);
    assert.equal(dialog.items[0].items[3].getValue(), '');
    dialog.items[0].items[2].setValue(content.replace('secret', 'changed'));
    dialog.items[0].items[2].fire('blur');
    runTimeouts();
    assert.equal(requests[1].params.raw, 1);
    assert.equal(requests[1].params.text, content.replace('secret', 'changed'));
});

test('advanced configuration stages edits without a credentials button', () => {
    const { requests, definitions, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    assert.equal(requests[0].url, '/nodes/node%201/pve-mods-ups-config');
    assert.equal(requests[0].params.file, 'ups.conf');
    requests[0].success({ result: { data: { text: 'port = auto', digest: 'abc', staged: false, conflict: false } } });
    const fields = dialog.items[0].items;
    fields[2].setValue('port = /dev/ttyS0');
    assert.deepEqual(Array.from(dialog.buttons, button => button.text), ['Apply staged changes', 'Close']);
    fields[2].fire('blur');
    runTimeouts();
    assert.equal(requests[1].method, 'PUT');
    assert.equal(requests[1].params.digest, 'abc');
    assert.equal(requests[1].params.text, 'port = /dev/ttyS0');
    requests[1].success({ result: { data: null } });
    requests[2].success({ result: { data: { text: 'port = /dev/ttyS0', digest: 'def', staged: true, conflict: false } } });
});

test('protects unstaged edits during actions, close and task completion', () => {
    const { requests, definitions, created, alerts } = setup();
    const dialog = {
        nodename: 'node 1', callParent() {}, setLoading() {},
        close() { this.closed = true; },
    };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { text: 'port = auto', digest: 'abc', staged: false, conflict: false } } });
    const editor = dialog.items[0].items[2];
    editor.setValue('port = /dev/ttyS0');
    dialog.buttons[0].handler();
    assert.equal(requests.length, 1);
    assert.equal(alerts.length, 1);
    editor.resetOriginalValue();
    dialog.buttons[0].handler();
    assert.equal(requests[1].url, '/nodes/node%201/pve-mods-ups-version');
    requests[1].success({ result: { data: { client: 'upsc 2.8.4', server: 'upsd 2.8.4',
        tested: true, digest: 'a'.repeat(64), errors: [] } } });
    assert.equal(requests[2].params.action, 'apply');
    requests[2].success({ result: { data: 'UPID:test' } });
    const task = created.find(item => item.upid === 'UPID:test');
    assert.equal(task.type, 'Proxmox.window.TaskViewer');
    assert.equal(task.tabs.items.length, 1, 'advanced apply also hides the status tab');
    editor.setValue('new draft while task runs');
    task.taskDone();
    assert.equal(requests.length, 3);
    assert.equal(editor.getValue(), 'new draft while task runs');
    assert.equal(alerts.length, 2);
});

test('closing advanced discards the draft and all staged changes', () => {
    const { requests, definitions, created, confirmations, runTimeouts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { text: 'staged text', digest: 'abc', staged: true, conflict: false } } });
    const editor = dialog.items[0].items[2];
    editor.setValue('unstaged draft');
    editor.fire('blur');
    assert.equal(dialog.listeners.beforeclose(), false);
    assert.equal(requests[1].url, '/nodes/node%201/pve-mods-ups-pending');
    requests[1].success({ result: { data: { staged: 1 } } });
    assert.match(confirmations[0].text, /current text draft and all staged NUT changes/);
    assert.equal(requests[2].params.action, 'discard');
    runTimeouts();
    assert.equal(requests.length, 3, 'does not stage the draft while discarding');
    requests[2].success({ result: { data: 'UPID:discard' } });
    runTimeouts();
    assert.equal(requests.length, 3, 'does not stage while the task is running');
    assert.equal(dialog.closed, undefined, 'waits for discard to complete');
    created.find(item => item.upid === 'UPID:discard').taskDone(true);
    assert.equal(dialog.closed, true);
    runTimeouts();
    assert.equal(requests.length, 3);
});

test('declining or failing close preserves the draft', () => {
    for (const outcome of ['declined', 'status failed', 'invalid status', 'request failed', 'task failed']) {
        const { requests, definitions, created, runTimeouts } = setup(outcome === 'declined' ? 'no' : 'yes');
        const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
        definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
        dialog.listeners.afterrender();
        requests[0].success({ result: { data: { text: 'live text', digest: 'abc', staged: false, conflict: false } } });
        const editor = dialog.items[0].items[2];
        editor.setValue('draft text');
        editor.fire('blur');
        assert.equal(dialog.listeners.beforeclose(), false);
        if (outcome === 'status failed') {
            requests[1].failure({ message: 'status failed' });
        } else {
            requests[1].success({ result: { data: outcome === 'invalid status' ? {} : { staged: true } } });
        }
        if (outcome === 'request failed') {
            requests[2].failure({ message: 'discard failed' });
        } else if (outcome === 'task failed') {
            requests[2].success({ result: { data: 'UPID:discard' } });
            created.find(item => item.upid === 'UPID:discard').taskDone(false);
        }
        assert.equal(editor.getValue(), 'draft text', `${outcome} retains the draft`);
        assert.equal(editor.isDirty(), true);
        assert.equal(dialog.closed, undefined);
        runTimeouts();
        assert.equal(requests.at(-1).method, 'PUT', `${outcome} resumes normal staging`);
    }
});

test('close confirmation pauses staging until answered', () => {
    let respond;
    const { requests, definitions, runTimeouts } = setup((title, callback) => { respond = callback; });
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {} };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { text: 'live text', digest: 'abc', staged: false, conflict: false } } });
    const editor = dialog.items[0].items[2];
    editor.setValue('draft text');
    editor.fire('blur');
    dialog.listeners.beforeclose();
    runTimeouts();
    assert.equal(requests.length, 2, 'does not stage while checking');
    requests[1].success({ result: { data: { staged: 1 } } });
    runTimeouts();
    assert.equal(requests.length, 2, 'does not stage while confirmation is open');
    respond('no');
    runTimeouts();
    assert.equal(requests[2].method, 'PUT', 'resumes staging after declining');
});

test('close does not discard text edited while its task runs', () => {
    const { requests, definitions, created, alerts } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { text: 'live text', digest: 'abc', staged: false, conflict: false } } });
    const editor = dialog.items[0].items[2];
    editor.setValue('draft to discard');
    dialog.listeners.beforeclose();
    requests[1].success({ result: { data: { staged: true } } });
    requests[2].success({ result: { data: 'UPID:discard' } });
    editor.setValue('new draft');
    created.find(item => item.upid === 'UPID:discard').taskDone(true);
    assert.equal(editor.getValue(), 'new draft');
    assert.equal(dialog.closed, undefined);
    assert.equal(alerts[0].title, 'Unsaved changes');
});

test('closing advanced discards staged changes even without a text draft', () => {
    const { requests, definitions, created } = setup();
    const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
    definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
    dialog.listeners.afterrender();
    requests[0].success({ result: { data: { text: 'live text', digest: 'abc', staged: false, conflict: false } } });
    assert.equal(dialog.listeners.beforeclose(), false);
    requests[1].success({ result: { data: { staged: 1 } } });
    assert.equal(requests[2].params.action, 'discard', 'clears staged changes from other files too');
    requests[2].success({ result: { data: 'UPID:discard' } });
    assert.equal(dialog.closed, undefined);
    created.find(item => item.upid === 'UPID:discard').taskDone(true);
    assert.equal(dialog.closed, true);
});

test('closing without staged changes never starts a discard task', () => {
    for (const draft of [false, true]) {
        const { requests, definitions, confirmations } = setup();
        const dialog = { nodename: 'node 1', callParent() {}, setLoading() {}, close() { this.closed = true; } };
        definitions['PVE.node.PVEModsUPSConfig'].initComponent.call(dialog);
        dialog.listeners.afterrender();
        requests[0].success({ result: { data: { text: 'live text', digest: 'abc', staged: false, conflict: false } } });
        if (draft) { dialog.items[0].items[2].setValue('draft text'); }
        assert.equal(dialog.listeners.beforeclose(), false);
        requests[1].success({ result: { data: { staged: 0 } } });
        assert.equal(dialog.closed, true);
        assert.equal(requests.length, 2, 'no discard task is requested');
        assert.equal(confirmations.length, draft ? 1 : 0);
    }
});

test('retains unavailable devices without stale readings when status requests fail', () => {
    const { panel, requests, timers } = setup();
    panel.listeners.afterrender();
    requests[0].success({ result: { data: {
        devices: [{ name: 'rack', driver: 'usbhid-ups', values: { 'ups.status': 'OL', 'battery.charge': '80' } }],
        errors: [],
    } } });
    [...timers.values()][0].callback();
    requests[2].failure({ message: '<offline>' });
    assert.equal(panel.store.data.length, 1);
    assert.equal(panel.store.data[0].name, 'rack');
    assert.equal(panel.store.data[0].status, 'Unavailable');
    assert.equal(panel.store.data[0].charge, '');
    assert.equal(Object.keys(panel.store.data[0].values).length, 0);
    assert.equal(panel.tbar[1].text, '&lt;offline&gt;');
    [...timers.values()][0].callback();
    requests[3].success({ result: { data: {
        devices: [{ name: 'rack', driver: '', values: {}, available: 0 }],
        errors: ['UPS offline'],
    } } });
    assert.equal(panel.store.data[0].status, 'Unavailable');
});

test('node view shows and refreshes the summarized overall status column', () => {
    const { panel, requests, timers } = setup();
    panel.listeners.afterrender();
    const column = panel.columns.find(item => item.header === 'Overall status');
    const render = () => {
        const meta = {};
        return { html: column.renderer(undefined, meta), tooltip: meta.tdAttr };
    };
    const overallTimer = [...timers.values()].find(timer => timer.interval === 30000);
    overallTimer.callback();
    assert.equal(requests.length, 2);
    assert.match(render().html, /fa-exclamation-circle warning/);
    requests[1].success({ result: { data: { units: [{ unit: 'nut-monitor.service', active: 'active' }] } } });
    requests[2].success({ result: { data: { text: 'MODE=netclient', staged: false } } });
    requests[3].success({ result: { data: { staged: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' }, { key: 'SHUTDOWNCMD', value: '/sbin/shutdown' },
    ] } } });
    requests[4].success({ result: { data: { devices: [{ values: { 'ups.status': 'OL' } }], errors: [] } } });
    assert.match(render().html, /fa-check-circle good/);
    assert.match(render().tooltip, /Active: Yes/);
    assert.match(render().tooltip, /not a guarantee of shutdown/);
    assert.match(render().tooltip, /Monitor authentication and battery health are not checked/);
    overallTimer.callback();
    assert.match(render().html, /fa-check-circle good/, 'keeps the previous complete result during refresh');
    requests[5].success({ result: { data: { units: [{ unit: 'nut-monitor.service', active: 'active' }] } } });
    requests[6].success({ result: { data: { text: 'MODE=netclient', staged: false } } });
    assert.match(render().html, /fa-check-circle good/, 'does not show partial results');
    requests[7].success({ result: { data: { staged: false, fields: [
        { key: 'LOCAL_SHUTDOWN', value: '1' }, { key: 'SHUTDOWNCMD', value: '/sbin/shutdown' },
    ] } } });
    requests[8].success({ result: { data: { devices: [{ values: { 'ups.status': 'OL' } }], errors: [] } } });
    requests[0].success({ result: { data: {
        devices: [{ name: 'rack', driver: '', values: {}, available: 0 }], errors: ['UPS offline'],
    } } });
    assert.match(render().html, /fa-exclamation-circle warning/, 'a later failed list overrides a stale green check');
    assert.match(render().tooltip, /UPS offline/);
    overallTimer.callback();
    requests[9].failure({ message: '<service error>' });
    requests[10].success({ result: { data: { text: 'MODE=netclient', staged: false } } });
    requests[11].success({ result: { data: { staged: true, fields: [] } } });
    requests[12].success({ result: { data: { devices: [], errors: [] } } });
    assert.match(render().html, /fa-times-circle critical/);
    assert.match(render().tooltip, /Active: No/);
    assert.match(render().tooltip, /Services: &lt;service error&gt;/);
    assert.match(render().tooltip, /staged changes/);
    overallTimer.callback();
    panel.listeners.hide();
    requests[13].success({ result: { data: { units: [] } } });
    assert.equal(requests.length, 14, 'ignores service results after hiding');
    assert.equal(timers.size, 0);
});

