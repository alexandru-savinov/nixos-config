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
async function scenario({ okAge, cleanAge, unit = { result: 'success', exitAge: HOUR } }, fn) {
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
    await fn({ rpi5: nume => verdict(lines, nume), published, choir: nume => verdict(choirLines, nume) });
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
    assert.deepEqual({ ...c.astept }, { status: 200, body: '"stare":"verde"' });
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
