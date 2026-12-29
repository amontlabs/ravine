import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import {
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import os from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  classifyChangedFiles,
  decideCiJobs,
  failClosedSelection,
  formatGithubOutput,
  matchesAppMacos,
  matchesBloodLinux,
  matchesBloodMacos,
  matchesEngineSims,
  matchesEngineTests,
  normalizeRepoPath,
  parseCliArgs,
  resolveExec,
} from './ci-router.mjs';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const ROUTER_CLI = fileURLToPath(new URL('./ci-router.mjs', import.meta.url));
const GIT = resolveExec('git') ?? 'git';
const ZERO_SHA = '0000000000000000000000000000000000000000';

/**
 * Creates a temporary git repository and cleans it up after `fn` finishes.
 * @param {(ctx: { dir: string, commit: (msg: string, files?: Record<string, string | null>) => string, git: (...args: string[]) => string }) => void} fn
 */
function withTempRepo(fn) {
  const dir = mkdtempSync(join(os.tmpdir(), 'ravine-ci-router-test-'));
  const gitEnv = {
    ...process.env,
    GIT_AUTHOR_NAME: 'Test',
    GIT_AUTHOR_EMAIL: 'test@example.com',
    GIT_COMMITTER_NAME: 'Test',
    GIT_COMMITTER_EMAIL: 'test@example.com',
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_CONFIG_SYSTEM: '/dev/null',
  };
  const git = (...args) =>
    execFileSync(GIT, ['-C', dir, ...args], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      env: gitEnv,
    }).trim();

  git('init', '-q', '-b', 'main');

  const commit = (msg, files = {}) => {
    for (const [rel, content] of Object.entries(files)) {
      const full = join(dir, rel);
      if (content === null) {
        rmSync(full, { force: true });
      } else {
        mkdirSync(dirname(full), { recursive: true });
        writeFileSync(full, content, 'utf8');
      }
    }
    git('add', '-A');
    git('commit', '-q', '--allow-empty', '-m', msg);
    return git('rev-parse', 'HEAD');
  };

  try {
    fn({ dir, commit, git });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/**
 * Parses `engine/build.zig` to extract:
 * - all module definitions (`name -> { root, imports }`)
 * - all simulator run steps wired into `sims_step.dependOn(...)`
 * - the module root/imports for every simulator executable wired into `sims_step`
 *
 * Also checks the `loop` module's server-only lazy imports (`drivers`, `extensions`, `panels`)
 * against the actual `loop_sim.zig` and `loop/*.zig` sources so that if `loop_sim` ever starts
 * reaching those modules, the test fails loudly.
 */
function verifyBuildZigSimulatorClosure({
  buildZigSource,
  loopSimSource,
  loopRuntimeFiles,
  matchesSim = matchesEngineSims,
  matchesTest = matchesEngineTests,
}) {
  /** @type {Map<string, { name: string, root: string, imports: string[] }>} */
  const modules = new Map();
  const modRegex =
    /\.\{\s*\.name\s*=\s*"([^"]+)",\s*\.root\s*=\s*"([^"]+)",\s*\.imports\s*=\s*&(?:\.\{([^}]*)\}|([a-z_]+))/g;
  for (const m of buildZigSource.matchAll(modRegex)) {
    const name = m[1];
    const root = m[2];
    const imports =
      m[3] !== undefined
        ? [...m[3].matchAll(/"([^"]+)"/g)].map((x) => x[1])
        : [m[4]];
    modules.set(name, { name, root, imports });
  }

  // Discover every simulator step wired into `sims_step` (either directly via
  // `sims_step.dependOn(&<run_var>.step)` or via `const all_sims = [_]struct { ... }{ ... }`
  // iterated into `sims_step.dependOn(<var>.step)`). Reject any unrecognized argument shape.
  /** @type {string[]} */
  const errors = [];
  /** @type {Set<string>} */
  const simRunVarSet = new Set();
  const allSimsBlock = buildZigSource.match(
    /const\s+all_sims\s*=\s*\[_\]struct\s*\{[^}]*\}\s*\{([\s\S]*?)\};/,
  );
  const allSimsLoopVars = new Set(
    [
      ...buildZigSource.matchAll(
        /for\s*\(\s*all_sims(?:\s*,\s*[^)]+)?\)\s*\|\s*([a-zA-Z0-9_]+)(?:\s*,\s*[a-zA-Z0-9_]+)*\s*\|/g,
      ),
    ].map((m) => m[1]),
  );

  // Extract every `sims_step.dependOn(<arg>)` call with balanced parentheses so nested calls like
  // `sims_step.dependOn(helperStep(b))` are captured intact and rejected cleanly.
  const dependOnRe = /sims_step\.dependOn\(/g;
  let usedAllSimsLoop = false;
  let callMatch;
  while ((callMatch = dependOnRe.exec(buildZigSource)) !== null) {
    const argStart = callMatch.index + callMatch[0].length;
    let depth = 1;
    let pos = argStart;
    while (pos < buildZigSource.length && depth > 0) {
      const ch = buildZigSource[pos];
      if (ch === '(') depth += 1;
      else if (ch === ')') depth -= 1;
      pos += 1;
    }
    if (depth !== 0) {
      errors.push('unclosed sims_step.dependOn(...) call in build.zig');
      break;
    }
    const arg = buildZigSource.slice(argStart, pos - 1).trim();
    const directMatch = arg.match(/^&([a-zA-Z0-9_]+)\.step$/);
    if (directMatch) {
      simRunVarSet.add(directMatch[1]);
      continue;
    }
    const loopVarMatch = arg.match(/^([a-zA-Z0-9_]+)\.step$/);
    if (loopVarMatch && allSimsBlock && allSimsLoopVars.has(loopVarMatch[1])) {
      usedAllSimsLoop = true;
      continue;
    }
    errors.push(`unrecognized sims_step.dependOn(...) argument: ${arg}`);
  }
  if (usedAllSimsLoop && allSimsBlock) {
    for (const m of allSimsBlock[1].matchAll(/\.step\s*=\s*([^,}]+)/g)) {
      const stepExpr = m[1].trim();
      const stepMatch = stepExpr.match(/^&([a-zA-Z0-9_]+)\.step$/);
      if (stepMatch) {
        simRunVarSet.add(stepMatch[1]);
      } else {
        errors.push(`unrecognized all_sims .step expression: ${stepExpr}`);
      }
    }
  }
  const simRunVars = [...simRunVarSet];
  if (simRunVars.length === 0) {
    if (errors.length === 0) {
      errors.push('no sims_step.dependOn(...) entries found in build.zig');
    }
    return { ok: false, errors };
  }

  // Map each `run_*` variable -> `exe_*` variable -> module name or direct root file.
  /** @type {string[]} */
  const entryModules = [];
  /** @type {string[]} */
  const directFiles = [];

  for (const runVar of simRunVars) {
    const runMatch = buildZigSource.match(
      new RegExp(`const\\s+${runVar}\\s*=\\s*b\\.addRunArtifact\\(([a-zA-Z0-9_]+)\\)`),
    );
    if (!runMatch) {
      errors.push(`cannot trace addRunArtifact for ${runVar}`);
      continue;
    }
    const exeVar = runMatch[1];
    const exeMatch = buildZigSource.match(
      new RegExp(
        `const\\s+${exeVar}\\s*=\\s*b\\.addExecutable\\(\\.\\{[^}]*\\.root_module\\s*=\\s*([^}]+)\\}\\);`,
      ),
    );
    if (!exeMatch) {
      errors.push(`cannot trace addExecutable for ${exeVar}`);
      continue;
    }
    const rootExpr = exeMatch[1].replace(/,\s*$/, '').trim();
    const modOfMatch = rootExpr.match(/^moduleOf\(made,\s*"([^"]+)"\)$/);
    if (modOfMatch) {
      entryModules.push(modOfMatch[1]);
    } else if (/^[a-zA-Z0-9_]+$/.test(rootExpr)) {
      // Custom module (e.g. `sim_tiny_mod` created directly via `b.createModule`).
      const createMatch = buildZigSource.match(
        new RegExp(
          `const\\s+${rootExpr}\\s*=\\s*b\\.createModule\\(\\.\\{([\\s\\S]*?)\\}\\);`,
        ),
      );
      if (!createMatch) {
        errors.push(`cannot trace custom module ${rootExpr} for ${exeVar}`);
        continue;
      }
      const body = createMatch[1];
      const rootFile = body.match(/\.root_source_file\s*=\s*b\.path\("([^"]+)"\)/);
      if (rootFile) directFiles.push(`engine/${rootFile[1]}`);
      for (const imp of body.matchAll(/\.name\s*=\s*"([^"]+)"/g)) {
        entryModules.push(imp[1]);
      }
    } else {
      errors.push(`unrecognized .root_module expression for ${exeVar}: ${rootExpr}`);
    }
  }

  // `loop`'s root is `src/loop/server.zig`, which declares lazy imports of `drivers`,
  // `extensions`, and `panels` for the live socket server. Verify `loop_sim` never reaches them.
  const SERVER_ONLY_LOOP_IMPORTS = new Set(['drivers', 'extensions', 'panels']);
  const ALLOWED_LOOP_SIM_REFS = new Set([
    'loop.bundle_marker',
    'loop.bundle_marker_text',
    'loop.datadir',
    'loop.recording',
    'loop.runtime',
    'loop.secret_vault',
    'loop.store_mod',
    'loop.writeBundle',
  ]);

  const loopRefs = [...new Set([...loopSimSource.matchAll(/\bloop\.([a-zA-Z0-9_]+)/g)].map((m) => m[0]))];
  for (const ref of loopRefs) {
    if (!ALLOWED_LOOP_SIM_REFS.has(ref)) {
      errors.push(
        `loop_sim.zig references unexpected loop symbol ${ref}; audit whether server-only imports became reachable`,
      );
    }
  }

  // Transitive local `.zig` closure walk across `engine/src/loop/` starting from the files
  // referenced by `loop_sim.zig` (`runtime`, `recording`, `secret_vault`, `store_mod`) so adding
  // `@import("panels_read.zig")` or `@import("server.zig")` cannot bypass the server-only check.
  const loopRoots = [
    'engine/src/loop/datadir.zig',
    'engine/src/loop/runtime.zig',
    'engine/src/loop/recording.zig',
    'engine/src/loop/secret_vault.zig',
    'engine/src/loop/store.zig',
  ];
  const visitedLoopFiles = new Set();
  const loopQueue = [...loopRoots];
  while (loopQueue.length > 0) {
    const relPath = loopQueue.shift();
    if (!relPath || visitedLoopFiles.has(relPath)) continue;
    visitedLoopFiles.add(relPath);
    const src = loopRuntimeFiles[relPath];
    if (typeof src !== 'string') {
      errors.push(`loop closure missing source for ${relPath}`);
      continue;
    }
    const baseDir = dirname(relPath);
    for (const m of src.matchAll(/@import\("([^"]+)"\)/g)) {
      const target = m[1];
      if (SERVER_ONLY_LOOP_IMPORTS.has(target)) {
        errors.push(`${relPath} transitively imports server-only module "${target}"`);
      } else if (target.endsWith('.zig')) {
        const resolved = join(baseDir, target).replace(/\\/g, '/');
        if (resolved === 'engine/src/loop/server.zig') {
          errors.push(`${relPath} imports loop/server.zig`);
        } else {
          loopQueue.push(resolved);
        }
      }
    }
  }

  // Transitive module closure starting from all simulator entry modules.
  /** @type {Set<string>} */
  const visitedMods = new Set();
  const queue = [...entryModules];
  while (queue.length > 0) {
    const modName = queue.shift();
    if (!modName || visitedMods.has(modName)) continue;
    const mod = modules.get(modName);
    if (!mod) {
      errors.push(`unknown module "${modName}" referenced by simulator closure`);
      continue;
    }
    visitedMods.add(modName);
    for (const imp of mod.imports) {
      if (modName === 'loop' && SERVER_ONLY_LOOP_IMPORTS.has(imp)) continue;
      queue.push(imp);
    }
  }

  const requiredFiles = new Set(directFiles);
  for (const modName of visitedMods) {
    const mod = modules.get(modName);
    if (mod) requiredFiles.add(`engine/${mod.root}`);
  }

  for (const file of requiredFiles) {
    if (!matchesSim(file)) {
      errors.push(`simulator dependency not matched by ENGINE_SIMS: ${file}`);
    }
    if (!matchesTest(file)) {
      errors.push(`simulator dependency not matched by ENGINE_TESTS: ${file}`);
    }
  }

  return {
    ok: errors.length === 0,
    simCount: simRunVars.length,
    modules: [...visitedMods].sort(),
    requiredFiles: [...requiredFiles].sort(),
    errors,
  };
}

