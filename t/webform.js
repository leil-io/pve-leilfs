// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 Leil Storage OÜ
//
// Tests www/leilfs-storage.js with Node.js and stand-ins for Ext JS and the
// web interface of Proxmox VE: what the file registers, which fields the form
// has when adding and when editing, and what the fields accept. It does not
// replace a look at the form in a browser, see TESTING.md.

const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '..', 'www', 'leilfs-storage.js'), 'utf8');

function load(globals) {
    vm.runInNewContext(source, globals, { filename: 'leilfs-storage.js' });
    return globals;
}

function webInterface(withAddActions) {
    let defined = {};
    let overrides = [];
    let storageView = function () {};
    if (withAddActions) {
        storageView.prototype.addActions = () => [
            { id: 'type:nfs', category: 'network', description: 'Mount an NFS export.' },
            { id: 'type:leilfs', category: 'other', description: '' },
        ];
    }
    return {
        defined,
        overrides,
        gettext: (text) => text,
        Proxmox: { Utils: { noneText: 'none' } },
        Ext: {
            define: (name, config) => { defined[name] = config; },
            override: (cls, members) => { overrides.push([cls, members]); },
            isFunction: (value) => typeof value === 'function',
            isArray: Array.isArray,
        },
        PVE: {
            Utils: { storageSchema: { nfs: { name: 'NFS', ipanel: 'NFSInputPanel' } } },
            panel: { StorageBase: {} },
            dc: { StorageView: storageView },
        },
    };
}

// Outside of the web interface the file does nothing, and does not fail
load({});
load({ Ext: {}, PVE: {} });

let ui = load(webInterface(true));

assert.deepStrictEqual(
    { ...ui.PVE.Utils.storageSchema.leilfs },
    { name: 'LeilFS', ipanel: 'LeilFSInputPanel', faIcon: 'building', backups: true },
    'the storage type is registered',
);
assert.deepStrictEqual(Object.keys(ui.PVE.Utils.storageSchema), ['nfs', 'leilfs'], 'next to the others');

let panel = ui.defined['PVE.storage.LeilFSInputPanel'];
assert.ok(panel, 'the form that the registration names is defined');
assert.strictEqual(panel.extend, 'PVE.panel.StorageBase');

function fields(isCreate) {
    let me = { isCreate, callParent: () => {} };
    panel.initComponent.call(me);
    let all = [...me.column1, ...me.column2, ...me.advancedColumn1, ...me.advancedColumn2];
    return { me, byName: Object.fromEntries(all.map((field) => [field.name, field])) };
}

let add = fields(true);
assert.deepStrictEqual(
    Object.keys(add.byName),
    [
        'lfsmaster', 'lfsport', 'lfssubfolder', 'content', 'path', 'shared', 'lfsoptions', 'password',
        'lfsgoal', 'lfstrashtime', 'lfsquota', 'lfssnapshots',
    ],
    'fields of the form, without the ones of the base form (ID, nodes, enable)',
);
assert.deepStrictEqual(
    [...add.me.advancedColumn1, ...add.me.advancedColumn2].map((field) => field.name),
    ['lfsgoal', 'lfstrashtime', 'lfsquota', 'lfssnapshots'],
    'goal, trash time, quota and snapshots are advanced settings',
);
assert.strictEqual(add.me.columnB, undefined, 'no hint when adding');
assert.strictEqual(add.byName.shared.checked, true, 'shared by default');
assert.strictEqual(add.byName.shared.uncheckedValue, 0);
assert.strictEqual(add.byName.lfsport.emptyText, '9421', 'the default port is shown');
assert.deepStrictEqual(
    [...add.byName.content.cts],
    ['images', 'rootdir', 'iso', 'vztmpl', 'backup', 'snippets', 'import'],
    'content types',
);
for (const name of [
    'lfsmaster', 'lfsport', 'lfssubfolder', 'path', 'lfsoptions', 'password', 'lfsgoal', 'lfstrashtime',
    'lfsquota', 'lfssnapshots',
]) {
    assert.notStrictEqual(add.byName[name].allowBlank, false, `${name} is optional`);
    assert.ok(!add.byName[name].deleteEmpty, `${name}: nothing to delete when adding`);
}

