var pveModsUPSAutoStage = function (owner, fields, options) {
    let timer;
    let running = false;
    let suspended = false;
    let paused = false;
    let waiting;
    let passwordPending = false;
    const snapshot = () => fields.map(field => field.getValue());
    const dirty = () => options.dirty();
    const schedule = function () {
        clearTimeout(timer);
        timer = undefined;
        if (!suspended && !paused && !owner.destroyed && dirty() && options.ready() && !passwordPending) {
            timer = setTimeout(run, 800);
        }
    };
    const finish = function (success) {
        running = false;
        if (owner.destroyed) { return; }
        if (!success) {
            waiting = undefined;
            return;
        }
        if (dirty()) {
            if (waiting) { run(); } else { schedule(); }
        } else if (waiting) {
            const callback = waiting;
            waiting = undefined;
            callback();
        }
    };
    const run = function () {
        clearTimeout(timer);
        timer = undefined;
        if (running || paused || owner.destroyed) { return; }
        if (!dirty()) {
            if (waiting) { const callback = waiting; waiting = undefined; callback(); }
            return;
        }
        if (!options.ready() || passwordPending) {
            waiting = undefined;
            options.invalid();
            return;
        }
        running = true;
        options.stage(snapshot(), finish);
    };
    fields.forEach(field => {
        field.on('change', function () {
            if (suspended) { return; }
            if (field === options.password) { passwordPending = true; }
            schedule();
        });
        if (field === options.password) {
            field.on('blur', function () { passwordPending = false; schedule(); });
        }
    });
    return {
        suspend: function (callback) {
            suspended = true;
            try { callback(); } finally { suspended = false; }
        },
        restore: function (sent, values) {
            this.suspend(function () {
                fields.forEach((field, index) => {
                    if (field.getValue() === sent[index]) {
                        if (field === options.password) { passwordPending = false; }
                        field.setValue(values[index]);
                        field.resetOriginalValue();
                    } else {
                        field.originalValue = values[index];
                    }
                });
            });
        },
        flush: function (callback) { waiting = callback; run(); },
        cancel: function () { clearTimeout(timer); timer = undefined; waiting = undefined; passwordPending = false; },
        pause: function () { paused = true; clearTimeout(timer); timer = undefined; },
        resume: function () { paused = false; schedule(); },
        isBusy: () => running,
    };
};

var pveModsUPSApplyViewer = function (upid, taskDone) {
    const viewer = Ext.create('Proxmox.window.TaskViewer', { upid: upid, taskDone: taskDone });
    const tabs = viewer.down('tabpanel');
    const status = tabs.items.getAt(1);
    // The viewer uses this grid to track task completion, even without its tab.
    tabs.remove(status, false);
    viewer.on('destroy', () => status.destroy());
    viewer.show();
};

var pveModsUPSConfirmApply = function (owner, warning, canProceed, setChecking, apply) {
    setChecking(true);
    const finish = function (data, error) {
        if (owner.destroyed) { return; }
        setChecking(false);
        if (!canProceed()) { return; }
        const valid = data && typeof data.client === 'string' && typeof data.server === 'string'
            && Array.isArray(data.errors) && /^[a-f0-9]{64}$/.test(data.digest)
            && (data.tested === true || data.tested === false || data.tested === 0 || data.tested === 1);
        const tested = valid && !!data.tested;
        const params = {};
        let message = Ext.htmlEncode(warning);
        if (!tested) {
            params.version_ack = 1;
            if (valid) { params.version_digest = data.digest; }
            else { params.version_unknown = 1; }
            const readable = valid && data.client && data.server && data.errors.length === 0;
            const details = valid
                ? [`${gettext('Current client version')}: ${data.client || gettext('Unavailable')}`,
                    `${gettext('Current server version')}: ${data.server || gettext('Unavailable')}`, ...data.errors]
                : [`${gettext('Current NUT versions')}: ${gettext('Unavailable')}`,
                    `${gettext('Unable to check NUT versions')}: ${error || gettext('Invalid version response')}`];
            const heading = readable
                ? gettext('One or more current NUT versions are not in the list of tested versions.')
                : gettext('One or more current NUT versions could not be verified.');
            message += '<br><br>' + [heading, ...details, gettext('Tested NUT version: 2.8.4'),
                gettext('Apply anyway?')].map(Ext.htmlEncode).join('<br>');
        }
        Ext.Msg.confirm(gettext('Confirm'), message, function (answer) {
            if (answer === 'yes' && !owner.destroyed && canProceed()) { apply(params); }
        });
    };
    Proxmox.Utils.API2Request({
        url: `/nodes/${encodeURIComponent(owner.nodename)}/pve-mods-ups-version`, method: 'GET',
        success: response => finish(response.result?.data),
        failure: response => finish(undefined, response.message || gettext('Request failed')),
    });
};