test('run_fast is always true across all valid events and even empty diffs', () => {
  for (const event of ['push', 'pull_request', 'schedule', 'workflow_dispatch']) {
    const res = classifyChangedFiles([], event);
    assert.deepEqual(res, {
      run_fast: true,
      run_engine_tests: false,
      run_engine_sims: false,
      run_app_macos: false,
      run_blood_macos: false,
      run_blood_linux: false,
    });
  }
});

test('non-engine docs/plan/website/films edits skip engine-tests, engine-sims, app-macos, blood-macos, and blood-linux', () => {
  const nonEngineFiles = [
    'plan/README.md',
    'plan/features/some-feature.json',
    'docs/getting-started.md',
    'docs/src/pages/index.mdx',
    'guides/engineering.md',
    'website/src/pages/index.tsx',
    'website/package-lock.json',
    'films/overview.mp4',
    'tools/plan/bin/plan',
    'tools/workshop/bin/workshop',
    '.github/workflows/vm-runtime.yml',
    'README.md',
    'AGENTS.md',
  ];

  for (const file of nonEngineFiles) {
    for (const event of ['push', 'pull_request', 'workflow_dispatch']) {
      const res = classifyChangedFiles([file], event);
      assert.deepEqual(
        res,
        {
          run_fast: true,
          run_engine_tests: false,
          run_engine_sims: false,
          run_app_macos: false,
          run_blood_macos: false,
          run_blood_linux: false,
        },
        `expected only fast for ${file} on ${event}`,
      );
    }
  }
});

