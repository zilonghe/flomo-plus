(() => {
  const key = 'weiji.theme';
  const root = document.documentElement;
  const chromeColors = [...document.querySelectorAll('meta[name="theme-color"]')]
    .map(meta => [meta, meta.content]);
  const colors = { light: '#FAF8F4', dark: '#151514' };
  let buttons = [];

  function read() {
    try {
      const value = localStorage.getItem(key);
      if (value === 'light' || value === 'dark') return value;
    } catch {}
    return 'system';
  }

  let mode = read();

  function apply() {
    if (mode === 'system') delete root.dataset.theme;
    else root.dataset.theme = mode;
    for (const [meta, fallback] of chromeColors) meta.content = colors[mode] ?? fallback;
    for (const button of buttons) button.setAttribute('aria-pressed', button.dataset.themeMode === mode);
  }

  function restore() {
    mode = read();
    apply();
  }

  apply();
  document.addEventListener('DOMContentLoaded', () => {
    buttons = document.querySelectorAll('[data-theme-mode]');
    for (const button of buttons) button.addEventListener('click', () => {
      mode = button.dataset.themeMode;
      try {
        if (mode === 'system') localStorage.removeItem(key);
        else localStorage.setItem(key, mode);
      } catch {}
      apply();
    });
    apply();
  });
  window.addEventListener('storage', event => {
    if (event.key !== key && event.key !== null) return;
    try {
      if (event.storageArea === localStorage) restore();
    } catch {}
  });
  window.addEventListener('pageshow', event => {
    if (event.persisted) restore();
  });
})();