var pveModsUPSOverall = function (owner, onUpdate) {
    const base = `/nodes/${encodeURIComponent(owner.nodename)}`;
    let generation = 0;
    return {
        cancel: () => { generation++; },
        refresh: function (units, onDone, serviceError) {
            const currentGeneration = ++generation;
            let mode;
            let shutdown;
            let reachable;
            const issues = {};
            if (serviceError) { issues.services = serviceError; }
            let pending = 3;
            const update = function () {
                if (owner.destroyed || currentGeneration !== generation) { return; }
                let running;
                if (mode === 'none') {
                    running = false;
                } else if (['standalone', 'netserver', 'netclient'].includes(mode) && Array.isArray(units)) {
                    const required = mode === 'netclient' ? ['nut-monitor.service']
                        : ['nut-monitor.service', 'nut-server.service', 'nut-driver.target'];
                    const states = required.map(name => units.find(item => item.unit === name)?.active);
                    if (states.some(value => ['inactive', 'failed'].includes(value))) { running = false; }
                    else if (states.every(value => value === 'active')) { running = true; }
                }
                const checks = [running, reachable, shutdown];
                const active = checks.includes(false) ? false
                    : checks.every(value => value === true) ? true : undefined;
                onUpdate({ active, running, reachable, shutdown, issues: Object.values(issues) });
            };
            const get = function (endpoint, params, label, receive) {
                Proxmox.Utils.API2Request({
                    url: `${base}/${endpoint}`, method: 'GET', params: params,
                    success: function (response) {
                        if (!owner.destroyed && currentGeneration === generation) {
                            receive(response.result.data, label);
                            if (--pending === 0) {
                                update();
                                if (onDone) { onDone(); }
                            }
                        }
                    },
                    failure: function (response) {
                        if (!owner.destroyed && currentGeneration === generation) {
                            issues[label] = `${label}: ${response.message || gettext('Request failed')}`;
                            if (--pending === 0) {
                                update();
                                if (onDone) { onDone(); }
                            }
                        }
                    },
                });
            };
            get('pve-mods-ups-config', { file: 'nut.conf' }, gettext('NUT mode'), function (data, label) {
                if (data.staged || data.conflict) {
                    issues[label] = gettext('Live NUT mode is unavailable while nut.conf has staged changes.');
                    return;
                }
                if (typeof data.text !== 'string') {
                    issues[label] = gettext('Invalid NUT mode response.');
                    return;
                }
                const matches = data.text.match(/^[ \t]*MODE[ \t]*=[ \t]*(?:"(?:none|standalone|netserver|netclient)"|'(?:none|standalone|netserver|netclient)'|(?:none|standalone|netserver|netclient))[ \t]*(?:#.*)?$/gm);
                if (matches?.length !== 1 || (data.text.match(/^\s*MODE\b/gm) || []).length !== 1) {
                    issues[label] = gettext('Unable to determine the live NUT mode.');
                    return;
                }
                mode = matches[0].match(/\b(none|standalone|netserver|netclient)\b/)[1];
            });
            get('pve-mods-ups-options', { group: 'shutdown_host' }, gettext('Node shutdown'), function (data, label) {
                if (data.staged || data.conflict) {
                    issues[label] = gettext('Live shutdown configuration is unavailable while upsmon.conf has staged changes.');
                    return;
                }
                if (!Array.isArray(data.fields)) {
                    issues[label] = gettext('Invalid node shutdown response.');
                    return;
                }
                const values = Object.fromEntries(data.fields.map(item => [item.key, item.value]));
                if (values.LOCAL_SHUTDOWN === '0') { shutdown = false; }
                else if (values.LOCAL_SHUTDOWN === '1' && typeof values.SHUTDOWNCMD === 'string') {
                    const command = values.SHUTDOWNCMD.trim();
                    if (/^(?:(?:\/usr)?\/bin\/)?(?:true|false)$/.test(command)) { shutdown = false; }
                    else if (command) { shutdown = true; }
                }
                if (shutdown === undefined) { issues[label] = gettext('Unable to determine whether a node shutdown command is configured.'); }
            });
            get('pve-mods-ups', {}, gettext('UPS status'), function (data, label) {
                if (!Array.isArray(data.devices) || !Array.isArray(data.errors)) {
                    issues[label] = gettext('Invalid UPS status response.');
                    return;
                }
                if (data.errors.length) {
                    issues[label] = data.errors.join(' ');
                    return;
                }
                reachable = data.devices.some(item => typeof item.values?.['ups.status'] === 'string' && item.values['ups.status'].trim());
            });
        },
    };
};

var pveModsUPSOverallState = value => value === true ? gettext('Yes')
    : value === false ? gettext('No') : gettext('Unknown');
var pveModsUPSOverallIcon = value => `<i class="fa fa-${value === true ? 'check-circle good'
    : value === false ? 'times-circle critical' : 'exclamation-circle warning'}" aria-hidden="true"></i>`;

var pveModsUPSOverallNote = () => gettext('Status is a point-in-time check, not a guarantee of shutdown. Monitor authentication and battery health are not checked.');

var pveModsUPSOverallHTML = function (data) {
    const check = (label, value) => `${Ext.htmlEncode(label)}: ${pveModsUPSOverallIcon(value)} ${Ext.htmlEncode(pveModsUPSOverallState(value))}`;
    return [
        check(gettext('Active'), data.active),
        check(gettext('Required NUT services running'), data.running),
        check(gettext('UPS reachable'), data.reachable),
        check(gettext('Node shutdown configured'), data.shutdown),
        ...[pveModsUPSOverallNote(),
            ...data.issues].map(value => Ext.htmlEncode(value)),
    ].join('<br>');
};

if (!Ext.ClassManager.get('PVE.node.PVEModsUPS')) {
    Ext.define('PVE.node.PVEModsUPS', {
        extend: 'Ext.grid.Panel',
        alias: 'widget.pveModsUPS',

        initComponent: function () {
            const me = this;
            const text = value => Ext.htmlEncode(value === undefined || value === null ? '' : String(value));
            const runtime = function (value) {
                if (value === '' || value === undefined || value === null) { return ''; }
                const seconds = Number(value);
                if (!Number.isSafeInteger(seconds) || seconds < 0) { return text(value); }
                const part = number => String(number).padStart(2, '0');
                return `${part(Math.floor(seconds / 3600))}:${part(Math.floor(seconds / 60) % 60)}:${part(seconds % 60)}`;
            };
            const statusText = function (value) {
                const names = {
                    OL: gettext('Online'), OB: gettext('On battery'), LB: gettext('Low battery'),
                    CHRG: gettext('Charging'), DISCHRG: gettext('Discharging'),
                    OFF: gettext('UPS off'), FSD: gettext('Forced shutdown'),
                };
                return text(String(value || '').split(/\s+/).filter(Boolean).map(flag => names[flag] || flag).join(' - '));
            };
            const store = Ext.create('Ext.data.Store', {
                fields: ['name', 'driver', 'model', 'status', 'charge', 'runtime', 'load', 'power', 'nominal', 'values'],
                data: [],
            });
            let timer;
            let busy = false;
            let rows = [];
            const message = Ext.create('Ext.toolbar.TextItem', { text: '' });
            const accessMessage = Ext.create('Ext.toolbar.TextItem', { text: '' });
            let overallStatus = { active: undefined, issues: [] };
            let listIssue;
            let canManage = false;
            const setOverallStatus = data => {
                overallStatus = data;
                if (me.rendered) { me.getView().refresh(); }
            };
            const overallCheck = pveModsUPSOverall(me, setOverallStatus);
            let overallTimer;
            let overallBusy = false;
            let overallGeneration = 0;
            const refreshOverall = function () {
                if (!canManage || overallBusy || me.destroyed || !me.isVisible(true)) { return; }
                overallBusy = true;
                const generation = ++overallGeneration;
                const complete = () => { if (generation === overallGeneration) { overallBusy = false; } };
                Proxmox.Utils.API2Request({
                    url: `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups-services`,
                    method: 'GET',
                    success: function (response) {
                        if (!me.destroyed && generation === overallGeneration) {
                            overallCheck.refresh(response.result.data.units, complete);
                        }
                    },
                    failure: function (response) {
                        if (!me.destroyed && generation === overallGeneration) {
                            overallCheck.refresh(undefined, complete,
                                `${gettext('Services')}: ${response.message || gettext('Request failed')}`);
                        }
                    },
                });
            };

            let capabilityGeneration = 0;
            let capabilityBusy = false;
            const refreshCapability = function () {
                if (capabilityBusy || me.destroyed || !me.isVisible(true)) { return; }
                capabilityBusy = true;
                const generation = ++capabilityGeneration;
                const finish = function (allowed, error) {
                    if (me.destroyed || generation !== capabilityGeneration) { return; }
                    capabilityBusy = false;
                    canManage = allowed;
                    me.down('#pve-mods-ups-config').setDisabled(!allowed);
                    me.down('#pve-mods-ups-overall').setHidden(!allowed);
                    accessMessage.setText(text(error || ''));
                    if (allowed) {
                        refreshOverall();
                    } else {
                        overallGeneration++;
                        overallBusy = false;
                        overallCheck.cancel();
                        setOverallStatus({ active: undefined, issues: [] });
                    }
                };
                Proxmox.Utils.API2Request({
                    url: `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups-capability`,
                    method: 'GET',
                    success: function (response) {
                        const value = response.result?.data?.manage;
                        if (![true, false, 0, 1].includes(value)) {
                            finish(false, gettext('Invalid UPS access response'));
                            return;
                        }
                        finish(value === true || value === 1);
                    },
                    failure: response => finish(false, response.message || gettext('Unable to check UPS access')),
                });
            };

            const refresh = function () {
                if (busy || me.destroyed || !me.isVisible(true)) {
                    return;
                }
                busy = true;
                Proxmox.Utils.API2Request({
                    url: `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups`,
                    method: 'GET',
                    success: function (response) {
                        busy = false;
                        if (me.destroyed) {
                            return;
                        }
                        const data = response.result.data;
                        listIssue = data.errors.length ? data.errors.join(' ') : undefined;
                        rows = data.devices.map(device => {
                            const values = device.values;
                            return {
                                name: device.name,
                                driver: device.driver,
                                model: values['ups.model'] || values['device.model'] || '',
                                status: device.available === 0 || device.available === false ? gettext('Unavailable') : values['ups.status'] || '',
                                charge: values['battery.charge'] ?? '',
                                runtime: values['battery.runtime'] ?? '',
                                load: values['ups.load'] ?? '',
                                power: values['ups.realpower'] ?? '',
                                nominal: values['ups.realpower.nominal'] ?? '',
                                values: values,
                            };
                        });
                        store.loadData(rows);
                        message.setText(text(data.errors.join(' ')));
                    },
                    failure: function (response) {
                        busy = false;
                        if (me.destroyed) {
                            return;
                        }
                        rows = rows.map(row => ({ name: row.name, driver: '', model: '', status: gettext('Unavailable'),
                            charge: '', runtime: '', load: '', power: '', nominal: '', values: {} }));
                        listIssue = response.message || gettext('Unable to load UPS status');
                        store.loadData(rows);
                        message.setText(text(listIssue));
                    },
                });
            };
            const start = function () {
                refresh();
                if (!timer) {
                    timer = setInterval(refresh, 3000);
                }
                if (!overallTimer) {
                    refreshCapability();
                    overallTimer = setInterval(refreshCapability, 30000);
                }
            };
            const stop = function () {
                if (timer) {
                    clearInterval(timer);
                    timer = undefined;
                }
                if (overallTimer) {
                    clearInterval(overallTimer);
                    overallTimer = undefined;
                }
                overallGeneration++;
                overallBusy = false;
                overallCheck.cancel();
                capabilityGeneration++;
                capabilityBusy = false;
                canManage = false;
                me.down('#pve-mods-ups-config')?.setDisabled(true);
                me.down('#pve-mods-ups-overall')?.setHidden(true);
            };

            Ext.apply(me, {
                store: store,
                columns: [
                    {
                        header: gettext('Overall status'), width: 110, minWidth: 110, align: 'center',
                        itemId: 'pve-mods-ups-overall',
                        hidden: true,
                        renderer: function (value, meta) {
                            const active = listIssue && overallStatus.active !== false ? undefined : overallStatus.active;
                            const description = [
                                `${gettext('Active')}: ${pveModsUPSOverallState(active)}`,
                                pveModsUPSOverallNote(),
                                ...overallStatus.issues,
                                ...(listIssue ? [listIssue] : []),
                            ].join(' ');
                            meta.tdAttr = `data-qtip="${Ext.htmlEncode(description)}"`;
                            return `<span role="img" aria-label="${Ext.htmlEncode(description)}">${pveModsUPSOverallIcon(active)}</span>`;
                        },
                    },
                    { header: gettext('Name'), dataIndex: 'name', flex: 1, minWidth: 120, renderer: text },
                    { header: gettext('Model'), dataIndex: 'model', flex: 2, minWidth: 180, renderer: text },
                    { header: gettext('Driver'), dataIndex: 'driver', flex: 1, minWidth: 130, renderer: text },
                    { header: gettext('Status'), dataIndex: 'status', flex: 1, minWidth: 160, renderer: statusText },
                    { header: gettext('Battery') + ' (%)', dataIndex: 'charge', width: 110, minWidth: 110, renderer: text },
                    { header: gettext('Runtime left'), dataIndex: 'runtime', width: 110, minWidth: 110, renderer: runtime },
                    { header: gettext('Load') + ' (%)', dataIndex: 'load', width: 100, minWidth: 100, renderer: text },
                    { header: gettext('Power') + ' (W)', dataIndex: 'power', width: 110, minWidth: 110, renderer: text },
                    { header: gettext('Nominal power') + ' (W)', dataIndex: 'nominal', width: 140, minWidth: 140, renderer: text },
                ],
                viewConfig: {
                    emptyText: gettext('No UPS devices found'),
                    deferEmptyText: false,
                },
                tbar: [
                    {
                        text: gettext('Configuration'),
                        iconCls: 'fa fa-cog',
                        itemId: 'pve-mods-ups-config',
                        disabled: true,
                        handler: function () {
                            Ext.create('PVE.node.PVEModsUPSBasic', { nodename: me.nodename }).show();
                        },
                    },
                    message,
                    accessMessage,
                ],
                listeners: {
                    afterrender: start,
                    show: start,
                    hide: stop,
                    destroy: stop,
                    itemdblclick: function (grid, record) {
                        const rows = Object.entries(record.get('values')).map(([key, value]) => ({
                            property: key,
                            value: value,
                        }));
                        Ext.create('Ext.window.Window', {
                            title: text(record.get('name')),
                            width: 650,
                            height: 450,
                            modal: true,
                            layout: 'fit',
                            items: [{
                                xtype: 'grid',
                                store: { fields: ['property', 'value'], data: rows },
                                columns: [
                                    { header: gettext('Property'), dataIndex: 'property', flex: 1, renderer: text },
                                    { header: gettext('Value'), dataIndex: 'value', flex: 1, renderer: text },
                                ],
                            }],
                        }).show();
                    },
                },
            });
            me.callParent();
        },
    });
}

if (!Ext.ClassManager.get('PVE.node.PVEModsUPSBasic')) {
    Ext.define('PVE.node.PVEModsUPSBasic', {
        extend: 'Ext.window.Window',
        title: gettext('Configuration'),
        width: 1000,
        height: 560,
        modal: true,
        layout: 'fit',

        initComponent: function () {
            const me = this;
            const base = `/nodes/${encodeURIComponent(me.nodename)}`;
            const devices = Ext.create('Ext.data.Store', { fields: ['name', 'driver', 'port'], data: [] });
            let current;
            let busy = false;
            let allowClose = false;
            let tabs;
            const mode = Ext.create('Ext.form.field.ComboBox', {
                name: 'mode', fieldLabel: gettext('NUT mode'), store: ['none', 'standalone', 'netserver', 'netclient'],
                editable: false, forceSelection: true, allowBlank: false, anchor: '100%',
                listeners: {
                    change: function () { updateMode(); },
                },
            });
            const introText = gettext('Configure Network UPS Tools (NUT). Valid edits are staged automatically. Apply staged changes applies all staged settings. Incorrect settings can cause an immediate node and guest shutdown.');
            const intro = Ext.create('Ext.form.field.Display', { value: Ext.htmlEncode(introText) });
            const status = Ext.create('Ext.form.field.Display', { value: gettext('Loading NUT settings...') });
            const versions = Ext.create('Ext.form.field.Display', {
                fieldLabel: gettext('NUT tools'), value: gettext('Loading versions...'), anchor: '100%',
            });
            const overall = Ext.create('Ext.form.field.Display', {
                fieldLabel: gettext('Overall status'),
                value: pveModsUPSOverallHTML({ active: undefined, running: undefined, reachable: undefined, shutdown: undefined, issues: [] }),
                htmlEncode: false, anchor: '100%',
            });
            const device = Ext.create('Ext.form.field.ComboBox', {
                fieldLabel: gettext('Select UPS'), labelWidth: 210, store: devices,
                valueField: 'name', displayField: 'name', queryMode: 'local',
                editable: false, forceSelection: true, allowBlank: false, anchor: '100%',
                listeners: {
                    beforeselect: function () {
                        const active = tabs.getActiveTab();
                        if (busy || (active && (active.isBusy() || active.hasDraft()))) {
                            Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage or discard your changes before selecting another UPS.'));
                            return false;
                        }
                    },
                    select: function (field, record) {
                        const selected = Array.isArray(record) ? record[0] : record;
                        device.resetOriginalValue();
                        const active = tabs.getActiveTab();
                        active.deviceName = selected.get('name');
                        active.loadSettings();
                    },
                },
            });
            const form = Ext.create('Ext.form.Panel', {
                bodyPadding: 15,
                anchor: '100%',
                items: [
                    versions,
                    intro,
                    status,
                    { xtype: 'displayfield', value: gettext('Changing mode does not configure service dependencies or boot enablement. Manage these separately.') },
                    mode,
                    overall,
                ],
            });
            const services = Ext.create('PVE.node.PVEModsUPSServices', {
                title: gettext('Services'), nodename: me.nodename, anchor: '100%',
                onStatus: function (units) { refreshOverall(units); },
                canChange: function () {
                    if (busy) { return false; }
                    if (form.getForm().isDirty()) {
                        Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage your changes before continuing.'));
                        return false;
                    }
                    return true;
                },
            });
            const overallCheck = pveModsUPSOverall(me, data => overall.setValue(pveModsUPSOverallHTML(data)));
            const refreshOverall = units => overallCheck.refresh(units);
            const request = function (method, endpoint, params, success, failure) {
                if (busy) { return; }
                busy = true;
                me.setLoading(true);
                Proxmox.Utils.API2Request({
                    url: `${base}/${endpoint}`, method: method, params: params,
                    success: function (response) {
                        busy = false;
                        if (!me.destroyed) { me.setLoading(false); success(response.result.data); }
                    },
                    failure: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            Ext.Msg.alert(gettext('Error'), response.htmlStatus || Ext.htmlEncode(response.message || gettext('Request failed')));
                            if (failure) { failure(); }
                        }
                    },
                });
            };
            const updateMode = function () {
                const value = mode.getValue();
                const local = value === 'standalone' || value === 'netserver';
                const monitoring = local || value === 'netclient';
                const disabled = !local || !device.getValue() || !!current?.conflict;
                device.setDisabled(disabled);
                if (tabs) {
                    tabs.items.each(item => {
                        if (item.localOnly) { item.setDisabled(!local); }
                        if (item.monitorOnly) { item.setDisabled(!monitoring); }
                    });
                }
            };
            const load = function (preferredName, onLoaded, sent, onFailure) {
                current = undefined;
                request('GET', 'pve-mods-ups-basic', {}, function (data) {
                    current = data;
                    devices.loadData(data.devices);
                    if (sent) { auto.restore(sent, [data.mode]); }
                    else { auto.suspend(() => { mode.setValue(data.mode); mode.resetOriginalValue(); }); }
                    const selected = data.devices.find(item => item.name === (preferredName || device.getValue())) || data.devices[0];
                    device.setValue(selected ? selected.name : '');
                    device.setVisible(false);
                    mode.setDisabled(!!data.conflict && !(sent && mode.isDirty()));
                    updateMode();
                    device.resetOriginalValue();
                    const message = data.conflict
                        ? gettext('Configuration changed on disk. Open Advanced and close it to discard staged changes.')
                        : data.devices.length > 1
                            ? gettext('Only one local UPS is supported. Resolve existing UPS entries in Advanced before editing the device.')
                            : !selected && ['standalone', 'netserver'].includes(data.mode)
                                ? gettext('No local UPS is configured. Enter its settings on the UPS device tab.') : '';
                    status.setValue(Ext.htmlEncode(message));
                    status.setVisible(!!message);
                    if (onLoaded) { onLoaded(selected); }
                }, onFailure);
            };
            const auto = pveModsUPSAutoStage(me, [mode], {
                dirty: () => mode.isDirty(),
                ready: () => !!current && !current.conflict && form.getForm().isValid(),
                invalid: () => Ext.Msg.alert(gettext('Unsaved changes'), gettext('Correct invalid settings before continuing.')),
                stage: function (sent, done) {
                    request('PUT', 'pve-mods-ups-basic', {
                        mode: sent[0], nut_digest: current.nut_digest, ups_digest: current.ups_digest,
                    }, () => load(undefined, () => done(!current.conflict), sent, () => done(false)), () => done(false));
                },
            });
            const openDevice = function (scan, onDiscovered) {
                if (busy || services.isBusy() || !current || current.conflict) { return; }
                if (form.getForm().isDirty()) {
                    Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage your changes before adding a UPS.'));
                    return;
                }
                if (!['standalone', 'netserver'].includes(current.mode)) {
                    Ext.Msg.alert(gettext('Configuration'), gettext('Stage standalone or server mode before adding a local UPS.'));
                    return;
                }
                request('GET', 'pve-mods-ups-basic', {}, function (data) {
                    if (data.conflict || !['standalone', 'netserver'].includes(data.mode)) {
                        Ext.Msg.alert(gettext('Configuration'), gettext('The configuration changed or is no longer in standalone or server mode. Reload the settings.'));
                        return;
                    }
                    Ext.create('PVE.node.PVEModsUPSDevice', {
                        nodename: me.nodename, autoScan: scan, onDiscovered: onDiscovered,
                    }).show();
                });
            };
            const loadVersions = function () {
                Proxmox.Utils.API2Request({
                    url: `${base}/pve-mods-ups-version`, method: 'GET',
                    success: function (response) {
                        if (me.destroyed) { return; }
                        const data = response.result.data;
                        const message = [`${gettext('Client')}: ${data.client || gettext('Unavailable')}; ${gettext('Server')}: ${data.server || gettext('Unavailable')}`,
                            ...(data.errors || []),
                            ...(data.tested ? [] : [gettext('NUT versions are untested or unavailable; confirmation is required before applying.')])].join(' ');
                        versions.setValue(Ext.htmlEncode(message));
                    },
                    failure: function (response) {
                        if (!me.destroyed) {
                            versions.setValue(Ext.htmlEncode(`${gettext('Unable to load NUT versions')}: ${response.message || gettext('Request failed')}`));
                        }
                    },
                });
            };
            const common = {
                xtype: 'panel',
                title: gettext('Common'),
                layout: 'anchor',
                scrollable: true,
                items: [form, services],
                hasDraft: () => form.getForm().isDirty(),
                isBusy: () => busy || services.isBusy(),
                flush: callback => auto.flush(callback),
                loadSettings: function () { load(); services.loadSettings(); },
            };
            tabs = Ext.create('Ext.tab.Panel', {
                items: [
                    common,
                    { xtype: 'pveModsUPSOptions', title: gettext('UPS device'), nodename: me.nodename, group: 'device_setup', localOnly: true,
                        deviceSelector: [device], scanUSB: onDiscovered => openDevice(true, onDiscovered),
                        onCreated: function (name) {
                            current.devices = [{ name: name }];
                            devices.loadData(current.devices);
                            device.setValue(name);
                            device.resetOriginalValue();
                            updateMode();
                        },
                        onRenamed: function (oldName, newName) {
                            const item = current?.devices.find(entry => entry.name === oldName);
                            if (item) { item.name = newName; devices.loadData(current.devices); }
                            device.setValue(newName);
                            device.resetOriginalValue();
                        } },
                    { xtype: 'pveModsUPSOptions', title: gettext('Server'), nodename: me.nodename, group: 'server', localOnly: true },
                    { xtype: 'pveModsUPSMonitors', title: gettext('Monitor'), nodename: me.nodename, monitorOnly: true },
                    { xtype: 'pveModsUPSOptions', title: gettext('Shutdown triggers'), nodename: me.nodename, group: 'thresholds', localOnly: true },
                    { xtype: 'pveModsUPSOptions', title: gettext('Shutdown timing'), nodename: me.nodename, group: 'timing', monitorOnly: true },
                    { xtype: 'pveModsUPSOptions', title: gettext('Node shutdown'), nodename: me.nodename, group: 'shutdown_host', monitorOnly: true },
                    { xtype: 'pveModsUPSOptions', title: gettext('UPS shutdown'), nodename: me.nodename, group: 'shutdown_ups', localOnly: true },
                    { xtype: 'pveModsUPSOptions', title: gettext('UPS polling'), nodename: me.nodename, group: 'device', localOnly: true },
                    { xtype: 'pveModsUPSOptions', title: gettext('Notifications'), nodename: me.nodename, group: 'notifications', monitorOnly: true },
                ],
                listeners: {
                    beforetabchange: function (panel, next, previous) {
                        if (busy || (previous && previous.isBusy())) { return false; }
                        if (previous && previous.hasDraft()) {
                            Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage your changes before switching tabs.'));
                            return false;
                        }
                        if (['device', 'device_setup', 'thresholds', 'shutdown_ups'].includes(next.group)) {
                            if (current?.devices.length > 1) {
                                Ext.Msg.alert(gettext('Configuration'), gettext('Only one local UPS is supported. Resolve existing UPS entries in Advanced before editing the device.'));
                                return false;
                            }
                            const name = device.getValue();
                            if (!name && next.group !== 'device_setup') {
                                Ext.Msg.alert(gettext('Configuration'), gettext('Select a configured UPS on the UPS device tab first.'));
                                return false;
                            }
                            next.deviceName = name;
                        }
                    },
                    tabchange: function (panel, next) { if (me.rendered) { next.loadSettings(); } },
                },
            });
            const activeClean = function () {
                const active = tabs.getActiveTab();
                if (busy || (active && active.isBusy())) { return false; }
                if (active && active.hasDraft()) {
                    Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage your changes before continuing.'));
                    return false;
                }
                return true;
            };
            Ext.apply(me, {
                items: [tabs],
                buttons: [
                    {
                        text: gettext('Apply staged changes'),
                        handler: function () {
                            const active = tabs.getActiveTab();
                            if (busy && !active?.hasDraft()) { return; }
                            const proceed = function () {
                                if (!activeClean()) { return; }
                                pveModsUPSConfirmApply(me, gettext('Apply all staged NUT files? This can interrupt monitoring or cause an immediate node shutdown. Changes are not rolled back if Apply fails.'),
                                activeClean, value => { busy = value; me.setLoading(value); }, function (versionParams) {
                                    request('POST', 'pve-mods-ups-config', { action: 'apply', confirm: 1, ...versionParams }, function (upid) {
                                        pveModsUPSApplyViewer(upid, function () {
                                            if (!me.destroyed && activeClean()) { tabs.getActiveTab().loadSettings(); }
                                        });
                                    });
                                });
                            };
                            if (active?.hasDraft() && active.flush) { active.flush(proceed); } else { proceed(); }
                        },
                    },
                    {
                        text: gettext('Advanced'),
                        handler: function () {
                            if (!activeClean()) { return; }
                            const advanced = Ext.create('PVE.node.PVEModsUPSConfig', { nodename: me.nodename });
                            advanced.on('destroy', function () {
                                if (me.destroyed || !activeClean()) { return; }
                                const active = tabs.getActiveTab();
                                load(undefined, function (selected) {
                                    if (me.destroyed || tabs.getActiveTab() !== active || !activeClean()) { return; }
                                    if (active !== common) {
                                        if (active.localOnly) { active.deviceName = selected?.name; }
                                        active.loadSettings();
                                    }
                                });
                                services.loadSettings();
                            });
                            advanced.show();
                        },
                    },
                    { text: gettext('Close'), handler: function () { me.close(); } },
                ],
                listeners: {
                    afterrender: function () { common.loadSettings(); loadVersions(); },
                    beforeclose: function () {
                        const active = tabs.getActiveTab();
                        if (busy || (active && active.isBusy())) { return false; }
                        if (!allowClose && active && active.hasDraft()) {
                            Ext.Msg.confirm(gettext('Unsaved changes'), gettext('Close without staging your changes?'), function (answer) {
                                if (answer === 'yes') { allowClose = true; me.close(); }
                            });
                            return false;
                        }
                        auto.cancel();
                    },
                },
            });
            me.callParent();
        },
    });
}