test('vm/stage.sh, vm/kernel/, vm/libkrun/, and vm/gvproxy/ trigger app-macos on PR/dispatch/schedule', () => {
  const vmRuntimeFiles = [
    'vm/stage.sh',
    'vm/kernel/ravine-arm64.config',
    'vm/kernel/build.sh',
    'vm/libkrun/PIN',
    'vm/gvproxy/verify-patches.sh',
  ];
  for (const file of vmRuntimeFiles) {
    for (const event of ['pull_request', 'workflow_dispatch', 'schedule']) {
      assert.deepEqual(
        classifyChangedFiles([file], event),
        {
          run_fast: true,
          run_engine_tests: false,
          run_engine_sims: false,
          run_app_macos: true,
          run_blood_macos: false,
          run_blood_linux: false,
        },
        `${file} on ${event}`,
      );
    }
    assert.deepEqual(
      classifyChangedFiles([file], 'push'),
      {
        run_fast: true,
        run_engine_tests: false,
        run_engine_sims: false,
        run_app_macos: false,
        run_blood_macos: false,
        run_blood_linux: false,
      },
      `${file} on push skips app-macos`,
    );
  }
  // vm/gvproxy/patches/ triggers both engine-tests and app-macos on pull_request.
  assert.deepEqual(
    classifyChangedFiles(['vm/gvproxy/patches/01-deny.patch'], 'pull_request'),
    {
      run_fast: true,
      run_engine_tests: true,
      run_engine_sims: false,
      run_app_macos: true,
      run_blood_macos: false,
      run_blood_linux: false,
    },
  );
});

test('app/ runs app-macos on PR/dispatch/schedule and skip on push', () => {
  const appOnlyFiles = [
    'app/Package.swift',
    'app/Sources/RavineAppUI/Resources/Fonts/ibm-plex-sans-400-normal.woff2',
    'app/Sources/RavineAppUI/AppView.swift',
    'app/Tests/RavineAppTests/StoreTests.swift',
  ];

  for (const file of appOnlyFiles) {
    assert.deepEqual(
      classifyChangedFiles([file], 'pull_request'),
      {
        run_fast: true,
        run_engine_tests: false,
        run_engine_sims: false,
        run_app_macos: true,
        run_blood_macos: false,
        run_blood_linux: false,
      },
      `${file} on pull_request`,
    );
    assert.deepEqual(
      classifyChangedFiles([file], 'workflow_dispatch'),
      {
        run_fast: true,
        run_engine_tests: false,
        run_engine_sims: false,
        run_app_macos: true,
        run_blood_macos: false,
        run_blood_linux: false,
      },
      `${file} on workflow_dispatch`,
    );
    assert.deepEqual(
      classifyChangedFiles([file], 'schedule'),
      {
        run_fast: true,
        run_engine_tests: false,
        run_engine_sims: false,
        run_app_macos: true,
        run_blood_macos: false,
        run_blood_linux: false,
      },
      `${file} on schedule`,
    );
    assert.deepEqual(
      classifyChangedFiles([file], 'push'),
      {
        run_fast: true,
        run_engine_tests: false,
        run_engine_sims: false,
        run_app_macos: false,
        run_blood_macos: false,
        run_blood_linux: false,
      },
      `${file} on push skips app-macos`,
    );
    assert.deepEqual(
      classifyChangedFiles([file], 'push', { forceAll: true }),
      {
        run_fast: true,
        run_engine_tests: true,
        run_engine_sims: true,
        run_app_macos: true,
        run_blood_macos: true,
        run_blood_linux: true,
      },
      `${file} on push with forceAll`,
    );
  }
});

test('ui-blood/ runs blood-macos on all events without triggering Swift app-macos or engine jobs', () => {
  const bloodOnlyFiles = [
    'ui-blood/PIN',
    'ui-blood/resources/Fonts/ibm-plex-sans-400-normal.woff2',
    'ui-blood/package.blood',
    'ui-blood/package.lock',
    'ui-blood/src/app.blood',
    'ui-blood/src/secret_tests.blood',
    'ui-blood/mac/shim_tests.m',
    'ui-blood/refusals/check.sh',
    'ui-blood/Scripts/build-blood-app.sh',
  ];

  for (const file of bloodOnlyFiles) {
    assert.equal(matchesBloodMacos(file), true, file);
    assert.equal(matchesBloodLinux(file), false, file);
    for (const event of ['push', 'pull_request', 'workflow_dispatch', 'schedule']) {
      assert.deepEqual(
        classifyChangedFiles([file], event),
        {
          run_fast: true,
          run_engine_tests: false,
          run_engine_sims: false,
          run_app_macos: false,
          run_blood_macos: true,
          run_blood_linux: false,
        },
        `${file} on ${event}`,
      );
    }
    assert.deepEqual(
      classifyChangedFiles([file], 'push', { forceAll: true }),
      {
        run_fast: true,
        run_engine_tests: true,
        run_engine_sims: true,
        run_app_macos: true,
        run_blood_macos: true,
        run_blood_linux: true,
      },
      `${file} on push with forceAll`,
    );
  }

  // ui-blood/linux/ triggers BOTH blood-macos AND blood-linux on all events.
  const bloodLinuxFiles = [
    'ui-blood/linux/ravine_linux.h',
    'ui-blood/linux/shell_shim_linux.c',
    'ui-blood/linux/recipe_linux.c',
    'ui-blood/linux/secret_linux.c',
    'ui-blood/linux/text_pane_linux.c',
    'ui-blood/linux/preview_linux.c',
    'ui-blood/linux/materials.wgsl',
    'ui-blood/linux/linux_shim_tests.c',
    'ui-blood/mac/ravine_mac.h',
  ];
  for (const file of bloodLinuxFiles) {
    assert.equal(matchesBloodMacos(file), true, `expected blood-macos match for ${file}`);
    assert.equal(matchesBloodLinux(file), true, `expected blood-linux match for ${file}`);
    for (const event of ['push', 'pull_request', 'workflow_dispatch', 'schedule']) {
      assert.deepEqual(
        classifyChangedFiles([file], event),
        {
          run_fast: true,
          run_engine_tests: false,
          run_engine_sims: false,
          run_app_macos: false,
          run_blood_macos: true,
          run_blood_linux: true,
        },
        `${file} on ${event}`,
      );
    }
  }

  // Shared app/ bundle scripts and resources trigger BOTH app-macos and blood-macos.
  const sharedAppFiles = [
    'app/Scripts/build-engine-lib.sh',
    'app/Scripts/signing-common.sh',
    'app/Resources/Info.plist',
  ];
  for (const file of sharedAppFiles) {
    assert.deepEqual(
      classifyChangedFiles([file], 'pull_request'),
      {
        run_fast: true,
        run_engine_tests: false,
        run_engine_sims: false,
        run_app_macos: true,
        run_blood_macos: true,
        run_blood_linux: false,
      },
      `shared asset ${file} on pull_request`,
    );
  }
});

