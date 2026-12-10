// Writes public/favicon.ico (16 and 32 px) and public/apple-touch-icon.png (180 px, also as apple-touch-icon-precomposed.png
// for the clients that only ask for that path) from public/favicon.svg, in
// its light colours: a bitmap cannot follow the theme. The touch icon is opaque (iOS fills a transparent one with
// black), on the page's light background. Run `node scripts/make-icons.mjs` and commit the result, like public/og.png.
import { readFile, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

const publicDir = fileURLToPath(new URL('../public/', import.meta.url));
const PAPER = '#f5f5f3';
const svg = await readFile(`${publicDir}favicon.svg`, 'utf8');
const light = svg.replace(/@media \(prefers-color-scheme: dark\) \{[\s\S]*?\n    \}\n/, '');
const dataUri = (viewBox) => `data:image/svg+xml;base64,${Buffer.from(light.replace('viewBox="0 0 64 64"', `viewBox="${viewBox}"`)).toString('base64')}`;

const browser = await chromium.launch();
/** @param {number} size @param {{ background?: string, mark: number, viewBox: string }} options */
async function render(size, { background, mark, viewBox }) {
  const page = await browser.newPage({ viewport: { width: size, height: size } });
  const offset = (size - mark) / 2;
  await page.setContent(`<style>html,body{margin:0;background:${background ?? 'transparent'}}img{position:absolute;left:${offset}px;top:${offset}px;width:${mark}px;height:${mark}px}</style><img src="${dataUri(viewBox)}">`);
  await page.waitForFunction(() => document.images[0].complete);
  const png = await page.screenshot({ omitBackground: !background });
  await page.close();
  return png;
}

// The mark fills 8..56 of the 64 unit box: the icon crops to it, with a one-pixel breath at 16 px.
const small = await render(16, { mark: 16, viewBox: '8 8 48 48' });
const large = await render(32, { mark: 32, viewBox: '8 8 48 48' });
const touch = await render(180, { background: PAPER, mark: 112, viewBox: '8 8 48 48' });
await browser.close();

// ICO: a header, one directory entry per image, then the PNG images themselves.
/** @type {[number, Buffer][]} */
const images = [[16, small], [32, large]];
const header = Buffer.alloc(6 + 16 * images.length);
header.writeUInt16LE(1, 2);
header.writeUInt16LE(images.length, 4);
let offset = header.length;
images.forEach(([size, png], i) => {
  const at = 6 + 16 * i;
  header.writeUInt8(size, at);
  header.writeUInt8(size, at + 1);
  header.writeUInt16LE(1, at + 4);
  header.writeUInt16LE(32, at + 6);
  header.writeUInt32LE(png.length, at + 8);
  header.writeUInt32LE(offset, at + 12);
  offset += png.length;
});
await writeFile(`${publicDir}favicon.ico`, Buffer.concat([header, ...images.map(([, png]) => png)]));
await writeFile(`${publicDir}apple-touch-icon.png`, touch);
await writeFile(`${publicDir}apple-touch-icon-precomposed.png`, touch);