if (!Ext.ClassManager.get('PVE.node.PVEModsUPSDevice')) {
    Ext.define('PVE.node.PVEModsUPSDevice', {
        extend: 'Ext.window.Window',
        title: gettext('Select USB device'),
        width: 720,
        height: 600,
        modal: true,
        layout: 'fit',
        initComponent: function () {
            const me = this;
            const base = `/nodes/${encodeURIComponent(me.nodename)}`;
            const store = Ext.create('Ext.data.Store', { fields: ['name'], data: [] });
            let results = [];
            let warnings = [];
            let busy = false;
            const discovered = Ext.create('Ext.form.field.ComboBox', {
                fieldLabel: gettext('Discovered USB UPS'), labelWidth: 210, anchor: '100%',
                store: store, valueField: 'name', displayField: 'name', queryMode: 'local',
                editable: false, forceSelection: true, emptyText: gettext('Select a discovered device'),
                listeners: {
                    select: function (field, records) {
                        const record = Array.isArray(records) ? records[0] : records;
                        const selected = results.find(item => item.name === record.get('name'));
                        showSelected(selected);
                    },
                },
            });
            const status = Ext.create('Ext.form.field.Display', { value: '' });
            const preview = Ext.create('Ext.form.field.Display', { value: '' });
            const form = Ext.create('Ext.form.Panel', {
                bodyPadding: 15, scrollable: true,
                items: [
                    { xtype: 'displayfield', value: gettext('Select a discovered USB device to fill the UPS settings. Scanning probes USB and may affect active devices.') },
                    discovered, preview, status,
                ],
            });
            const request = function (endpoint, params, success) {
                if (busy) { return; }
                busy = true;
                me.setLoading(true);
                Proxmox.Utils.API2Request({
                    url: `${base}/${endpoint}`, method: 'POST', params: params,
                    ...(endpoint === 'pve-mods-ups-scan' ? { timeout: 45000 } : {}),
                    success: function (response) {
                        busy = false;
                        if (!me.destroyed) { me.setLoading(false); success(response.result.data); }
                    },
                    failure: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            Ext.Msg.alert(gettext('Error'), response.htmlStatus || Ext.htmlEncode(response.message || gettext('Request failed')));
                        }
                    },
                });
            };
            const showSelected = function (selected) {
                const values = selected ? [
                    [gettext('NUT driver'), selected.driver], [gettext('Port'), selected.port],
                    [gettext('USB vendor ID'), selected.vendorid], [gettext('USB product ID'), selected.productid],
                    [gettext('USB serial'), selected.serial], [gettext('USB product'), selected.product],
                ].filter(item => item[1]).map(item => `${item[0]}: ${item[1]}`) : [];
                preview.setValue(Ext.htmlEncode(values.join(' | ')));
            };
            const useSelected = function (selected) {
                if (!selected || busy) { return; }
                const values = { ...selected, desc: selected.product || '' };
                for (const key of ['serial', 'vendor', 'product']) {
                    values[key] = (selected[key] || '').replace(/[\\.^$|?*+()[\]{}]/g, '\\$&');
                }
                me.close();
                me.onDiscovered(values, warnings);
            };
            const scan = function () {
                if (busy) { return; }
                Ext.Msg.confirm(gettext('Scan USB'), gettext('Scan USB devices now? Scanning may affect active devices.'), function (answer) {
                    if (answer !== 'yes' || me.destroyed) { return; }
                    request('pve-mods-ups-scan', {}, function (data) {
                        results = data.devices;
                        warnings = data.warnings.filter(line =>
                            !/^Cannot load (SNMP|XML|IPMI) library \([^)]*\) : file not found\. \1 search disabled\.$/.test(line.trim()));
                        store.loadData(results);
                        discovered.setValue('');
                        showSelected(undefined);
                        const message = results.length
                            ? gettext('Select a discovered USB device and use it to fill the UPS settings.')
                            : gettext('No compatible USB devices found.');
                        status.setValue(Ext.htmlEncode([message, ...warnings].join(' ')));
                        if (results.length === 1) {
                            discovered.setValue(results[0].name);
                            showSelected(results[0]);
                        }
                    });
                });
            };
            Ext.apply(me, {
                items: [form],
                buttons: [
                    {
                        text: gettext('Scan USB'),
                        handler: scan,
                    },
                    {
                        text: gettext('Use selected device'),
                        handler: function () { useSelected(results.find(item => item.name === discovered.getValue())); },
                    },
                    { text: gettext('Close'), handler: function () { me.close(); } },
                ],
                listeners: {
                    afterrender: function () { if (me.autoScan) { scan(); } },
                    beforeclose: function () {
                        if (busy) { return false; }
                    },
                },
            });
            me.callParent();
        },
    });
}

