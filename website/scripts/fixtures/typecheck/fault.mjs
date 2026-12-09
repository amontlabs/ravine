// Planted faults the tools typecheck (tsconfig.tools.json) must refuse. Never imported or run.
import { readFileSync } from 'node:fs';
import { missingExport } from './nowhere.mjs';

/** @param {string} path @returns {{ name: string } | null} */
function load(path) {
  return path ? JSON.parse(readFileSync(path, 'utf8')) : null;
}

// A null dereference: load answers null for an empty path.
export const name = load('').name;
// A misspelled property.
export const size = 'text'.lenght;
// A call with the wrong number of arguments.
export const again = load('a', 'b');
export { missingExport };
