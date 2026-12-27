#!/usr/bin/env bash
# Headless 2x Retina Metal visual regression suite for RavineBlood.
#
# Renders all 10 flagship screens in both Dark and Light (20 Metal offscreen PNGs) using
# bundled IBM Plex Sans/Mono fonts and custom Metal materials (`rv_raised`, `rv_recess`,
# `rv_ridge`), asserts strict layout & contrast lints (0 findings), verifies decoded PNG
# pixel invariants (2x Retina dimensions, non-blank variance, Dark < 60 / Light > 190 mean
# luminance, 0 magenta fallback pixels), and writes `<out-dir>/manifest.json`.
#
#   ui-blood/Scripts/visual-regression.sh --out-dir <dir> [--blood <path>]
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ui_blood="$(cd "$script_dir/.." && pwd -P)"
root="$(cd "$ui_blood/.." && pwd -P)"

die() {
  echo "visual-regression.sh: $*" >&2
  exit 1
}

usage() {
  echo "usage: ui-blood/Scripts/visual-regression.sh --out-dir <dir> [--blood <path>]" >&2
  exit 2
}

out_dir=""
blood_opt="${BLOOD:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir)
      [ $# -ge 2 ] || usage
      out_dir=$2
      shift 2
      ;;
    --blood)
      [ $# -ge 2 ] || usage
      blood_opt=$2
      shift 2
      ;;
    -h | --help)
      usage
      ;;
    *)
      echo "visual-regression.sh: unknown argument: $1" >&2
      usage
      ;;
  esac
done

[ -n "$out_dir" ] || die "--out-dir is required"
[ "$(uname -s)" = "Darwin" ] || die "headless Metal visual regression requires macOS (Darwin)"

# Verify pinned Blood manifest and resolve the pinned Blood compiler.
"$ui_blood/bump.sh" --check >/dev/null
pinned_ver="$(sed -n 's/^BLOOD_TOOLCHAIN_VERSION=//p' "$ui_blood/PIN")"
[ -n "$pinned_ver" ] || die "could not read BLOOD_TOOLCHAIN_VERSION from $ui_blood/PIN"

if [ -n "$blood_opt" ]; then
  blood="$("$root/tools/ci/install-blood.sh" --verify --compiler-only --blood "$blood_opt" --print-blood)"
elif blood_found="$("$root/tools/ci/install-blood.sh" --verify --compiler-only --print-blood 2>/dev/null)"; then
  blood="$blood_found"
else
  # Fallback to worktree-local pinned toolchain cache beside Linked worktrees if present.
  common_git="$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  main_root="$(dirname "$common_git")"
  wt_blood="$main_root/.worktrees/toolchain/blood-${pinned_ver}/blood"
  if [ -x "$wt_blood" ]; then
    blood="$("$root/tools/ci/install-blood.sh" --verify --compiler-only --blood "$wt_blood" --print-blood)"
  else
    die "Blood ${pinned_ver} compiler not found; pass --blood <path> or set BLOOD"
  fi
fi

# Ensure BOTH ui-blood/lib/libravine_client.a and ui-blood/lib/ravine_client.h are staged and
# up to date relative to engine/ sources before building the ephemeral package.
need_stage=0
if [ ! -f "$ui_blood/lib/libravine_client.a" ] || [ ! -f "$ui_blood/lib/ravine_client.h" ]; then
  need_stage=1
elif ! cmp -s "$root/engine/include/ravine_client.h" "$ui_blood/lib/ravine_client.h" 2>/dev/null; then
  need_stage=1
elif [ -n "$(find "$root/engine" \( -name '.zig-cache' -o -name 'zig-out' \) -prune -o -type f \
    \( -newer "$ui_blood/lib/libravine_client.a" -o -newer "$ui_blood/lib/ravine_client.h" \) \
    -print -quit 2>/dev/null || true)" ]; then
  need_stage=1
fi
if [ "$need_stage" -eq 1 ]; then
  RAVINE_SKIP_HELPER_CODESIGN=1 "$root/app/Scripts/build-engine-lib.sh" safe
  "$ui_blood/Scripts/build-blood-app.sh" --stage-only
fi
[ -f "$ui_blood/lib/libravine_client.a" ] || die "missing staged $ui_blood/lib/libravine_client.a"
[ -f "$ui_blood/lib/ravine_client.h" ] || die "missing staged $ui_blood/lib/ravine_client.h"

mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd -P)"

# Clear any stale manifest or numbered screen PNGs from a previous run so a failed build or
# partial render never leaves a stale `"verdict": "pass"` behind.
rm -f "$out_dir/manifest.json"
for stale_png in "$out_dir"/[0-9][0-9]-*.png; do
  if [ -e "$stale_png" ]; then
    rm -f "$stale_png"
  fi
done

work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-visual-regression.XXXXXX")"
work_q="$(printf '%q' "$work")"
trap "rm -rf $work_q" EXIT
trap "rm -rf $work_q; exit 130" INT
trap "rm -rf $work_q; exit 143" TERM

# Stage all 4 bundled fonts exclusively from ui-blood/resources/Fonts/ identically to build-blood-app.sh.
fonts_dir="$work/fonts"
mkdir -p "$fonts_dir"
for font_file in \
  ibm-plex-sans-400-normal.woff2 \
  ibm-plex-mono-400-normal.woff2 \
  ibm-plex-mono-500-normal.woff2 \
  ibm-plex-mono-400-italic.woff2 \
  OFL.txt; do
  [ -s "$ui_blood/resources/Fonts/$font_file" ] || die "missing font asset: $ui_blood/resources/Fonts/$font_file"
  cp "$ui_blood/resources/Fonts/$font_file" "$fonts_dir/$font_file"
done

# Stage an ephemeral package copy (regular files, never symlinks) that loads e2e/visual_golden.blood
# without altering ui-blood/package.blood.
copy_fast() {
  cp -c "$1" "$2" 2>/dev/null || cp "$1" "$2"
}

