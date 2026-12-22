import { afterEach, describe, expect, it, vi } from 'vitest';
import { mountChrome } from './chrome';

let unmount: (() => void) | null = null;

afterEach(() => {
  unmount?.();
  unmount = null;
  document.body.innerHTML = '';
});

const nextFrame = () => new Promise((done) => requestAnimationFrame(done));

describe('the calibration bar', () => {
  it('takes the chosen item\'s new width when only its text changes', async () => {
    document.body.innerHTML =
      '<div class="cal-track"><span class="cal-bar"></span><button aria-pressed="true">All <span>172</span></button></div>';
    const button = document.querySelector('button')!;
    // jsdom lays nothing out, so the width follows the label's length.
    Object.defineProperty(button, 'offsetWidth', { get: () => button.textContent!.length * 6 });
    const track = document.querySelector<HTMLElement>('.cal-track')!;

    unmount = mountChrome(document);
    expect(track.style.getPropertyValue('--cal-w')).toBe('42px');

    // What React does to a number that changes: the text node's value, and nothing else in the page.
    button.querySelector('span')!.firstChild!.nodeValue = '22';
    await vi.waitFor(async () => {
      await nextFrame();
      expect(track.style.getPropertyValue('--cal-w')).toBe('36px');
    });
  });
});
