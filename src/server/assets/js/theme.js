// Light and dark theme, shared by the editor and the docs page. Each page's
// <head> applies the stored choice (or the OS preference) before first paint
// with js/theme-boot.js; this module switches it and follows later changes.

const KEY = 'pdftools.theme';
const media = matchMedia('(prefers-color-scheme: dark)');
const root = document.documentElement;

/** The user's explicit choice, or null to follow the OS. */
function stored() {
  try {
    const t = localStorage.getItem(KEY);
    return t === 'light' || t === 'dark' ? t : null;
  } catch {
    return null;
  }
}

export function currentTheme() {
  return root.dataset.theme === 'dark' ? 'dark' : 'light';
}

export function toggleTheme() {
  const next = currentTheme() === 'dark' ? 'light' : 'dark';
  root.dataset.theme = next;
  try {
    localStorage.setItem(KEY, next);
  } catch {}
  return next;
}

/** Call `onChange` whenever the theme changes outside this page's toggle:
 *  the OS setting (while no choice is stored) or another open tab. */
export function watchTheme(onChange) {
  const apply = () => {
    const t = stored() || (media.matches ? 'dark' : 'light');
    if (t === root.dataset.theme) return;
    root.dataset.theme = t;
    onChange(t);
  };
  media.addEventListener('change', apply);
  window.addEventListener('storage', (ev) => {
    if (ev.key === KEY || ev.key === null) apply();
  });
}

/** Wire a toolbar button: sun or moon icon from `icon`, with a tooltip. */
export function themeButton(button, icon) {
  const update = () => {
    const dark = currentTheme() === 'dark';
    const label = dark ? 'Switch to light theme' : 'Switch to dark theme';
    button.replaceChildren(icon(dark ? 'sun' : 'moon'));
    button.title = label;
    button.setAttribute('aria-label', label);
  };
  button.addEventListener('click', () => {
    toggleTheme();
    update();
  });
  watchTheme(update);
  update();
}