test('engine files outside simulator closure run engine-tests + blood-macos and skip engine-sims', () => {
  const skipSimEngineFiles = [
    { file: 'engine/test/auth_hostile.zig', appOnPr: false, bloodLinux: false },
    { file: 'engine/test/c_api_test.zig', appOnPr: false, bloodLinux: false },
    { file: 'engine/test/e2e_engine.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/test/support.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/check/source_check.zig', appOnPr: false, bloodLinux: false },
    { file: 'engine/src/command/parse.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/appcore/presenter_read.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/client/client.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/drivers/helper.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/recipes/toml.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/ssh/proxy.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/panels/eval.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/extensions/manifest.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/boundary/relay.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/adapters/block_hook.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/decoders/json.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/runner/managed.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/runner.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/signin/listener.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/main_engine.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/main_helper.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/include/ravine_client.h', appOnPr: true, bloodLinux: true },
    { file: 'engine/entitlements/ravine-helper.plist', appOnPr: true, bloodLinux: false },
    { file: 'extensions/anthropic/messages.rvn', appOnPr: true, bloodLinux: false },
    { file: 'vm/image/guest-setup.sh', appOnPr: true, bloodLinux: false },
  ];

  for (const { file, appOnPr, bloodLinux } of skipSimEngineFiles) {
    assert.deepEqual(
      classifyChangedFiles([file], 'pull_request'),
      {
        run_fast: true,
        run_engine_tests: true,
        run_engine_sims: false,
        run_app_macos: appOnPr,
        run_blood_macos: true,
        run_blood_linux: bloodLinux,
      },
      `${file} on pull_request`,
    );
    assert.deepEqual(
      classifyChangedFiles([file], 'push'),
      {
        run_fast: true,
        run_engine_tests: true,
        run_engine_sims: false,
        run_app_macos: false,
        run_blood_macos: true,
        run_blood_linux: bloodLinux,
      },
      `${file} on push`,
    );
  }
});

test('every simulator closure path triggers both engine-tests and engine-sims', () => {
  const simClosureFiles = [
    { file: 'engine/sim/sim.zig', appOnPr: false, bloodLinux: false },
    { file: 'engine/sim/loop_sim.zig', appOnPr: false, bloodLinux: false },
    { file: 'engine/sim/helper_sim.zig', appOnPr: false, bloodLinux: false },
    { file: 'engine/src/engine.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/core/state.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/protocol/api.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/io/sim_sys.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/recorder/recorder.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/receipts/export.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/receipts/matcher/match.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/loop/runtime.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/daemon/lease.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/src/helper/storage/delta.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/build.zig', appOnPr: true, bloodLinux: false },
    { file: 'engine/build.zig.zon', appOnPr: true, bloodLinux: false },
    { file: 'tools/ci/check.sh', appOnPr: true, bloodLinux: true },
    { file: 'tools/ci/ci-router.mjs', appOnPr: true, bloodLinux: true },
    { file: 'tools/ci/lib/swift-tests.sh', appOnPr: true, bloodLinux: true },
    { file: '.github/workflows/ci.yml', appOnPr: true, bloodLinux: true },
    { file: '.nvmrc', appOnPr: true, bloodLinux: true },
  ];

  for (const { file, appOnPr, bloodLinux } of simClosureFiles) {
    assert.deepEqual(
      classifyChangedFiles([file], 'pull_request'),
      {
        run_fast: true,
        run_engine_tests: true,
        run_engine_sims: true,
        run_app_macos: appOnPr,
        run_blood_macos: true,
        run_blood_linux: bloodLinux,
      },
      `${file} on pull_request`,
    );
    assert.deepEqual(
      classifyChangedFiles([file], 'push'),
      {
        run_fast: true,
        run_engine_tests: true,
        run_engine_sims: true,
        run_app_macos: false,
        run_blood_macos: true,
        run_blood_linux: bloodLinux,
      },
      `${file} on push`,
    );
  }
});

test('path normalization handles leading ./, leading /, Windows separators, and mixed file sets', () => {
  assert.equal(normalizeRepoPath('./engine/src/core/state.zig'), 'engine/src/core/state.zig');
  assert.equal(normalizeRepoPath('/app/Package.swift'), 'app/Package.swift');
  assert.equal(normalizeRepoPath('engine\\sim\\sim.zig'), 'engine/sim/sim.zig');
  assert.equal(normalizeRepoPath(''), '');

  assert.deepEqual(
    classifyChangedFiles(
      ['./plan/README.md', 'engine\\src\\core\\state.zig', ''],
      'pull_request',
    ),
    {
      run_fast: true,
      run_engine_tests: true,
      run_engine_sims: true,
      run_app_macos: true,
      run_blood_macos: true,
      run_blood_linux: false,
    },
  );
  assert.equal(matchesAppMacos('engine/build.zig.zon'), true);
  assert.equal(matchesAppMacos('engine/build.zig/nested'), false);
  assert.equal(matchesBloodMacos('ui-blood/src/main.blood'), true);
  assert.equal(matchesBloodMacos('docs/src/pages/index.mdx'), false);
  assert.equal(matchesBloodLinux('ui-blood/linux/materials.wgsl'), true);
  assert.equal(matchesBloodLinux('ui-blood/src/main.blood'), false);
});