let edit = fields(false);
assert.deepStrictEqual(
    Object.keys(edit.byName).filter((name) => !(name in add.byName)),
    ['removepassword'],
    'when editing, there is a box to remove the password',
);
for (const name of ['path', 'lfssubfolder']) {
    assert.strictEqual(add.byName[name].xtype, 'proxmoxtextfield', `${name} can be set when adding`);
    assert.strictEqual(edit.byName[name].xtype, 'displayfield', `${name} is only shown when editing`);
}
for (const name of ['lfsmaster', 'lfsport', 'lfsoptions', 'lfsgoal', 'lfstrashtime', 'lfsquota', 'lfssnapshots']) {
    assert.notStrictEqual(edit.byName[name].xtype, 'displayfield', `${name} can be edited`);
    assert.strictEqual(edit.byName[name].deleteEmpty, true, `${name} is deleted when emptied`);
}

// The password: typed as one, never shown, and only sent when one was typed
for (const form of [add, edit]) {
    assert.strictEqual(form.byName.password.inputType, 'password', 'the password is not shown');
    assert.strictEqual(form.byName.password.value, undefined, 'the form never holds a stored password');
    assert.ok(!form.byName.password.deleteEmpty, 'an empty password field deletes nothing');
}
assert.strictEqual(edit.byName.password.emptyText, 'Unchanged', 'when editing, an empty field leaves the password');
{
    let sent = [];
    let me = { callParent: (args) => { sent.push({ ...args[0] }); return args[0]; } };
    panel.onGetValues.call(me, { lfsmaster: 'm', password: '' });
    panel.onGetValues.call(me, { lfsmaster: 'm' });
    panel.onGetValues.call(me, { lfsmaster: 'm', password: 'Secret.1' });
    assert.deepStrictEqual(
        sent,
        [{ lfsmaster: 'm' }, { lfsmaster: 'm' }, { lfsmaster: 'm', password: 'Secret.1' }],
        'an empty password is not sent',
    );
    sent.length = 0;
    panel.onGetValues.call(me, { lfsmaster: 'm', removepassword: 1 });
    panel.onGetValues.call(me, { removepassword: 1, password: 'typed', delete: 'lfsport' });
    panel.onGetValues.call(me, { removepassword: 1, delete: ['lfsport', 'lfsgoal'] });
    // through JSON: the lists come from the context that the form runs in
    assert.deepStrictEqual(
        JSON.parse(JSON.stringify(sent)),
        [
            { lfsmaster: 'm', delete: 'password' },
            { delete: ['lfsport', 'password'] },
            { delete: ['lfsport', 'lfsgoal', 'password'] },
        ],
        'the box removes the password, next to whatever else is removed',
    );
}
for (const name of ['lfsquota', 'lfssnapshots']) {
    assert.strictEqual(add.byName[name].xtype, 'proxmoxcheckbox');
    assert.strictEqual(add.byName[name].checked, false, `${name} is off by default`);
    assert.strictEqual(add.byName[name].uncheckedValue, undefined, `${name}: nothing is sent while it is off`);
}
assert.deepStrictEqual(
    [add.byName.lfstrashtime.minValue, add.byName.lfstrashtime.maxValue],
    [0, 4294967295],
    'range of the trash time',
);
assert.strictEqual(edit.me.columnB.length, 1, 'hint when editing');