pkg="$work/pkg"
mkdir -p "$pkg/src" "$pkg/e2e" "$pkg/mac" "$pkg/lib"
copy_fast "$ui_blood/package.lock" "$pkg/package.lock"
for f in "$ui_blood"/mac/*; do
  if [ -f "$f" ]; then
    copy_fast "$f" "$pkg/mac/$(basename "$f")"
  fi
done
copy_fast "$ui_blood/lib/libravine_client.a" "$pkg/lib/libravine_client.a"
copy_fast "$ui_blood/lib/ravine_client.h" "$pkg/lib/ravine_client.h"
for f in "$ui_blood"/src/*.blood; do
  case "$f" in
    *_tests.blood) continue ;;
  esac
  copy_fast "$f" "$pkg/src/$(basename "$f")"
done
copy_fast "$ui_blood/e2e/visual_golden.blood" "$pkg/e2e/visual_golden.blood"

# Ephemeral root entry wiring WindowHost + MacShellApi.Live + Host so e2e/visual_golden.blood stays
# completely free of MacSys/extern references and passes ui-blood/refusals/check.sh without exemptions.
cat >"$pkg/e2e/visual_golden_entry.blood" <<'BLOOD_EOF'
namespace ravine.visual_golden_entry

pub fn main() -> u8 {
    provide { ui.WindowHost, ravine.presenter.MacSys, ravine.presenter.MacShellApi.Live, std.sys.Host } {
        ravine.visual_golden.run()
    }
}
BLOOD_EOF

# Derive package.blood for the ephemeral build (entry = ravine.visual_golden_entry,
# caps = [.Fs, .Env, .Stdio, .Clock, .Process], no unloaded globs since refusals/ is not copied).
perl -0777 -e '
  local $/;
  my $text = <>;
  my $n_entry = ($text =~ s{entry:\s*"ravine\.main"}{entry: "ravine.visual_golden_entry"}g);
  my $n_caps = ($text =~ s{caps:\s*\[\.Fs\]}{caps: [.Fs, .Env, .Stdio, .Clock, .Process]}g);
  my $n_unloaded = ($text =~ s{^[ \t]*unloaded:\s*\[[^\]]*\]\r?\n}{}mg);
  die "visual-regression.sh: package.blood rewrite mismatch (entry=$n_entry, caps=$n_caps, unloaded=$n_unloaded)\n"
    unless $n_entry == 1 && $n_caps == 1 && $n_unloaded == 1;
  print $text;
' "$ui_blood/package.blood" >"$pkg/package.blood"

echo "visual-regression: building headless Metal golden renderer..."
bin="$work/visual_golden"
build_env=()
fork_commit="$(sed -n 's/^BLOOD_FORK_COMMIT=//p' "$ui_blood/PIN")"
fork_repo="$(sed -n 's/^BLOOD_FORK_REPO=//p' "$ui_blood/PIN")"
fork_src=""
if [ -n "${BLOOD_FORK_SRC:-}" ]; then
  fork_src="$BLOOD_FORK_SRC"
else
  cached_fork="${RUNNER_TOOL_CACHE:-$HOME/.cache/ravine-tools}/blood-fork-${fork_commit}"
  if [ -d "$cached_fork" ]; then
    fork_src="$cached_fork"
  fi
fi
if [ -n "$fork_src" ]; then
  [ -d "$fork_src" ] || die "BLOOD_FORK_SRC directory does not exist: $fork_src"
  [ -f "$fork_src/std/package.blood" ] || die "Blood fork checkout $fork_src is missing std/package.blood"
  git -C "$fork_src" rev-parse --verify --quiet "${fork_commit}^{commit}" >/dev/null ||
    die "Blood fork checkout $fork_src does not contain pinned commit $fork_commit"
  if [ -z "${BLOOD_STD_STORE:-}" ] || [ "${BLOOD_STD_STORE:-}" = "0" ]; then
    mkdir -p "$work/std-src"
    git -C "$fork_src" archive "$fork_commit" std package.blood | tar -x -C "$work/std-src"
    printf 'Workspace { members: ["std"] }\n' > "$work/std-src/workspace.blood"
    (cd "$work/std-src" && BLOOD_DAEMON=0 BLOOD_STD_STORE=0 "$blood" --db "$work/std-db" build --std-store "$work/std-store")
    [ -s "$work/std-store/sysroot.k2" ] || die "failed to seal std-store from $fork_src ($fork_commit)"
    build_env+=("BLOOD_STD_STORE=$work/std-store")
  fi
  if [ -z "${BLOOD_PKG_CACHE:-}" ] && [ "$fork_repo" = "amontlabs/blood" ]; then
    mirror="$work/pkg-cache/git/eaaefa0061e05090a4a10290019013a1621ffbc69f98b12605c83dfe35514186.git"
    mkdir -p "$work/pkg-cache/git"
    git clone --bare --quiet "$fork_src" "$mirror"
    git -C "$mirror" remote set-url origin "https://github.com/$fork_repo.git"
    (cd "$pkg" && BLOOD_DAEMON=0 BLOOD_PKG_CACHE="$work/pkg-cache" "$blood" --color never pkg fetch --offline >/dev/null)
    build_env+=("BLOOD_PKG_CACHE=$work/pkg-cache")
  fi
fi
(cd "$pkg" && env BLOOD_DAEMON=0 ${build_env[@]+"${build_env[@]}"} "$blood" --db "$work/db" --color never build ravine.visual_golden_entry --release -o "$bin")

report_jsonl="$work/blood-frames.jsonl"
echo "visual-regression: rendering 20 2x Retina frames (10 screens x Dark/Light) -> $out_dir"
RAVINE_VISUAL_OUT_DIR="$out_dir" \
RAVINE_VISUAL_FONTS_DIR="$fonts_dir" \
RAVINE_VISUAL_REPORT_PATH="$report_jsonl" \
  "$bin"

echo "visual-regression: verifying decoded PNG invariants & writing manifest.json..."
node - "$out_dir" "$report_jsonl" <<'EOF'
import { createHash } from 'node:crypto';
import { readFileSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { inflateSync } from 'node:zlib';

const [outDir, reportPath] = process.argv.slice(2);
const lines = readFileSync(reportPath, 'utf8').trim().split('\n').filter(Boolean);
if (lines.length !== 20) {
  throw new Error(`expected 20 rendered frames in report, got ${lines.length}`);
}

const PNG_SIG = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

function paeth(a, b, c) {
  const p = a + b - c;
  const pa = Math.abs(p - a);
  const pb = Math.abs(p - b);
  const pc = Math.abs(p - c);
  if (pa <= pb && pa <= pc) return a;
  if (pb <= pc) return b;
  return c;
}

function decodePngRgba(buf) {
  if (buf.length < 33 || !buf.subarray(0, 8).equals(PNG_SIG)) {
    throw new Error('invalid PNG signature');
  }
  let pos = 8;
  let width = 0;
  let height = 0;
  let bitDepth = 0;
  let colorType = 0;
  const idatChunks = [];
  let sawIhdr = false;
  let sawIend = false;

  while (pos + 12 <= buf.length) {
    const len = buf.readUInt32BE(pos);
    const type = buf.subarray(pos + 4, pos + 8).toString('ascii');
    const dataStart = pos + 8;
    const dataEnd = dataStart + len;
    if (dataEnd + 4 > buf.length) throw new Error(`truncated PNG chunk ${type}`);
    const data = buf.subarray(dataStart, dataEnd);
    if (type === 'IHDR') {
      if (len !== 13) throw new Error(`bad IHDR length ${len}`);
      width = data.readUInt32BE(0);
      height = data.readUInt32BE(4);
      bitDepth = data[8];
      colorType = data[9];
      const compression = data[10];
      const filter = data[11];
      const interlace = data[12];
      if (bitDepth !== 8 || colorType !== 6 || compression !== 0 || filter !== 0 || interlace !== 0) {
        throw new Error(`unsupported PNG format depth=${bitDepth} color=${colorType} interlace=${interlace}`);
      }
      sawIhdr = true;
    } else if (type === 'IDAT') {
      idatChunks.push(data);
    } else if (type === 'IEND') {
      sawIend = true;
      break;
    }
    pos = dataEnd + 4;
  }
  if (!sawIhdr || !sawIend || idatChunks.length === 0) {
    throw new Error('incomplete PNG structure');
  }

  const inflated = inflateSync(Buffer.concat(idatChunks));
  const bpp = 4;
  const stride = width * bpp;
  const expectedLen = height * (stride + 1);
  if (inflated.length !== expectedLen) {
    throw new Error(`inflated PNG byte length ${inflated.length} != expected ${expectedLen}`);
  }

  const prev = new Uint8Array(stride);
  const curr = new Uint8Array(stride);
  let sum = 0;
  let sumSq = 0;
  let magentaPixels = 0;
  let transparentPixels = 0;

  for (let y = 0; y < height; y += 1) {
    const rowOff = y * (stride + 1);
    const filter = inflated[rowOff];
    for (let x = 0; x < stride; x += 1) {
      const raw = inflated[rowOff + 1 + x];
      const a = x >= bpp ? curr[x - bpp] : 0;
      const b = prev[x];
      const c = x >= bpp ? prev[x - bpp] : 0;
      let val = raw;
      if (filter === 0) val = raw;
      else if (filter === 1) val = (raw + a) & 0xff;
      else if (filter === 2) val = (raw + b) & 0xff;
      else if (filter === 3) val = (raw + ((a + b) >> 1)) & 0xff;
      else if (filter === 4) val = (raw + paeth(a, b, c)) & 0xff;
      else throw new Error(`unknown PNG filter ${filter} at row ${y}`);
      curr[x] = val;
    }
    for (let p = 0; p < stride; p += 4) {
      const r = curr[p];
      const g = curr[p + 1];
      const b = curr[p + 2];
      const a = curr[p + 3];
      if (a === 0) transparentPixels += 1;
      if (r >= 250 && g <= 5 && b >= 250) magentaPixels += 1;
      const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      sum += lum;
      sumSq += lum * lum;
    }
    prev.set(curr);
  }

  const n = width * height;
  const meanLuminance = sum / n;
  const variance = Math.max(0, sumSq / n - meanLuminance * meanLuminance);
  const stdLuminance = Math.sqrt(variance);
  return { width, height, meanLuminance, stdLuminance, magentaPixels, transparentPixels };
}

const frames = [];
const errors = [];

for (const line of lines) {
  const rec = JSON.parse(line);
  const fullPath = join(outDir, rec.file);
  const rawBytes = readFileSync(fullPath);
  const sha256 = createHash('sha256').update(rawBytes).digest('hex');
  const fileBytes = statSync(fullPath).size;
  const decoded = decodePngRgba(rawBytes);

  const wantW = rec.logical_w * 2;
  const wantH = rec.logical_h * 2;
  const checks = [];
  if (rec.layout_findings !== 0) checks.push(`layout_findings=${rec.layout_findings}`);
  if (rec.contrast_findings !== 0) checks.push(`contrast_findings=${rec.contrast_findings}`);
  if (decoded.width !== wantW || decoded.height !== wantH) {
    checks.push(`png_dims=${decoded.width}x${decoded.height} != ${wantW}x${wantH}`);
  }
  if (!Number.isFinite(decoded.meanLuminance) || !Number.isFinite(decoded.stdLuminance)) {
    checks.push('non-finite luminance stats');
  }
  if (rec.theme === 'dark' && !(decoded.meanLuminance < 60)) {
    checks.push(`dark_mean_luminance=${decoded.meanLuminance.toFixed(2)} >= 60`);
  }
  if (rec.theme === 'light' && !(decoded.meanLuminance > 190)) {
    checks.push(`light_mean_luminance=${decoded.meanLuminance.toFixed(2)} <= 190`);
  }
  if (!(decoded.stdLuminance > 5)) {
    checks.push(`std_luminance=${decoded.stdLuminance.toFixed(2)} <= 5`);
  }
  if (decoded.magentaPixels !== 0) checks.push(`magenta_pixels=${decoded.magentaPixels}`);
  if (decoded.transparentPixels !== 0) checks.push(`transparent_pixels=${decoded.transparentPixels}`);
  if (Math.abs(decoded.meanLuminance - rec.mean_luminance) > 1.5) {
    checks.push(`png_vs_metal_lum_delta=${Math.abs(decoded.meanLuminance - rec.mean_luminance).toFixed(2)}`);
  }

  const verdict = checks.length === 0 ? 'pass' : 'fail';
  if (checks.length > 0) errors.push(`${rec.id}: ${checks.join(', ')}`);

  frames.push({
    id: rec.id,
    screen: rec.screen,
    theme: rec.theme,
    file: rec.file,
    sha256,
    bytes: fileBytes,
    logical_width: rec.logical_w,
    logical_height: rec.logical_h,
    pixel_width: decoded.width,
    pixel_height: decoded.height,
    scale: rec.scale,
    fonts_registered: rec.fonts_registered,
    materials_registered: rec.materials_registered,
    layout_findings: rec.layout_findings,
    contrast_findings: rec.contrast_findings,
    mean_luminance: Number(decoded.meanLuminance.toFixed(2)),
    std_luminance: Number(decoded.stdLuminance.toFixed(2)),
    magenta_pixels: decoded.magentaPixels,
    transparent_pixels: decoded.transparentPixels,
    verdict,
  });
}

// Verify distinct Dark vs Light contrast per screen.
const byScreen = new Map();
for (const f of frames) {
  const pair = byScreen.get(f.screen) ?? {};
  pair[f.theme] = f;
  byScreen.set(f.screen, pair);
}
if (byScreen.size !== 10) errors.push(`expected 10 distinct screens, got ${byScreen.size}`);
for (const [screen, pair] of byScreen) {
  if (!pair.dark || !pair.light) {
    errors.push(`${screen}: missing dark or light frame`);
    continue;
  }
  if (pair.light.mean_luminance - pair.dark.mean_luminance < 130) {
    errors.push(`${screen}: insufficient dark/light separation (dark=${pair.dark.mean_luminance}, light=${pair.light.mean_luminance})`);
  }
}

const manifest = {
  schema_version: 1,
  renderer: 'blood-metal-headless-2x',
  screens: byScreen.size,
  frames_total: frames.length,
  frames_passed: frames.filter((f) => f.verdict === 'pass').length,
  layout_findings_total: frames.reduce((s, f) => s + f.layout_findings, 0),
  contrast_findings_total: frames.reduce((s, f) => s + f.contrast_findings, 0),
  verdict: errors.length === 0 ? 'pass' : 'fail',
  frames,
};

writeFileSync(join(outDir, 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n', 'utf8');
if (errors.length > 0) {
  for (const e of errors) process.stderr.write(`FAIL ${e}\n`);
  process.exit(1);
}
process.stdout.write(
  `visual-regression: ${manifest.frames_passed}/${manifest.frames_total} frames passed `
  + `(${manifest.screens} screens x Dark/Light, 0 layout lint, 0 contrast lint) -> ${join(outDir, 'manifest.json')}\n`,
);
EOF