test('simulator closure matches real engine/build.zig for all 6 simulators and catches planted faults', () => {
  const buildZigSource = readFileSync(join(REPO_ROOT, 'engine/build.zig'), 'utf8');
  const loopSimSource = readFileSync(join(REPO_ROOT, 'engine/sim/loop_sim.zig'), 'utf8');
  /** @type {Record<string, string>} */
  const loopRuntimeFiles = {};
  for (const entry of readdirSync(join(REPO_ROOT, 'engine/src/loop'))) {
    if (entry.endsWith('.zig')) {
      const rel = `engine/src/loop/${entry}`;
      loopRuntimeFiles[rel] = readFileSync(join(REPO_ROOT, rel), 'utf8');
    }
  }

  const live = verifyBuildZigSimulatorClosure({
    buildZigSource,
    loopSimSource,
    loopRuntimeFiles,
  });
  assert.equal(live.ok, true, `build.zig simulator closure errors: ${live.errors.join('; ')}`);
  assert.equal(live.simCount, 6, 'expected all 6 simulators wired into sims_step');
  assert.ok(live.modules.includes('engine'));
  assert.ok(live.modules.includes('io'));
  assert.ok(live.modules.includes('recorder'));
  assert.ok(live.modules.includes('receipts'));
  assert.ok(live.modules.includes('loop'));
  assert.ok(live.modules.includes('matcher'));
  assert.ok(live.modules.includes('storage'));
  assert.ok(live.modules.includes('helper_daemon'));

  // Planted fault 1: `helper_sim` starts importing `boundary` -> must be caught as uncovered.
  const plantedHelperBoundary = buildZigSource.replace(
    '.{ .name = "helper_sim", .root = "sim/helper_sim.zig", .imports = &.{"helper_daemon"}',
    '.{ .name = "helper_sim", .root = "sim/helper_sim.zig", .imports = &.{ "helper_daemon", "boundary" }',
  );
  assert.notEqual(plantedHelperBoundary, buildZigSource);
  const fault1 = verifyBuildZigSimulatorClosure({
    buildZigSource: plantedHelperBoundary,
    loopSimSource,
    loopRuntimeFiles,
  });
  assert.equal(fault1.ok, false);
  assert.ok(
    fault1.errors.some((e) => e.includes('engine/src/helper/boundary/boundary.zig')),
    `expected planted boundary import error, got: ${fault1.errors.join('; ')}`,
  );

  // Planted fault 2: a 7th simulator using `drivers` is added to `sims_step` -> must be caught.
  const plantedSeventhSim = buildZigSource
    .replace(
      '    .{ .name = "helper_sim", .root = "sim/helper_sim.zig",',
      '    .{ .name = "driver_sim", .root = "sim/driver_sim.zig", .imports = &.{"drivers"}, .tested = false },\n    .{ .name = "helper_sim", .root = "sim/helper_sim.zig",',
    )
    .replace(
      '    const all_sims = [_]struct { name: []const u8, step: *std.Build.Step }{',
      '    const driver_sim_exe = b.addExecutable(.{ .name = "driver-sim", .root_module = moduleOf(made, "driver_sim") });\n    const run_driver_sim = b.addRunArtifact(driver_sim_exe);\n    const all_sims = [_]struct { name: []const u8, step: *std.Build.Step }{\n        .{ .name = "driver-sim", .step = &run_driver_sim.step },',
    );
  assert.notEqual(plantedSeventhSim, buildZigSource);
  assert.ok(plantedSeventhSim.includes('run_driver_sim.step'));
  const fault2 = verifyBuildZigSimulatorClosure({
    buildZigSource: plantedSeventhSim,
    loopSimSource,
    loopRuntimeFiles,
  });
  assert.equal(fault2.ok, false);
  assert.ok(
    fault2.errors.some((e) => e.includes('engine/src/drivers/driver.zig')),
    `expected planted driver_sim closure error, got: ${fault2.errors.join('; ')}`,
  );

  // Planted fault 3: `loop/runtime.zig` starts importing `drivers` -> laziness audit must catch it.
  const fault3 = verifyBuildZigSimulatorClosure({
    buildZigSource,
    loopSimSource,
    loopRuntimeFiles: {
      ...loopRuntimeFiles,
      'engine/src/loop/runtime.zig': `${loopRuntimeFiles['engine/src/loop/runtime.zig']}\nconst d = @import("drivers");\n`,
    },
  });
  assert.equal(fault3.ok, false);
  assert.ok(
    fault3.errors.some((e) => e.includes('server-only module "drivers"')),
    `expected planted runtime drivers import error, got: ${fault3.errors.join('; ')}`,
  );

  // Planted fault 4: `loop_sim.zig` starts touching `loop.Server` -> laziness audit must catch it.
  const fault4 = verifyBuildZigSimulatorClosure({
    buildZigSource,
    loopSimSource: `${loopSimSource}\nconst _ = loop.Server;\n`,
    loopRuntimeFiles,
  });
  assert.equal(fault4.ok, false);
  assert.ok(
    fault4.errors.some((e) => e.includes('unexpected loop symbol loop.Server')),
    `expected planted loop.Server error, got: ${fault4.errors.join('; ')}`,
  );

  // Planted fault 5: `loop/runtime.zig` transitively imports `panels_read.zig` (which imports `panels`/`extensions`).
  const fault5 = verifyBuildZigSimulatorClosure({
    buildZigSource,
    loopSimSource,
    loopRuntimeFiles: {
      ...loopRuntimeFiles,
      'engine/src/loop/runtime.zig': `${loopRuntimeFiles['engine/src/loop/runtime.zig']}\nconst pr = @import("panels_read.zig");\n`,
    },
  });
  assert.equal(fault5.ok, false);
  assert.ok(
    fault5.errors.some((e) => e.includes('panels_read.zig') && e.includes('server-only module')),
    `expected planted transitive panels_read.zig error, got: ${fault5.errors.join('; ')}`,
  );

  // Planted fault 6: an unrecognized `sims_step.dependOn(...)` shape must be rejected fail-closed.
  const plantedUnknownDependOn = buildZigSource.replace(
    'for (all_sims) |s| sims_step.dependOn(s.step);',
    'for (all_sims) |s| sims_step.dependOn(s.step);\n        sims_step.dependOn(extraStep(b));',
  );
  assert.notEqual(plantedUnknownDependOn, buildZigSource);
  const fault6 = verifyBuildZigSimulatorClosure({
    buildZigSource: plantedUnknownDependOn,
    loopSimSource,
    loopRuntimeFiles,
  });
  assert.equal(fault6.ok, false);
  assert.ok(
    fault6.errors.some((e) => e.includes('unrecognized sims_step.dependOn(...) argument: extraStep(b)')),
    `expected unrecognized sims_step.dependOn error, got: ${fault6.errors.join('; ')}`,
  );
});

