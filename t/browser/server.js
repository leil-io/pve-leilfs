// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 Leil Storage OÜ
//
// A stand-in for pveproxy, for t/browser/form.test.js: serves the files of the
// Proxmox VE web interface from where they are installed, the form of this
// tree, and an API that answers just enough for the storage dialogs and
// records what the dialogs send. It listens on 127.0.0.1 only.

const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');

const dirs = {
    extjs: process.env.LEILFS_TEST_EXTJS || '/usr/share/javascript/extjs',
    toolkit: process.env.LEILFS_TEST_TOOLKIT || '/usr/share/javascript/proxmox-widget-toolkit',
    manager: process.env.LEILFS_TEST_MANAGER || '/usr/share/pve-manager',
};
const form = path.join(__dirname, '..', '..', 'www', 'leilfs-storage.js');

// the scripts in the order of index.html.tpl, with the form right after pvemanagerlib.js
const page = `<!DOCTYPE html>
<html>
  <head>
    <meta http-equiv="Content-Type" content="text/html; charset=utf-8" />
    <title>node1 - Proxmox Virtual Environment</title>
    <link rel="stylesheet" type="text/css" href="/pve2/ext6/theme-crisp/resources/theme-crisp-all.css" />
    <link rel="stylesheet" type="text/css" href="/pve2/css/ext6-pve.css" />
    <link rel="stylesheet" type="text/css" href="/pwt/css/ext6-pmx.css" />
    <script type="text/javascript">
        function gettext(message) { return message; }
        function ngettext(singular, plural, count) { return count === 1 ? singular : plural; }
        function pgettext(context, message) { return message; }
        function npgettext(context, singular, plural, count) { return count === 1 ? singular : plural; }
    </script>
    <script type="text/javascript" src="/pve2/ext6/ext-all.js"></script>
    <script type="text/javascript" src="/pve2/ext6/charts.js"></script>
    <script type="text/javascript">
    Proxmox = {
        Setup: { auth_cookie_name: 'PVEAuthCookie' },
        defaultLang: 'en',
        NodeName: 'node1',
        NodeArch: 'amd64',
        UserName: '',
        CSRFPreventionToken: 'null',
        ConsentText: '',
        UIVersion: 'test',
    };
    </script>
    <script type="text/javascript" src="/proxmoxlib.js"></script>
    <script type="text/javascript" src="/pve2/js/pvemanagerlib.js"></script>
    <script type="text/javascript" src="/pve2/js/leilfs-storage.js"></script>
    <script type="text/javascript" src="/pve2/ext6/locale/locale-en.js"></script>
    <script type="text/javascript">
    if (typeof(PVE) === 'undefined') PVE = {};
    Ext.History.fieldid = 'x-history-field';
    Ext.onReady(function() { Ext.create('PVE.StdWorkspace');});
    </script>
  </head>
  <body>
    <form id="history-form" class="x-hidden">
    <input type="hidden" id="x-history-field"/>
    </form>
  </body>
</html>
`;

const privileges = [
    'Datastore.Allocate', 'Datastore.AllocateSpace', 'Datastore.AllocateTemplate',
    'Datastore.Audit', 'Sys.Audit', 'Sys.Modify', 'VM.Allocate', 'VM.Audit',
];
const capabilities = Object.fromEntries(
    ['vms', 'storage', 'access', 'nodes', 'dc', 'sdn', 'mapping'].map((area) => [
        area,
        Object.fromEntries(privileges.map((privilege) => [privilege, 1])),
    ]),
);

// What the plugin reports about itself to newer versions of Proxmox VE. With
// the form loaded, the web interface must not list the storage type twice.
const pluginMetadata = {
    type: 'leilfs',
    origin: 'custom',
    'display-name': 'LeilFS',
    content: {
        supported: ['backup', 'images', 'import', 'iso', 'rootdir', 'snippets', 'vztmpl'],
        default: ['images', 'rootdir'],
    },
    schema: {},
};

