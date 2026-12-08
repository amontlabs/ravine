// Lazy Home route controller used when entering the site at /workshop and switching to /.
// Importing this module pulls in style.css, trilogy.css, the walkthrough stage and index.html's <main>.
import './style.css';
import template from 'virtual:home-main';
import { mountStage, videoFromQuery, type StageController } from './home';
import { ensureSymbols, type RouteController } from './nav';

export function loadHomeRoute(): RouteController {
  ensureSymbols(document, template.symbols);
  const parsed = new DOMParser().parseFromString(template.main, 'text/html');
  const main = parsed.body.querySelector<HTMLElement>('main');
  if (!main) throw new Error('virtual:home-main did not produce a <main> element');
  const adopted = document.importNode(main, true);

  let controller: StageController | null = null;

  return {
    page: 'home',
    meta: {
      title: template.title,
      description: template.description,
      canonical: template.canonical,
    },
    main: adopted,
    activate(url) {
      const requested = new URLSearchParams(url.search).has('watch') ? videoFromQuery(url.search) : undefined;
      if (!controller) {
        controller = mountStage(adopted);
        if (controller && requested && controller.active() !== requested) {
          controller.select(requested, { autoplay: false, syncUrl: false });
        }
        return;
      }
      controller.resume(requested);
    },
    suspend() {
      controller?.suspend();
    },
  };
}
