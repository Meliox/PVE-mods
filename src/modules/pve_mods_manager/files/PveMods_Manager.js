Ext.define('PVE.node.PVEModsManager', {
    extend: 'Ext.panel.Panel',
    alias: 'widget.pveModsManager',

    layout: 'fit',
    jobPollInterval: 1500,
    jobRetryLimit: 60,

    // Promise wrapper around the Proxmox API. A failure rejects with the formatted message.
    api: function (method, path, params) {
        const me = this;
        return new Promise((resolve, reject) => Proxmox.Utils.API2Request({
            url: `/nodes/${me.nodename}/${path}`,
            method,
            params,
            success: response => resolve(response.result.data),
            failure: response => reject(response),
        }));
    },

    errorText: function (error) {
        const message = error && (error.htmlStatus || error.statusText) ? (error.htmlStatus || error.statusText) : String(error);
        return message;
    },

    initComponent: function () {
        const me = this;
        if (!me.nodename) {
            throw 'no node name specified';
        }

        me.store = Ext.create('Ext.data.Store', {
            fields: ['id', 'title', 'description', 'enabled', 'incompatible', 'blocked', 'locked', 'root_only', 'state',
                'restarts', 'notes', 'packages', 'settings', 'enabled_from_settings', 'canModify'],
            // Alphabetical by default; the grid columns can still be used to sort differently.
            sorters: [{ property: 'title', direction: 'ASC', transform: value => String(value).toLowerCase() }],
        });

        const stateText = function (record) {
            const state = record.get('state');
            if (record.get('locked')) {
                return ['fa-lock', '', gettext('Always on')];
            }
            if (record.get('incompatible')) {
                return ['fa-exclamation-triangle', 'warning', record.get('enabled')
                    ? gettext('Incompatible with this Proxmox VE version')
                    : gettext('Disabled; would not apply to this Proxmox VE version')];
            }
            if (record.get('enabled')) {
                return state === 'applied'
                    ? ['fa-check-circle', 'good', gettext('Active')]
                    : ['fa-exclamation-triangle', 'warning', gettext('Enabled, but patches are not applied')];
            }
            return state === 'applied'
                ? ['fa-exclamation-triangle', 'warning', gettext('Disabled, patches are still applied')]
                : ['fa-circle-o', '', gettext('Disabled')];
        };

        Ext.apply(me, {
            tbar: [
                {
                    text: gettext('Reload'),
                    iconCls: 'fa fa-refresh',
                    handler: () => me.load(),
                },
                '->',
                { xtype: 'tbtext', itemId: 'info', text: '' },
                '-',
                { xtype: 'tbtext', itemId: 'version', text: '', style: 'opacity: 0.7' },
            ],
            items: [{
                xtype: 'grid',
                itemId: 'grid',
                store: me.store,
                border: false,
                scrollable: true,
                emptyText: gettext('No modules found'),
                viewConfig: { enableTextSelection: true, markDirty: false },
                columns: [
                    {
                        xtype: 'actioncolumn',
                        text: gettext('Enabled'),
                        width: 80,
                        align: 'center',
                        sortable: false,
                        items: [{
                            getClass: (value, meta, record) => (record.get('enabled')
                                ? 'fa fa-toggle-on good' : 'fa fa-toggle-off'),
                            getTip: (value, meta, record) => {
                                if (record.get('locked')) {
                                    return gettext('This module cannot be disabled here');
                                }
                                if (!record.get('canModify')) {
                                    return gettext('You are not allowed to change this module');
                                }
                                if (record.get('enabled') && (record.get('state') !== 'applied' || record.get('incompatible'))) {
                                    return gettext('Click to retry applying or to disable');
                                }
                                return record.get('enabled') ? gettext('Click to disable') : gettext('Click to enable');
                            },
                            isActionDisabled: (view, row, col, item, record) => record.get('locked')
                                || !record.get('canModify'),
                            handler: (view, row, col, item, event, record) => me.toggle(record),
                        }],
                    },
                    {
                        text: gettext('Module'),
                        dataIndex: 'title',
                        width: 220,
                        renderer: (value, metaData, record) => `<b>${Ext.htmlEncode(value)}</b>`
                            + (record.get('root_only') ? ` <i class="fa fa-user-secret" data-qtip="${Ext.htmlEncode(
                                gettext('Only root@pam can change this module'))}"></i>` : ''),
                    },
                    {
                        text: gettext('Description'),
                        dataIndex: 'description',
                        flex: 1,
                        cellWrap: true,
                        renderer: value => Ext.htmlEncode(value),
                    },
                    {
                        text: gettext('Status'),
                        width: 280,
                        sortable: false,
                        renderer: (value, metaData, record) => {
                            const [icon, cls, text] = stateText(record);
                            const blocked = record.get('blocked') || [];
                            if (blocked.length) {
                                metaData.tdAttr = `data-qtip="${Ext.htmlEncode(Ext.String.format(
                                    gettext('These patches do not apply: {0}'), blocked.join(', ')))}"`;
                            }
                            return `<i class="fa ${icon} ${cls}"></i> ${Ext.htmlEncode(text)}`;
                        },
                    },
                    {
                        xtype: 'actioncolumn',
                        text: gettext('Settings'),
                        width: 80,
                        align: 'center',
                        sortable: false,
                        items: [{
                            getClass: (value, meta, record) => (record.get('settings').length ? 'fa fa-gear' : 'x-hidden-display'),
                            getTip: () => gettext('Configure'),
                            isActionDisabled: (view, row, col, item, record) => !record.get('canModify')
                                || !record.get('settings').length,
                            handler: (view, row, col, item, event, record) => me.configure(record),
                        }],
                    },
                ],
                listeners: {
                    itemdblclick: (view, record) => {
                        if (record.get('canModify') && record.get('settings').length) {
                            me.configure(record);
                        }
                    },
                },
            }],
            listeners: {
                afterrender: () => me.load(),
                show: () => me.load(),
            },
        });

        me.callParent();
    },

    load: async function () {
        const me = this;
        if (me.destroyed || !me.rendered) {
            return;
        }
        try {
            const data = await me.api('GET', 'pve-mods');
            if (me.destroyed) {
                return;
            }
            me.canModify = data.can_modify || {};
            me.store.loadData(data.mods.map(mod => Object.assign({}, mod, { canModify: !!me.canModify[mod.id] })));
            me.down('#version').setText(data.version ? `PVE-mods ${Ext.htmlEncode(data.version)}` : 'PVE-mods');
            me.down('#info').setText(Object.values(me.canModify).some(Boolean) ? ''
                : gettext('Read-only: you are not allowed to change modules'));
        } catch (error) {
            if (!me.destroyed) {
                me.store.removeAll();
                me.down('#info').setText(me.errorText(error));
            }
        }
    },

    // Description of what a change will do, shown before it is applied.
    confirmText: function (record, plan) {
        const lines = [];
        if (record.get('notes')) {
            lines.push(Ext.htmlEncode(record.get('notes')));
        }
        if (plan.packages.length) {
            lines.push(`${Ext.htmlEncode(gettext('These packages will be installed:'))} <b>${
                Ext.htmlEncode(plan.packages.join(', '))}</b>`);
        }
        if (plan.action !== 'configure') {
            lines.push(Ext.htmlEncode(Ext.String.format(
                gettext('The following services will be restarted: {0}. The web interface is unavailable for a few seconds and must be reloaded afterwards.'),
                plan.restarts.join(', '))));
        }
        return lines.join('<br><br>');
    },

    // Plans the change, asks for confirmation, then starts it.
    submit: async function (record, params, title) {
        const me = this;
        let plan;
        try {
            plan = (await me.api('POST', 'pve-mods-apply', Object.assign({ mod: record.get('id'), 'dry-run': 1 }, params))).plan;
        } catch (error) {
            Ext.Msg.alert(gettext('Error'), me.errorText(error));
            return false;
        }
        if (plan.action === 'none') {
            Ext.Msg.alert(gettext('Nothing to do'), gettext('There are no changes to apply.'));
            return false;
        }
        if (plan.problems && plan.problems.length) {
            Ext.Msg.alert(gettext('Cannot continue'), Ext.htmlEncode(
                `${plan.problems.join(' ')} ${gettext('Nothing was changed.')}`));
            return false;
        }
        if (plan.incompatible && plan.incompatible.length) {
            Ext.Msg.alert(gettext('Not compatible'), Ext.htmlEncode(Ext.String.format(
                gettext('This module does not apply to this Proxmox VE version (patches that do not apply: {0}). Nothing was changed.'),
                plan.incompatible.join(', '))));
            return false;
        }
        return new Promise(resolve => {
            Ext.Msg.show({
                title,
                message: me.confirmText(record, plan) || Ext.htmlEncode(gettext('Apply this change?')),
                icon: Ext.Msg.QUESTION,
                buttons: Ext.Msg.OKCANCEL,
                fn: async button => {
                    if (button !== 'ok') {
                        resolve(false);
                        return;
                    }
                    try {
                        const result = await me.api('POST', 'pve-mods-apply', Object.assign(
                            { mod: record.get('id'), 'install-packages': plan.packages.length ? 1 : 0 }, params));
                        me.showJob(record.get('title'), result.job);
                        resolve(true);
                    } catch (error) {
                        Ext.Msg.alert(gettext('Error'), me.errorText(error));
                        resolve(false);
                    }
                },
            });
        });
    },

    toggle: function (record) {
        const me = this;
        if (record.get('enabled_from_settings')) {
            me.configure(record);
            return;
        }
        if (record.get('enabled') && (record.get('state') !== 'applied' || record.get('incompatible'))) {
            me.retryOrDisable(record);
            return;
        }
        const enable = !record.get('enabled');
        const title = Ext.String.format(enable ? gettext('Enable {0}') : gettext('Disable {0}'), record.get('title'));
        if (enable && record.get('settings').length) {
            me.configure(record, true);
            return;
        }
        me.submit(record, { enabled: enable ? 1 : 0 }, title);
    },

    // An enabled module whose patches are missing or do not fit: apply it again, or switch it off.
    retryOrDisable: function (record) {
        const me = this;
        Ext.Msg.show({
            title: record.get('title'),
            message: Ext.htmlEncode(record.get('incompatible')
                ? gettext('This module does not currently apply to this Proxmox VE version. Try to apply it again, or disable it?')
                : gettext('This module is enabled, but its patches are not applied. Apply it again, or disable it?')),
            icon: Ext.Msg.QUESTION,
            buttons: Ext.Msg.YESNOCANCEL,
            buttonText: { yes: gettext('Retry'), no: gettext('Disable'), cancel: gettext('Cancel') },
            fn: button => {
                if (button === 'yes') {
                    me.submit(record, { retry: 1 }, Ext.String.format(gettext('Apply {0} again'), record.get('title')));
                } else if (button === 'no') {
                    me.submit(record, { enabled: 0 }, Ext.String.format(gettext('Disable {0}'), record.get('title')));
                }
            },
        });
    },

    configure: function (record, enableOnSave) {
        const me = this;
        const settings = record.get('settings');
        const groups = [];
        settings.forEach(setting => {
            if (!groups.includes(setting.group)) {
                groups.push(setting.group);
            }
        });

        const fields = new Map();
        const items = [];
        if (!record.get('enabled_from_settings') && !record.get('locked')) {
            const enabled = Ext.create('Ext.form.field.Checkbox', {
                boxLabel: gettext('Enable this module'),
                checked: enableOnSave || record.get('enabled'),
                margin: '0 0 10 0',
            });
            fields.set('__enabled', enabled);
            items.push(enabled);
        }
        if (record.get('notes')) {
            items.push({
                xtype: 'displayfield',
                value: `<i class="fa fa-info-circle"></i> ${Ext.htmlEncode(record.get('notes'))}`,
                htmlEncode: false,
            });
        }

        groups.forEach(group => {
            const members = settings.filter(setting => setting.group === group).map(setting => {
                const common = {
                    fieldLabel: setting.label,
                    labelWidth: 320,
                    anchor: '100%',
                };
                // A checkbox shows its help next to the box; other fields show it underneath.
                const help = setting.description ? Ext.htmlEncode(setting.description) : undefined;
                if (help && setting.type !== 'boolean') {
                    common.afterSubTpl = `<div style="opacity:.7;font-size:90%">${help}</div>`;
                }
                let field;
                if (setting.type === 'boolean') {
                    field = Ext.create('Ext.form.field.Checkbox', Object.assign(common, {
                        checked: Number(setting.value) === 1,
                        boxLabel: help,
                    }));
                } else if (setting.type === 'integer') {
                    field = Ext.create('Ext.form.field.Number', Object.assign(common, {
                        value: Number(setting.value), minValue: setting.min, maxValue: setting.max,
                        allowDecimals: false, allowBlank: false,
                    }));
                } else if (setting.type === 'enum') {
                    field = Ext.create('Ext.form.field.ComboBox', Object.assign(common, {
                        store: setting.values.map(value => [String(value), String(value)]),
                        value: String(setting.value), editable: false, forceSelection: true,
                    }));
                } else {
                    field = Ext.create('Ext.form.field.Text', Object.assign(common, {
                        value: setting.value, maxLength: setting.max_length || 255,
                        validator: value => new RegExp(`^(?:${setting.pattern})$`).test(value)
                            || gettext('Invalid format'),
                    }));
                }
                fields.set(setting.key, field);
                return field;
            });
            items.push({ xtype: 'fieldset', title: group, items: members });
        });

        // A sub-feature is only editable while the feature it belongs to is on.
        settings.filter(setting => setting.depends).forEach(setting => {
            const parent = fields.get(setting.depends);
            const child = fields.get(setting.key);
            if (parent && child) {
                const sync = () => child.setDisabled(!parent.getValue());
                parent.on('change', sync);
                sync();
            }
        });

        const value = (setting, field) => (setting.type === 'boolean' ? (field.getValue() ? 1 : 0) : field.getValue());
        const win = Ext.create('Ext.window.Window', {
            title: Ext.String.format(gettext('Configure {0}'), record.get('title')),
            modal: true,
            width: Math.min(760, Ext.getBody().getWidth() - 40),
            maxHeight: Ext.getBody().getHeight() - 40,
            scrollable: true,
            bodyPadding: 12,
            items,
            buttons: [
                {
                    text: gettext('Save and apply'),
                    handler: async () => {
                        const params = {};
                        const changed = {};
                        settings.forEach(setting => {
                            const field = fields.get(setting.key);
                            if (!field.isValid()) {
                                params.invalid = true;
                            }
                            const now = value(setting, field);
                            if (String(now) !== String(setting.value)) {
                                changed[setting.key] = now;
                            }
                        });
                        if (params.invalid) {
                            Ext.Msg.alert(gettext('Error'), gettext('Some values are invalid.'));
                            return;
                        }
                        const request = {};
                        if (Object.keys(changed).length) {
                            request.settings = JSON.stringify(changed);
                        }
                        const enabledField = fields.get('__enabled');
                        if (enabledField && (enabledField.getValue() ? 1 : 0) !== (record.get('enabled') ? 1 : 0)) {
                            request.enabled = enabledField.getValue() ? 1 : 0;
                        }
                        if (await me.submit(record, request, Ext.String.format(gettext('Apply changes to {0}'), record.get('title')))) {
                            win.close();
                        }
                    },
                },
                { text: gettext('Cancel'), handler: () => win.close() },
            ],
        });
        win.show();
    },

    // Progress window: follows the detached job through the service restarts it causes.
    showJob: function (title, id) {
        const me = this;
        const log = Ext.create('Ext.form.field.TextArea', {
            readOnly: true, anchor: '100% 100%', fieldStyle: 'font-family: monospace; font-size: 12px',
            value: '',
        });
        const state = Ext.create('Ext.toolbar.TextItem', { text: gettext('Running...') });
        const reload = Ext.create('Ext.button.Button', {
            text: gettext('Reload page'), iconCls: 'fa fa-refresh', hidden: true,
            handler: () => window.location.reload(),
        });
        const close = Ext.create('Ext.button.Button', {
            text: gettext('Close'), disabled: true, handler: () => win.close(),
        });
        const win = Ext.create('Ext.window.Window', {
            title: Ext.String.format(gettext('Applying {0}'), title),
            modal: true,
            closable: false,
            width: 720,
            height: 420,
            layout: 'fit',
            items: [log],
            bbar: [state, '->', reload, close],
        });
        win.show();

        let misses = 0;
        const poll = async function () {
            if (win.destroyed) {
                return;
            }
            try {
                const job = await me.api('GET', 'pve-mods-job', { id });
                misses = 0;
                log.setValue(job.log);
                log.inputEl && (log.inputEl.dom.scrollTop = log.inputEl.dom.scrollHeight);
                if (['ok', 'warning', 'failed'].includes(job.status)) {
                    const ok = job.status !== 'failed';
                    const text = {
                        ok: `<i class="fa fa-check good"></i> ${Ext.htmlEncode(gettext('Done'))}`,
                        warning: `<i class="fa fa-exclamation-triangle warning"></i> ${Ext.htmlEncode(
                            gettext('Done, with a warning: see the log'))}`,
                        failed: `<i class="fa fa-times critical"></i> ${Ext.htmlEncode(
                            gettext('Failed; the previous state was restored'))}`,
                    }[job.status];
                    state.setText(text);
                    close.setDisabled(false);
                    reload.setHidden(!ok);
                    me.load();
                    return;
                }
            } catch (error) {
                // Services restart during a change; keep trying for a while.
                misses++;
                state.setText(Ext.htmlEncode(gettext('Waiting for the services to restart...')));
                if (misses > me.jobRetryLimit) {
                    state.setText(Ext.htmlEncode(gettext('Lost contact with the node; reload the page')));
                    close.setDisabled(false);
                    reload.setHidden(false);
                    return;
                }
            }
            setTimeout(poll, me.jobPollInterval);
        };
        poll();
    },
});