// The fields accept what the plugin accepts: same values as in t/plugin.t
const values = {
    lfsmaster: {
        good: [
            'master', 'leil-master.example.com', '192.0.2.1', '2001:db8::1',
            // host names with '_', as version 0.1 accepted them
            'leil_master', 'sfs_master_1.local', '_srv.example.com', 'a_-_b',
        ],
        bad: [
            'a b', 'a;b', '-H', '-leil', 'leil-', 'master:9421', 'a/b', '$(id)', 'a\nb',
            'master\n', '.master', 'master.', 'a..b', 'a b_c', 'a|b', 'a&b', '`id`', 'a,b',
            'a'.repeat(64), 'x' + '.abcdefghi'.repeat(26),
        ],
    },
    lfssubfolder: {
        good: ['/', '/pve', 'pve', '/a/b_c/d.e', 'a/b/', '/pve-1/x+y'],
        bad: [
            '//', '/a//b', '..', '/..', '/a/../b', './a', '/a b', '/a;b', '-S', '/-a', '/a/$b',
            '/a`b`', '/a\nb', '/a\\b', '/.hidden', '/a|b', '/a&b',
        ],
    },
    lfsoptions: {
        good: [
            'ro', 'ro,noatime', 'cache=1', 'a=b,c', 'big_writes,opt.x-y=/a/b:c@d%1+2',
            // forms that version 0.1 accepted
            'a=1, b=2', 'a=1 ,b=2', ' a=1 , b=2 ', 'cacheexpirationtime=12000 x=1',
            '-o cacheexpirationtime=12000 -o x=1', '-o a,b', 'a\tb', 'a=b c', 'a -o b',
            // names that only contain "password", or end in it without carrying one
            'passwordfile=/x', 'nopasswords', 'sfsdonotrememberpassword', 'ro,SfsDoNotRememberPassword',
            'nopassword',
            // names that only contain a refused one
            'nodebug', 'debugger=1', 'sfsmasterx', 'my.fsname=x', 'sfs.master=x', 'port=1',
            'fsmaster2', 'sfsioretries=30', 'sfscachemode=AUTO',
        ],
        bad: [
            ' ', ',', 'a,,b', ',a', 'a,', 'a , , b', '-o', 'a -o', '-o -o a', '-o,a', '-x', '-oa',
            '--opt', '-o -x', '=x', 'a=', 'a=b=c', 'a;b', 'a=$(id)', 'a=`id`', 'a\nb', 'a\rb',
            'a="b"', "a='b'", 'a|b', 'a&b', 'a>b', 'a<b', 'a\\b', 'a*', '1a', 'a=b;c', 'a\0b',
            'a,'.repeat(600) + 'a',
        ],
        refused: [
            'askpassword', 'AskPassword', 'sfsdelayedinit', 'SfsDelayedInit', 'ro,SFSDELAYEDINIT',
            'sfscfgfile=/etc/x', 'SfsCfgFile=/tmp/x', 'xfsmaster=other', 'AbcFsPort=1',
            'sfsaskpassword', 'XfsAskPassword',
            'leilfssubfolder=/x', 'fsmeta', 'ro,qfscfgfile=/etc/x', 'zfsdebug', 'xfsdelayedinit',
            'debug', 'nonempty', 'sfsdebug', 'sfsmeta', 'sfsmaster=other', 'sfsport=1',
            'sfssubfolder=/x', 'fsname=x', 'subtype=y', 'NonEmpty', 'DEBUG', 'SfsMaster=other',
            'SFSSUBFOLDER=/x', 'FsName=x', 'ro,nonempty', 'ro, Debug', '-o ro -o NONEMPTY',
            'sfsmeta ro', 'a=1 subtype=b',
        ],
    },
    password: {
        good: ['a', 'Secret.1', 'p@ss:w0rd/+-_%', 'a=b!c?d*e^f~g$h&i(j)k[l]m{n}o<p>q|r;s', 'x'.repeat(256)],
        bad: [
            'two words', 'tab\there', 'line\nbreak', 'comma,separated', 'hash#mark', 'quo"te', "quo'te",
            'back\\slash', 'caf\u00e9', 'x'.repeat(257),
        ],
    },
    lfsgoal: {
        good: ['ec_4_2', '3', 'default=2,backup=ec_8_2,iso=1', '2,images=3', 'import=x'],
        bad: [
            ',', '2,', 'a b', 'ec-4-2', 'x'.repeat(33), 'rootdir=2', 'none=2', 'backup=', '=2', '2,3',
            'backup=2,backup=3', '-r', 'a;b', '2\n3', 'images=2=3',
        ],
    },
    path: {
        good: ['/mnt/pve/leilfs', '/mnt/leilfs', '/srv/leil_1/a.b', '/data'],
        bad: [
            'mnt/leilfs', '/', '//mnt/x', '/mnt//x', '/mnt/x/', '/mnt/../etc', '/mnt/./x', '/mnt/x y',
            '/mnt/x;y', '/mnt/$(id)', '/mnt/`id`', '/mnt/x\ny', '/mnt/-x', '/mnt/x|y', '/mnt/x&y',
            '/mnt/x*',
        ],
    },
};
// A field checks its value with a pattern or with a function that returns
// true or the message to show.
function check(field, value) {
    assert.ok(field.regex || field.validator, `${field.name} is checked`);
    return field.regex ? field.regex.test(value) : field.validator(value);
}
for (const value of [
    'sfspassword=Secret.1', 'ro,SfsMd5Pass=0123abcd', '-o ro -o xfspassword=x', 'password=x', 'leilfsmd5pass=0',
]) {
    let result = add.byName.lfsoptions.validator(value);
    assert.match(result, /^Use the field Password for the password, not a mount option: \w+$/, `the password is refused as mount option: ${value}`);
}
for (const [value, name] of [
    ...['_netdev', 'auto', 'bg', 'defaults', 'fail', 'fg', 'group', 'noauto', 'nofail', 'nouser', 'owner', 'user',
        'users', 'x-systemd.automount', 'x-gvfs-show', 'NoFail'].map((word) => [word, word]),
    ['comment=x', 'comment'], ['ro, nofail', 'nofail'], ['-o ro -o _netdev', '_netdev'],
]) {
    assert.strictEqual(
        add.byName.lfsoptions.validator(value),
        `Leave out this option, it is only for /etc/fstab: ${name}`,
        `an option of /etc/fstab is refused: ${value}`,
    );
}
for (const value of ['user_id=0', 'autoconf', 'xattr', 'sfsioretries=120', 'noatime']) {
    assert.strictEqual(add.byName.lfsoptions.validator(value), true, `${value} is not one of them`);
}
assert.notStrictEqual(add.byName.lfsoptions.validator('_other'), true, 'no other option can start with _');
for (const [name, { good, bad, refused }] of Object.entries(values)) {
    let field = add.byName[name];
    for (const value of good) {
        assert.strictEqual(check(field, value), true, `${name} accepts ${JSON.stringify(value)}`);
    }
    for (const value of bad) {
        let result = check(field, value);
        assert.notStrictEqual(result, true, `${name} refuses ${JSON.stringify(value)}`);
        assert.ok(result === false || (typeof result === 'string' && result.length > 0));
    }
    for (const value of refused ?? []) {
        let result = check(field, value);
        assert.strictEqual(typeof result, 'string', `${name} refuses ${JSON.stringify(value)}`);
        assert.match(result, /not allowed: [A-Za-z]+$/, 'and names the option');
    }
    // an optional field is valid when empty
    if (field.validator) {
        assert.strictEqual(field.validator(''), true, `${name} can stay empty`);
    }
    // when editing, the same check applies to the fields that can be edited
    if (edit.byName[name].xtype !== 'displayfield') {
        assert.strictEqual(edit.byName[name].validator, field.validator);
        assert.deepStrictEqual(edit.byName[name].regex, field.regex);
    }
}
assert.strictEqual(
    add.byName.lfsoptions.validator('ro, NonEmpty'),
    'This mount option is not allowed: NonEmpty',
    'the refused option is named as it was written',
);
assert.strictEqual(add.byName.lfsmaster.vtype, undefined, 'no check that refuses "_" in host names');
assert.strictEqual(add.byName.lfsoptions.value, undefined, 'no mount options by default');

