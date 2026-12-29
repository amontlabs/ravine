#!/usr/bin/env bash
# Headless 2x Retina Metal visual regression suite for RavineBlood.
#
# Renders all 18 flagship screens in both Dark and Light (36 Metal offscreen PNGs) using
# bundled IBM Plex Sans/Mono fonts and custom Metal materials (`rv_raised`, `rv_recess`,
# `rv_ridge`), asserts strict layout & contrast lints (0 findings), verifies decoded PNG
# pixel invariants (2x Retina dimensions, non-blank variance, Dark < 60 / Light > 190 mean
# luminance, 0 magenta fallback pixels), compares every frame's 16x10 spatial RGB + edge-density
# grid and 16-bin luminance histogram against `ui-blood/e2e/visual_baseline.json` (or updates
# it with `--update-baseline`), and writes `<out-dir>/manifest.json`.
#
#   ui-blood/Scripts/visual-regression.sh [--out-dir <dir>] [--blood <path>] [--screen <slug>]
#                                         [--update-baseline] [--baseline <path>]
set -euo pipefail
unset CDPATH

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ui_blood="$(cd "$script_dir/.." && pwd -P)"
root="$(cd "$ui_blood/.." && pwd -P)"

die() {
  echo "visual-regression.sh: $*" >&2
  exit 1
}

usage() {
  echo "usage: ui-blood/Scripts/visual-regression.sh [--out-dir <dir>] [--blood <path>] [--screen <slug>] [--update-baseline] [--baseline <path>]" >&2
  exit 2
}

out_dir=""
blood_opt="${BLOOD:-}"
screen_filter=""
update_baseline=0
baseline_path="$ui_blood/e2e/visual_baseline.json"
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
    --screen)
      [ $# -ge 2 ] && [ -n "$2" ] || usage
      screen_filter=$2
      shift 2
      ;;
    --update-baseline)
      update_baseline=1
      shift
      ;;
    --baseline)
      [ $# -ge 2 ] || usage
      baseline_path=$2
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

if [ "$update_baseline" -eq 1 ] && [ -n "$screen_filter" ]; then
  echo "visual-regression.sh: --update-baseline cannot be combined with --screen (full 36-frame run is required to update baseline)" >&2
  exit 2
fi

[ "$(uname -s)" = "Darwin" ] || die "headless Metal visual regression requires macOS (Darwin)"

# A caller's output directory may contain other numbered images.
all_screens=(
  01-overview 02-workspace-record 03-workspace-diff 04-workspace-network
  05-workspace-traffic 06-jumpto 07-boundary-dock 08-secrets-dock 09-new-computer
  10-deck 11-extensions-inspector 12-servers-wizard 13-settings 14-quit-confirm
  15-switcher 16-import-panel 17-disconnected-empty 18-error-waiting-ask
)
if [ -n "$screen_filter" ]; then
  screens=()
  for screen in "${all_screens[@]}"; do
    if [[ "$screen" == *"$screen_filter"* ]]; then
      screens+=("$screen")
    fi
  done
  if [ "${#screens[@]}" -eq 0 ]; then
    echo "visual-regression.sh: --screen '$screen_filter' matched 0 screens; valid screens: ${all_screens[*]}" >&2
    exit 2
  fi
else
  screens=("${all_screens[@]}")
fi

if [ -z "$out_dir" ]; then
  out_dir="$(mktemp -d "${TMPDIR:-/tmp}/ravine-visual-regression.XXXXXX")"
fi

mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd -P)"
echo "out_dir=$out_dir"

rm -f "$out_dir/manifest.json"
for screen in "${screens[@]}"; do
  rm -f "$out_dir/$screen-dark.png" "$out_dir/$screen-light.png"
done