test('decideCiJobs fails closed on missing/zero/unreachable/invalid refs and unknown events', () => {
  withTempRepo(({ dir, commit }) => {
    const c1 = commit('chore: init', { 'README.md': '# hi\n' });

    // Missing base on PR -> all 6 true
    const missingBasePr = decideCiJobs({ event: 'pull_request', base: '', head: c1, root: dir });
    assert.equal(missingBasePr.fallback, true);
    assert.equal(missingBasePr.reason, 'missing-or-zero-base');
    assert.deepEqual(
      {
        run_fast: missingBasePr.run_fast,
        run_engine_tests: missingBasePr.run_engine_tests,
        run_engine_sims: missingBasePr.run_engine_sims,
        run_app_macos: missingBasePr.run_app_macos,
        run_blood_macos: missingBasePr.run_blood_macos,
        run_blood_linux: missingBasePr.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: true, run_engine_sims: true, run_app_macos: true, run_blood_macos: true, run_blood_linux: true },
    );

    // Zero base on PR -> all 6 true
    const zeroBasePr = decideCiJobs({ event: 'pull_request', base: ZERO_SHA, head: c1, root: dir });
    assert.equal(zeroBasePr.fallback, true);
    assert.equal(zeroBasePr.reason, 'missing-or-zero-base');
    assert.equal(zeroBasePr.run_app_macos, true);
    assert.equal(zeroBasePr.run_blood_macos, true);
    assert.equal(zeroBasePr.run_blood_linux, true);

    // Zero base on push -> all push-applicable jobs true, only app-macos stays off
    const zeroBasePush = decideCiJobs({ event: 'push', base: ZERO_SHA, head: c1, root: dir });
    assert.equal(zeroBasePush.fallback, true);
    assert.equal(zeroBasePush.reason, 'missing-or-zero-base');
    assert.deepEqual(
      {
        run_fast: zeroBasePush.run_fast,
        run_engine_tests: zeroBasePush.run_engine_tests,
        run_engine_sims: zeroBasePush.run_engine_sims,
        run_app_macos: zeroBasePush.run_app_macos,
        run_blood_macos: zeroBasePush.run_blood_macos,
        run_blood_linux: zeroBasePush.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: true, run_engine_sims: true, run_app_macos: false, run_blood_macos: true, run_blood_linux: true },
    );

    // Zero base on push WITH forceAll -> all 6 true
    const forcePush = decideCiJobs({
      event: 'push',
      base: ZERO_SHA,
      head: c1,
      root: dir,
      forceAll: true,
    });
    assert.equal(forcePush.fallback, false);
    assert.equal(forcePush.reason, 'force-all');
    assert.equal(forcePush.run_app_macos, true);
    assert.equal(forcePush.run_blood_macos, true);
    assert.equal(forcePush.run_blood_linux, true);

    // Missing / zero head -> fail closed
    const zeroHead = decideCiJobs({ event: 'pull_request', base: c1, head: ZERO_SHA, root: dir });
    assert.equal(zeroHead.fallback, true);
    assert.equal(zeroHead.reason, 'missing-or-zero-head');
    assert.equal(zeroHead.run_engine_sims, true);
    assert.equal(zeroHead.run_app_macos, true);
    assert.equal(zeroHead.run_blood_macos, true);
    assert.equal(zeroHead.run_blood_linux, true);

    // Unreachable SHA -> fail closed
    const badSha = 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef';
    const unreachable = decideCiJobs({ event: 'pull_request', base: badSha, head: c1, root: dir });
    assert.equal(unreachable.fallback, true);
    assert.equal(unreachable.reason, 'git-diff-failed');
    assert.equal(unreachable.run_engine_tests, true);
    assert.equal(unreachable.run_engine_sims, true);
    assert.equal(unreachable.run_app_macos, true);
    assert.equal(unreachable.run_blood_macos, true);
    assert.equal(unreachable.run_blood_linux, true);

    // Option-injection ref -> fail closed
    const flagRef = decideCiJobs({ event: 'pull_request', base: '--all', head: c1, root: dir });
    assert.equal(flagRef.fallback, true);
    assert.equal(flagRef.reason, 'invalid-git-ref');
    assert.equal(flagRef.run_app_macos, true);
    assert.equal(flagRef.run_blood_macos, true);
    assert.equal(flagRef.run_blood_linux, true);

    // Unknown event -> fail closed with all 6 true
    const unknownEvent = decideCiJobs({ event: 'release', base: c1, head: c1, root: dir });
    assert.equal(unknownEvent.fallback, true);
    assert.equal(unknownEvent.reason, 'unknown-event');
    assert.deepEqual(failClosedSelection('release'), {
      run_fast: true,
      run_engine_tests: true,
      run_engine_sims: true,
      run_app_macos: true,
      run_blood_macos: true,
      run_blood_linux: true,
    });
    assert.equal(unknownEvent.run_app_macos, true);
    assert.equal(unknownEvent.run_blood_macos, true);
    assert.equal(unknownEvent.run_blood_linux, true);

    // Schedule event -> always runs all 6 even with no base
    const sched = decideCiJobs({ event: 'schedule', base: '', head: c1, root: dir });
    assert.equal(sched.fallback, false);
    assert.equal(sched.reason, 'schedule');
    assert.deepEqual(
      {
        run_fast: sched.run_fast,
        run_engine_tests: sched.run_engine_tests,
        run_engine_sims: sched.run_engine_sims,
        run_app_macos: sched.run_app_macos,
        run_blood_macos: sched.run_blood_macos,
        run_blood_linux: sched.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: true, run_engine_sims: true, run_app_macos: true, run_blood_macos: true, run_blood_linux: true },
    );

    // Non-git directory -> fail closed
    const nonGit = mkdtempSync(join(os.tmpdir(), 'ravine-ci-router-nongit-'));
    try {
      const res = decideCiJobs({ event: 'pull_request', base: c1, head: c1, root: nonGit });
      assert.equal(res.fallback, true);
      assert.equal(res.reason, 'git-diff-failed');
      assert.equal(res.run_app_macos, true);
      assert.equal(res.run_blood_macos, true);
      assert.equal(res.run_blood_linux, true);
    } finally {
      rmSync(nonGit, { recursive: true, force: true });
    }
  });
});

