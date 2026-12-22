// Shared by the home page and the Workshop, before first paint.
(() => {
  const key = 'ravine-website-theme';
  const system = matchMedia('(prefers-color-scheme: dark)');
  const valid = value => ['light', 'dark'].includes(value) ? value : 'system';
  let preference = 'system';
  try { preference = valid(localStorage.getItem(key)); } catch { /* Storage is optional. */ }
  function apply() {
    const dark = preference === 'dark' || (preference === 'system' && system.matches);
    document.documentElement.dataset.theme = dark ? 'dark' : 'light';
    document.documentElement.classList.toggle('dark', dark);
    document.documentElement.style.colorScheme = dark ? 'dark' : 'light';
    document.querySelector('meta[name="theme-color"]')?.setAttribute('content', dark ? '#0b0c0e' : '#f5f5f3');
    document.querySelectorAll('[data-theme-trigger]').forEach(trigger => { trigger.title = `Color theme: ${preference[0].toUpperCase()}${preference.slice(1)}`; });
    document.querySelectorAll('[data-theme-option]').forEach(option => { option.setAttribute('aria-checked', String(option.dataset.themeOption === preference)); });
  }
  system.addEventListener('change', apply);
  addEventListener('storage', event => {
    if (event.key === key || event.key === null) { preference = valid(event.newValue); apply(); }
  });
  let bound = false;
  function init() {
    if (bound) return;
    bound = true;
    document.querySelectorAll('[data-theme-picker]').forEach(picker => {
      const trigger = picker.querySelector('[data-theme-trigger]');
      const menu = picker.querySelector('[role="menu"]');
      const options = [...picker.querySelectorAll('[data-theme-option]')];
      function close(restoreFocus = false) {
        menu.hidden = true;
        trigger.setAttribute('aria-expanded', 'false');
        if (restoreFocus) trigger.focus({ preventScroll: true });
      }
      function open() {
        menu.hidden = false;
        trigger.setAttribute('aria-expanded', 'true');
        options.find(option => option.dataset.themeOption === preference).focus({ preventScroll: true });
      }
      trigger.addEventListener('click', () => menu.hidden ? open() : close());
      trigger.addEventListener('keydown', event => {
        if (event.key === 'ArrowDown' || event.key === 'ArrowUp') { event.preventDefault(); open(); }
      });
      menu.addEventListener('keydown', event => {
        const index = options.indexOf(document.activeElement);
        const next = { ArrowDown: (index + 1) % options.length, ArrowUp: (index + options.length - 1) % options.length, Home: 0, End: options.length - 1 }[event.key];
        if (next !== undefined) { event.preventDefault(); options[next].focus({ preventScroll: true }); }
        if (event.key === 'Escape') { event.preventDefault(); close(true); }
        if (event.key === 'Tab') close(true);
      });
      document.addEventListener('pointerdown', event => { if (!picker.contains(event.target)) close(); });
      // Focus that moves on to another element closes the menu. A press is the pointerdown above: Safari takes focus
      // from the menu without giving it to the button pressed, which may be the one that closes it.
      picker.addEventListener('focusout', event => { if (event.relatedTarget && !picker.contains(event.relatedTarget)) close(); });
      options.forEach(option => option.addEventListener('click', () => {
        preference = valid(option.dataset.themeOption);
        try { localStorage.setItem(key, preference); } catch { /* Still works for this visit. */ }
        apply();
        close(true);
      }));
    });
    apply();
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
  apply();
})();
