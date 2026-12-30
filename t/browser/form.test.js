// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 Leil Storage OÜ
//
// Drives the add and edit forms for LeilFS storages in the real web interface
// of Proxmox VE, in a headless browser, against the stand-in server of this
// directory. See README.md here for what it needs. Run with: make check-browser

const fs = require('node:fs');
const path = require('node:path');

const { create, dirs } = require('./server');

function skip(reason) {
    console.log(`t/browser/form.test.js skipped: ${reason}`);
    process.exit(0);
}

let chromium;
try {
    ({ chromium } = require('playwright'));
} catch {
    skip('Playwright is not installed (see t/browser/README.md)');
}
for (const file of [
    path.join(dirs.extjs, 'ext-all.js'),
    path.join(dirs.toolkit, 'proxmoxlib.js'),
    path.join(dirs.manager, 'js', 'pvemanagerlib.js'),
]) {
    if (!fs.existsSync(file)) {
        skip(`${file} not found: run on a Proxmox VE node or set LEILFS_TEST_* (see README.md)`);
    }
}

// storages that exist already: one of this version and one written for 0.1.x,
// with a mount option that this version refuses
const storages = [
    { storage: 'local', type: 'dir', path: '/var/lib/vz', content: 'iso,vztmpl,backup', digest: 'd1' },
    {
        storage: 'leilold', type: 'leilfs', path: '/mnt/pve/leilold', lfsmaster: 'sfs_master_1.local',
        lfssubfolder: 'pve/', lfsoptions: 'big_writes, NonEmpty', content: 'images', shared: 1, digest: 'd1',
    },
    {
        storage: 'leil1', type: 'leilfs', path: '/mnt/pve/leil1', lfsmaster: 'leil-master.example.com',
        lfsport: 9500, lfssubfolder: '/pve', lfsoptions: 'ro,cache=1', content: 'images,rootdir,backup',
        shared: 1, nodes: 'node1', digest: 'd1', 'prune-backups': 'keep-last=3',
        lfsgoal: 'default=2,backup=ec_8_2', lfstrashtime: 3600, lfssnapshots: 1,
    },
];

let count = 0;
let failed = 0;
function ok(condition, name, detail) {
    count++;
    if (!condition) {
        failed++;
    }
    let extra = condition || detail === undefined ? '' : ` :: ${JSON.stringify(detail)}`;
    console.log(`${condition ? 'ok' : 'not ok'} ${count} - ${name}${extra}`);
}

// the body of a request as an object, repeated parameters joined with ','
function params(body) {
    let result = {};
    for (const [key, value] of new URLSearchParams(body)) {
        result[key] = key in result ? `${result[key]},${value}` : value;
    }
    return result;
}