test('decideCiJobs routes real git diffs accurately including renames, spaces, and empty commits', () => {
  withTempRepo(({ dir, commit, git }) => {
    const c0 = commit('chore: seed', {
      'README.md': '# Ravine\n',
      'engine/src/core/moved.zig': 'pub const x = 1;\n',
    });

    const cPlan = commit('docs(plan): update plan', {
      'plan/README.md': '# Plan\n',
      'docs/my notes.md': 'space in filename\n',
    });
    const planDec = decideCiJobs({ event: 'pull_request', base: c0, head: cPlan, root: dir });
    assert.equal(planDec.fallback, false);
    assert.equal(planDec.reason, 'diff');
    assert.deepEqual(planDec.changedFiles, ['docs/my notes.md', 'plan/README.md']);
    assert.deepEqual(
      {
        run_fast: planDec.run_fast,
        run_engine_tests: planDec.run_engine_tests,
        run_engine_sims: planDec.run_engine_sims,
        run_app_macos: planDec.run_app_macos,
        run_blood_macos: planDec.run_blood_macos,
        run_blood_linux: planDec.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: false, run_engine_sims: false, run_app_macos: false, run_blood_macos: false, run_blood_linux: false },
    );

    const cBlood = commit('feat(ui-blood): update app screen', {
      'ui-blood/src/app.blood': '// app\n',
    });
    const bloodDec = decideCiJobs({ event: 'pull_request', base: cPlan, head: cBlood, root: dir });
    assert.deepEqual(
      {
        run_fast: bloodDec.run_fast,
        run_engine_tests: bloodDec.run_engine_tests,
        run_engine_sims: bloodDec.run_engine_sims,
        run_app_macos: bloodDec.run_app_macos,
        run_blood_macos: bloodDec.run_blood_macos,
        run_blood_linux: bloodDec.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: false, run_engine_sims: false, run_app_macos: false, run_blood_macos: true, run_blood_linux: false },
    );

    const cBloodLinux = commit('feat(ui-blood): update linux shim', {
      'ui-blood/linux/shell_shim_linux.c': '/* linux shim */\n',
    });
    const bloodLinuxPr = decideCiJobs({ event: 'pull_request', base: cBlood, head: cBloodLinux, root: dir });
    assert.deepEqual(
      {
        run_fast: bloodLinuxPr.run_fast,
        run_engine_tests: bloodLinuxPr.run_engine_tests,
        run_engine_sims: bloodLinuxPr.run_engine_sims,
        run_app_macos: bloodLinuxPr.run_app_macos,
        run_blood_macos: bloodLinuxPr.run_blood_macos,
        run_blood_linux: bloodLinuxPr.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: false, run_engine_sims: false, run_app_macos: false, run_blood_macos: true, run_blood_linux: true },
    );
    const bloodLinuxPush = decideCiJobs({ event: 'push', base: cBlood, head: cBloodLinux, root: dir });
    assert.deepEqual(
      {
        run_fast: bloodLinuxPush.run_fast,
        run_engine_tests: bloodLinuxPush.run_engine_tests,
        run_engine_sims: bloodLinuxPush.run_engine_sims,
        run_app_macos: bloodLinuxPush.run_app_macos,
        run_blood_macos: bloodLinuxPush.run_blood_macos,
        run_blood_linux: bloodLinuxPush.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: false, run_engine_sims: false, run_app_macos: false, run_blood_macos: true, run_blood_linux: true },
    );

    const cTest = commit('test(engine): add auth test', {
      'engine/test/auth_hostile.zig': '// test\n',
    });
    const testDec = decideCiJobs({ event: 'pull_request', base: cBloodLinux, head: cTest, root: dir });
    assert.deepEqual(
      {
        run_fast: testDec.run_fast,
        run_engine_tests: testDec.run_engine_tests,
        run_engine_sims: testDec.run_engine_sims,
        run_app_macos: testDec.run_app_macos,
        run_blood_macos: testDec.run_blood_macos,
        run_blood_linux: testDec.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: true, run_engine_sims: false, run_app_macos: false, run_blood_macos: true, run_blood_linux: false },
    );

    // Planted rename-blindness check: moving a file OUT of `engine/src/core/` into
    // `engine/src/command/` MUST still trigger `engine-sims` because `--no-renames` emits both
    // the deleted old path and added new path.
    mkdirSync(join(dir, 'engine/src/command'), { recursive: true });
    git('mv', 'engine/src/core/moved.zig', 'engine/src/command/moved.zig');
    git('commit', '-q', '-m', 'refactor(engine): move file out of core');
    const cRename = git('rev-parse', 'HEAD');
    const renameDec = decideCiJobs({ event: 'push', base: cTest, head: cRename, root: dir });
    assert.ok(renameDec.changedFiles.includes('engine/src/core/moved.zig'));
    assert.ok(renameDec.changedFiles.includes('engine/src/command/moved.zig'));
    assert.deepEqual(
      {
        run_fast: renameDec.run_fast,
        run_engine_tests: renameDec.run_engine_tests,
        run_engine_sims: renameDec.run_engine_sims,
        run_app_macos: renameDec.run_app_macos,
        run_blood_macos: renameDec.run_blood_macos,
        run_blood_linux: renameDec.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: true, run_engine_sims: true, run_app_macos: false, run_blood_macos: true, run_blood_linux: false },
    );

    // Same rename on pull_request also runs app-macos.
    const renamePr = decideCiJobs({ event: 'pull_request', base: cTest, head: cRename, root: dir });
    assert.equal(renamePr.run_app_macos, true);
    assert.equal(renamePr.run_blood_macos, true);
    assert.equal(renamePr.run_blood_linux, false);

    // Empty commit: valid diff with 0 changed files runs only fast.
    const cEmpty = commit('chore: empty commit');
    const emptyDec = decideCiJobs({ event: 'pull_request', base: cRename, head: cEmpty, root: dir });
    assert.equal(emptyDec.fallback, false);
    assert.deepEqual(emptyDec.changedFiles, []);
    assert.deepEqual(
      {
        run_fast: emptyDec.run_fast,
        run_engine_tests: emptyDec.run_engine_tests,
        run_engine_sims: emptyDec.run_engine_sims,
        run_app_macos: emptyDec.run_app_macos,
        run_blood_macos: emptyDec.run_blood_macos,
        run_blood_linux: emptyDec.run_blood_linux,
      },
      { run_fast: true, run_engine_tests: false, run_engine_sims: false, run_app_macos: false, run_blood_macos: false, run_blood_linux: false },
    );
  });
});

