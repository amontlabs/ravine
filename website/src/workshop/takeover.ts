// The script takes over the page in one synchronous step: what the build drew stays until the first render is in
// the document, and both are swapped within one task, so no frame shows an empty root. What the visitor did with
// the built page meanwhile, the search typed and the keyboard's place, goes over to the new one.
import type { ReactNode } from 'react';
import { flushSync } from 'react-dom';
import { createRoot } from 'react-dom/client';
import type { Root } from 'react-dom/client';

const SEARCH = '[data-slash-focus]';

/** Where `element` stands in `root`: the place among its siblings at each level, from the root down. */
function placeIn(root: HTMLElement, element: Element): number[] {
  const place: number[] = [];
  for (let at = element; at !== root && at.parentElement; at = at.parentElement) {
    place.unshift([...at.parentElement.children].indexOf(at));
  }
  return place;
}

/** Types `text` into a field React controls: React hears of a value only through the event. */
function type(field: HTMLInputElement, text: string): void {
  Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')?.set?.call(field, text);
  flushSync(() => field.dispatchEvent(new Event('input', { bubbles: true })));
}

/** Renders the page into `root` and returns React's root, which a caller may unmount. */
export function takeOver(root: HTMLElement, page: ReactNode): Root {
  const built = root.querySelector<HTMLInputElement>(SEARCH);
  const typed = built?.value ?? '';
  const held = document.activeElement !== root && root.contains(document.activeElement) ? document.activeElement : null;
  const place = held ? placeIn(root, held) : [];
  const caret = held && held === built ? [built.selectionStart, built.selectionEnd] : null;

  // React empties the root when it commits its first render; flushSync commits it before this returns.
  const react = createRoot(root);
  flushSync(() => react.render(page));
  root.removeAttribute('data-prerendered');
  // The address's own view is now drawn: nothing the build drew is held hidden any more (workshop/index.html).
  document.documentElement.classList.remove('ws-hold');

  const field = root.querySelector<HTMLInputElement>(SEARCH);
  if (held) {
    // The first render draws what the build drew, except at an address that names another view.
    const same = caret ? field : place.reduce<Element | null>((at, index) => at?.children[index] ?? null, root);
    if (same instanceof HTMLElement && same.tagName === held.tagName && same.textContent === held.textContent) {
      same.focus({ preventScroll: true });
    }
  }
  if (field && typed) type(field, typed);
  if (field && caret) field.setSelectionRange(caret[0], caret[1]);
  return react;
}
