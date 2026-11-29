import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { test } from 'node:test';
import { run } from '../pkgs/vigil/vigil-check.mjs';
import { publish } from '../pkgs/vigil/vigil-tick.mjs';

// Run from a Git checkout with the previous deployment available as origin/main.
test('origin/main can consume candidate state, preserve queued delivery and publish another tick', async t => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'vigil-rollback-'));
  t.after(() => fs.rmSync(tmp, { force: true, recursive: true }));
  const archive = execFileSync('git', ['archive', 'origin/main', 'pkgs/vigil']);
  execFileSync('tar', ['-xf', '-', '-C', tmp], { input: archive });
  const old = name => pathToFileURL(path.join(tmp, 'pkgs/vigil', name)).href;
  const { loadStore } = await import(old('lib/store.mjs'));
  const { run: oldRun } = await import(old('vigil-check.mjs'));
  const { publish: oldPublish, response: oldResponse } = await import(old('vigil-tick.mjs'));
  const root = fs.mkdtempSync(path.join(tmp, 'state-'));
  const env = { STATE_DIRECTORY: root, INVOCATION_ID: 'candidate', VIGIL_PUBLIC_NAMES: '["existing"]' };
  const now = Date.parse('2026-11-29T12:00:00Z');
  const entries = ['existing', 'unifi-config-change', 'unifi-feed'].map(nume => ({ contract: {
    nume, verifica: 'age', picat_dupa: 1, nivel: 'incident', page: nume !== 'unifi-feed',
  } }));
  let eventId = 'fixture-1';
  const options = { env, gazda: 'fixture', clock: () => now, probe: async () => 0,
    inspect: async ({ nume }) => nume === 'unifi-feed' ? { verdict: 'galben', motiv: 'freshness-missing' }
      : { verdict: 'picat', motiv: 'age-stale', ...(nume.startsWith('unifi-') && { eventId }) },
    deliver: async () => 1, output: () => {}, summary: () => {},
  };
  const tickEnv = { ...env, SERVICE_RESULT: 'success', EXIT_STATUS: '1' };
  assert.equal(await run(entries, options), 1);
  eventId = 'fixture-2';
  assert.equal(await run(entries, options), 1);
  assert.equal(publish(tickEnv), true);
  const before = loadStore(root);
  assert.deepEqual(before.queue.map(e => e.nume), ['existing', 'unifi-config-change', 'unifi-config-change']);
  assert.match(oldResponse(root, 'GET', '/', now, env), /^HTTP\/1.1 200/);
  assert.match(oldResponse(root, 'GET', '/checks/existing', now, env), /^HTTP\/1.1 200/);

  env.INVOCATION_ID = 'rolled-back';
  assert.equal(await oldRun(entries.slice(0, 1), options), 1);
  const after = loadStore(root);
  assert.deepEqual(Object.keys(after.contracts), ['existing']);
  assert.deepEqual(after.contracts.existing, before.contracts.existing);
  assert.deepEqual(after.queue, before.queue);
  assert.equal(oldPublish({ ...tickEnv, INVOCATION_ID: env.INVOCATION_ID }), true);
  assert.match(oldResponse(root, 'GET', '/', now, env), /^HTTP\/1.1 200/);
});
