// A feature's text goes through `inline`: it must stay fast on any text.
import { render } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { inline, RichText } from './RichText';

describe('RichText on hostile text', () => {
  it('reads 20,000 "[" on one line, and 100 lines of 5,000, in linear time', () => {
    // Each line is one call of `inline`. Linear work is a few milliseconds; work quadratic in a line's length is
    // over a second on a fast machine.
    const long = '['.repeat(20_000);
    const short = '['.repeat(5000);
    const started = performance.now();
    inline(long, 'long');
    for (let i = 0; i < 100; i += 1) inline(short, `s${i}`);
    const elapsed = performance.now() - started;
    expect(elapsed, `${elapsed.toFixed(0)} ms`).toBeLessThan(250);
  });

  it('a label holds no "[": the link is the innermost bracketed text before its address', () => {
    const { container } = render(<RichText text="[a [b](https://x.test/c) d" />);
    const links = container.querySelectorAll('a');
    expect([...links].map((link) => [link.textContent, link.getAttribute('href')])).toEqual([['b', 'https://x.test/c']]);
    expect(container.textContent).toBe('[a b d');
  });
});
