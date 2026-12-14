import assert from 'node:assert/strict';
import { test } from 'node:test';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { run } from './vigil-check.mjs';
import { publish, response } from './vigil-tick.mjs';
import { check } from './lib/checks.mjs';
import { contract as contractFromToml } from './lib/schema.mjs';

// The advisory-check results end to end, with the real contracts: rpi5's vigil
// ages /var/lib/advisory-check/advisory-{ok,clean} (stamp paths pointed at temp
// files) and the advisory-check unit's last result (systemctl answered by a
// fixture), its tick socket publishes each verdict at /checks/<name>, and
// choir's rpi5-advisory-* contracts read that through the existing peer http
// check. The host directories are handed in by pkgs/vigil.nix's checkPhase,
// else read relative to the repo checkout.
const rpi5Dir = process.env.VIGIL_RPI5_CONTRACTS_DIR
  || fileURLToPath(new URL('../../hosts/rpi5-full/vigil-contracts/', import.meta.url));
const choirDir = process.env.VIGIL_SOC_CONTRACTS_DIR
  || fileURLToPath(new URL('../../hosts/sancta-choir/vigil-contracts/', import.meta.url));
const load = (dir, file) => contractFromToml(fs.readFileSync(path.join(dir, file), 'utf8'));

const HOUR = 3600000;
const NAMES = ['advisory-ok', 'advisory-clean', 'advisory-unit'];

// unit: { result, exitAge } for `systemctl show advisory-check.service`.
async function scenario({ okAge, cleanAge, unit = { result: 'success', exitAge: HOUR }, statusJson = null }, fn) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vigil-advisory-'));
  const choirRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'vigil-advisory-choir-'));
  const now = Date.now();
  const stamps = { 'advisory-ok': path.join(root, 'advisory-ok'), 'advisory-clean': path.join(root, 'advisory-clean') };
  for (const [name, ageMs] of [['advisory-ok', okAge], ['advisory-clean', cleanAge]]) {
    if (ageMs === null) continue;
    fs.writeFileSync(stamps[name], '');
    const at = new Date(now - ageMs);
    fs.utimesSync(stamps[name], at, at);
  }
  // advisory-check's own status.json beside the stamps (vigil never reads it).
  if (statusJson) fs.writeFileSync(path.join(root, 'status.json'), JSON.stringify(statusJson));
  const exitedAt = unit.exitAge === null ? '' : new Date(now - unit.exitAge).toUTCString().replace('GMT', 'UTC');
  const systemctl = async argv => {
    assert.equal(argv[2], 'advisory-check.service');
    return { verdict: 'verde', output: `LoadState=loaded\nActiveState=inactive\nResult=${unit.result}\nExecMainExitTimestamp=${exitedAt}\n` };
  };
  const env = { STATE_DIRECTORY: root, VIGIL_SAY: '1', INVOCATION_ID: 'rpi5-run',
    VIGIL_PUBLIC_NAMES: JSON.stringify(NAMES), VIGIL_SYSTEMCTL: 'systemctl' };
  const quiet = { probe: async () => 0, deliver: async () => 0, output: () => {}, summary: () => {} };
  const lines = [];
  // rpi5: the real age checks, against the stamps and the unit.
  const rpi5 = NAMES.map(nume => {
    const c = load(rpi5Dir, `${nume}.toml`);
    return { contract: stamps[nume] ? { ...c, tinta: stamps[nume] } : c };
  });
  const code = await run(rpi5, { env, gazda: 'rpi5', clock: () => now, ...quiet,
    inspect: c => check(c, { env, clock: () => now, command: systemctl }),
    output: line => lines.push(JSON.parse(line)) });
  assert.equal(publish({ ...env, SERVICE_RESULT: 'success', EXIT_STATUS: String(code) }), true);
  // The tick socket, as vigil-tick@ serves it.
  const server = net.createServer(socket => {
    socket.once('data', chunk => {
      const [, target] = /^GET (\S+) HTTP/.exec(chunk.toString('latin1')) || [];
      socket.end(response(root, 'GET', target, now, env));
    });
  });
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  try {
    const base = `http://127.0.0.1:${server.address().port}`;
    const published = name => JSON.parse(response(root, 'GET', `/checks/${name}`, now, env).split('\r\n\r\n')[1]);
    // choir: the real mirror contracts, pointed at the local tick socket.
    const choirLines = [];
    const choir = NAMES.map(nume => {
      const c = load(choirDir, `rpi5-${nume}.toml`);
      return { contract: { ...c, tinta: `${base}${new URL(c.tinta).pathname}` } };
    });
    await run(choir, { env: { STATE_DIRECTORY: choirRoot, VIGIL_SAY: '1', INVOCATION_ID: 'choir-run', VIGIL_PUBLIC_NAMES: '[]' },
      gazda: 'choir', clock: () => now, ...quiet, output: line => choirLines.push(JSON.parse(line)) });
    const verdict = (list, nume) => list.find(l => l.nume === nume);
    // The raw /checks/<name> body as served `lateMs` after the rpi5 run.
    const publishedAt = (name, lateMs) => response(root, 'GET', `/checks/${name}`, now + lateMs, env).split('\r\n\r\n')[1];
    await fn({ rpi5: nume => verdict(lines, nume), published, publishedAt, choir: nume => verdict(choirLines, nume) });
  } finally {
    server.close();
    fs.rmSync(root, { recursive: true, force: true });
    fs.rmSync(choirRoot, { recursive: true, force: true });
  }
}