work="$(mktemp -d "${TMPDIR:-/tmp}/ravine-blood-visual-regression.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"$ui_blood/bump.sh" --check >/dev/null
blood="$(BLOOD="$blood_opt" "$root/tools/ci/install-blood.sh" --prepare "$work" --print-blood)"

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
  zig_bin="${ZIG:-}"
  if [ -z "$zig_bin" ] && ! command -v zig >/dev/null 2>&1 && [ -x "$HOME/.zvm/bin/zig" ]; then
    zig_bin="$HOME/.zvm/bin/zig"
  fi
  if [ -n "$zig_bin" ]; then
    RAVINE_SKIP_HELPER_CODESIGN=1 ZIG="$zig_bin" "$root/app/Scripts/build-engine-lib.sh" safe
    ZIG="$zig_bin" "$ui_blood/Scripts/build-blood-app.sh" --stage-only
  else
    RAVINE_SKIP_HELPER_CODESIGN=1 "$root/app/Scripts/build-engine-lib.sh" safe
    "$ui_blood/Scripts/build-blood-app.sh" --stage-only
  fi
fi
[ -f "$ui_blood/lib/libravine_client.a" ] || die "missing staged $ui_blood/lib/libravine_client.a"
[ -f "$ui_blood/lib/ravine_client.h" ] || die "missing staged $ui_blood/lib/ravine_client.h"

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
(
  cd "$pkg"
  export BLOOD_DAEMON=0 BLOOD_STD_STORE="$work/std-store" BLOOD_PKG_CACHE="$work/pkg-cache"
  "$blood" --db "$work/db" --color never build ravine.visual_golden_entry --release -o "$bin"
)

