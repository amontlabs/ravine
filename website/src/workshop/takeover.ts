// The script takes over the page in one synchronous step: what the build drew stays until the first render is in
// the document, and both are swapped within one task, so no frame shows an empty root.
import type { ReactNode } from 'react';
import { flushSync } from 'react-dom';
import { createRoot } from 'react-dom/client';
import type { Root } from 'react-dom/client';

/** Renders the page into `root` and returns React's root, which a caller may unmount. */
export function takeOver(root: HTMLElement, page: ReactNode): Root {
  // React empties the root when it commits its first render; flushSync commits it before this returns.
  const react = createRoot(root);
  flushSync(() => react.render(page));
  root.removeAttribute('data-prerendered');
  // The address's own view is now drawn: nothing the build drew is held hidden any more (workshop/index.html).
  document.documentElement.classList.remove('ws-hold');
  return react;
}