(async () => {
    const { server, requests } = create(storages);
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    const base = `http://127.0.0.1:${server.address().port}`;

    const browser = await chromium.launch({
        executablePath: process.env.LEILFS_TEST_BROWSER || undefined,
        args: ['--no-sandbox'],
    });
    const page = await browser.newPage({ viewport: { width: 1400, height: 1000 } });
    const errors = [];
    page.on('pageerror', (err) => errors.push(`${err.message} @ ${(err.stack || '').split('\n')[1]}`));
    const pause = (ms) => page.waitForTimeout(ms);

    // log in and open Datacenter > Storage
    await page.goto(`${base}/`);
    await page.waitForSelector('input[name=username]');
    await page.fill('input[name=username]', 'root');
    await page.fill('input[name=password]', 'secret');
    await pause(500);
    await page.keyboard.press('Enter');
    await pause(2500);
    await page.getByText('Datacenter', { exact: true }).first().click();
    await pause(1200);
    await page.getByText('Storage', { exact: true }).first().click();
    await pause(1500);
    errors.length = 0; // the stand-in API is too thin for the rest of the workspace

    const win = page.locator('.x-window').last();
    const search = 'input[placeholder="Search storage type"]';
    const input = (name) => win.locator(`input[name=${name}]`);
    const value = (name) => input(name).inputValue();
    const invalid = async (name) => (await input(name).getAttribute('aria-invalid')) === 'true';
    const disabled = async (button) => /x-btn-disabled|x-item-disabled/.test(await button.getAttribute('class'));
    const sent = (method) => requests.find((request) => request.method === method && request.path.startsWith('/storage'));

    // Newer versions have a dialog with steps, older ones a menu and one form.
    let wizard;
    const openAddForm = async () => {
        await page.locator('a.x-btn:has-text("Add")').first().click();
        await pause(900);
        wizard = (await page.locator(search).count()) > 0;
        if (wizard) {
            await page.fill(search, 'leil');
            await pause(600);
            let rows = await page.locator('.x-window .x-grid-item').count();
            await page.locator('.x-window .x-grid-item').first().click();
            await pause(400);
            await page.locator('.x-window a.x-btn:visible:has-text("Next")').first().click();
            await pause(900);
            return rows;
        }
        let items = await page.locator('.x-menu-item-text:text-is("LeilFS")').count();
        await page.locator('.x-menu-item-text:text-is("LeilFS")').click();
        await pause(900);
        return items;
    };
    const submitButton = () =>
        wizard
            ? win.locator('a.x-btn:visible:has-text("Next"), a.x-btn:visible:has-text("Add")').last()
            : win.locator('a.x-btn:visible:has-text("Add")').last();
    const submitAdd = async () => {
        requests.length = 0;
        for (let step = 0; step < 3 && !sent('POST'); step++) {
            await submitButton().click();
            await pause(900);
        }
        return params(sent('POST') ? sent('POST').body : '');
    };

    // the box that shows the advanced settings, at the bottom of the dialog
    const showAdvanced = async () => {
        if (await input('lfsgoal').isVisible()) {
            return;
        }
        await win.locator('label:has-text("Advanced")').last().click();
        await pause(400);
    };

    // --- add
    ok((await openAddForm()) === 1, 'adding a storage offers LeilFS exactly once');
    let names = await win.locator('input[name]').evaluateAll((elements) => elements.map((e) => e.name));
    for (const field of [
        'storage', 'lfsmaster', 'lfsport', 'lfssubfolder', 'content', 'path', 'shared', 'lfsoptions', 'nodes', 'enable',
        'password', 'lfsgoal', 'lfstrashtime', 'lfsquota', 'lfssnapshots',
    ]) {
        ok(names.includes(field), `the form has the field ${field}`, names);
    }
    ok((await input('password').getAttribute('type')) === 'password', 'the password is typed as one');
    ok(!(await input('lfsgoal').isVisible()), 'goal, trash time, quota and snapshots are advanced settings');
    await showAdvanced();
    ok(await input('lfsgoal').isVisible(), '... shown with "Advanced"');
    ok(await disabled(submitButton()), 'the form cannot be sent without an ID');
    await input('storage').fill('leiltest');
    await pause(400);
    ok(!(await disabled(submitButton())), 'an ID is all the form needs');
    ok((await value('lfsoptions')) === '', 'no mount options by default');

    for (const [name, bad, good] of [
        ['lfsmaster', '-m', 'sfs_master_1.local'],
        ['lfsmaster', 'a;b', 'leil-master.example.com'],
        ['lfsport', '70000', '9500'],
        ['lfssubfolder', '/a/../b', '/pve'],
        ['path', 'relative path', '/mnt/pve/leiltest'],
        ['lfsoptions', 'ro;cache', '-o ro -o cache=1'],
        ['lfsoptions', 'ro,,x', 'ro, cache=1 x'],
        ['lfsoptions', 'ro, NonEmpty', 'ro,nodebug'],
        ['lfsoptions', 'ro,sfscfgfile=/etc/x', 'ro,cache=1'],
        ['lfsoptions', 'ro,SfsDelayedInit', 'ro,cache=1'],
        ['lfsoptions', 'askpassword', 'ro,cache=1'],
        ['lfsoptions', 'ro,sfscfgfile=/etc/x', 'ro,cache=1'],
        ['lfsoptions', 'DEBUG', 'ro,cache=1'],
        ['lfsoptions', 'ro,sfspassword=Secret.1', 'ro,cache=1'],
        ['password', 'two words', 'Secret.1'],
        ['lfsgoal', 'ec-4-2', 'default=2,backup=ec_8_2'],
        ['lfsgoal', 'rootdir=2', 'ec_4_2'],
        ['lfstrashtime', '-1', '86400'],
    ]) {
        await input(name).fill(bad);
        await pause(250);
        let refused = (await invalid(name)) && (await disabled(submitButton()));
        await input(name).fill(good);
        await pause(250);
        let accepted = !(await invalid(name)) && !(await disabled(submitButton()));
        ok(refused && accepted, `${name}: '${bad}' is refused, '${good}' is accepted`, { refused, accepted });
    }

    let added = await submitAdd();
    console.log(`    # ${JSON.stringify(added)}`);
    ok(added.type === 'leilfs' && added.storage === 'leiltest', 'the form is sent with POST /storage, type leilfs');
    ok(
        added.lfsmaster === 'leil-master.example.com' && added.lfsport === '9500' && added.lfssubfolder === '/pve' &&
            added.lfsoptions === 'ro,cache=1' && added.path === '/mnt/pve/leiltest',
        'with the LeilFS settings',
    );
    ok(added.shared === '1' && added.disable === '0' && added.content === 'images,rootdir', 'shared, enabled, default content');
    ok(
        added.password === 'Secret.1' && added.lfsgoal === 'ec_4_2' && added.lfstrashtime === '86400' &&
            !('lfsquota' in added) && !('lfssnapshots' in added),
        'with password, goal and trash time, and without the boxes that are not checked',
    );
    await pause(800);
    await page.keyboard.press('Escape');
    await pause(500);

    // --- add with nothing but an ID
    await openAddForm();
    await input('storage').fill('leilmin');
    await pause(300);
    let minimal = await submitAdd();
    console.log(`    # ${JSON.stringify(minimal)}`);
    ok(
        minimal.storage === 'leilmin' && minimal.shared === '1' &&
            ![
                'lfsmaster', 'lfsport', 'lfssubfolder', 'lfsoptions', 'path', 'password', 'lfsgoal', 'lfstrashtime',
                'lfsquota', 'lfssnapshots', 'delete',
            ].some((name) => name in minimal),
        'a form with only an ID sends no empty settings',
    );
    await pause(600);
    await page.keyboard.press('Escape');
    await pause(500);

    // --- edit
    const okButton = () => win.locator('a.x-btn:has-text("OK")').last();
    await page.locator('.x-grid-item:has-text("leil1")').first().dblclick();
    await pause(1500);
    ok(
        (await value('lfsmaster')) === 'leil-master.example.com' && (await value('lfsport')) === '9500' &&
            (await value('lfsoptions')) === 'ro,cache=1',
        'edit shows master, port and options',
    );
    ok(
        (await input('path').count()) === 0 && (await input('lfssubfolder').count()) === 0 && (await input('storage').count()) === 0,
        'ID, mount point and subfolder cannot be edited',
    );
    let text = await win.innerText();
    ok(text.includes('/mnt/pve/leil1') && text.includes('/pve') && text.includes('leil1'), 'but they are shown');
    ok(text.includes('pve-leilfs remount'), 'the hint about changes is shown');
    ok((await input('removepassword').count()) === 1, 'there is a box to remove the password');
    ok((await value('password')) === '', 'the password field is empty');
    await showAdvanced();
    ok(
        (await value('lfsgoal')) === 'default=2,backup=ec_8_2' && (await value('lfstrashtime')) === '3600' &&
            (await input('lfssnapshots').isChecked()) && !(await input('lfsquota').isChecked()),
        'edit shows goal, trash time and the two boxes',
    );
    await input('lfstrashtime').fill('');
    await win.locator('label:has-text("Snapshots of Raw Images")').click();
    await win.locator('label:has-text("Size from Quota")').click();
    await input('lfsmaster').fill('192.0.2.7');
    await input('lfsoptions').fill('');
    await input('lfsport').fill('');
    await pause(300);
    requests.length = 0;
    await okButton().click();
    await pause(900);
    let changed = params(sent('PUT') ? sent('PUT').body : '');
    console.log(`    # ${JSON.stringify(changed)}`);
    ok(sent('PUT') && sent('PUT').path === '/storage/leil1' && changed.lfsmaster === '192.0.2.7', 'the form is sent with PUT /storage/leil1');
    ok(/lfsoptions/.test(changed.delete) && /lfsport/.test(changed.delete), 'emptied options and port are deleted', changed.delete);
    ok(!['path', 'lfssubfolder', 'storage', 'type'].some((name) => name in changed), 'fixed settings are not sent');
    ok(changed.shared === '1' && changed.content === 'images,rootdir,backup' && changed.nodes === 'node1', 'the other settings keep their values');
    ok(!('password' in changed) && !/password/.test(changed.delete), 'an empty password field leaves the password alone');

    // --- edit: remove the password
    await pause(800);
    await page.locator('.x-grid-item:has-text("leil1")').first().dblclick();
    await pause(1500);
    await win.locator('label:has-text("Remove the password")').click();
    await pause(300);
    ok(await input('password').isDisabled(), 'with the box ticked, no password can be typed');
    requests.length = 0;
    await okButton().click();
    await pause(900);
    let removed = params(sent('PUT') ? sent('PUT').body : '');
    console.log(`    # ${JSON.stringify(removed)}`);
    ok(/(^|,)password(,|$)/.test(removed.delete) && !('password' in removed) && !('removepassword' in removed),
        'the box removes the password', removed.delete);
    ok(
        changed.lfsgoal === 'default=2,backup=ec_8_2' && changed.lfsquota === '1' && !('lfssnapshots' in changed) &&
            /lfstrashtime/.test(changed.delete) && /lfssnapshots/.test(changed.delete),
        'the goal is kept, the quota switched on, trash time and snapshots removed',
    );
    await pause(800);

    // --- edit a storage of an earlier version, with a refused mount option
    await page.locator('.x-grid-item:has-text("leilold")').first().dblclick();
    await pause(1500);
    ok(
        (await value('lfsoptions')) === 'big_writes, NonEmpty' && (await value('lfsmaster')) === 'sfs_master_1.local',
        'edit shows the settings of the earlier version as they are',
    );
    ok(
        (await invalid('lfsoptions')) && !(await invalid('lfsmaster')) && (await disabled(okButton())),
        'the refused option marks the field and the form cannot be saved',
    );
    await input('lfsoptions').fill('big_writes');
    await pause(300);
    ok(!(await invalid('lfsoptions')) && !(await disabled(okButton())), 'without the refused option it can');
    requests.length = 0;
    await okButton().click();
    await pause(900);
    let corrected = params(sent('PUT') ? sent('PUT').body : '');
    console.log(`    # ${JSON.stringify(corrected)}`);
    ok(
        sent('PUT') && sent('PUT').path === '/storage/leilold' && corrected.lfsoptions === 'big_writes' &&
            corrected.lfsmaster === 'sfs_master_1.local' && !('lfssubfolder' in corrected),
        'and sends the corrected options',
    );

    ok(errors.length === 0, 'no script errors in the storage dialogs', errors);

    console.log(`1..${count}`);
    await browser.close();
    server.close();
    process.exit(failed ? 1 : 0);
})().catch((err) => {
    console.log(`not ok - ${err.message.split('\n')[0]}`);
    process.exit(1);
});
