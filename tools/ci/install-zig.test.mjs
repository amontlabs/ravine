import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { after, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const SCRIPT = fileURLToPath(new URL('./install-zig.sh', import.meta.url));
const VERSION = '9.9.9';
const HOST = process.platform === 'darwin' ? 'aarch64-macos' : 'x86_64-linux';
const TARBALL = `zig-${HOST}-${VERSION}.tar.xz`;

const tmp = mkdtempSync(join(tmpdir(), 'ravine-install-zig-'));
after(() => rmSync(tmp, { recursive: true, force: true }));

/** An archive shaped like Zig's: one top folder that holds `zig`. */
function makeArchive(name, script) {
  const top = join(tmp, name, `zig-${HOST}-${VERSION}`);
  mkdirSync(top, { recursive: true });
  writeFileSync(join(top, 'zig'), script);
  chmodSync(join(top, 'zig'), 0o755);
  const path = join(tmp, `${name}.tar.xz`);
  execFileSync('tar', ['-cJf', path, '-C', join(tmp, name), `zig-${HOST}-${VERSION}`]);
  return path;
}

const good = makeArchive('good', '#!/bin/sh\necho good\n');
const bad = makeArchive('bad', '#!/bin/sh\necho tampered\n');
const SHA256 = createHash('sha256').update(readFileSync(good)).digest('hex');

// A curl that answers the mirror list from $MIRRORS and every archive from the file that
// $SERVE_<HOST> names for the URL's host, failing for a host with none. It logs each URL asked.
const bin = join(tmp, 'bin');
mkdirSync(bin);
writeFileSync(join(bin, 'curl'), `#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    *) url=$1; shift ;;
  esac
done
printf '%s\\n' "$url" >>"$CURL_LOG"
if [[ "$url" == */community-mirrors.txt ]]; then
  printf '%s' "$MIRRORS"
  exit 0
fi
host=\${url#https://}
host=\${host%%/*}
var="SERVE_$(printf '%s' "$host" | tr '.-' '__')"
[ -n "\${!var:-}" ] || exit 22
cp "\${!var}" "$out"
`);
chmodSync(join(bin, 'curl'), 0o755);

let runs = 0;
function install(env, home = join(tmp, `home-${(runs += 1)}`)) {
  const runner = join(home, 'runner');
  mkdirSync(runner, { recursive: true });
  const log = join(home, 'curl.log');
  const githubPath = join(home, 'github-path');
  writeFileSync(log, '');
  const run = spawnSync('bash', [SCRIPT, HOST, SHA256], {
    encoding: 'utf8',
    env: {
      PATH: `${bin}${delimiter}${process.env.PATH}`,
      HOME: home,
      RUNNER_TEMP: runner,
      GITHUB_PATH: githubPath,
      ZIG_VERSION: VERSION,
      CURL_LOG: log,
      MIRRORS: '',
      ...env,
    },
  });
  const zigDir = join(home, '.cache/ravine/tools/zig');
  return {
    status: run.status,
    stderr: run.stderr,
    home,
    zigDir,
    zig: existsSync(join(zigDir, 'zig')) ? readFileSync(join(zigDir, 'zig'), 'utf8') : null,
    path: existsSync(githubPath) ? readFileSync(githubPath, 'utf8') : '',
    asked: readFileSync(log, 'utf8').split('\n').filter((url) => url.includes('.tar.xz')),
  };
}

test('installs from a listed mirror, asks no address that is not https, and keeps what is there', () => {
  const env = {
    MIRRORS: 'http://plain.example\nhttps://good.example/zig/\r\nhttps://good.example/zig\nnot a url\n',
    SERVE_good_example: good,
  };
  const first = install(env);
  assert.equal(first.status, 0, first.stderr);
  assert.equal(first.zig, '#!/bin/sh\necho good\n');
  assert.equal(first.path, `${first.zigDir}\n`);
  assert.deepEqual(first.asked, [`https://good.example/zig/${TARBALL}?source=ravine-ci`]);

  const second = install(env, first.home);
  assert.equal(second.status, 0, second.stderr);
  assert.deepEqual(second.asked, [], 'a toolchain already there is not downloaded again');
});

test('an archive with another SHA-256 is refused and the next address is tried', () => {
  const run = install({ MIRRORS: 'https://bad.example\n', SERVE_bad_example: bad, SERVE_ziglang_org: good });
  assert.equal(run.status, 0, run.stderr);
  assert.equal(run.zig, '#!/bin/sh\necho good\n');
  assert.match(run.stderr, /SHA-256 mismatch from https:\/\/bad\.example\//);
  assert.equal(run.asked[0], `https://bad.example/${TARBALL}?source=ravine-ci`);
  assert.equal(run.asked.at(-1), `https://ziglang.org/download/${VERSION}/${TARBALL}`);
});

test('nothing is installed when no address serves the right archive', () => {
  const run = install({ SERVE_pkg_earth: bad, SERVE_ziglang_org: bad });
  assert.equal(run.status, 1);
  assert.equal(run.zig, null);
  assert.equal(run.path, '');
  assert.equal(run.asked.length, 5, 'four fallback mirrors, then ziglang.org');
  assert.match(run.stderr, /failed to download and verify/);
});

test('F-07: cached archive SHA-256 is verified unconditionally and tampered binaries/archives are replaced', () => {
  const env = { MIRRORS: 'https://good.example\n', SERVE_good_example: good };
  const first = install(env);
  assert.equal(first.status, 0, first.stderr);

  // 1. Tamper with the unpacked binary while the verified cached archive stays intact:
  //    re-running re-extracts the verified binary with zero network calls.
  writeFileSync(join(first.zigDir, 'zig'), '#!/bin/sh\necho poisoned\n');
  const healed = install(env, first.home);
  assert.equal(healed.status, 0, healed.stderr);
  assert.deepEqual(healed.asked, []);
  assert.equal(healed.zig, '#!/bin/sh\necho good\n');

  // 2. Tamper with the cached archive itself: SHA-256 fails, archive is deleted, and a clean copy is downloaded.
  const cachedTarball = join(first.home, '.cache/ravine/tools/zig-archives', TARBALL);
  writeFileSync(cachedTarball, readFileSync(bad));
  const redownloaded = install(env, first.home);
  assert.equal(redownloaded.status, 0, redownloaded.stderr);
  assert.match(redownloaded.stderr, /failed SHA-256 check/);
  assert.equal(redownloaded.asked.length, 1);
  assert.equal(redownloaded.zig, '#!/bin/sh\necho good\n');
});