test('CLI writes GITHUB_OUTPUT cleanly, supports --force-all and --json, and rejects unknown flags', () => {
  assert.equal(
    formatGithubOutput({
      run_fast: true,
      run_engine_tests: false,
      run_engine_sims: false,
      run_app_macos: true,
      run_blood_macos: false,
      run_blood_linux: false,
    }),
    'run_fast=true\nrun_engine_tests=false\nrun_engine_sims=false\nrun_app_macos=true\nrun_blood_macos=false\nrun_blood_linux=false\n',
  );
  assert.equal(parseCliArgs(['--event', 'push', '--base', '', '--head', 'abc']).base, '');

  withTempRepo(({ dir, commit }) => {
    const c0 = commit('chore: init', { 'README.md': 'v1\n' });
    const c1 = commit('feat(app): tweak UI', { 'app/Sources/View.swift': '// view\n' });
    const outPath = join(dir, 'github_output.txt');

    const res = spawnSync(
      process.execPath,
      [
        ROUTER_CLI,
        '--event',
        'pull_request',
        '--base',
        c0,
        '--head',
        c1,
        '--root',
        dir,
        '--github-output',
        outPath,
      ],
      { encoding: 'utf8' },
    );
    assert.equal(res.status, 0, res.stderr);
    assert.equal(
      readFileSync(outPath, 'utf8'),
      'run_fast=true\nrun_engine_tests=false\nrun_engine_sims=false\nrun_app_macos=true\nrun_blood_macos=false\nrun_blood_linux=false\n',
    );

    const forceRes = spawnSync(
      process.execPath,
      [
        ROUTER_CLI,
        '--event',
        'push',
        '--base',
        '',
        '--head',
        c1,
        '--root',
        dir,
        '--force-all',
        '--json',
      ],
      { encoding: 'utf8' },
    );
    assert.equal(forceRes.status, 0, forceRes.stderr);
    const parsed = JSON.parse(forceRes.stdout);
    assert.equal(parsed.run_fast, true);
    assert.equal(parsed.run_engine_tests, true);
    assert.equal(parsed.run_engine_sims, true);
    assert.equal(parsed.run_app_macos, true);
    assert.equal(parsed.run_blood_macos, true);
    assert.equal(parsed.run_blood_linux, true);
    assert.equal(parsed.reason, 'force-all');

    const badFlag = spawnSync(process.execPath, [ROUTER_CLI, '--bogus'], { encoding: 'utf8' });
    assert.equal(badFlag.status, 2);
  });
});

test('the scheduled and forced runs of CI rerun every check, taking no earlier verdict', () => {
  const workflow = readFileSync(join(REPO_ROOT, '.github/workflows/ci.yml'), 'utf8');
  const env = workflow.slice(workflow.indexOf('\nenv:\n'), workflow.indexOf('\nconcurrency:'));
  assert.match(env, /^ {2}RAVINE_NO_CACHE: \$\{\{ \(github\.event_name == 'schedule' \|\| inputs\.force_all == true\) && '1' \|\| '0' \}\}$/m);
});

test('the Blood cache key survives Metal mount changes and tracks the selected SDK', () => {
  const workflow = readFileSync(join(REPO_ROOT, '.github/workflows/ci.yml'), 'utf8');
  const step = workflow.split('      - name: Check Xcode and Metal\n')[1].split('        run: |\n')[1].split('      - name:')[0];
  const script = `
    sw_vers() { echo 26A; }
    xcodebuild() { echo Xcode-26; }
    xcrun() {
      case "$*" in
        'metal --version') echo "InstalledDir: /Volumes/$MOUNT/Metal";;
        '--sdk macosx --show-sdk-version') echo "$SDK";;
        *) return 1;;
      esac
    }
    ${step}`;
  withTempRepo(({ dir }) => {
    const key = (mount, sdk) => {
      const output = join(dir, `${mount}-${sdk}`);
      execFileSync('bash', ['-eo', 'pipefail', '-c', script], {
        env: { ...process.env, GITHUB_OUTPUT: output, MOUNT: mount, SDK: sdk },
      });
      return readFileSync(output, 'utf8').trim();
    };
    assert.equal(key('first', 26), key('second', 26));
    assert.notEqual(key('third', 26), key('third', 27));
  });
});

test('Check enforces both Blood jobs selected by a workflow change', () => {
  const file = '.github/workflows/ci.yml';
  const workflow = readFileSync(join(REPO_ROOT, file), 'utf8');
  const check = workflow.slice(workflow.indexOf('\n  check:\n'));
  const script = check.split('        run: |\n')[1];
  const run = (event, statuses = {}) => {
    const env = { DETECT_RESULT: 'success' };
    for (const [output, requested] of Object.entries(classifyChangedFiles([file], event))) {
      const job = output.slice(4).toUpperCase();
      env[output.toUpperCase()] = String(requested);
      env[`${job}_RESULT`] = requested ? 'success' : 'skipped';
    }
    return spawnSync('bash', ['-e', '-c', script], { env: { ...env, ...statuses } }).status;
  };
  for (const os of ['macos', 'linux']) {
    const job = `blood-${os}`;
    const output = `run_blood_${os}`;
    const result = `BLOOD_${os.toUpperCase()}_RESULT`;
    assert.ok(workflow.includes(`${output}: \${{ steps.route.outputs.${output} }}`));
    const steps = workflow.split(`\n  ${job}:\n`)[1].split('\n\n')[0];
    assert.ok(steps.includes(`if: \${{ needs.detect.outputs.${output} == 'true' }}`));
    const parts = Array.from(steps.matchAll(/tools\/ci\/check\.sh (blood-[a-z-]+)/g), match => match[1]);
    assert.deepEqual(parts, os === 'macos'
      ? ['blood-check', 'blood-refusals', 'blood-shim-tests', 'blood-tests', 'blood-app-bundle']
      : ['blood-linux-shim-tests']);
    assert.ok(check.match(/needs: \[(.*)\]/)[1].split(', ').includes(job));
    assert.ok(check.includes(`${result}: \${{ needs.${job}.result }}`));
    assert.ok(check.includes(`${output.toUpperCase()}: \${{ needs.detect.outputs.${output} }}`));
    for (const status of ['skipped', 'failure', 'cancelled']) {
      for (const event of ['pull_request', 'push']) {
        assert.equal(run(event, { [result]: status }), 1, `${event} ${job} ${status}`);
      }
    }
  }
  assert.equal(run('pull_request'), 0);
  assert.equal(run('push'), 0);
});

test('the local merge gate runs the Blood checks required by both CI jobs', () => {
  const config = readFileSync(join(REPO_ROOT, '.atelier/atelier.toml'), 'utf8');
  const steps = Array.from(config.matchAll(/^run = \["tools\/ci\/check\.sh", "([^"]+)"\]$/gm), m => m[1]);
  const workflow = readFileSync(join(REPO_ROOT, '.github/workflows/ci.yml'), 'utf8');
  const parts = new Set(Array.from(workflow.matchAll(/tools\/ci\/check\.sh (blood-[a-z-]+)/g), m => m[1]));
  assert.ok(parts.size > 0);
  for (const part of parts) assert.ok(steps.includes(part), `missing merge gate for ${part}`);
});
