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
    const REFUSED_PREFIXED_RE =
        /^[a-z]*fs(?:askpassword|cfgfile|debug|delayedinit|meta|master|port|subfolder)$/;
    // Options that only mount and systemd know, for lines of /etc/fstab.
    // leil-mount does not mount with them.
    const FSTAB_OPTION_RE =
        /^(?:_netdev|auto|bg|comment|defaults|fail|fg|group|noauto|nofail|nouser|owner|user|users|x-.*)$/;
    // The options that carry the password. Not every option whose name ends
    // that way does: sfsdonotrememberpassword is a switch.
    const PASSWORD_OPTION_RE = /^(?:[a-z]*fs)?(?:password|md5pass)$/;

    // Printable characters without space , # " ' and \
    const PASSWORD_RE = /^[\x21\x24-\x26\x28-\x2b\x2d-\x5b\x5d-\x7e]{1,256}$/;
    const GOAL_NAME_RE = /^[A-Za-z0-9_]{1,32}$/;
    const GOAL_KEYS = ['default', 'images', 'iso', 'vztmpl', 'backup', 'snippets', 'import'];
    const MAX_TRASHTIME = 4294967295;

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
                if (!OPTION_RE.test(option) && option.toLowerCase() !== '_netdev') {
                    return syntax;
                }
                // the line above leaves nothing in the name that needs encoding
                let name = option.split('=')[0];
                let lower = name.toLowerCase();
                if (FSTAB_OPTION_RE.test(lower)) {
                    return gettext('Leave out this option, it is only for /etc/fstab') + ': ' + name;
                }
                if (REFUSED_OPTIONS.includes(lower) || REFUSED_PREFIXED_RE.test(lower)) {
                    return gettext('This mount option is not allowed') + ': ' + name;
                }
                // every user of a node can read the mount options
                if (PASSWORD_OPTION_RE.test(lower)) {
                    return gettext('Use the field Password for the password, not a mount option') + ': ' + name;
                }
                count++;
            }
        }
        return (!afterFlag && count > 0) || syntax;
    };

    let checkPassword = function (value) {
        return (
            value === '' ||
            PASSWORD_RE.test(value) ||
            gettext('Up to 256 characters, without spaces and without , # " \' \\')
        );
    };

    // One goal, or a list such as default=2,backup=ec_8_2
    let checkGoal = function (value) {
        if (value === '') {
            return true;
        }
        let syntax = gettext('The name of a goal, or a list such as default=2,backup=ec_8_2');
        if (value.length > 1024) {
            return syntax;
        }
        let seen = [];
        for (const part of value.split(',')) {
            let pair = part.includes('=') ? part.split('=') : ['default', part];
            if (pair.length !== 2 || !GOAL_NAME_RE.test(pair[1])) {
                return syntax;
            }
            if (!GOAL_KEYS.includes(pair[0])) {
                return gettext('A goal can be set for') + ': ' + GOAL_KEYS.join(', ');
            }
            if (seen.includes(pair[0])) {
                return syntax;
            }
            seen.push(pair[0]);
        }
        return true;
    };

    Ext.define('PVE.storage.LeilFSInputPanel', {
        extend: 'PVE.panel.StorageBase',

        // The password is only sent when one was typed. An empty field leaves
        // the password of the storage as it is.
        onGetValues: function (values) {
            let me = this;

            if (values.removepassword) {
                delete values.password;
                let other = values.delete;
                values.delete = Ext.isArray(other) ? [...other, 'password'] : other ? [other, 'password'] : 'password';
            } else if (!values.password) {
                delete values.password;
            }
            delete values.removepassword;

            return me.callParent([values]);
        },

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
                    cts: ['images', 'rootdir', 'iso', 'vztmpl', 'backup', 'snippets', 'import'],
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
                {
                    xtype: 'proxmoxtextfield',
                    inputType: 'password',
                    name: 'password',
                    fieldLabel: gettext('Password'),
                    emptyText: me.isCreate ? Proxmox.Utils.noneText : gettext('Unchanged'),
                    validator: checkPassword,
                    maxLength: 256,
                    autoComplete: 'new-password',
                },
            ];

            if (!me.isCreate) {
                me.column2.push({
                    xtype: 'proxmoxcheckbox',
                    name: 'removepassword',
                    boxLabel: gettext('Remove the password'),
                    checked: false,
                    listeners: {
                        change: function (box, checked) {
                            let panel = box.up('inputpanel');
                            let field = panel && panel.down('field[name=password]');
                            if (field) {
                                field.setDisabled(checked);
                            }
                        },
                    },
                });
            }

            // Shown with 'Advanced' checked
            me.advancedColumn1 = [
                {
                    xtype: 'proxmoxtextfield',
                    name: 'lfsgoal',
                    fieldLabel: gettext('Goal'),
                    emptyText: gettext('Default') + ' (LeilFS)',
                    validator: checkGoal,
                    maxLength: 1024,
                    deleteEmpty: !me.isCreate,
                    autoEl: {
                        tag: 'div',
                        'data-qtip': gettext(
                            'Goal of new files: a name, or a list by content type such as default=2,backup=ec_8_2. Files that exist keep their goal.',
                        ),
                    },
                },
                {
                    xtype: 'proxmoxintegerfield',
                    name: 'lfstrashtime',
                    fieldLabel: gettext('Trash Time') + ' (s)',
                    emptyText: gettext('Default') + ' (LeilFS)',
                    minValue: 0,
                    maxValue: MAX_TRASHTIME,
                    deleteEmpty: !me.isCreate,
                    autoEl: {
                        tag: 'div',
                        'data-qtip': gettext(
                            'Seconds for which LeilFS keeps a deleted file before its space is freed, for new files.',
                        ),
                    },
                },
            ];
            me.advancedColumn2 = [
                {
                    xtype: 'proxmoxcheckbox',
                    name: 'lfsquota',
                    boxLabel: gettext('Size from Quota'),
                    deleteEmpty: !me.isCreate,
                    checked: false,
                    autoEl: {
                        tag: 'div',
                        'data-qtip': gettext(
                            'Show the directory quota of the folder as the size of the storage.',
                        ),
                    },
                },
                {
                    xtype: 'proxmoxcheckbox',
                    name: 'lfssnapshots',
                    boxLabel: gettext('Snapshots of Raw Images'),
                    deleteEmpty: !me.isCreate,
                    checked: false,
                    autoEl: {
                        tag: 'div',
                        'data-qtip': gettext(
                            'Snapshots and linked clones of raw images, made as copies that share their data on LeilFS.',
                        ),
                    },
                },
            ];

            if (!me.isCreate) {
                me.columnB = [
                    {
                        xtype: 'displayfield',
                        userCls: 'pmx-hint',
                        value: gettext(
                            'A node keeps the master, port, password and mount options it mounted the storage with until the storage is mounted again there: "pve-leilfs remount <ID>" on the node, or a reboot.',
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
