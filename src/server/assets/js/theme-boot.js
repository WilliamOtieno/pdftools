// Theme before first paint, loaded as a classic blocking script from each
// page's <head> (the Content-Security-Policy allows no inline script);
// js/theme.js switches it later.
try {
  var theme = localStorage.getItem('pdftools.theme');
} catch (e) {}
document.documentElement.dataset.theme =
  theme === 'dark' || theme === 'light' ? theme : matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