test('advisory contracts: stamp paths, unit, limits and debounce', () => {
  for (const nume of ['advisory-ok', 'advisory-clean']) {
    const c = load(rpi5Dir, `${nume}.toml`);
    assert.equal(c.verifica, 'age');
    assert.equal(c.tinta, `/var/lib/advisory-check/${nume}`);
    assert.equal(c.prag, '26h');
  }
  const u = load(rpi5Dir, 'advisory-unit.toml');
  assert.equal(u.verifica, 'age');
  assert.equal(u.tinta, 'unit:advisory-check.service');
  assert.equal(u.prag, '26h');
  assert.equal(u.picat_dupa, 4);
  for (const nume of NAMES) {
    const c = load(choirDir, `rpi5-${nume}.toml`);
    assert.equal(c.verifica, 'http');
    assert.equal(c.peer, true);
    assert.equal(c.tinta, `http://100.106.93.87:8747/checks/${nume}`);
    assert.deepEqual({ ...c.astept }, { status: 200, body: `^\\{"nume":"${nume}","stare":"verde",` });
  }
  assert.equal(load(choirDir, 'rpi5-advisory-unit.toml').picat_dupa, 4);
});

test('advisory stamps: a stale advisory-ok reads red on both hosts even beside a fresh advisory-clean', async () =>
  scenario({ okAge: 27 * HOUR, cleanAge: 1 * HOUR }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'picat');
    assert.equal(s.rpi5('advisory-ok').motiv, 'age-stale');
    assert.equal(s.published('advisory-ok').stare, 'picat');
    assert.equal(s.choir('rpi5-advisory-ok').verdict, 'picat');
    assert.equal(s.choir('rpi5-advisory-ok').motiv, 'http-body');
    assert.equal(s.rpi5('advisory-clean').verdict, 'verde');
  }));

test('advisory stamps: findings (fresh advisory-ok, advisory-clean removed) read not-green for advisory-clean only', async () =>
  scenario({ okAge: 1 * HOUR, cleanAge: null }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'verde');
    assert.equal(s.choir('rpi5-advisory-ok').verdict, 'verde');
    assert.equal(s.rpi5('advisory-clean').verdict, 'NECITIT');
    assert.equal(s.rpi5('advisory-clean').motiv, 'age-unreadable');
    assert.equal(s.published('advisory-clean').stare, 'NECITIT');
    assert.equal(s.choir('rpi5-advisory-clean').verdict, 'picat');
    assert.equal(s.choir('rpi5-advisory-unit').verdict, 'verde');
  }));

