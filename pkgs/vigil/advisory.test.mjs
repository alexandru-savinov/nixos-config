import assert from 'node:assert/strict';
import { test } from 'node:test';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { run } from './vigil-check.mjs';
import { publish, response } from './vigil-tick.mjs';
import { contract as contractFromToml } from './lib/schema.mjs';

// The advisory-check stamps end to end, with the real contracts: rpi5's vigil
// ages /var/lib/advisory-check/advisory-{ok,clean} (stamp paths pointed at temp
// files), its tick socket publishes each verdict at /checks/<name>, and choir's
// rpi5-advisory-* contracts read that through the existing peer http check.
// The host directories are handed in by pkgs/vigil.nix's checkPhase, else read
// relative to the repo checkout.
const rpi5Dir = process.env.VIGIL_RPI5_CONTRACTS_DIR
  || fileURLToPath(new URL('../../hosts/rpi5-full/vigil-contracts/', import.meta.url));
const choirDir = process.env.VIGIL_SOC_CONTRACTS_DIR
  || fileURLToPath(new URL('../../hosts/sancta-choir/vigil-contracts/', import.meta.url));
const load = (dir, file) => contractFromToml(fs.readFileSync(path.join(dir, file), 'utf8'));

const HOUR = 3600000;

async function scenario({ okAge, cleanAge }, fn) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vigil-advisory-'));
  const choirRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'vigil-advisory-choir-'));
  const now = Date.now();
  const stamps = { ok: path.join(root, 'advisory-ok'), clean: path.join(root, 'advisory-clean') };
  for (const [key, ageMs] of [['ok', okAge], ['clean', cleanAge]]) {
    if (ageMs === null) continue;
    fs.writeFileSync(stamps[key], '');
    const at = new Date(now - ageMs);
    fs.utimesSync(stamps[key], at, at);
  }
  const env = { STATE_DIRECTORY: root, VIGIL_SAY: '1', INVOCATION_ID: 'rpi5-run',
    VIGIL_PUBLIC_NAMES: JSON.stringify(['advisory-ok', 'advisory-clean']) };
  const quiet = { probe: async () => 0, deliver: async () => 0, output: () => {}, summary: () => {} };
  const lines = [];
  // rpi5: the real age checks against the stamps.
  const rpi5 = ['advisory-ok', 'advisory-clean'].map(nume => {
    const c = load(rpi5Dir, `${nume}.toml`);
    return { contract: { ...c, tinta: nume === 'advisory-ok' ? stamps.ok : stamps.clean } };
  });
  const code = await run(rpi5, { env, gazda: 'rpi5', clock: () => now, ...quiet, output: line => lines.push(JSON.parse(line)) });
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
    const choir = ['rpi5-advisory-ok', 'rpi5-advisory-clean'].map(nume => {
      const c = load(choirDir, `${nume}.toml`);
      const remote = new URL(c.tinta);
      return { contract: { ...c, tinta: `${base}${remote.pathname}` } };
    });
    await run(choir, { env: { STATE_DIRECTORY: choirRoot, VIGIL_SAY: '1', INVOCATION_ID: 'choir-run', VIGIL_PUBLIC_NAMES: '[]' },
      gazda: 'choir', clock: () => now, ...quiet, output: line => choirLines.push(JSON.parse(line)) });
    const verdict = (list, nume) => list.find(l => l.nume === nume);
    await fn({
      rpi5: nume => verdict(lines, nume),
      published,
      choir: nume => verdict(choirLines, nume),
    });
  } finally {
    server.close();
    fs.rmSync(root, { recursive: true, force: true });
    fs.rmSync(choirRoot, { recursive: true, force: true });
  }
}

test('advisory contracts: the stamp paths and limits match the advisory-check unit', () => {
  for (const nume of ['advisory-ok', 'advisory-clean']) {
    const c = load(rpi5Dir, `${nume}.toml`);
    assert.equal(c.verifica, 'age');
    assert.equal(c.tinta, `/var/lib/advisory-check/${nume}`);
    assert.equal(c.prag, '30h');
  }
  for (const nume of ['advisory-ok', 'advisory-clean']) {
    const c = load(choirDir, `rpi5-${nume}.toml`);
    assert.equal(c.verifica, 'http');
    assert.equal(c.peer, true);
    assert.equal(c.tinta, `http://100.106.93.87:8747/checks/${nume}`);
    assert.deepEqual({ ...c.astept }, { status: 200, body: '"stare":"verde"' });
  }
});

test('advisory stamps: a stale advisory-ok reads red on both hosts even beside a fresh advisory-clean', async () =>
  scenario({ okAge: 31 * HOUR, cleanAge: 1 * HOUR }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'picat');
    assert.equal(s.rpi5('advisory-ok').motiv, 'age-stale');
    assert.equal(s.published('advisory-ok').stare, 'picat');
    assert.equal(s.choir('rpi5-advisory-ok').verdict, 'picat');
    assert.equal(s.choir('rpi5-advisory-ok').motiv, 'http-body');
    // The fresh-looking clean stamp does not make the check green overall.
    assert.equal(s.rpi5('advisory-clean').verdict, 'verde');
  }));

test('advisory stamps: findings (fresh advisory-ok, advisory-clean removed) read not-green for advisory-clean only', async () =>
  scenario({ okAge: 1 * HOUR, cleanAge: null }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'verde');
    assert.equal(s.choir('rpi5-advisory-ok').verdict, 'verde');
    // A missing stamp cannot be aged: rpi5 reads NECITIT (age-unreadable), which
    // its dashboard publishes as not verde, so choir's mirror reads picat.
    assert.equal(s.rpi5('advisory-clean').verdict, 'NECITIT');
    assert.equal(s.rpi5('advisory-clean').motiv, 'age-unreadable');
    assert.equal(s.published('advisory-clean').stare, 'NECITIT');
    assert.equal(s.choir('rpi5-advisory-clean').verdict, 'picat');
  }));

test('advisory stamps: fresh advisory-ok and advisory-clean read green on both hosts', async () =>
  scenario({ okAge: 1 * HOUR, cleanAge: 1 * HOUR }, async s => {
    for (const nume of ['advisory-ok', 'advisory-clean']) {
      assert.equal(s.rpi5(nume).verdict, 'verde');
      assert.equal(s.published(nume).stare, 'verde');
      assert.equal(s.choir(`rpi5-${nume}`).verdict, 'verde');
    }
  }));

test('advisory stamps: an advisory-ok just inside the limit is green, just past it is red', async () => {
  await scenario({ okAge: 30 * HOUR - 60000, cleanAge: 1 * HOUR }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'verde');
  });
  await scenario({ okAge: 30 * HOUR + 60000, cleanAge: 1 * HOUR }, async s => {
    assert.equal(s.rpi5('advisory-ok').verdict, 'picat');
  });
});
