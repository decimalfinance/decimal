import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { randomBytes } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

// The local Postgres password is per machine, never in the repo (the repo is
// public, and its old dev password is in its history).
//
//   scripts/db-password.sh           makes ~/.config/decimal/postgres-password.env
//   scripts/db-move-dev-password.sh  moves the dev role to it, in make dev only
//
// The move is proved against a throwaway Postgres of this test's own: its own
// Compose project, port and volume, removed at the end. Never the shared one on
// :54329. Without Docker, that test is skipped.

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const PASSWORD_SCRIPT = path.join(REPO, 'scripts/db-password.sh');
const MOVE_SCRIPT = path.join(REPO, 'scripts/db-move-dev-password.sh');
const SHAPE = /^# [^\n]*\nDECIMAL_DB_PASSWORD=[0-9a-f]{48}\nDECIMAL_AGENT_DB_PASSWORD=[0-9a-f]{48}\n$/;

function run(cmd: string, args: string[], env: Record<string, string> = {}, input?: string) {
  return spawnSync(cmd, args, { encoding: 'utf8', env: { ...process.env, ...env }, input });
}

test('a fresh home gets a 0600 file of two random passwords, and a second call keeps it', () => {
  const home = mkdtempSync(path.join(tmpdir(), 'decimal-pw-'));
  try {
    const first = run(PASSWORD_SCRIPT, [], { HOME: home });
    assert.equal(first.status, 0, first.stderr);
    const file = path.join(home, '.config/decimal/postgres-password.env');
    assert.equal(first.stdout.trim(), file, 'it prints the path and nothing else');

    assert.equal(statSync(file).mode & 0o777, 0o600);
    const contents = readFileSync(file, 'utf8');
    assert.match(contents, SHAPE);
    const [dev, agent] = [...contents.matchAll(/=([0-9a-f]{48})$/gm)].map((m) => m[1]);
    assert.notEqual(dev, agent, 'the dev and agent roles get different passwords');

    const second = run(PASSWORD_SCRIPT, [], { HOME: home });
    assert.equal(second.status, 0, second.stderr);
    assert.equal(readFileSync(file, 'utf8'), contents, 'a second call keeps the file');
    assert.equal(statSync(file).mode & 0o777, 0o600);

    // Another home gets its own.
    const otherHome = mkdtempSync(path.join(tmpdir(), 'decimal-pw-'));
    try {
      assert.equal(run(PASSWORD_SCRIPT, [], { HOME: otherHome }).status, 0);
      assert.notEqual(readFileSync(path.join(otherHome, '.config/decimal/postgres-password.env'), 'utf8'), contents);
    } finally {
      rmSync(otherHome, { recursive: true, force: true });
    }
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

function dockerAvailable(): boolean {
  return run('docker', ['info', '--format', '{{.ServerVersion}}']).status === 0;
}

async function portIsFree(port: number): Promise<boolean> {
  const published = run('docker', ['ps', '--format', '{{.Ports}}']).stdout;
  if (published.includes(`:${port}->`)) return false;
  return new Promise((resolve) => {
    const server = createServer();
    server.once('error', () => resolve(false));
    server.listen(port, () => server.close(() => resolve(true)));
  });
}

async function freePort(): Promise<number> {
  for (let port = 29960; port < 30000; port++) {
    if (await portIsFree(port)) return port;
  }
  throw new Error('no free port between 29960 and 29999');
}

test('the move keeps every row, takes the new password and refuses the old one', { timeout: 180_000 }, async (t) => {
  if (!dockerAvailable()) {
    t.skip('Docker is not running');
    return;
  }

  const port = await freePort();
  const project = `decimal-pwmove-test-${port}`;
  const container = `${project}-postgres-1`;
  const dir = mkdtempSync(path.join(tmpdir(), 'decimal-pwmove-'));
  const home = path.join(dir, 'home');
  const composeFile = path.join(dir, 'compose.yml');
  // Stands for the old setup's password. Random, so no real value is written.
  const oldPassword = randomBytes(12).toString('hex');
  // The compose file names variables only; the values come from the environment.
  writeFileSync(composeFile, [
    'services:',
    '  postgres:',
    '    image: postgres:16',
    '    ports: ["127.0.0.1:${MOVE_TEST_PORT}:5432"]',
    '    environment:',
    '      POSTGRES_USER: usdc_ops',
    '      POSTGRES_DB: usdc_ops',
    '      POSTGRES_PASSWORD: ${MOVE_TEST_OLD_PASSWORD}',
    '    volumes: ["data:/var/lib/postgresql/data"]',
    'volumes:',
    '  data: {}',
    '',
  ].join('\n'));
  const composeEnv = { MOVE_TEST_PORT: String(port), MOVE_TEST_OLD_PASSWORD: oldPassword };
  const compose = (...args: string[]) => run('docker', ['compose', '-p', project, '-f', composeFile, ...args], composeEnv);

  const socketSql = (sql: string) => run('docker', ['exec', '-i', container, 'psql', '-v', 'ON_ERROR_STOP=1', '-qAt', '-U', 'usdc_ops', '-d', 'usdc_ops'], {}, sql);
  // Over TCP to the container's own address, where pg_hba asks for a password.
  const passwordWorks = (password: string) => run('docker', ['exec', '-e', 'PGPASSWORD', container, 'sh', '-c',
    'psql -h "$(hostname -i | cut -d" " -f1)" -U usdc_ops -d postgres -Atc "SELECT 1"'], { PGPASSWORD: password }).status === 0;
  const hashDigest = () => socketSql("SELECT md5(rolpassword) FROM pg_authid WHERE rolname = 'usdc_ops'").stdout.trim();

  try {
    const up = compose('up', '-d');
    assert.equal(up.status, 0, up.stderr);
    // TCP only opens once initdb is done, so this waits for the real server.
    let ready = false;
    for (let i = 0; i < 90 && !ready; i++) {
      ready = passwordWorks(oldPassword);
      if (!ready) await new Promise((r) => setTimeout(r, 1000));
    }
    assert.ok(ready, 'the throwaway Postgres came up with the old password');

    const seed = socketSql("CREATE TABLE bills (id int PRIMARY KEY, vendor text); INSERT INTO bills VALUES (1, 'Kept Vendor');");
    assert.equal(seed.status, 0, seed.stderr);

    const moveEnv = { HOME: home, DECIMAL_PG_CONTAINER: container };
    const move = run(MOVE_SCRIPT, [], moveEnv);
    assert.equal(move.status, 0, move.stderr);
    assert.match(move.stdout, /Moved the dev database/);

    const newPassword = /^DECIMAL_DB_PASSWORD=([0-9a-f]{48})$/m.exec(
      readFileSync(path.join(home, '.config/decimal/postgres-password.env'), 'utf8'),
    )?.[1];
    assert.ok(newPassword);
    assert.ok(passwordWorks(newPassword), 'the new password is accepted');
    assert.ok(!passwordWorks(oldPassword), 'the old password is refused');
    assert.equal(socketSql('SELECT vendor FROM bills WHERE id = 1').stdout.trim(), 'Kept Vendor', 'the row is kept');

    // A second run changes nothing.
    const before = hashDigest();
    const again = run(MOVE_SCRIPT, [], moveEnv);
    assert.equal(again.status, 0, again.stderr);
    assert.equal(again.stdout, '');
    assert.equal(hashDigest(), before, 'a second run leaves the role alone');
  } finally {
    compose('down', '-v', '--remove-orphans');
    rmSync(dir, { recursive: true, force: true });
  }
});

test('the move on a container that is not running changes nothing and says so', () => {
  const home = mkdtempSync(path.join(tmpdir(), 'decimal-pw-'));
  try {
    const result = run(MOVE_SCRIPT, [], { HOME: home, DECIMAL_PG_CONTAINER: 'decimal-no-such-container' });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /isn't running\.\nNothing was changed\./);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