report_jsonl="$work/blood-frames.jsonl"
expected_frames=$((${#screens[@]} * 2))
total_baseline_frames=$((${#all_screens[@]} * 2))
if [ -n "$screen_filter" ]; then
  echo "visual-regression: rendering $expected_frames 2x Retina frames (${#screens[@]} screen(s) matching '$screen_filter' x Dark/Light) -> $out_dir"
else
  echo "visual-regression: rendering $expected_frames 2x Retina frames (${#screens[@]} screens x Dark/Light) -> $out_dir"
fi
RAVINE_VISUAL_OUT_DIR="$out_dir" \
RAVINE_VISUAL_FONTS_DIR="$fonts_dir" \
RAVINE_VISUAL_REPORT_PATH="$report_jsonl" \
RAVINE_VISUAL_SCREEN_FILTER="$screen_filter" \
  "$bin"

node_bin="$(command -v node || true)"
if [ -z "$node_bin" ] && [ -x "$HOME/.local/bin/node" ]; then
  node_bin="$HOME/.local/bin/node"
fi
[ -n "$node_bin" ] || die "node not found on PATH or $HOME/.local/bin/node"

echo "visual-regression: verifying decoded PNG invariants, golden baseline & writing manifest.json..."
"$node_bin" - "$out_dir" "$report_jsonl" "$baseline_path" "$update_baseline" "$screen_filter" "$total_baseline_frames" "${screens[@]}" <<'EOF'
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { inflateSync } from 'node:zlib';

const [outDir, reportPath, baselinePath, updateBaselineArg, screenFilter, totalBaselineFramesArg, ...screens] = process.argv.slice(2);
const updateBaseline = updateBaselineArg === '1';
const isFiltered = Boolean(screenFilter);
const TOTAL_BASELINE_FRAMES = Number.parseInt(totalBaselineFramesArg, 10);
const EXPECTED_SCREENS = screens.length;
const EXPECTED_FRAMES = EXPECTED_SCREENS * 2;
const GRID_COLS = 16;
const GRID_ROWS = 10;
const GRID_CELLS = GRID_COLS * GRID_ROWS;
const HIST_BINS = 16;
const EDGE_GRADIENT_THRESHOLD = 16;

// Deterministic perceptual tolerances against visual_baseline.json.
const TOL = {
  meanLum: 2.5,
  stdLum: 2.5,
  cellRgbBad: 8,
  cellRgbMax: 10,
  cellRgbMean: 2.5,
  maxBadCells: 4,
  chromaMax: 3,
  edgeDensity: 1,
  edgeMean: 1.5,
  edgeMax: 6,
  histL1: 60,
};

const lines = readFileSync(reportPath, 'utf8').trim().split('\n').filter(Boolean);
if (lines.length !== EXPECTED_FRAMES) {
  throw new Error(`expected ${EXPECTED_FRAMES} rendered frames in report, got ${lines.length}`);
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

function decodePngSignature(buf) {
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
  const prevLumRow = new Float32Array(width);
  const currLumRow = new Float32Array(width);

  const cellR = new Float64Array(GRID_CELLS);
  const cellG = new Float64Array(GRID_CELLS);
  const cellB = new Float64Array(GRID_CELLS);
  const cellEdge = new Float64Array(GRID_CELLS);
  const cellCount = new Uint32Array(GRID_CELLS);
  const histCounts = new Uint32Array(HIST_BINS);

  const gxOf = new Uint16Array(width);
  for (let x = 0; x < width; x += 1) {
    gxOf[x] = Math.min(GRID_COLS - 1, Math.floor((x * GRID_COLS) / width));
  }

  let sum = 0;
  let sumSq = 0;
  let magentaPixels = 0;
  let transparentPixels = 0;
  let totalEdgePixels = 0;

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

    const gy = Math.min(GRID_ROWS - 1, Math.floor((y * GRID_ROWS) / height));
    const gyBase = gy * GRID_COLS;
    for (let x = 0, p = 0; x < width; x += 1, p += 4) {
      const r = curr[p];
      const g = curr[p + 1];
      const b = curr[p + 2];
      const a = curr[p + 3];
      if (a === 0) transparentPixels += 1;
      if (r >= 250 && g <= 5 && b >= 250) magentaPixels += 1;
      const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      currLumRow[x] = lum;
      sum += lum;
      sumSq += lum * lum;
      const bin = Math.min(HIST_BINS - 1, Math.floor(lum / 16));
      histCounts[bin] += 1;

      const cellIdx = gyBase + gxOf[x];
      cellR[cellIdx] += r;
      cellG[cellIdx] += g;
      cellB[cellIdx] += b;
      cellCount[cellIdx] += 1;

      let grad = 0;
      if (x > 0) grad += Math.abs(lum - currLumRow[x - 1]);
      if (y > 0) grad += Math.abs(lum - prevLumRow[x]);
      if (grad >= EDGE_GRADIENT_THRESHOLD) {
        cellEdge[cellIdx] += 1;
        totalEdgePixels += 1;
      }
    }
    prev.set(curr);
    prevLumRow.set(currLumRow);
  }

  const n = width * height;
  const meanLuminance = sum / n;
  const variance = Math.max(0, sumSq / n - meanLuminance * meanLuminance);
  const stdLuminance = Math.sqrt(variance);

  const gridR = new Array(GRID_CELLS);
  const gridG = new Array(GRID_CELLS);
  const gridB = new Array(GRID_CELLS);
  const gridEdge = new Array(GRID_CELLS);
  for (let i = 0; i < GRID_CELLS; i += 1) {
    const cnt = cellCount[i] || 1;
    gridR[i] = Math.round(cellR[i] / cnt);
    gridG[i] = Math.round(cellG[i] / cnt);
    gridB[i] = Math.round(cellB[i] / cnt);
    gridEdge[i] = Math.round((cellEdge[i] * 1000) / cnt);
  }
  const lumHist = new Array(HIST_BINS);
  for (let b = 0; b < HIST_BINS; b += 1) {
    lumHist[b] = Math.round((histCounts[b] * 1000) / n);
  }
  const edgeDensity = Math.round((totalEdgePixels * 1000) / n);

  return {
    width,
    height,
    meanLuminance,
    stdLuminance,
    magentaPixels,
    transparentPixels,
    edgeDensity,
    lumHist,
    gridR,
    gridG,
    gridB,
    gridEdge,
  };
}

function compareAgainstBaseline(frame, sig, base) {
  const diffs = [];
  for (const key of ['mean_luminance', 'std_luminance', 'edge_density']) {
    if (!Number.isFinite(base[key])) diffs.push(`${key} must be a finite number`);
  }
  for (const key of ['grid_r', 'grid_g', 'grid_b', 'grid_edge', 'lum_hist']) {
    const size = key === 'lum_hist' ? HIST_BINS : GRID_CELLS;
    const values = base[key];
    if (!Array.isArray(values) || values.length !== size || !values.every(Number.isFinite)) {
      diffs.push(`${key} must contain ${size} finite numbers`);
    }
  }
  if (diffs.length) return { diffs };
  if (frame.pixel_width !== base.pixel_width || frame.pixel_height !== base.pixel_height) {
    diffs.push(`dims ${frame.pixel_width}x${frame.pixel_height} != baseline ${base.pixel_width}x${base.pixel_height}`);
  }
  const lumDelta = Math.abs(frame.mean_luminance - base.mean_luminance);
  if (lumDelta > TOL.meanLum) {
    diffs.push(`mean_lum ${frame.mean_luminance} vs ${base.mean_luminance} (delta=${lumDelta.toFixed(2)} > ${TOL.meanLum})`);
  }
  const stdDelta = Math.abs(frame.std_luminance - base.std_luminance);
  if (stdDelta > TOL.stdLum) {
    diffs.push(`std_lum ${frame.std_luminance} vs ${base.std_luminance} (delta=${stdDelta.toFixed(2)} > ${TOL.stdLum})`);
  }

  const densityDelta = Math.abs(sig.edgeDensity - base.edge_density);
  if (densityDelta > TOL.edgeDensity) {
    diffs.push(`edge_density_delta=${densityDelta} > ${TOL.edgeDensity}`);
  }
  const chroma = (r, g, b) => Math.max(r, g, b) - Math.min(r, g, b);
  let maxChroma = 0;
  let maxChromaCell = -1;
  let sumRgb = 0;
  let maxRgb = 0;
  let maxRgbCell = -1;
  let badCells = 0;
  let sumEdge = 0;
  let maxEdge = 0;
  let maxEdgeCell = -1;
  for (let i = 0; i < GRID_CELLS; i += 1) {
    const dr = Math.abs(sig.gridR[i] - base.grid_r[i]);
    const dg = Math.abs(sig.gridG[i] - base.grid_g[i]);
    const db = Math.abs(sig.gridB[i] - base.grid_b[i]);
    const dc = Math.abs(chroma(sig.gridR[i], sig.gridG[i], sig.gridB[i])
      - chroma(base.grid_r[i], base.grid_g[i], base.grid_b[i]));
    if (dc > maxChroma) {
      maxChroma = dc;
      maxChromaCell = i;
    }
    const cellDelta = Math.max(dr, dg, db);
    sumRgb += (dr + dg + db) / 3;
    if (cellDelta > maxRgb) {
      maxRgb = cellDelta;
      maxRgbCell = i;
    }
    if (cellDelta > TOL.cellRgbBad) badCells += 1;

    const de = Math.abs(sig.gridEdge[i] - base.grid_edge[i]);
    sumEdge += de;
    if (de > maxEdge) {
      maxEdge = de;
      maxEdgeCell = i;
    }
  }
  const meanRgb = sumRgb / GRID_CELLS;
  const meanEdge = sumEdge / GRID_CELLS;
  if (maxChroma > TOL.chromaMax) {
    diffs.push(`grid_chroma_max=${maxChroma}@cell ${maxChromaCell} > ${TOL.chromaMax}`);
  }
  if (meanRgb > TOL.cellRgbMean) {
    diffs.push(`grid_rgb_mean=${meanRgb.toFixed(2)} > ${TOL.cellRgbMean}`);
  }
  if (maxRgb > TOL.cellRgbMax) {
    const cx = maxRgbCell % GRID_COLS;
    const cy = Math.floor(maxRgbCell / GRID_COLS);
    diffs.push(`grid_rgb_max=${maxRgb}@(${cx},${cy}) > ${TOL.cellRgbMax}`);
  }
  if (badCells > TOL.maxBadCells) {
    diffs.push(`grid_bad_cells=${badCells} > ${TOL.maxBadCells}`);
  }
  if (meanEdge > TOL.edgeMean) {
    diffs.push(`grid_edge_mean=${meanEdge.toFixed(1)} > ${TOL.edgeMean}`);
  }
  if (maxEdge > TOL.edgeMax) {
    const cx = maxEdgeCell % GRID_COLS;
    const cy = Math.floor(maxEdgeCell / GRID_COLS);
    diffs.push(`grid_edge_max=${maxEdge}@(${cx},${cy}) > ${TOL.edgeMax}`);
  }

  let histL1 = 0;
  for (let b = 0; b < HIST_BINS; b += 1) {
    histL1 += Math.abs(sig.lumHist[b] - base.lum_hist[b]);
  }
  if (histL1 > TOL.histL1) {
    diffs.push(`lum_hist_l1=${histL1} > ${TOL.histL1}`);
  }

  const metrics = {
    mean_rgb_delta: Number(meanRgb.toFixed(2)),
    max_rgb_delta: maxRgb,
    max_chroma_delta: maxChroma,
    edge_density_delta: densityDelta,
    bad_cells: badCells,
    mean_edge_delta: Number(meanEdge.toFixed(2)),
    max_edge_delta: maxEdge,
    hist_l1: histL1,
  };
  if (!Object.values(metrics).every(Number.isFinite)) {
    diffs.push('non-finite comparison metrics');
    return { diffs };
  }
  return { diffs, metrics };
}

function formatBaselineJson(obj) {
  // Compact single-line arrays for grid_* / lum_hist while keeping object keys readable & diff-friendly.
  return JSON.stringify(obj, null, 2).replace(
    /\[\n\s+((?:-?\d+,\n\s+)*-?\d+)\n\s+\]/g,
    (_, inner) => `[${inner.replace(/\s+/g, '')}]`,
  ) + '\n';
}

const frames = [];
const signatures = new Map();
const errors = [];

for (const line of lines) {
  const rec = JSON.parse(line);
  if (!screens.includes(rec.screen) || !['dark', 'light'].includes(rec.theme)
      || rec.id !== `${rec.screen}-${rec.theme}` || rec.file !== `${rec.id}.png`) {
    throw new Error(`unexpected frame in renderer report: ${rec.id} (${rec.file})`);
  }
  const fullPath = join(outDir, rec.file);
  const rawBytes = readFileSync(fullPath);
  const sha256 = createHash('sha256').update(rawBytes).digest('hex');
  const fileBytes = statSync(fullPath).size;
  const decoded = decodePngSignature(rawBytes);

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

  const frameObj = {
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
    edge_density: decoded.edgeDensity,
    magenta_pixels: decoded.magentaPixels,
    transparent_pixels: decoded.transparentPixels,
    verdict,
  };
  frames.push(frameObj);
  signatures.set(rec.id, decoded);
}

// Verify distinct Dark vs Light contrast per screen.
const byScreen = new Map();
for (const f of frames) {
  const pair = byScreen.get(f.screen) ?? {};
  pair[f.theme] = f;
  byScreen.set(f.screen, pair);
}
if (byScreen.size !== EXPECTED_SCREENS) {
  errors.push(`expected ${EXPECTED_SCREENS} distinct screens, got ${byScreen.size}`);
}
for (const [screen, pair] of byScreen) {
  if (!pair.dark || !pair.light) {
    errors.push(`${screen}: missing dark or light frame`);
    continue;
  }
  if (pair.light.mean_luminance - pair.dark.mean_luminance < 130) {
    errors.push(`${screen}: insufficient dark/light separation (dark=${pair.dark.mean_luminance}, light=${pair.light.mean_luminance})`);
  }
}

let baselineMode = updateBaseline ? 'updated' : 'compared';
if (updateBaseline) {
  if (errors.length === 0) {
    const baseline = {
      schema_version: 2,
      renderer: 'blood-metal-headless-2x',
      grid_cols: GRID_COLS,
      grid_rows: GRID_ROWS,
      hist_bins: HIST_BINS,
      edge_threshold: EDGE_GRADIENT_THRESHOLD,
      screens: byScreen.size,
      frames_total: frames.length,
      frames: frames
        .slice()
        .sort((a, b) => a.id.localeCompare(b.id))
        .map((f) => {
          const sig = signatures.get(f.id);
          return {
            id: f.id,
            screen: f.screen,
            theme: f.theme,
            logical_width: f.logical_width,
            logical_height: f.logical_height,
            pixel_width: f.pixel_width,
            pixel_height: f.pixel_height,
            layout_findings: f.layout_findings,
            contrast_findings: f.contrast_findings,
            mean_luminance: f.mean_luminance,
            std_luminance: f.std_luminance,
            edge_density: sig.edgeDensity,
            lum_hist: sig.lumHist,
            grid_r: sig.gridR,
            grid_g: sig.gridG,
            grid_b: sig.gridB,
            grid_edge: sig.gridEdge,
          };
        }),
    };
    const tmpPath = `${baselinePath}.tmp.${process.pid}`;
    writeFileSync(tmpPath, formatBaselineJson(baseline), 'utf8');
    renameSync(tmpPath, baselinePath);
    process.stdout.write(`visual-regression: updated baseline (${frames.length} frames) -> ${baselinePath}\n`);
  }
} else {
  if (!existsSync(baselinePath)) {
    errors.push(`missing golden baseline ${baselinePath} (run with --update-baseline to generate)`);
  } else {
    const baseline = JSON.parse(readFileSync(baselinePath, 'utf8'));
    if (baseline.schema_version !== 2 || baseline.grid_cols !== GRID_COLS || baseline.grid_rows !== GRID_ROWS
        || baseline.hist_bins !== HIST_BINS || baseline.edge_threshold !== EDGE_GRADIENT_THRESHOLD
        || !Array.isArray(baseline.frames) || baseline.frames.length !== TOTAL_BASELINE_FRAMES) {
      errors.push(`incompatible baseline schema in ${baselinePath}`);
    } else {
      const baseById = new Map(baseline.frames.map((b) => [b.id, b]));
      for (const f of frames) {
        const base = baseById.get(f.id);
        if (!base) {
          f.verdict = 'fail';
          errors.push(`${f.id}: missing from baseline ${baselinePath}`);
          continue;
        }
        baseById.delete(f.id);
        const cmp = compareAgainstBaseline(f, signatures.get(f.id), base);
        f.baseline = cmp.metrics;
        if (cmp.diffs.length > 0) {
          f.verdict = 'fail';
          errors.push(`${f.id} [baseline mismatch]: ${cmp.diffs.join(', ')}`);
        }
      }
      if (!isFiltered) {
        for (const leftoverId of baseById.keys()) {
          errors.push(`baseline frame ${leftoverId} was not rendered`);
        }
      }
    }
  }
}

const manifest = {
  schema_version: 2,
  renderer: 'blood-metal-headless-2x',
  baseline_mode: baselineMode,
  baseline_path: baselinePath,
  screen_filter: screenFilter || null,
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
  process.exitCode = 1;
} else {
  process.stdout.write(
    `visual-regression: ${manifest.frames_passed}/${manifest.frames_total} frames passed `
    + `(${manifest.screens} screens x Dark/Light, 0 layout lint, 0 contrast lint, baseline ${baselineMode}) -> ${join(outDir, 'manifest.json')}\n`,
  );
}
EOF