test('advisory stamps: fresh stamps and a successful recent run read green on both hosts', async () =>
  scenario({ okAge: 1 * HOUR, cleanAge: 1 * HOUR }, async s => {
    for (const nume of NAMES) {
      assert.equal(s.rpi5(nume).verdict, 'verde', nume);
      assert.equal(s.published(nume).stare, 'verde', nume);
      assert.equal(s.choir(`rpi5-${nume}`).verdict, 'verde', nume);
    }
  }));

test('advisory reader rule: a failed advisory-check unit reads red even with fresh stamps', async () =>
  // A stamp that cannot be touched after the final status.json leaves status.json
  // valid (fetch_ok true, a fresh checked_at) and the unit failed: the reader goes
  // by the unit and the stamps, never by status.json.
  scenario({ okAge: 1 * HOUR, cleanAge: 1 * HOUR, unit: { result: 'exit-code', exitAge: 60000 } }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'verde');
    assert.equal(s.rpi5('advisory-clean').verdict, 'verde');
    assert.notEqual(s.rpi5('advisory-unit').verdict, 'verde');
    assert.notEqual(s.published('advisory-unit').stare, 'verde');
    assert.equal(s.choir('rpi5-advisory-unit').verdict, 'picat');
  }));

test('advisory reader rule: a unit with no result in this boot reads not-green even with fresh stamps', async () =>
  // systemd keeps ExecMainExitTimestamp in memory only: after a reboot the unit
  // has none until it runs again. This reads not-green (and pages from choir),
  // which is why advisory-check-boot-run starts one real run on every boot.
  scenario({ okAge: 1 * HOUR, cleanAge: 1 * HOUR, unit: { result: 'success', exitAge: null } }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'verde');
    assert.equal(s.rpi5('advisory-unit').verdict, 'NECITIT');
    assert.equal(s.rpi5('advisory-unit').motiv, 'age-unreadable');
    assert.equal(s.choir('rpi5-advisory-unit').verdict, 'picat');
  }));

test('advisory reader rule: a successful run older than the limit reads red', async () =>
  scenario({ okAge: 1 * HOUR, cleanAge: 1 * HOUR, unit: { result: 'success', exitAge: 27 * HOUR } }, async s => {
    assert.equal(s.rpi5('advisory-unit').verdict, 'picat');
    assert.equal(s.choir('rpi5-advisory-unit').verdict, 'picat');
  }));

test('advisory stamps: advisory-ok just inside 26h is green, just past it is red', async () => {
  await scenario({ okAge: 26 * HOUR - 60000, cleanAge: 1 * HOUR }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'verde');
  });
  await scenario({ okAge: 26 * HOUR + 60000, cleanAge: 1 * HOUR }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'picat');
  });
});

// ── choir's match is fail-closed and tied to this check's own stare field ──

// Run one choir mirror against a canned HTTP answer (or none).
async function mirrorAgainst(nume, answer) {
  const choirRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'vigil-advisory-mirror-'));
  const sockets = new Set();
  const server = net.createServer(socket => {
    sockets.add(socket);
    socket.once('data', () => { if (answer !== 'hang') socket.end(answer); });
  });
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  const port = server.address().port;
  if (answer === 'down') await new Promise(resolve => server.close(resolve));
  const lines = [];
  try {
    const c = load(choirDir, `rpi5-${nume}.toml`);
    await run([{ contract: { ...c, tinta: `http://127.0.0.1:${port}${new URL(c.tinta).pathname}` } }], {
      env: { STATE_DIRECTORY: choirRoot, VIGIL_SAY: '1', INVOCATION_ID: 'choir-run', VIGIL_PUBLIC_NAMES: '[]' },
      gazda: 'choir', clock: Date.now, probe: async () => 0, deliver: async () => 0, summary: () => {},
      output: line => lines.push(JSON.parse(line)),
    });
    return lines.find(l => l.nume === `rpi5-${nume}`);
  } finally {
    for (const socket of sockets) socket.destroy();
    if (answer !== 'down') server.close();
    fs.rmSync(choirRoot, { recursive: true, force: true });
  }
}
const httpAnswer = (status, body) =>
  `HTTP/1.1 ${status}\r\nContent-Type: application/json\r\nContent-Length: ${Buffer.byteLength(body)}\r\nConnection: close\r\n\r\n${body}`;