if (!Ext.ClassManager.get('PVE.node.PVEModsUPSOptions')) {
    Ext.define('PVE.node.PVEModsUPSOptions', {
        extend: 'Ext.panel.Panel',
        alias: 'widget.pveModsUPSOptions',
        layout: 'fit',
        initComponent: function () {
            const me = this;
            const url = `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups-options`;
            const definitions = {
                server: [
                    ['LISTEN', gettext('Listeners'), true, gettext('One address and optional port per line, for example 127.0.0.1 3493.')],
                    ['MAXAGE', gettext('Maximum data age (seconds)')],
                    ['MAXCONN', gettext('Maximum connections')],
                ],
                timing: [
                    ['MINSUPPLIES', gettext('Minimum supplies')],
                    ['POLLFREQ', gettext('Poll interval (seconds)')],
                    ['POLLFREQALERT', gettext('Alert poll interval (seconds)')],
                    ['DEADTIME', gettext('Dead time (seconds)')],
                    ['FINALDELAY', gettext('Final delay (seconds)')],
                    ['HOSTSYNC', gettext('Host synchronization (seconds)')],
                ],
                notifications: [
                    ['NOTIFYFLAG', gettext('Notification actions'), true,
                        gettext('One event and action list per line, for example ONBATT SYSLOG+WALL. EXEC requires a separately configured NOTIFYCMD; email is not configured here.')],
                ],
                device: [
                    ['pollinterval', gettext('Driver polling interval (seconds)')],
                    ['pollfreq', gettext('Driver poll frequency (driver-specific)')],
                ],
                device_setup: [
                    ['new_name', gettext('UPS name')],
                    ['driver', gettext('NUT driver')],
                    ['port', gettext('Port')],
                    ['desc', gettext('Description')],
                    ['vendorid', gettext('USB vendor ID')],
                    ['productid', gettext('USB product ID')],
                    ['serial', gettext('USB serial')],
                    ['vendor', gettext('USB vendor')],
                    ['product', gettext('USB product')],
                    ['pollonly', gettext('Poll only')],
                    ['lbrb_log_delay_sec', gettext('Low battery delay (seconds)')],
                    ['lbrb_log_delay_without_calibrating', gettext('Delay outside calibration')],
                    ['onlinedischarge_calibration', gettext('Online discharge is calibration')],
                    ['override.battery.mfr.date', gettext('Battery manufacture date override')],
                    ['OTHER_OVERRIDES', gettext('Other overrides'), true, gettext('One override.variable = value per line.')],
                ],
                thresholds: [
                    ['ignorelb', gettext('Low battery source')],
                    ['override.battery.charge.low', gettext('Battery charge threshold (%)')],
                    ['override.battery.runtime.low', gettext('Runtime threshold (seconds)')],
                ],
                shutdown_host: [
                    ['LOCAL_SHUTDOWN', gettext('Node shutdown enabled')],
                    ['SHUTDOWNCMD', gettext('Node shutdown command')],
                    ['POWERDOWNFLAG', gettext('UPS power-down flag path')],
                ],
                shutdown_ups: [
                    ['sdorder', gettext('UPS shutdown order')],
                    ['sdcommands', gettext('UPS shutdown commands')],
                    ['offdelay', gettext('UPS power-off delay (seconds)')],
                    ['ondelay', gettext('UPS power-on delay (seconds)')],
                ],
            };
            const fields = definitions[me.group].map(([key, label, multiline, help]) => {
                if (['new_name', 'driver', 'port'].includes(key)) {
                    return Ext.create('Ext.form.field.Text', {
                        name: key, fieldLabel: label, labelWidth: 210, anchor: '100%', allowBlank: false,
                        regex: key === 'new_name' ? /^[A-Za-z0-9._-]+$/ : key === 'driver' ? /^[A-Za-z0-9_-]+$/ : /^[A-Za-z0-9_./:-]+$/,
                        maxLength: key === 'port' ? 128 : 64,
                    });
                }
                if (['LOCAL_SHUTDOWN', 'pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(key)) {
                    return Ext.create('Ext.form.field.Checkbox', {
                        name: key, fieldLabel: label, labelWidth: 210, anchor: '100%',
                    });
                }
                if (key === 'ignorelb') {
                    return Ext.create('Ext.form.field.ComboBox', {
                        name: key, fieldLabel: label, labelWidth: 210, anchor: '100%',
                        store: { fields: ['value', 'label'], data: [
                            { value: '0', label: gettext('UPS low-battery signal') },
                            { value: '1', label: gettext('Charge or runtime thresholds (ignore UPS signal)') },
                        ] },
                        valueField: 'value', displayField: 'label', queryMode: 'local',
                        editable: false, forceSelection: true, allowBlank: false,
                    });
                }
                if (['SHUTDOWNCMD', 'POWERDOWNFLAG', 'sdcommands', 'desc', 'vendorid', 'productid', 'serial', 'vendor', 'product', 'override.battery.mfr.date'].includes(key)) {
                    return Ext.create('Ext.form.field.Text', {
                        name: key, fieldLabel: label, labelWidth: 210, anchor: '100%', maxLength: 2048,
                    });
                }
                return Ext.create(multiline ? 'Ext.form.field.TextArea' : 'Ext.form.field.Number', {
                    name: key, fieldLabel: label, labelWidth: 210, anchor: '100%',
                    ...(multiline ? { height: 110, emptyText: help, ...(key === 'OTHER_OVERRIDES' ? { maxLength: 8192 } : {}) } : {
                        minValue: ['sdorder', 'offdelay', 'ondelay'].includes(key) ? -1 : 0,
                        maxValue: key === 'override.battery.charge.low' ? 100 : 1000000, allowDecimals: false,
                    }),
                });
            });
            const status = Ext.create('Ext.form.field.Display', { value: gettext('Loading NUT settings...') });
            const form = Ext.create('Ext.form.Panel', {
                bodyPadding: 15, scrollable: true,
                items: [
                    ...(me.group === 'device_setup' && me.deviceSelector ? me.deviceSelector : []),
                    ...(me.group === 'thresholds' ? [
                        { xtype: 'displayfield', value: gettext('With threshold mode, the driver reports low battery when charge OR runtime falls below its threshold. Blank thresholds use UPS-reported values if available. This requires a compatible driver and reliable UPS readings.') },
                        { xtype: 'displayfield', value: gettext('Threshold mode ignores the UPS low-battery signal. This can prevent shutdown or cause an immediate shutdown. NUT monitoring must also be running and configured correctly.') },
                    ] : me.group === 'device_setup' ? [
                        { xtype: 'displayfield', value: gettext('USB identifiers are driver-specific regular expressions. Use a unique serial when multiple devices share the same IDs. The polling and calibration options require driver support and can affect shutdown detection.') },
                        { xtype: 'displayfield', value: gettext('Battery charge and runtime overrides are on the Shutdown triggers tab. Enter other overrides one per line. Blank values remove directives; changes must be staged and applied.') },
                    ] : me.group === 'shutdown_host' ? [
                        { xtype: 'displayfield', value: gettext('NUT runs the shutdown command as root. Blank fields remove their directives; the power-down flag alone does not turn off the UPS.') },
                        { xtype: 'displayfield', value: gettext('Disabling node shutdown removes its protection. Other nodes may still shut down, monitoring may stop, and the UPS may cut power. This is not a full dry run.') },
                    ] : me.group === 'shutdown_ups' ? [
                        { xtype: 'displayfield', value: gettext('These driver-specific settings affect UPS power-off and restart and may affect all connected equipment. Behavior varies by UPS and driver.') },
                        { xtype: 'displayfield', value: gettext('Blank fields remove the directive. A shutdown order of -1 excludes this UPS; -1 delays may have driver-specific effects.') },
                    ] : [
                        { xtype: 'displayfield', value: gettext('Blank fields remove the directive and use NUT defaults. Changes to monitoring can cause a shutdown.') },
                    ]),
                    ...fields, status,
                ],
            });
            let current;
            let busy = false;
            let createdSnapshot;
            const request = function (method, params, success, failure, endpoint) {
                if (busy) { return; }
                busy = true;
                me.setLoading(true);
                Proxmox.Utils.API2Request({
                    url: endpoint || url, method: method, params: params,
                    success: function (response) {
                        busy = false;
                        if (!me.destroyed) { me.setLoading(false); success(response.result.data); }
                    },
                    failure: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            Ext.Msg.alert(gettext('Error'), response.htmlStatus || Ext.htmlEncode(response.message || gettext('Request failed')));
                            if (failure) { failure(); }
                        }
                    },
                });
            };
            const params = () => ({ group: me.group, ...(['device', 'device_setup', 'thresholds', 'shutdown_ups'].includes(me.group) ? { name: me.deviceName } : {}) });
            const load = function (sent, done) {
                current = undefined;
                if (me.group === 'device_setup' && !me.deviceName) {
                    auto.suspend(() => fields.forEach(field => {
                        field.setValue(['pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(field.name) ? false : '');
                        field.resetOriginalValue();
                        field.setDisabled(false);
                    }));
                    current = { creating: true };
                    status.setValue(Ext.htmlEncode(gettext('Enter UPS settings or scan USB. Valid settings are staged automatically.')));
                    if (done) { done(true); }
                    return;
                }
                request('GET', params(), function (data) {
                    const values = Object.fromEntries(data.fields.map(item => [item.key, item.value]));
                    const flags = me.group === 'device_setup'
                        ? ['pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'] : [];
                    if (me.group === 'device_setup' && (fields.some(field => typeof values[field.name] !== 'string')
                        || flags.some(key => !['0', '1'].includes(values[key])))) {
                        fields.forEach(field => field.setDisabled(true));
                        status.setValue(Ext.htmlEncode(gettext('Unable to load the UPS device settings.')));
                        Ext.Msg.alert(gettext('Error'), Ext.htmlEncode(gettext('Invalid UPS device settings returned by the server.')));
                        if (done) { done(false); }
                        return;
                    }
                    if (me.group === 'shutdown_host' && !['0', '1'].includes(values.LOCAL_SHUTDOWN)) {
                        fields.forEach(field => field.setDisabled(true));
                        status.setValue(Ext.htmlEncode(gettext('Unable to load the node shutdown setting.')));
                        Ext.Msg.alert(gettext('Error'), Ext.htmlEncode(gettext('Invalid node shutdown setting returned by the server.')));
                        if (done) { done(false); }
                        return;
                    }
                    current = data;
                    createdSnapshot = undefined;
                    const loaded = fields.map(field =>
                        ['LOCAL_SHUTDOWN', 'pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(field.name) ? values[field.name] === '1' : values[field.name]);
                    if (sent) { auto.restore(sent, loaded); }
                    else { auto.suspend(() => fields.forEach((field, index) => {
                        field.setValue(loaded[index]);
                        field.resetOriginalValue();
                    })); }
                    const preserveDraft = sent && form.getForm().isDirty();
                    fields.forEach(field => field.setDisabled(!!data.conflict && !preserveDraft));
                    status.setValue(Ext.htmlEncode(data.conflict
                        ? gettext('Configuration changed on disk. Open Advanced and close it to discard staged changes.')
                        : ''));
                    if (done) { done(!data.conflict); }
                }, () => { if (done) { done(false); } });
            };
            const auto = pveModsUPSAutoStage(me, fields, {
                dirty: () => form.getForm().isDirty() || !!createdSnapshot,
                ready: () => (!!current && !current.conflict || !!createdSnapshot) && form.getForm().isValid()
                    && (me.group !== 'device_setup' || fields.filter(field => ['new_name', 'driver', 'port'].includes(field.name))
                        .every(field => !!field.getValue())),
                invalid: () => Ext.Msg.alert(gettext('Unsaved changes'), gettext('Correct invalid settings before continuing.')),
                stage: function (sent, done) {
                    if (createdSnapshot) {
                        load(createdSnapshot, done);
                        return;
                    }
                    const values = Object.fromEntries(fields.map((field, index) => [field.name,
                        ['LOCAL_SHUTDOWN', 'pollonly', 'lbrb_log_delay_without_calibrating', 'onlinedischarge_calibration'].includes(field.name) ? (sent[index] ? '1' : '0') : String(sent[index] ?? '')]));
                    const stageValues = function () {
                        if (me.group === 'device_setup') { values.monitor_digest = current.monitor_digest; }
                        request('PUT', { ...params(), digest: current.digest, values: JSON.stringify(values) },
                        function () {
                            if (me.group === 'device_setup' && values.new_name !== me.deviceName) {
                                const oldName = me.deviceName;
                                me.deviceName = values.new_name;
                                if (me.onRenamed) { me.onRenamed(oldName, me.deviceName); }
                            }
                            load(sent, done);
                        }, () => done(false));
                    };
                    if (current.creating) {
                        const base = `/nodes/${encodeURIComponent(me.nodename)}`;
                        request('GET', {}, function (basic) {
                            if (basic.conflict || basic.devices.length || !['standalone', 'netserver'].includes(basic.mode)) {
                                Ext.Msg.alert(gettext('Configuration'), gettext('The configuration changed. Reload the settings before creating a UPS.'));
                                done(false);
                                return;
                            }
                            request('PUT', {
                                group: 'device_setup', create: 1, digest: basic.ups_digest,
                                nut_digest: basic.nut_digest, values: JSON.stringify(values),
                            }, function () {
                                me.deviceName = values.new_name;
                                if (me.onCreated) { me.onCreated(me.deviceName); }
                                createdSnapshot = sent;
                                load(sent, done);
                            }, () => done(false));
                        }, () => done(false), `${base}/pve-mods-ups-basic`);
                    } else { stageValues(); }
                },
            });
            Ext.apply(me, {
                items: [form],
                hasDraft: () => form.getForm().isDirty() || !!createdSnapshot,
                isBusy: () => busy,
                flush: callback => auto.flush(callback),
                loadSettings: load,
                buttons: [
                    ...(me.group === 'device_setup' ? [{
                        text: gettext('Scan USB'),
                        handler: function () {
                            if (busy) { return; }
                            if (form.getForm().isDirty()) {
                                Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage your device changes before scanning.'));
                                return;
                            }
                            me.scanUSB(function (result, warnings) {
                                const keys = ['driver', 'port', 'desc', 'vendorid', 'productid', 'serial', 'vendor', 'product'];
                                fields.filter(field => keys.includes(field.name) && result[field.name])
                                    .forEach(field => field.setValue(result[field.name]));
                                if (!me.deviceName && !fields.find(field => field.name === 'new_name').getValue()) {
                                    fields.find(field => field.name === 'new_name').setValue(result.name);
                                }
                                const message = gettext('USB settings filled. Valid changes are staged automatically.');
                                status.setValue(Ext.htmlEncode([message, ...warnings].join(' ')));
                            });
                        },
                    }] : []),
                    ...(me.group === 'server' ? [{
                        text: gettext('Manage users'),
                        handler: function () {
                            if (busy || !current || current.conflict) { return; }
                            if (form.getForm().isDirty()) {
                                Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage your server changes before managing users.'));
                                return;
                            }
                            Ext.create('PVE.node.PVEModsUPSUsers', { nodename: me.nodename }).show();
                        },
                    }] : []),
                ],
            });
            me.callParent();
        },
    });
}

if (!Ext.ClassManager.get('PVE.node.PVEModsUPSUsers')) {
    Ext.define('PVE.node.PVEModsUPSUsers', {
        extend: 'Ext.window.Window',
        title: gettext('NUT server users'),
        width: 720,
        height: 560,
        modal: true,
        layout: 'fit',
        initComponent: function () {
            const me = this;
            const url = `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups-users`;
            const store = Ext.create('Ext.data.Store', { fields: ['username', 'role', 'allow_set', 'allow_fsd', 'commands'], data: [] });
            let current;
            let users = [];
            let creating = false;
            let busy = false;
            let allowClose = false;
            const selected = Ext.create('Ext.form.field.ComboBox', {
                fieldLabel: gettext('Existing user'), labelWidth: 210, store: store, valueField: 'username', displayField: 'username',
                queryMode: 'local', editable: false, forceSelection: true, anchor: '100%',
                listeners: {
                    beforeselect: function () {
                        if (busy || form.getForm().isDirty()) {
                            Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage or discard your changes before selecting another user.'));
                            return false;
                        }
                    },
                    select: function (field, records) {
                        const record = Array.isArray(records) ? records[0] : records;
                        setUser(users.find(user => user.username === record.get('username')));
                    },
                },
            });
            const username = Ext.create('Ext.form.field.Text', {
                name: 'username', fieldLabel: gettext('NUT username'), labelWidth: 210, allowBlank: false, maxLength: 64, anchor: '100%',
            });
            const password = Ext.create('Ext.form.field.Text', {
                name: 'password', fieldLabel: gettext('New password'), labelWidth: 210, inputType: 'password', maxLength: 256, anchor: '100%',
            });
            const role = Ext.create('Ext.form.field.ComboBox', {
                name: 'role', fieldLabel: gettext('Monitoring role'), labelWidth: 210, store: ['none', 'primary', 'secondary'],
                editable: false, forceSelection: true, allowBlank: false, anchor: '100%',
            });
            const allowSet = Ext.create('Ext.form.field.Checkbox', {
                name: 'allow_set', fieldLabel: gettext('Allow variable changes (SET)'), labelWidth: 210, anchor: '100%',
            });
            const allowFsd = Ext.create('Ext.form.field.Checkbox', {
                name: 'allow_fsd', fieldLabel: gettext('Allow forced shutdown (FSD)'), labelWidth: 210, anchor: '100%',
            });
            const commands = Ext.create('Ext.form.field.TextArea', {
                name: 'commands', fieldLabel: gettext('Instant commands'), labelWidth: 210, height: 90, maxLength: 8192,
                anchor: '100%', emptyText: gettext('One command per line, or ALL'),
            });
            const fields = [username, password, role, allowSet, allowFsd, commands];
            const status = Ext.create('Ext.form.field.Display', { value: gettext('Loading users...') });
            const form = Ext.create('Ext.form.Panel', {
                bodyPadding: 15,
                scrollable: true,
                items: [
                    { xtype: 'displayfield', value: gettext('Server accounts are separate from monitor connections. Matching usernames and passwords must be configured on each monitoring node.') },
                    { xtype: 'displayfield', value: gettext('SET, FSD and instant commands can affect UPS power or cause an immediate node and guest shutdown. The primary monitoring role also permits FSD. Grant only the permissions needed.') },
                    { xtype: 'displayfield', value: gettext('Enter a password for a new user. Leave it blank to keep an existing password. Changes must be staged and applied.') },
                    selected, ...fields, status,
                ],
            });
            const setUser = function (user) {
                creating = !user;
                auto.cancel();
                auto.suspend(function () {
                    selected.setValue(user ? user.username : '');
                    username.setValue(user ? user.username : '');
                    password.setValue('');
                    role.setValue(user ? user.role : 'none');
                    allowSet.setValue(user ? !!user.allow_set : false);
                    allowFsd.setValue(user ? !!user.allow_fsd : false);
                    commands.setValue(user ? user.commands : '');
                    [selected, ...fields].forEach(field => field.resetOriginalValue());
                });
                selected.setDisabled(!!current?.conflict || !users.length);
                fields.forEach(field => field.setDisabled(!!current?.conflict));
                username.setDisabled(!!current?.conflict || !creating);
            };
            const request = function (method, params, success, failure) {
                if (busy) { return; }
                busy = true;
                me.setLoading(true);
                Proxmox.Utils.API2Request({
                    url: url, method: method, params: params,
                    success: function (response) {
                        busy = false;
                        if (!me.destroyed) { me.setLoading(false); success(response.result.data); }
                    },
                    failure: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            Ext.Msg.alert(gettext('Error'), response.htmlStatus || Ext.htmlEncode(response.message || gettext('Request failed')));
                            if (failure) { failure(); }
                        }
                    },
                });
            };
            const load = function (preferred, sent, done) {
                current = undefined;
                request('GET', {}, function (data) {
                    current = data;
                    users = data.users;
                    store.loadData(users);
                    const user = users.find(item => item.username === preferred) || (!sent && users[0]);
                    if (sent && user) {
                        creating = false;
                        username.setDisabled(true);
                        selected.setValue(user.username);
                        selected.setDisabled(!!data.conflict || !users.length);
                        selected.resetOriginalValue();
                        auto.restore(sent, [user.username, '', user.role, !!user.allow_set, !!user.allow_fsd, user.commands]);
                    } else if (sent) {
                        Ext.Msg.alert(gettext('Error'), gettext('The staged user could not be reloaded.'));
                        if (done) { done(false); }
                        return;
                    } else { setUser(user); }
                    status.setValue(Ext.htmlEncode(data.conflict
                        ? gettext('Configuration changed on disk. Open Advanced and close it to discard staged changes.')
                        : ''));
                    if (done) { done(!data.conflict); }
                }, () => { if (done) { done(false); } });
            };
            const stage = function (sent, done) {
                const params = {
                    digest: current.digest, username: sent[0], role: sent[2],
                    allow_set: sent[3] ? 1 : 0, allow_fsd: sent[4] ? 1 : 0,
                    commands: sent[5], create: creating ? 1 : 0,
                };
                if (sent[1]) { params.password = sent[1]; }
                request('POST', params, () => load(sent[0], sent, done), () => done(false));
            };
            const auto = pveModsUPSAutoStage(me, fields, {
                password: password,
                dirty: () => form.getForm().isDirty(),
                ready: () => !!current && !current.conflict && !creating && form.getForm().isValid(),
                invalid: () => Ext.Msg.alert(gettext('Unsaved changes'), gettext('Correct invalid settings before continuing.')),
                stage: stage,
            });
            Ext.apply(me, {
                items: [form],
                buttons: [
                    {
                        text: gettext('New user'),
                        handler: function () {
                            if (busy || !current || current.conflict) { return; }
                            if (form.getForm().isDirty()) {
                                Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage or discard your changes before creating another user.'));
                                return;
                            }
                            setUser(undefined);
                        },
                    },
                    {
                        text: gettext('Add user'),
                        handler: function () {
                            if (busy || !creating || !current || current.conflict || !form.getForm().isValid()) { return; }
                            if (!password.getValue()) {
                                Ext.Msg.alert(gettext('Error'), gettext('A password is required for a new user.'));
                                return;
                            }
                            stage(fields.map(field => field.getValue()), () => {});
                        },
                    },
                    {
                        text: gettext('Discard edits'),
                        handler: function () {
                            if (!busy && current) { setUser(users.find(user => user.username === selected.getValue())); }
                        },
                    },
                    { text: gettext('Close'), handler: function () { me.close(); } },
                ],
                listeners: {
                    afterrender: function () { load(); },
                    beforeclose: function () {
                        if (busy) { return false; }
                        if (!allowClose && form.getForm().isDirty()) {
                            Ext.Msg.confirm(gettext('Unsaved changes'), gettext('Close without staging your changes?'), function (answer) {
                                if (answer === 'yes') { allowClose = true; me.close(); }
                            });
                            return false;
                        }
                        auto.cancel();
                    },
                },
            });
            me.callParent();
        },
    });
}

if (!Ext.ClassManager.get('PVE.node.PVEModsUPSMonitors')) {
    Ext.define('PVE.node.PVEModsUPSMonitors', {
        extend: 'Ext.panel.Panel',
        alias: 'widget.pveModsUPSMonitors',
        layout: 'fit',
        initComponent: function () {
            const me = this;
            const base = `/nodes/${encodeURIComponent(me.nodename)}`;
            const store = Ext.create('Ext.data.Store', { fields: ['system', 'power', 'username', 'role'], data: [] });
            let current;
            let busy = false;
            let selectedSystem;
            const system = Ext.create('Ext.form.field.ComboBox', {
                name: 'system', fieldLabel: gettext('UPS system'), store: store, valueField: 'system', displayField: 'system',
                queryMode: 'local', editable: true, allowBlank: false, anchor: '100%', emptyText: 'ups@localhost',
                listeners: {
                    beforeselect: function () {
                        if (busy || form.getForm().isDirty()) {
                            Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage or discard your changes before selecting another connection.'));
                            return false;
                        }
                    },
                    select: function (field, records) {
                        const selected = Array.isArray(records) ? records[0] : records;
                        selectedSystem = selected.get('system');
                        auto.cancel();
                        auto.suspend(function () {
                            username.setValue(selected.get('username'));
                            role.setValue(selected.get('role'));
                            power.setValue(selected.get('power'));
                            password.setValue('');
                            fields.forEach(item => item.resetOriginalValue());
                        });
                    },
                },
            });
            const username = Ext.create('Ext.form.field.Text', {
                name: 'username', fieldLabel: gettext('NUT username'), allowBlank: false, maxLength: 64, anchor: '100%',
            });
            const password = Ext.create('Ext.form.field.Text', {
                name: 'password', fieldLabel: gettext('New password'), inputType: 'password', maxLength: 256, anchor: '100%',
            });
            const role = Ext.create('Ext.form.field.ComboBox', {
                name: 'role', fieldLabel: gettext('Role'), store: ['primary', 'secondary'],
                value: 'secondary', editable: false, forceSelection: true, allowBlank: false, anchor: '100%',
            });
            const power = Ext.create('Ext.form.field.Number', {
                name: 'power', fieldLabel: gettext('Power value'), value: 1, allowBlank: false,
                minValue: 0, maxValue: 999, allowDecimals: false, anchor: '100%',
            });
            const fields = [system, username, password, role, power];
            const status = Ext.create('Ext.form.field.Display', { value: gettext('Loading monitor connections...') });
            const form = Ext.create('Ext.form.Panel', {
                bodyPadding: 15,
                items: [
                    { xtype: 'displayfield', value: gettext('Select a connection or enter a new UPS system. Leave the password blank to keep an existing password. New connections require a password.') },
                    { xtype: 'displayfield', value: gettext('The server user and password must match. Changing monitoring settings can cause an immediate shutdown.') },
                    ...fields, status,
                ],
            });
            const request = function (method, endpoint, params, success, failure) {
                if (busy) { return; }
                busy = true;
                me.setLoading(true);
                Proxmox.Utils.API2Request({
                    url: `${base}/${endpoint}`, method: method, params: params,
                    success: function (response) {
                        busy = false;
                        if (!me.destroyed) { me.setLoading(false); success(response.result.data); }
                    },
                    failure: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            Ext.Msg.alert(gettext('Error'), response.htmlStatus || Ext.htmlEncode(response.message || gettext('Request failed')));
                            if (failure) { failure(); }
                        }
                    },
                });
            };
            const load = function (sent, done) {
                current = undefined;
                request('GET', 'pve-mods-ups-monitors', {}, function (data) {
                    current = data;
                    store.loadData(data.monitors);
                    const selected = data.monitors.find(item => item.system === (sent ? sent[0] : system.getValue())) || (!sent && data.monitors[0]);
                    if (sent && !selected) {
                        Ext.Msg.alert(gettext('Error'), gettext('The staged monitor connection could not be reloaded.'));
                        if (done) { done(false); }
                        return;
                    }
                    selectedSystem = selected?.system;
                    const loaded = [selected ? selected.system : '', selected ? selected.username : '', '',
                        selected ? selected.role : 'secondary', selected ? selected.power : 1];
                    if (sent) { auto.restore(sent, loaded); }
                    else { auto.suspend(() => fields.forEach((field, index) => {
                        field.setValue(loaded[index]);
                        field.resetOriginalValue();
                    })); }
                    const preserveDraft = sent && form.getForm().isDirty();
                    fields.forEach(field => field.setDisabled(!!data.conflict && !preserveDraft));
                    status.setValue(Ext.htmlEncode(data.conflict
                        ? gettext('Configuration changed on disk. Open Advanced and close it to discard staged changes.')
                        : ''));
                    if (done) { done(!data.conflict); }
                }, () => { if (done) { done(false); } });
            };
            const stage = function (sent, done) {
                const params = { kind: 'monitor', digest: current.digest, system: sent[0],
                    username: sent[1], role: sent[3], power: sent[4] };
                if (sent[2]) { params.password = sent[2]; }
                request('POST', 'pve-mods-ups-credential', params, () => load(sent, done), () => done(false));
            };
            const auto = pveModsUPSAutoStage(me, fields, {
                password: password,
                dirty: () => form.getForm().isDirty(),
                ready: () => !!current && !current.conflict && selectedSystem === system.getValue()
                    && !!selectedSystem && form.getForm().isValid(),
                invalid: () => Ext.Msg.alert(gettext('Unsaved changes'), gettext('Correct invalid settings or add the new connection before continuing.')),
                stage: stage,
            });
            Ext.apply(me, {
                items: [form],
                hasDraft: () => form.getForm().isDirty(),
                isBusy: () => busy,
                flush: callback => auto.flush(callback),
                loadSettings: load,
                buttons: [
                    {
                        text: gettext('Add connection'),
                        handler: function () {
                            if (busy || !current || current.conflict || !form.getForm().isValid()) { return; }
                            if (current.monitors.some(item => item.system === system.getValue())) {
                                Ext.Msg.alert(gettext('Error'), gettext('Select an existing connection to edit it.'));
                                return;
                            }
                            if (!password.getValue()) {
                                Ext.Msg.alert(gettext('Error'), gettext('A password is required for a new connection.'));
                                return;
                            }
                            stage(fields.map(field => field.getValue()), () => {});
                        },
                    },
                ],
            });
            me.callParent();
        },
    });
}

