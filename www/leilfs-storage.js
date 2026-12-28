// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 Leil Storage OÜ
//
// Form for adding and editing storages of type 'leilfs' in the web interface
// of Proxmox VE 9 (Datacenter > Storage).
//
// The page template loads this file right after pvemanagerlib.js, see
// scripts/webui-hook. It registers the storage type in the table that the
// storage view builds its 'Add' list and its editor from, and defines the
// form that the table entry names. The file pvemanagerlib.js is not changed.
(function () {
    // No 'use strict' here: callParent() of Ext JS finds the method to call
    // through the caller of a function, which strict mode does not allow.

    if (
        typeof Ext === 'undefined' ||
        typeof PVE === 'undefined' ||
        !PVE.Utils ||
        !PVE.Utils.storageSchema ||
        !PVE.panel ||
        !PVE.panel.StorageBase
    ) {
        return; // not the web interface this file was written for
    }

    // The same rules as in PVE/Storage/Custom/LeilFSPlugin.pm, which checks
    // every value again.
    const NAME = '[A-Za-z0-9_][A-Za-z0-9_.+-]*';
    const HOST_LABEL = '[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?';
    const PATH_RE = new RegExp(`^(?:/${NAME})+$`);
    const SUBFOLDER_RE = new RegExp(`^(?:/|/?${NAME}(?:/${NAME})*/?)$`);
    const OPTION_RE = /^[A-Za-z][A-Za-z0-9_.-]*(?:=[A-Za-z0-9_.:/@%+-]+)?$/;
    const HOST_NAME_RE = new RegExp(`^${HOST_LABEL}(?:\\.${HOST_LABEL})*$`);

    // leil-mount ignores the case of option names
    const REFUSED_OPTIONS = [
        'askpassword',
        'debug',
        'nonempty',
        'sfscfgfile',
        'sfsdebug',
        'sfsdelayedinit',
        'sfsmeta',
        'sfsmaster',
        'sfsport',
        'sfssubfolder',
        'fsname',
        'subtype',
    ];

    // ... and the ones that start with 'sfs', under any other prefix that ends in 'fs'
    const REFUSED_PREFIXED_RE = /^[a-z]*fs(?:cfgfile|debug|delayedinit|meta|master|port|subfolder)$/;

    const DEFAULT_PORT = 9421;

    // Validators return true or the message to show at the field.

    // An IPv4 or IPv6 address or a host name, which can have '_'.
    let checkMaster = function (value) {
        if (value === '') {
            return true;
        }
        let valid;
        if (value.includes(':')) {
            let ipv6 = Proxmox.Utils.IP6_match;
            valid = /^[0-9A-Fa-f:.]+$/.test(value) && (!ipv6 || ipv6.test(value));
        } else {
            valid = HOST_NAME_RE.test(value);
        }
        return (valid && value.length <= 253) || gettext('Not a valid host name or IP address.');
    };

    // Options are separated by commas. Storages of version 0.1 also have them
    // separated by spaces and with '-o' in front, which stays accepted.
    let checkOptions = function (value) {
        if (value === '') {
            return true;
        }
        let syntax = gettext('A comma-separated list of name or name=value');
        if (value.length > 1024 || /[^\x20-\x7e\t]/.test(value)) {
            return syntax;
        }
        let list = value.replace(/^[ \t]+|[ \t]+$/g, '').replace(/[ \t]*,[ \t]*/g, ',');
        let afterFlag = false;
        let count = 0;
        for (const word of list.split(/[ \t]+/)) {
            if (word === '-o') {
                if (afterFlag) {
                    return syntax;
                }
                afterFlag = true;
                continue;
            }
            afterFlag = false;
            for (const option of word.split(',')) {
                if (!OPTION_RE.test(option)) {
                    return syntax;
                }
                // the pattern above leaves nothing in the name that needs encoding
                let name = option.split('=')[0];
                let lower = name.toLowerCase();
                if (REFUSED_OPTIONS.includes(lower) || REFUSED_PREFIXED_RE.test(lower)) {
                    return gettext('This mount option is not allowed') + ': ' + name;
                }
                count++;
            }
        }
        return (!afterFlag && count > 0) || syntax;
    };

    Ext.define('PVE.storage.LeilFSInputPanel', {
        extend: 'PVE.panel.StorageBase',

        initComponent: function () {
            let me = this;

            // 'path' and 'lfssubfolder' cannot be changed once the storage exists
            let fixedField = me.isCreate ? 'proxmoxtextfield' : 'displayfield';

            me.column1 = [
                {
                    xtype: 'proxmoxtextfield',
                    name: 'lfsmaster',
                    fieldLabel: gettext('Master'),
                    emptyText: gettext('Default') + ' (leil-mount)',
                    validator: checkMaster,
                    maxLength: 253,
                    deleteEmpty: !me.isCreate,
                },
                {
                    xtype: 'proxmoxintegerfield',
                    name: 'lfsport',
                    fieldLabel: gettext('Port'),
                    emptyText: String(DEFAULT_PORT),
                    minValue: 1,
                    maxValue: 65535,
                    deleteEmpty: !me.isCreate,
                },
                {
                    xtype: fixedField,
                    name: 'lfssubfolder',
                    fieldLabel: gettext('Subfolder'),
                    value: '',
                    emptyText: '/',
                    regex: SUBFOLDER_RE,
                    regexText: gettext('A path such as /pve, without spaces, "." or ".."'),
                    maxLength: 1024,
                },
                {
                    xtype: 'pveContentTypeSelector',
                    name: 'content',
                    cts: ['images', 'rootdir', 'iso', 'vztmpl', 'backup', 'snippets'],
                    value: ['images', 'rootdir'],
                    multiSelect: true,
                    fieldLabel: gettext('Content'),
                    allowBlank: false,
                },
            ];

            me.column2 = [
                {
                    xtype: fixedField,
                    name: 'path',
                    fieldLabel: gettext('Mount Point'),
                    value: '',
                    emptyText: '/mnt/pve/<ID>',
                    regex: PATH_RE,
                    regexText: gettext(
                        'An absolute path such as /mnt/pve/leilfs, without spaces, "." or ".."',
                    ),
                    maxLength: 1024,
                },
                {
                    xtype: 'proxmoxcheckbox',
                    name: 'shared',
                    checked: true,
                    uncheckedValue: 0,
                    fieldLabel: gettext('Shared'),
                    autoEl: {
                        tag: 'div',
                        'data-qtip': gettext(
                            'LeilFS has the same contents on all nodes. Live migration needs this.',
                        ),
                    },
                },
                {
                    xtype: 'proxmoxtextfield',
                    name: 'lfsoptions',
                    fieldLabel: gettext('Mount Options'),
                    emptyText: Proxmox.Utils.noneText,
                    validator: checkOptions,
                    maxLength: 1024,
                    deleteEmpty: !me.isCreate,
                },
            ];

            if (!me.isCreate) {
                me.columnB = [
                    {
                        xtype: 'displayfield',
                        userCls: 'pmx-hint',
                        value: gettext(
                            'A node uses a new master, port or mount options the next time it mounts the storage.',
                        ),
                    },
                ];
            }

            me.callParent();
        },
    });

    PVE.Utils.storageSchema.leilfs = {
        name: 'LeilFS',
        ipanel: 'LeilFSInputPanel',
        faIcon: 'building',
        backups: true,
    };

    // The 'Add Storage' dialog of newer versions sorts the storage types into
    // categories and puts the ones it has no description for under 'Other'.
    // List LeilFS with the other network file systems instead. Older
    // versions have a plain menu and no addActions().
    let storageView = PVE.dc && PVE.dc.StorageView;
    if (storageView && Ext.isFunction(storageView.prototype.addActions)) {
        Ext.override(storageView, {
            addActions: function () {
                let actions = this.callParent(arguments);
                for (const action of Ext.isArray(actions) ? actions : []) {
                    if (action && action.id === 'type:leilfs') {
                        action.category = 'network';
                        action.description = gettext('Mount a LeilFS file system.');
                        action.keywords = 'leilfs leil nas';
                    }
                }
                return actions;
            },
        });
    }
})();
