// A feature's text (RichText) and the plan's notes (Markdown) against the shapes that break Markdown renderers:
// deep nesting, long runs of one character, and addresses that run code.
import { render } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { Markdown } from './Markdown';
import { inline, RichText, safeHref } from './RichText';

// Lines far longer than any text in the plan, one sixteen times the other. Work linear in a line's length grows about
// sixteenfold between them and quadratic work about 256-fold, on a slow machine as on a fast one.
const SHORT = 5_000;
const LONG = 16 * SHORT;
const LIMIT = 64;

/** The processor time this thread has used, in ms: waiting for a core is not counted. */
function threadTime(): number {
  const used = process.threadCpuUsage();
  return (used.user + used.system) / 1000;
}

/** What one run of `work` costs, repeated until the total is far above the grain of the clock. */
function cost(work: () => void, clock: () => number): number {
  const before = clock();
  let runs = 0;
  let used = 0;
  do {
    work();
    runs += 1;
    used = clock() - before;
  } while (used < 5);
  return used / runs;
}

/** How many times more `work` costs on the long line than on the short one, the best of up to five tries of each. */
function growth(make: (size: number) => string, work: (line: string) => void, clock = threadTime): number {
  let short = Infinity;
  let long = Infinity;
  for (let run = 0; run < 5; run++) {
    const [a, b] = [make(SHORT), make(LONG)];
    short = Math.min(short, cost(() => work(a), clock));
    long = Math.min(long, cost(() => work(b), clock));
    if (long / short < LIMIT) break;
  }
  return long / short;
}

const fill = (unit: string) => (size: number) => unit.repeat(Math.ceil(size / unit.length)).slice(0, size);

describe('hostile text', () => {
  const shapes: [string, (size: number) => string][] = [
    ['blockquotes nested on one line', fill('> ')],
    ['emphasis and strikethrough nested', fill('*_~')],
    ['a table of single cells', fill('|')],
    ['brackets then parentheses', (size) => '['.repeat(size / 2) + '('.repeat(size / 2)],
    ['labels and addresses that never close', fill('[a](https://x.test/(')],
    ['backticks that never pair', fill('`a')],
    ['bare addresses that end on punctuation', fill('https://.')],
    ['addresses opened inside labels', fill('[https://x.test/[')],
  ];
  for (const [name, make] of shapes) {
    it(`reads ${name} in linear time`, () => {
      const times = growth(make, (line) => inline(line, 'line'));
      expect(times, `${times.toFixed(0)} times the cost for 16 times the length`).toBeLessThan(LIMIT);
    }, 60_000);
  }

  it('would catch work that walks the rest of the line from place after place', () => {
    // From every sixty-fourth character to the end: quadratic, at a sixty-fourth of the cost of from every one.
    let odd = 0;
    const walk = (line: string) => {
      for (let i = 0; i < line.length; i += 64) for (let j = i; j < line.length; j++) odd += line.charCodeAt(j) & 1;
    };
    expect(growth(fill('['), walk)).toBeGreaterThan(LIMIT);
    // The same on a machine twenty times faster, whose clock reads a twentieth of every cost.
    expect(growth(fill('['), walk, () => threadTime() / 20)).toBeGreaterThan(LIMIT);
    expect(odd).toBeGreaterThan(0);
  }, 60_000);

  it('reads blockquotes nested 5,000 deep, one per line, in the notes without running out of stack', () => {
    const text = Array.from({ length: 5000 }, (_, i) => `${'>'.repeat(i + 1)} x`).join('\n');
    expect(() => render(<Markdown text={text} />)).not.toThrow();
  });

  it('makes a link of no address that is not http or https, however it is spelled', () => {
    const hostile = [
      'javascript:alert(1)', 'JaVaScRiPt:alert(1)', 'java\tscript:alert(1)', 'java\nscript:alert(1)', ' javascript:alert(1)',
      '\u0000javascript:alert(1)', '&#x6a;avascript:alert(1)', 'vbscript:msgbox(1)', 'data:text/html,<script>alert(1)</script>',
      '//evil.test/x', '\\\\evil.test\\x', '/\\evil.test', 'file:///etc/passwd',
    ];
    for (const url of hostile) {
      expect(safeHref(url), url).toBeNull();
      for (const text of [url, `[x](${url})`, `[x](https://ok.test/)${url}`]) {
        const { container, unmount } = render(<RichText text={text} />);
        for (const link of container.querySelectorAll('a')) expect(link.getAttribute('href'), text).toMatch(/^https?:\/\//);
        expect(container.querySelector('script, iframe, object, embed'), text).toBeNull();
        unmount();
      }
      const { container, unmount } = render(<Markdown text={`[x](${url}) and <a href="${url}">y</a> <script>alert(1)</script>`} />);
      for (const link of container.querySelectorAll('a')) expect(link.getAttribute('href'), url).toMatch(/^https?:\/\//);
      expect(container.querySelector('script, iframe, object, embed'), url).toBeNull();
      unmount();
    }
  });

  it('keeps raw HTML as text', () => {
    const { container } = render(<RichText text={'<img src=x onerror=alert(1)> <a href="javascript:alert(1)">x</a> <!-- hidden -->'} />);
    expect(container.querySelector('img, a, script')).toBeNull();
    expect(container.textContent).toContain('<img src=x onerror=alert(1)>');
  });
});