if (!Ext.ClassManager.get('PVE.node.PVEModsUPSServices')) {
    Ext.define('PVE.node.PVEModsUPSServices', {
        extend: 'Ext.panel.Panel',
        alias: 'widget.pveModsUPSServices',
        layout: 'auto',
        initComponent: function () {
            const me = this;
            const url = `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups-services`;
            const store = Ext.create('Ext.data.Store', { fields: ['unit', 'active', 'enabled'], data: [] });
            const state = Ext.create('Ext.form.field.Display', {
                fieldLabel: gettext('Status'), value: Ext.htmlEncode(gettext('Loading service status...')),
                htmlEncode: false, anchor: '100%',
            });
            let units = [];
            let busy = false;
            const updateState = function () {
                state.setValue(units.map(item => {
                    const active = item.active === 'active' ? gettext('Running')
                        : ['inactive', 'failed'].includes(item.active) ? gettext('Not running') : item.active;
                    return Ext.htmlEncode(`${item.unit}: ${active} (${item.active}, ${item.enabled})`);
                }).join('<br>'));
            };
            const unit = Ext.create('Ext.form.field.ComboBox', {
                fieldLabel: gettext('Service'), store: store, valueField: 'unit', displayField: 'unit',
                queryMode: 'local', editable: false, forceSelection: true, flex: 1, margin: '0 10 0 0',
            });
            const form = Ext.create('Ext.form.Panel', {
                bodyPadding: 15,
                items: [
                    { xtype: 'displayfield', value: gettext('Start or stop services without changing boot enablement or masks. Service dependencies may affect other units.') },
                    state,
                    {
                        xtype: 'container',
                        layout: { type: 'hbox', align: 'middle' },
                        items: [
                            unit,
                            { xtype: 'button', text: gettext('Start'), margin: '0 5 0 0', handler: function () { action('start'); } },
                            { xtype: 'button', text: gettext('Stop'), margin: '0 5 0 0', handler: function () { action('stop'); } },
                            { xtype: 'button', text: gettext('Refresh'), handler: function () { load(); } },
                        ],
                    },
                ],
            });
            const request = function (method, params, success) {
                if (busy) { return; }
                busy = true;
                me.setLoading(true);
                Proxmox.Utils.API2Request({
                    url: url, method: method, params: params,
                    success: function (response) {
                        busy = false;
                        if (!me.destroyed) { me.setLoading(false); success(response.result.data); }
                    },
                    failure: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            if (method === 'GET') {
                                units = [];
                                store.loadData(units);
                                unit.setValue('');
                                state.setValue(Ext.htmlEncode(gettext('Unable to load service status.')));
                                if (me.onStatus) { me.onStatus(undefined); }
                            }
                            Ext.Msg.alert(gettext('Error'), response.htmlStatus || Ext.htmlEncode(response.message || gettext('Request failed')));
                        }
                    },
                });
            };
            const load = function () {
                request('GET', {}, function (data) {
                    units = data.units;
                    store.loadData(units);
                    if (!units.some(item => item.unit === unit.getValue())) { unit.setValue(units[0]?.unit || ''); }
                    updateState();
                    if (me.onStatus) { me.onStatus(units); }
                });
            };
            const action = function (name) {
                const selected = unit.getValue();
                if (busy || !units.some(item => item.unit === selected)) { return; }
                if (me.canChange && !me.canChange()) { return; }
                Ext.Msg.confirm(gettext('Confirm service action'),
                    gettext('Changing NUT services can interrupt monitoring or cause an immediate node and guest shutdown. Dependencies may start or stop other services. Continue?'),
                    function (answer) {
                        if (answer !== 'yes' || me.destroyed || (me.canChange && !me.canChange())) { return; }
                        request('POST', { unit: selected, action: name, confirm: 1 }, function (upid) {
                            Ext.create('Proxmox.window.TaskProgress', {
                                upid: upid, taskDone: function () { if (!me.destroyed) { load(); } },
                            }).show();
                        });
                    });
            };
            Ext.apply(me, {
                items: [form],
                hasDraft: () => false,
                isBusy: () => busy,
                loadSettings: load,
            });
            me.callParent();
        },
    });
}