function create(storages) {
    const requests = [];

    function api(req, res, url, body) {
        const extjs = url.pathname.startsWith('/api2/extjs');
        const route = url.pathname.replace(/^\/api2\/(json|extjs)/, '');
        requests.push({ method: req.method, path: route, body });

        let data = [];
        if (route === '/version') {
            data = { version: 'test', release: 'test', repoid: 'test' };
        } else if (route === '/access/domains') {
            data = [{ realm: 'pam', comment: 'Linux PAM standard authentication', type: 'pam' }];
        } else if (route === '/access/ticket') {
            data = {
                username: 'root@pam',
                ticket: 'PVE:root@pam:TEST',
                CSRFPreventionToken: 'TEST',
                clustername: 'test',
                cap: capabilities,
            };
        } else if (route === '/nodes' || route === '/cluster/resources') {
            data = ['node1', 'node2'].map((node) => ({
                node, id: `node/${node}`, type: 'node', status: 'online',
            }));
        } else if (route === '/cluster/status') {
            data = [{ type: 'node', name: 'node1', local: 1, online: 1, id: 'node/node1' }];
        } else if (route === '/storage' && req.method === 'GET') {
            data = storages;
        } else if (route === '/plugins/storage/plugin') {
            data = [pluginMetadata];
        } else if (route.startsWith('/plugins/storage/plugin/')) {
            data = pluginMetadata;
        } else if (route.startsWith('/storage/') && req.method === 'GET') {
            let id = decodeURIComponent(route.slice('/storage/'.length));
            data = storages.find((storage) => storage.storage === id) || {};
        } else if (/\/(status|options|config)$/.test(route)) {
            data = {};
        }

        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(extjs ? { success: 1, data } : { data }));
    }

    const types = {
        '.js': 'application/javascript', '.css': 'text/css', '.png': 'image/png',
        '.svg': 'image/svg+xml', '.gif': 'image/gif',
    };
    function file(res, name) {
        // no '..' in any served path: the tests only ask for known files
        if (name.includes('..')) {
            res.writeHead(404);
            res.end();
            return;
        }
        fs.readFile(name, (err, content) => {
            if (err) {
                res.writeHead(404);
                res.end();
                return;
            }
            res.writeHead(200, { 'Content-Type': types[path.extname(name)] || 'application/octet-stream' });
            res.end(content);
        });
    }

    const server = http.createServer((req, res) => {
        const url = new URL(req.url, 'http://127.0.0.1');
        const p = url.pathname;
        if (p.startsWith('/api2/')) {
            let body = '';
            req.on('data', (chunk) => { body += chunk; });
            req.on('end', () => api(req, res, url, body));
        } else if (p === '/') {
            res.writeHead(200, { 'Content-Type': 'text/html' });
            res.end(page);
        } else if (p === '/proxmoxlib.js') {
            file(res, path.join(dirs.toolkit, 'proxmoxlib.js'));
        } else if (p === '/pve2/js/leilfs-storage.js') {
            file(res, form);
        } else if (p.startsWith('/pve2/js/')) {
            file(res, path.join(dirs.manager, 'js', p.slice('/pve2/js/'.length)));
        } else if (p.startsWith('/pve2/css/')) {
            file(res, path.join(dirs.manager, 'css', p.slice('/pve2/css/'.length)));
        } else if (p.startsWith('/pve2/images/')) {
            file(res, path.join(dirs.manager, 'images', p.slice('/pve2/images/'.length)));
        } else if (p.startsWith('/pve2/ext6/')) {
            file(res, path.join(dirs.extjs, p.slice('/pve2/ext6/'.length)));
        } else if (p.startsWith('/pwt/')) {
            file(res, path.join(dirs.toolkit, p.slice('/pwt/'.length)));
        } else {
            res.writeHead(404);
            res.end();
        }
    });

    return { server, requests, dirs };
}

module.exports = { create, dirs };
