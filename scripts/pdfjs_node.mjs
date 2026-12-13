// What PDF.js 6.5 takes from the JavaScript engine beyond node 22, for the
// scripts that run the editor's copy of PDF.js in node (xfahtml.mjs,
// xfa_layout.mjs): Promise.try, Uint8Array toHex and fromBase64, Map and
// WeakMap getOrInsert and getOrInsertComputed, and Math.sumPrecise. Each is
// added only when node lacks it, so a newer node runs PDF.js on its own.
// Browsers that run the editor have them; nothing here is served.

if (typeof Promise.try !== 'function') {
  Object.defineProperty(Promise, 'try', {
    value(fn, ...args) {
      return new this((resolve) => resolve(fn(...args)));
    },
    writable: true,
    configurable: true,
  });
}
const hex = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, '0'));
if (typeof Uint8Array.prototype.toHex !== 'function') {
  Object.defineProperty(Uint8Array.prototype, 'toHex', {
    value() {
      let s = '';
      for (const b of this) s += hex[b];
      return s;
    },
    writable: true,
    configurable: true,
  });
}
if (typeof Uint8Array.fromBase64 !== 'function') {
  Object.defineProperty(Uint8Array, 'fromBase64', {
    value: (text) => new Uint8Array(Buffer.from(text, 'base64')),
    writable: true,
    configurable: true,
  });
}
for (const M of [Map, WeakMap]) {
  if (typeof M.prototype.getOrInsert !== 'function') {
    Object.defineProperty(M.prototype, 'getOrInsert', {
      value(key, value) {
        if (!this.has(key)) this.set(key, value);
        return this.get(key);
      },
      writable: true,
      configurable: true,
    });
  }
  if (typeof M.prototype.getOrInsertComputed !== 'function') {
    Object.defineProperty(M.prototype, 'getOrInsertComputed', {
      value(key, compute) {
        if (!this.has(key)) this.set(key, compute(key));
        return this.get(key);
      },
      writable: true,
      configurable: true,
    });
  }
}
if (typeof Math.sumPrecise !== 'function') {
  Math.sumPrecise = (values) => {
    let sum = 0;
    for (const v of values) sum += v;
    return sum;
  };
}