if (!Ext.ClassManager.get('PVE.node.PVEModsUPSConfig')) {
    Ext.define('PVE.node.PVEModsUPSConfig', {
        extend: 'Ext.window.Window',
        title: gettext('Advanced Configuration'),
        width: 900,
        height: 650,
        modal: true,
        layout: 'fit',

        initComponent: function () {
            const me = this;
            const url = `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups-config`;
            let digest;
            let busy = false;
            let allowClose = false;
            const editor = Ext.create('Ext.form.field.TextArea', {
                grow: false,
                flex: 1,
                disabled: true,
                style: 'font-family: monospace',
            });
            const status = Ext.create('Ext.form.field.Display', { value: '' });
            const file = Ext.create('Ext.form.field.ComboBox', {
                fieldLabel: gettext('File'),
                store: ['nut.conf', 'ups.conf', 'upsd.conf', 'upsd.users', 'upsmon.conf', 'upssched.conf'],
                value: 'ups.conf',
                editable: false,
                forceSelection: true,
                listeners: {
                    beforeselect: function () {
                        if (busy) {
                            return false;
                        }
                        if (!editor.disabled && editor.isDirty()) {
                            Ext.Msg.alert(gettext('Unsaved changes'), gettext('Stage your changes before selecting another file.'));
                            return false;
                        }
                    },
                    select: function () { load(); },
                },
            });
            const showError = response => {
                Ext.Msg.alert(gettext('Error'), response.htmlStatus || Ext.htmlEncode(response.message || gettext('Request failed')));
            };
            const request = function (method, params, success, failure, requestUrl = url) {
                if (busy) {
                    return;
                }
                busy = true;
                me.setLoading(true);
                Proxmox.Utils.API2Request({
                    url: requestUrl,
                    method: method,
                    params: params,
                    success: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            success(response.result.data);
                        }
                    },
                    failure: function (response) {
                        busy = false;
                        if (!me.destroyed) {
                            me.setLoading(false);
                            showError(response);
                            if (failure) { failure(); }
                        }
                    },
                });
            };
            const load = function (sent, done) {
                const name = file.getValue();
                if (!sent) { editor.setDisabled(true); }
                digest = undefined;
                request('GET', { file: name, raw: 1 }, function (data) {
                    if (file.getValue() !== name) {
                        load();
                        return;
                    }
                    digest = data.digest;
                    if (sent) { auto.restore(sent, [data.text]); }
                    else { auto.suspend(function () { editor.setValue(data.text); editor.resetOriginalValue(); }); }
                    editor.setDisabled(!!data.conflict && !(sent && editor.isDirty()));
                    status.setValue(Ext.htmlEncode(data.conflict
                        ? gettext('Configuration changed on disk. Close Advanced to discard staged changes.')
                        : ''));
                    if (done) { done(!data.conflict); }
                }, () => { if (done) { done(false); } });
            };
            const auto = pveModsUPSAutoStage(me, [editor], {
                password: editor,
                dirty: () => editor.isDirty(),
                ready: () => !!digest && !editor.disabled,
                invalid: () => Ext.Msg.alert(gettext('Unsaved changes'), gettext('Finish editing and correct invalid settings before continuing.')),
                stage: function (sent, done) {
                    request('PUT', { file: file.getValue(), text: sent[0], digest: digest, raw: 1 },
                        () => load(sent, done), () => done(false));
                },
            });
            const apply = function (versionParams) {
                request('POST', { action: 'apply', confirm: 1, ...versionParams }, function (upid) {
                    const taskDone = function () {
                        if (!me.destroyed) {
                            if (editor.isDirty()) {
                                Ext.Msg.alert(gettext('Unsaved changes'), gettext('The task finished while you were editing. Copy your changes before reloading if staging fails.'));
                            } else {
                                load();
                            }
                        }
                    };
                    pveModsUPSApplyViewer(upid, taskDone);
                });
            };
            const confirmApply = function (warning) {
                const proceed = function () {
                    if (busy || editor.isDirty()) { return; }
                    pveModsUPSConfirmApply(me, warning, () => !busy && !editor.isDirty(),
                        value => { busy = value; me.setLoading(value); }, apply);
                };
                if (editor.isDirty()) { auto.flush(proceed); } else { proceed(); }
            };
            const discardAndClose = function () {
                auto.pause();
                const close = function () {
                    auto.cancel();
                    allowClose = true;
                    me.close();
                };
                const confirm = function (warning, accept) {
                    Ext.Msg.confirm(gettext('Confirm'), warning, function (answer) {
                        if (answer !== 'yes' || me.destroyed || busy) {
                            auto.resume();
                            return;
                        }
                        accept();
                    });
                };
                const discard = function () {
                    const discardedText = editor.getValue();
                    request('POST', { action: 'discard', confirm: 1 }, function (upid) {
                        busy = true;
                        me.setLoading(true);
                        Ext.create('Proxmox.window.TaskProgress', {
                            upid: upid,
                            taskDone: function (success) {
                                if (me.destroyed) { return; }
                                busy = false;
                                me.setLoading(false);
                                if (!success || editor.getValue() !== discardedText) {
                                    if (success) {
                                        Ext.Msg.alert(gettext('Unsaved changes'), gettext('The task finished while you were editing. Copy your changes before reloading if staging fails.'));
                                    }
                                    auto.resume();
                                    return;
                                }
                                close();
                            },
                        }).show();
                    }, () => auto.resume());
                };
                request('GET', {}, function (data) {
                    if (!data || ![true, false, 0, 1].includes(data.staged)) {
                        showError({ message: gettext('Invalid staged changes response') });
                        auto.resume();
                        return;
                    }
                    if (data.staged) {
                        confirm(gettext('Close Advanced and discard the current text draft and all staged NUT changes?'), discard);
                    } else if (editor.isDirty()) {
                        confirm(gettext('Close Advanced and discard the current text draft?'), close);
                    } else {
                        close();
                    }
                }, () => auto.resume(), `/nodes/${encodeURIComponent(me.nodename)}/pve-mods-ups-pending`);
            };
            Ext.apply(me, {
                items: [{
                    xtype: 'container',
                    layout: { type: 'vbox', align: 'stretch' },
                    padding: 10,
                    items: [
                        file,
                        { xtype: 'displayfield', value: gettext('Full file contents are shown, including passwords and other secrets.') },
                        editor,
                        status,
                    ],
                }],
                buttons: [
                    {
                        text: gettext('Apply staged changes'),
                        handler: function () {
                            confirmApply(gettext('Applying NUT settings can interrupt UPS monitoring or cause an immediate node shutdown. Changes are not rolled back if Apply fails. Continue?'));
                        },
                    },
                    { text: gettext('Close'), handler: function () { me.close(); } },
                ],
                listeners: {
                    afterrender: function () { load(); },
                    beforeclose: function () {
                        if (busy) {
                            return false;
                        }
                        if (!allowClose) {
                            discardAndClose();
                            return false;
                        }
                        auto.cancel();
                    },
                },
            });
            me.callParent();
        },
    });
}