const checkBody = (nume, fields) => `${JSON.stringify({ nume, stare: 'verde', detail: 'ok', checked_at: new Date().toISOString(), fresh: true, ...fields })}\n`;

test('advisory mirrors: only this check\'s own stare = verde reads green', async () => {
  for (const nume of NAMES) {
    assert.equal((await mirrorAgainst(nume, httpAnswer('200 OK', checkBody(nume, {})))).verdict, 'verde', nume);
  }
  const notGreen = {
    'NECITIT (stale rpi5 run)': httpAnswer('200 OK', checkBody('advisory-ok', { stare: 'NECITIT', detail: 'No fresh complete-run evidence', fresh: false })),
    'picat': httpAnswer('200 OK', checkBody('advisory-ok', { stare: 'picat', detail: 'picat: last success is too old' })),
    '404 check-absent': httpAnswer('404 Not Found', 'check-absent\n'),
    '503 tick-unreadable': httpAnswer('503 Service Unavailable', 'tick-unreadable\n'),
    'empty body': httpAnswer('200 OK', ''),
    'another check\'s verde': httpAnswer('200 OK', checkBody('ha-alive', {})),
    'verde only in another field': httpAnswer('200 OK', `{"nume":"advisory-ok","stare":"picat","detail":"\\"stare\\":\\"verde\\"","x":{"stare":"verde"}}\n`),
    'verde text not as this field': httpAnswer('200 OK', 'stare verde advisory-ok\n'),
  };
  for (const [label, answer] of Object.entries(notGreen)) {
    assert.notEqual((await mirrorAgainst('advisory-ok', answer)).verdict, 'verde', label);
  }
});

test('advisory mirrors: choir reads red when rpi5 is down or stuck', async () => {
  // Down: nothing listens on the tick port.
  assert.equal((await mirrorAgainst('advisory-ok', 'down')).verdict, 'picat');
  // Stuck: the socket accepts but never answers (the check times out).
  assert.equal((await mirrorAgainst('advisory-ok', 'hang')).verdict, 'picat');
});

test('advisory mirrors: choir reads red when rpi5\'s vigil stops running (stale tick)', async () =>
  scenario({ okAge: 1 * HOUR, cleanAge: 1 * HOUR }, async s => {
    // The same stamps, but the last complete rpi5 run is 16 minutes old.
    const stale = JSON.parse(s.publishedAt('advisory-ok', 16 * 60000));
    assert.equal(stale.stare, 'NECITIT');
    assert.equal(stale.fresh, false);
    assert.equal((await mirrorAgainst('advisory-ok', httpAnswer('200 OK', `${JSON.stringify(stale)}\n`))).verdict, 'picat');
  }));

test('advisory exposure: /checks/advisory-* carries state only, never finding ids, packages or versions', async () =>
  scenario({ okAge: 1 * HOUR, cleanAge: null, statusJson: {
    fetch_ok: true, ha_version: 'SECRET-VERSION-1.2.3',
    findings: [{ source: 'home-assistant', id: 'SECRET-FINDING-ID', title: 'SECRET TITLE', url: 'https://alerts.home-assistant.io/alerts/SECRET-FINDING-ID/', fixed_in: 'SECRET-FIXED-9.9' }],
    unranged: [{ id: 'SECRET-UNRANGED', integrations: ['SECRET-PACKAGE'] }],
  } }, async s => {
    const allowed = ['nume', 'stare', 'detail', 'checked_at', 'fresh', 'verdict', 'reason', 'consecutive', 'threshold',
      'incident', 'delivery', 'pending', 'green_since', 'close_not_before'];
    for (const nume of NAMES) {
      const raw = s.publishedAt(nume, 0);
      assert.doesNotMatch(raw, /SECRET/, nume);
      for (const key of Object.keys(JSON.parse(raw))) assert.ok(allowed.includes(key), `${nume}: ${key}`);
    }
  }));