// With the address check of the web interface, IPv6 addresses are checked in full
let strict = load({
    ...webInterface(true),
    Proxmox: { Utils: { noneText: 'none', IP6_match: /^(?:[0-9a-f]{1,4}:){1,7}(?::[0-9a-f]{1,4}){1,6}$|^::1$/i } },
});
let strictMaster = (() => {
    let me = { isCreate: true, callParent: () => {} };
    strict.defined['PVE.storage.LeilFSInputPanel'].initComponent.call(me);
    return me.column1.find((field) => field.name === 'lfsmaster').validator;
})();
assert.strictEqual(strictMaster('2001:db8::1'), true);
assert.notStrictEqual(strictMaster('2001:db8'), true);
assert.strictEqual(strictMaster('leil_master'), true);

assert.deepStrictEqual([add.byName.lfsport.minValue, add.byName.lfsport.maxValue], [1, 65535]);

// Newer versions: LeilFS is listed with the network file systems
assert.strictEqual(ui.overrides.length, 1, 'addActions() is extended where it exists');
let [cls, members] = ui.overrides[0];
assert.strictEqual(cls, ui.PVE.dc.StorageView);
let original = cls.prototype.addActions;
let actions = members.addActions.call({ callParent: () => original() });
assert.deepStrictEqual(
    actions.map((action) => [action.id, action.category]),
    [['type:nfs', 'network'], ['type:leilfs', 'network']],
    'only the entry of LeilFS is changed',
);
assert.strictEqual(actions[0].description, 'Mount an NFS export.');
assert.ok(actions[1].description.includes('LeilFS'));

// Older versions: no addActions(), nothing to extend
let old = load(webInterface(false));
assert.strictEqual(old.overrides.length, 0, 'nothing is extended without addActions()');
assert.ok(old.PVE.Utils.storageSchema.leilfs, 'the storage type is registered there too');

console.log('t/webform.js: ok');
