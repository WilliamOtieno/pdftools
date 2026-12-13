// The part of Acrobat's JavaScript API for forms that is plain JavaScript,
// run once in each context acrojs.zig makes for a fill, before the
// document's own scripts: Acrobat's constants (display, color, border,
// ...), the rest of the app and util objects, and the AForm functions
// (AFNumber_Format, AFSimple_Calculate, ...) that form tools write into
// fields' keystroke, format, validate and calculate actions.
//
// Written for pdftools from the behaviour the Acrobat JavaScript API
// Reference documents; not derived from Adobe's AForm.js. The fields, the
// document and `event` are host objects (acrojs.zig); `__pdftools` is the
// host's helper for notes and the actions that are never performed.
//
// `this` here is the document. A function the document's scripts define
// and call without a receiver sees the global object as `this`, so the
// document's methods are copied onto it too (Acrobat scripts call
// this.getField inside such functions).

var global = { setPersistent: function () {}, subscribe: function () {} };

var display = { visible: 0, hidden: 1, noPrint: 2, noView: 3 };
var border = { s: "solid", b: "beveled", d: "dashed", i: "inset", u: "underline" };
var style = { ch: "check", cr: "cross", di: "diamond", ci: "circle", st: "star", sq: "square" };
var highlight = { n: "none", i: "invert", p: "push", o: "outline" };
var position = { textOnly: 0, iconOnly: 1, iconTextV: 2, textIconV: 3, iconTextH: 4, textIconH: 5, overlay: 6 };
var scaleHow = { proportional: 0, anamorphic: 1 };
var scaleWhen = { always: 0, never: 1, tooBig: 2, tooSmall: 3 };
var cursor = { visible: 0, hidden: 1, delay: 2 };
var zoomtype = { none: "NoVary", fitP: "FitPage", fitW: "FitWidth", fitH: "FitHeight", fitV: "FitVisibleWidth", pref: "Preferred", refW: "ReflowWidth" };
var font = {
  Times: "Times-Roman", TimesB: "Times-Bold", TimesI: "Times-Italic", TimesBI: "Times-BoldItalic",
  Helv: "Helvetica", HelvB: "Helvetica-Bold", HelvI: "Helvetica-Oblique", HelvBI: "Helvetica-BoldOblique",
  Cour: "Courier", CourB: "Courier-Bold", CourI: "Courier-Oblique", CourBI: "Courier-BoldOblique",
  Symbol: "Symbol", ZapfD: "ZapfDingbats", KaGo: "HeiseiKakuGo-W5-UniJIS-UCS2-H", KaMi: "HeiseiMin-W3-UniJIS-UCS2-H"
};
var identity = { name: "", loginName: "", corporation: "", email: "" };
var ADBE = { Reader_Value_Asked: true, Viewer_Value_Asked: true };

var color = {
  transparent: ["T"], black: ["G", 0], white: ["G", 1], dkGray: ["G", 0.25], gray: ["G", 0.5], ltGray: ["G", 0.75],
  red: ["RGB", 1, 0, 0], green: ["RGB", 0, 1, 0], blue: ["RGB", 0, 0, 1],
  cyan: ["CMYK", 1, 0, 0, 0], magenta: ["CMYK", 0, 1, 0, 0], yellow: ["CMYK", 0, 0, 1, 0],

  // A colour array in another colour space ("T", "G", "RGB", "CMYK").
  convert: function (c, space) {
    if (!c || !c.length) return ["T"];
    var from = String(c[0]), n = [];
    for (var i = 1; i < c.length; i++) n.push(Number(c[i]) || 0);
    if (from == space || from == "T" || space == "T") return from == "T" || space == "T" ? ["T"] : c.slice(0);
    var r, g, b;
    if (from == "G") r = g = b = n[0];
    else if (from == "RGB") { r = n[0]; g = n[1]; b = n[2]; }
    else if (from == "CMYK") {
      r = 1 - Math.min(1, n[0] + n[3]);
      g = 1 - Math.min(1, n[1] + n[3]);
      b = 1 - Math.min(1, n[2] + n[3]);
    } else return ["T"];
    if (space == "G") return ["G", 0.3 * r + 0.59 * g + 0.11 * b];
    if (space == "RGB") return ["RGB", r, g, b];
    if (space == "CMYK") {
      var k = 1 - Math.max(r, g, b);
      return k >= 1 ? ["CMYK", 0, 0, 0, 1] : ["CMYK", (1 - r - k) / (1 - k), (1 - g - k) / (1 - k), (1 - b - k) / (1 - k), k];
    }
    return ["T"];
  },

  // Whether two colour arrays are the same colour.
  equal: function (c1, c2) {
    if (!c1 || !c2 || !c1.length || !c2.length) return false;
    if (c1[0] == "T" || c2[0] == "T") return c1[0] == c2[0];
    var x = c1[0] == c2[0] ? c1 : color.convert(c1, c2[0]);
    if (x.length != c2.length) return false;
    for (var i = 1; i < x.length; i++) if (Math.abs(Number(x[i]) - Number(c2[i])) > 0.0005) return false;
    return true;
  }
};

(function (G, D, H) {
  // The document's methods and properties on the global object.
  var m = ["getField", "getNthFieldName", "calculateNow", "resetForm", "submitForm", "mailDoc", "mailForm",
    "print", "saveAs", "exportAsFDF", "exportAsXFDF", "exportAsText", "exportXFAData", "importAnFDF",
    "importAnXFDF", "importDataObject", "importTextData", "importXFAData", "getURL", "closeDoc",
    "getPageBox", "getPageRotation", "getPageNthWord", "getPageNumWords", "getPageLabel", "addScript",
    "setAction", "getAnnots", "getAnnot", "syncAnnotScan", "removeField", "addField", "getTemplate",
    "spawnPageFromTemplate", "gotoNamedDest", "scroll", "bringToFront", "getOCGs", "getLinks",
    "getDataObject", "createDataObject", "exportDataObject", "getIcon", "addIcon"];
  for (var i = 0; i < m.length; i++) G[m[i]] = D[m[i]];
  var p = ["info", "path", "documentFileName", "filesize", "URL", "external", "layout", "zoom", "zoomType",
    "hidden"];
  for (i = 0; i < p.length; i++) G[p[i]] = D[p[i]];

  // app: alerts and questions are dialogs in the editor, notes elsewhere
  // (answered with the first button, OK or Yes, and null). Nothing that
  // would reach outside the document runs.
  function text(x) { return x === undefined || x === null ? "" : String(x); }
  app.alert = function (cMsg, nIcon, nType, cTitle) {
    if (cMsg !== null && typeof cMsg == "object") { nIcon = cMsg.nIcon; nType = cMsg.nType; cTitle = cMsg.cTitle; cMsg = cMsg.cMsg; }
    return H.alert(text(cMsg), Number(nIcon) || 0, Number(nType) || 0, text(cTitle));
  };
  app.response = function (cQuestion, cTitle, cDefault, bPassword, cLabel) {
    if (cQuestion !== null && typeof cQuestion == "object") {
      var o = cQuestion;
      cQuestion = o.cQuestion; cTitle = o.cTitle; cDefault = o.cDefault; bPassword = o.bPassword; cLabel = o.cLabel;
    }
    return H.response(text(cQuestion), text(cTitle), text(cDefault), !!bPassword, text(cLabel));
  };
  app.beep = function () {};
  // Timers fire in the editor; elsewhere their scripts do not run.
  function timer(what, cExpr, nMilliseconds, repeat) {
    var id = H.timer(what, text(cExpr), Number(nMilliseconds) || 0, repeat);
    return { cExpr: cExpr, nMilliseconds: nMilliseconds, __timer: id };
  }
  app.setTimeOut = function (cExpr, nMilliseconds) { return timer("app.setTimeOut", cExpr, nMilliseconds, false); };
  app.setInterval = function (cExpr, nMilliseconds) { return timer("app.setInterval", cExpr, nMilliseconds, true); };
  app.clearTimeOut = app.clearInterval = function (oTime) { if (oTime && oTime.__timer) H.clearTimer(oTime.__timer); };
  app.launchURL = function (cURL) { H.outside("app.launchURL", cURL); };
  app.mailMsg = function (bUI, cTo) {
    if (bUI !== null && typeof bUI == "object") cTo = bUI.cTo;
    H.outside("app.mailMsg", cTo);
  };
  app.mailGetAddrs = function () { H.outside("app.mailGetAddrs", ""); return null; };
  app.openDoc = function (cPath) {
    if (cPath !== null && typeof cPath == "object") cPath = cPath.cPath;
    H.outside("app.openDoc", cPath);
    return null;
  };
  app.openFDF = function (cDIPath) { H.outside("app.openFDF", cDIPath); return null; };
  app.newDoc = function () { H.outside("app.newDoc", ""); return null; };
  app.browseForDoc = function () { H.outside("app.browseForDoc", ""); return undefined; };
  app.execMenuItem = function (cMenuItem) { H.outside("app.execMenuItem", cMenuItem); };
  app.execDialog = function () { H.outside("app.execDialog", ""); return "cancel"; };
  app.popUpMenu = app.popUpMenuEx = function () { H.outside("app.popUpMenu", ""); return null; };
  app.getPath = function () { return "/"; };
  app.goBack = app.goForward = app.addMenuItem = app.addSubMenu = app.addToolButton = function () {};
  app.removeToolButton = app.hideMenuItem = app.hideToolbarButton = app.beginPriv = app.endPriv = function () {};
  app.setProfile = app.clearPrintParams = function () {};
  app.listMenuItems = app.listToolbarButtons = function () { return []; };
  app.trustedFunction = app.trustPropagatorFunction = function (f) { return f; };
  app.getNthPlugInName = function () { return ""; };
  app.platform = "UNIX";
  app.language = "ENU";
  app.viewerVariation = "Full";
  app.formsVersion = app.viewerVersion;
  app.calculate = true;
  app.focusRect = true;
  app.toolbar = true;
  app.toolbarHorizontal = true;
  app.toolbarVertical = true;
  app.openInPlace = false;
  app.runtimeHighlight = false;
  app.runtimeHighlightColor = color.ltGray;
  app.numPlugIns = 0;
  app.plugIns = [];
  app.printerNames = [];
  app.printColorProfiles = [];
  app.fromPDFConverters = [];
  app.monitors = [];
  app.activeDocs = [D];
  app.fs = { isFullScreen: false, backgroundColor: color.black, cursor: 0, defaultTransition: "", escapeExits: true, timeDelay: 0, transitions: [], usePageTiming: false, useTimer: false };
  app.thermometer = { cancelled: false, duration: 100, value: 0, text: "", begin: function () {}, end: function () {} };
  app.media = { getPlayers: function () { return null; }, openPlayer: function () { H.outside("app.media.openPlayer", ""); return null; } };

  util.readFileIntoStream = function (cDIPath) { H.outside("util.readFileIntoStream", cDIPath); return null; };
  util.streamFromString = function (s) { var t = String(s); return { read: function () { return t; }, toString: function () { return t; } }; };
  util.stringFromStream = function (s) { return s && s.read ? String(s.read()) : String(s); };
  util.iconStreamFromIcon = function () { return null; };
  util.crackURL = function (cURL) {
    var r = /^([A-Za-z][A-Za-z0-9+.-]*):\/\/(?:([^:@\/]*)(?::([^@\/]*))?@)?([^:\/?#]*)(?::(\d+))?([^?#]*)(?:\?([^#]*))?(?:#(.*))?$/.exec(String(cURL));
    if (!r) throw new TypeError("util.crackURL: not a URL");
    var o = { cScheme: r[1], cHost: r[4], cPath: r[6] || "/" };
    if (r[2]) o.cUser = r[2];
    if (r[3]) o.cPassword = r[3];
    o.nPort = r[5] ? Number(r[5]) : (r[1].toLowerCase() == "https" ? 443 : 80);
    if (r[7] !== undefined && r[7] !== "") o.cQuery = r[7];
    if (r[8] !== undefined && r[8] !== "") o.cFragment = r[8];
    return o;
  };
})((function () { return this; })(), this, __pdftools);

// The AForm functions.

var AFDoc_ = this;

var AFDateFormats_ = ["m/d", "m/d/yy", "mm/dd/yy", "mm/yy", "d-mmm", "d-mmm-yy", "dd-mmm-yy", "yy-mm-dd",
  "mmm-yy", "mmmm-yy", "mmm d, yyyy", "mmmm d, yyyy", "m/d/yy h:MM tt", "m/d/yy HH:MM"];
var AFTimeFormats_ = ["HH:MM", "h:MM tt", "HH:MM:ss", "h:MM:ss tt"];
var AFMonths_ = ["january", "february", "march", "april", "may", "june", "july", "august", "september",
  "october", "november", "december"];

function AFTrim_(s) { return String(s).replace(/^\s+|\s+$/g, ""); }

function AFTargetName_(e) {
  var t = e && e.target;
  return t && t.name !== undefined ? String(t.name) : "";
}

// The value does not fit the field's format: say so and refuse it.
function AFInvalid_(e, msg) {
  app.alert(msg || "The value entered does not match the format of the field [ " + AFTargetName_(e) + " ]", 0);
  e.rc = false;
}

// A number from text: optional sign, digits with "." or "," as the
// decimal separator; or digits grouped by thousands ("1,234.56",
// "1.234,56", "1 234,56", "1'234.56"); null otherwise.
function AFMakeNumber(x) {
  if (typeof x == "number") return isFinite(x) ? x : null;
  if (x === null || x === undefined || typeof x == "object") return null;
  var s = AFTrim_(x);
  if (s == "") return null;
  var m = /^([+-]?)(\d*)(?:([.,])(\d*))?(?:[eE]([+-]?\d+))?$/.exec(s);
  if (m && (m[2] != "" || (m[4] !== undefined && m[4] != ""))) {
    if (m[5] !== undefined && m[5] !== "" && m[3] == ",") return null;
    var n = Number(m[1] + (m[2] || "0") + "." + (m[4] || "0") + (m[5] !== undefined && m[5] !== "" ? "e" + m[5] : ""));
    return isFinite(n) ? n : null;
  }
  m = /^([+-]?)(\d{1,3}(?:([,. '])\d{3})+)(?:([.,])(\d*))?$/.exec(s);
  if (m && m[3] != m[4]) {
    var whole = m[2].split(m[3]).join("");
    return Number(m[1] + whole + "." + (m[5] || "0"));
  }
  return null;
}

// A number as a field with this separator style shows it, without the
// currency or the brackets of a negative amount; null when it is none.
function AFParseNumber_(v, sepStyle, strCurrency) {
  if (typeof v == "number") return isFinite(v) ? v : null;
  var s = AFTrim_(v);
  var neg = false;
  if (/^\(.*\)$/.test(s)) { neg = true; s = AFTrim_(s.substring(1, s.length - 1)); }
  if (s.charAt(0) == "-") { neg = !neg; s = AFTrim_(s.substring(1)); }
  if (strCurrency) {
    var c = String(strCurrency), ct = AFTrim_(c);
    if (ct != "") {
      if (s.indexOf(ct) == 0) s = AFTrim_(s.substring(ct.length));
      else if (s.length >= ct.length && s.lastIndexOf(ct) == s.length - ct.length) s = AFTrim_(s.substring(0, s.length - ct.length));
    }
  }
  if (s.charAt(0) == "-") { neg = !neg; s = AFTrim_(s.substring(1)); }
  if (s == "") return null;
  var n = null;
  var dot = sepStyle == 2 || sepStyle == 3 ? "," : ".";
  var group = sepStyle == 0 ? "," : sepStyle == 2 ? "." : sepStyle == 4 ? "'" : "";
  var re = dot == "," ? /^\d*(,\d*)?$/ : /^\d*(\.\d*)?$/;
  var plain = s;
  if (group != "" && s.indexOf(group) >= 0) {
    var parts = s.split(dot);
    if (parts.length <= 2 && /^\d{1,3}(.\d{3})*$/.test(parts[0]) && parts[0].split(group).join("").length > 0) {
      var ok = true, g = parts[0].split(group);
      for (var i = 1; i < g.length; i++) if (g[i].length != 3) ok = false;
      if (ok) plain = g.join("") + (parts.length == 2 ? dot + parts[1] : "");
    }
  }
  if (re.test(plain) && /\d/.test(plain)) n = Number(plain.replace(",", "."));
  else n = AFMakeNumber(s);
  if (n === null || !isFinite(n)) return null;
  return neg ? -n : n;
}

// The text a keystroke event would leave in the field.
function AFMergeChange(e) {
  e = e || event;
  if (e.willCommit) return e.value;
  var v = e.value === undefined || e.value === null ? "" : String(e.value);
  var s = Number(e.selStart), t = Number(e.selEnd);
  if (!(s >= 0)) s = v.length;
  if (!(t >= s)) t = s;
  return v.substring(0, s) + (e.change === undefined ? "" : String(e.change)) + v.substring(t);
}

function AFExtractNums(s) {
  var m = String(s).match(/\d+/g);
  return m && m.length ? m : null;
}

function AFMakeArrayFromList(x) {
  if (x === null || x === undefined) return [];
  if (typeof x == "string") {
    var parts = x.split(","), out = [];
    for (var i = 0; i < parts.length; i++) { var t = AFTrim_(parts[i]); if (t != "") out.push(t); }
    return out;
  }
  if (typeof x == "object" && typeof x.length == "number") return x;
  return [x];
}

// Index (1-based) of the first pattern that the whole string matches, else 0.
function AFExactMatch(rePatterns, sString) {
  var list = rePatterns && typeof rePatterns.length == "number" && typeof rePatterns != "string" ? rePatterns : [rePatterns];
  var s = String(sString);
  for (var i = 0; i < list.length; i++) {
    var re = list[i] instanceof RegExp ? list[i] : new RegExp(String(list[i]));
    var m = re.exec(s);
    if (m && m.index == 0 && m[0].length == s.length) return i + 1;
  }
  return 0;
}

// Month (1-12) a word starts with, at least three letters of it; else 0.
function AFGetMonthIndex(s) {
  var w = String(s).toLowerCase();
  if (w.length < 3) return 0;
  for (var i = 0; i < 12; i++) if (AFMonths_[i].indexOf(w) == 0) return i + 1;
  return 0;
}

// Month (1-12) named anywhere in a string; else 0.
function AFMatchMonth(s) {
  var words = String(s).match(/[A-Za-z]+/g) || [];
  for (var i = 0; i < words.length; i++) {
    var w = words[i].toLowerCase();
    for (var j = 0; j < 12; j++) if (w.length >= 3 && AFMonths_[j].indexOf(w) == 0) return j + 1;
  }
  return 0;
}

// The time in a string ("14:30", "2:30:15 pm", "2 PM") set on `date` (a
// new Date of today when none); null when there is no valid time.
function AFParseTime(s, date) {
  var str = String(s);
  var m = /(\d{1,2})(?::(\d{1,2}))?(?::(\d{1,2}))?\s*([aApP])\.?\s*[mM]?\.?/.exec(str);
  var h, mi, sec, ap = null;
  if (m) { h = Number(m[1]); mi = m[2] ? Number(m[2]) : 0; sec = m[3] ? Number(m[3]) : 0; ap = m[4].toLowerCase(); }
  else {
    m = /(\d{1,2}):(\d{1,2})(?::(\d{1,2}))?/.exec(str);
    if (!m) return null;
    h = Number(m[1]); mi = Number(m[2]); sec = m[3] ? Number(m[3]) : 0;
  }
  if (ap !== null) {
    if (h < 1 || h > 12) return null;
    if (ap == "p" && h < 12) h += 12;
    if (ap == "a" && h == 12) h = 0;
  }
  if (h > 23 || mi > 59 || sec > 59) return null;
  var d = date ? new Date(date.getTime()) : new Date();
  d.setHours(h, mi, sec, 0);
  return d;
}

// What a date format asks for, in order: "y", "m" (a number or a month
// name) and "d"; and whether it has a time.
function AFDateParts_(cFormat) {
  var f = String(cFormat), order = [], time = false;
  var re = /(\\.)|(y+)|(m+)|(d+)|([HhMst]+)/g, t;
  while ((t = re.exec(f)) !== null) {
    if (t[1]) continue;
    if (t[2]) order.push("y");
    else if (t[3]) order.push("m");
    else if (t[4]) { if (t[4].length <= 2) order.push("d"); }
    else time = true;
  }
  return { order: order, time: time };
}

function AFDaysIn_(y, m) {
  return [31, (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1];
}

// A date from text written roughly as `cOrder` says (its order of day,
// month and year), as Acrobat reads what users type: exactly the format,
// else the numbers and month name in the format's order, a number of
// three or four digits being the year, a missing year this year and a
// missing day the first; a time after the date when the format has one.
// Null when it gives no real date.
function AFParseDateEx(cString, cOrder) {
  var s = AFTrim_(cString);
  if (s == "") return null;
  var exact = util.scand(cOrder, s);
  if (exact && !isNaN(exact.getTime()) && util.printd(cOrder, exact) == s) return exact;
  var parts = AFDateParts_(cOrder);
  var timeAt = parts.time ? s.search(/\d{1,2}\s*:\s*\d{1,2}|\d{1,2}\s*[aApP]\.?[mM]/) : -1;
  var time = timeAt >= 0 ? AFParseTime(s.substring(timeAt), null) : null;
  if (timeAt >= 0 && !time) return null;
  if (parts.order.length == 0) return time;
  var dateText = timeAt >= 0 ? s.substring(0, timeAt) : s;
  var nums = AFExtractNums(dateText) || [];
  var month = AFMatchMonth(dateText);
  var y = null, mo = null, d = null, slots = [], i;
  for (i = 0; i < parts.order.length; i++) {
    if (parts.order[i] == "m" && month) { mo = month; continue; }
    slots.push(parts.order[i]);
  }
  // A number of three or four digits is the year wherever it is.
  for (i = 0; i < nums.length; i++) {
    if (nums[i].length >= 3 && nums[i].length <= 4) {
      y = Number(nums[i]);
      nums.splice(i, 1);
      for (var j = 0; j < slots.length; j++) if (slots[j] == "y") { slots.splice(j, 1); break; }
      break;
    }
  }
  if (nums.length > slots.length) return null;
  for (i = 0; i < nums.length; i++) {
    if (nums[i].length > 2) return null;
    var v = Number(nums[i]);
    if (slots[i] == "y") y = v < 50 ? 2000 + v : 1900 + v;
    else if (slots[i] == "m") mo = v;
    else d = v;
  }
  if (mo === null) return null;
  if (y === null) y = new Date().getFullYear();
  if (d === null) d = 1;
  if (mo < 1 || mo > 12 || d < 1 || d > AFDaysIn_(y, mo)) return null;
  var out = new Date(y, mo - 1, d, 0, 0, 0, 0);
  if (time) out.setHours(time.getHours(), time.getMinutes(), time.getSeconds(), 0);
  return out;
}

// A PDF date (D:YYYYMMDDHHmmSSOHH'mm') or a date Date.parse reads.
function AFParseGMTDateString(s) {
  var m = /^(?:D:)?(\d{4})(\d{2})?(\d{2})?(\d{2})?(\d{2})?(\d{2})?/.exec(String(s));
  if (m) return new Date(Number(m[1]), m[2] ? Number(m[2]) - 1 : 0, m[3] ? Number(m[3]) : 1, m[4] ? Number(m[4]) : 0, m[5] ? Number(m[5]) : 0, m[6] ? Number(m[6]) : 0);
  var t = Date.parse(String(s));
  return isNaN(t) ? null : new Date(t);
}

function AFDate_FormatEx(cFormat) {
  var e = event, v = e.value;
  if (v === "" || v === null || v === undefined) return;
  var d = AFParseDateEx(String(v), cFormat);
  e.value = d ? util.printd(cFormat, d) : "";
}

function AFDate_Format(pdf) { AFDate_FormatEx(AFDateFormats_[Number(pdf)] || AFDateFormats_[0]); }

function AFDate_KeystrokeEx(cFormat) {
  var e = event;
  if (!e.willCommit) return;
  var v = AFMergeChange(e);
  if (v === "" || v === null || v === undefined) return;
  if (!AFParseDateEx(String(v), cFormat))
    AFInvalid_(e, "Invalid date/time: please ensure that the date/time exists. Field [ " + AFTargetName_(e) + " ] should match format " + cFormat);
}

function AFDate_Keystroke(pdf) { AFDate_KeystrokeEx(AFDateFormats_[Number(pdf)] || AFDateFormats_[0]); }

function AFTime_FormatEx(cFormat) { AFDate_FormatEx(cFormat); }

function AFTime_Format(ptf) { AFDate_FormatEx(AFTimeFormats_[Number(ptf)] || AFTimeFormats_[0]); }

function AFTime_KeystrokeEx(cFormat) {
  var e = event;
  if (!e.willCommit) return;
  var v = AFMergeChange(e);
  if (v === "" || v === null || v === undefined) return;
  if (!AFParseTime(String(v), null))
    AFInvalid_(e, "Invalid date/time: please ensure that the date/time exists. Field [ " + AFTargetName_(e) + " ] should match format " + cFormat);
}

function AFTime_Keystroke(ptf) { AFTime_KeystrokeEx(AFTimeFormats_[Number(ptf)] || AFTimeFormats_[0]); }

// nDec decimals; sepStyle 0 "1,234.56", 1 "1234.56", 2 "1.234,56",
// 3 "1234,56", 4 "1'234.56"; negStyle 0 "-1,234.56", 1 red, 2
// "(1,234.56)", 3 red in brackets; currStyle is unused.
function AFNumber_Format(nDec, sepStyle, negStyle, currStyle, strCurrency, bCurrencyPrepend) {
  var e = event, v = e.value;
  if (v === "" || v === null || v === undefined) return;
  sepStyle = Math.min(Math.max(Math.floor(Number(sepStyle) || 0), 0), 4);
  nDec = Math.min(Math.max(Math.floor(Number(nDec) || 0), 0), 15);
  negStyle = Number(negStyle) || 0;
  var n = AFParseNumber_(v, sepStyle, strCurrency);
  if (n === null) { e.value = ""; return; }
  var text = util.printf("%," + sepStyle + "." + nDec + "f", Math.abs(n));
  var neg = n < 0 && /[1-9]/.test(text);
  var cur = strCurrency === undefined || strCurrency === null ? "" : String(strCurrency);
  if (cur != "") text = bCurrencyPrepend ? cur + text : text + cur;
  if (neg) {
    if (negStyle == 2 || negStyle == 3) text = "(" + text + ")";
    else if (negStyle != 1) text = "-" + text;
  }
  if (negStyle == 1 || negStyle == 3) {
    var t = e.target;
    if (t && t.textColor !== undefined) {
      if (neg) t.textColor = color.red;
      else if (color.equal(t.textColor, color.red)) t.textColor = color.black;
    }
  }
  e.value = text;
}

function AFNumber_Keystroke(nDec, sepStyle, negStyle, currStyle, strCurrency, bCurrencyPrepend) {
  var e = event;
  sepStyle = Math.min(Math.max(Math.floor(Number(sepStyle) || 0), 0), 4);
  var v = AFMergeChange(e);
  if (e.willCommit) {
    if (v === "" || v === null || v === undefined || AFTrim_(v) == "") return;
    var n = AFParseNumber_(v, sepStyle, strCurrency);
    if (n === null) { AFInvalid_(e); return; }
    // Grouped, comma-decimal or currency text is kept as the number it is.
    if (typeof v != "number" && !/^[+-]?(\d+\.?\d*|\.\d+)$/.test(AFTrim_(v))) e.value = String(n);
    return;
  }
  var re = sepStyle == 2 || sepStyle == 3 ? /^[+-]?\d*,?\d*$/ : /^[+-]?\d*\.?\d*$/;
  if (!re.test(String(v))) { e.rc = false; app.beep(0); }
}

function AFPercent_Format(nDec, sepStyle, percentPrepend) {
  var e = event, v = e.value;
  if (v === "" || v === null || v === undefined) return;
  sepStyle = Math.min(Math.max(Math.floor(Number(sepStyle) || 0), 0), 4);
  nDec = Math.min(Math.max(Math.floor(Number(nDec) || 0), 0), 15);
  var n = AFParseNumber_(v, sepStyle, "");
  if (n === null) { e.value = ""; return; }
  var text = util.printf("%," + sepStyle + "." + nDec + "f", Math.abs(n) * 100);
  text = percentPrepend ? "%" + text : text + "%";
  if (n < 0 && /[1-9]/.test(text)) text = "-" + text;
  e.value = text;
}

function AFPercent_Keystroke(nDec, sepStyle) {
  var e = event;
  if (e.willCommit && typeof e.value == "string" && /%\s*$|^\s*%/.test(e.value)) {
    // "7%" is 0.07.
    var n = AFParseNumber_(e.value.replace("%", ""), Number(sepStyle) || 0, "");
    if (n === null) { AFInvalid_(e); return; }
    e.value = String(n / 100);
    return;
  }
  AFNumber_Keystroke(nDec, sepStyle, 0, 0, "", true);
}

// psf 0 zip code, 1 zip + 4, 2 phone number, 3 social security number.
function AFSpecial_Format(psf) {
  var e = event, v = e.value;
  if (v === "" || v === null || v === undefined) return;
  var s = String(v), f;
  switch (Number(psf)) {
    case 0: f = "99999"; break;
    case 1: f = "99999-9999"; break;
    case 2: f = s.replace(/\D/g, "").length >= 10 ? "(999) 999-9999" : "999-9999"; break;
    case 3: f = "999-99-9999"; break;
    default: return;
  }
  e.value = util.printx(f, s);
}

function AFSpecial_Keystroke(psf) {
  var e = event, v = AFMergeChange(e);
  if (v === null || v === undefined) return;
  var s = String(v), digits = s.replace(/\D/g, "");
  var kind = Number(psf);
  var max = [5, 9, 10, 9][kind];
  if (max === undefined) return;
  if (!e.willCommit) {
    if (/[^\d\s().-]/.test(s) || digits.length > max) { e.rc = false; app.beep(0); }
    return;
  }
  if (AFTrim_(s) == "") return;
  var ok;
  switch (kind) {
    case 0: ok = /^\s*\d{5}\s*$/.test(s); break;
    case 1: ok = /^\s*\d{5}[\s.-]?\d{4}\s*$/.test(s); break;
    case 2: ok = /^\s*(\(?\d{3}\)?[\s.-]*)?\d{3}[\s.-]?\d{4}\s*$/.test(s); break;
    case 3: ok = /^\s*\d{3}[\s.-]?\d{2}[\s.-]?\d{4}\s*$/.test(s); break;
  }
  if (!ok) AFInvalid_(e);
}

function AFMaskChar_(m, c) {
  if (m == "9") return /\d/.test(c);
  if (m == "A") return /[A-Za-z]/.test(c);
  if (m == "O") return /[A-Za-z0-9]/.test(c);
  if (m == "X") return true;
  return false;
}

// cMask: 9 a digit, A a letter, O a letter or digit, X any character,
// anything else itself. The value must fit the mask; one typed without
// the mask's own characters gets them.
function AFSpecial_KeystrokeEx(cMask) {
  var e = event, mask = String(cMask === undefined || cMask === null ? "" : cMask);
  if (mask == "") return;
  var v = AFMergeChange(e);
  if (v === null || v === undefined) return;
  var s = String(v), i;
  if (!e.willCommit) {
    if (s.length > mask.length) { e.rc = false; app.beep(0); return; }
    for (i = 0; i < s.length; i++) {
      var m = mask.charAt(i);
      if ("9AOX".indexOf(m) >= 0 ? !AFMaskChar_(m, s.charAt(i)) : s.charAt(i) != m) { e.rc = false; app.beep(0); return; }
    }
    return;
  }
  if (s == "") return;
  var fits = s.length == mask.length;
  for (i = 0; fits && i < s.length; i++) {
    var mc = mask.charAt(i);
    fits = "9AOX".indexOf(mc) >= 0 ? AFMaskChar_(mc, s.charAt(i)) : s.charAt(i) == mc;
  }
  if (fits) return;
  var lits = "";
  for (i = 0; i < mask.length; i++) if ("9AOX".indexOf(mask.charAt(i)) < 0) lits += mask.charAt(i);
  var bare = "";
  for (i = 0; i < s.length; i++) if (lits.indexOf(s.charAt(i)) < 0 && s.charAt(i) != " ") bare += s.charAt(i);
  var out = "", j = 0;
  for (i = 0; i < mask.length; i++) {
    var c = mask.charAt(i);
    if ("9AOX".indexOf(c) < 0) { out += c; continue; }
    if (j >= bare.length || !AFMaskChar_(c, bare.charAt(j))) { AFInvalid_(e); return; }
    out += bare.charAt(j++);
  }
  if (j != bare.length) { AFInvalid_(e); return; }
  e.value = out;
}

// The terminal fields a name stands for (a parent's children).
function AFFields_(name) {
  var f = AFDoc_.getField(String(name));
  if (!f) return [];
  var kids = f.getArray ? f.getArray() : null;
  return kids && kids.length ? kids : [f];
}

// cFunction "AVG", "SUM", "PRD", "MIN" or "MAX" over the values of the
// fields named in cFields (an array, or names separated by commas);
// fields that hold no number count as 0.
function AFSimple_Calculate(cFunction, cFields) {
  var names = AFMakeArrayFromList(cFields);
  var fn = String(cFunction).toUpperCase();
  var sum = 0, prd = 1, min = null, max = null, count = 0;
  for (var i = 0; i < names.length; i++) {
    var fields = AFFields_(names[i]);
    for (var j = 0; j < fields.length; j++) {
      var f = fields[j];
      var n = AFMakeNumber(f.value);
      if (n === null) n = 0;
      sum += n;
      prd *= n;
      min = min === null ? n : Math.min(min, n);
      max = max === null ? n : Math.max(max, n);
      count++;
    }
  }
  var r;
  switch (fn) {
    case "AVG": r = count ? sum / count : 0; break;
    case "SUM": r = sum; break;
    case "PRD": r = count ? prd : 0; break;
    case "MIN": r = min === null ? 0 : min; break;
    case "MAX": r = max === null ? 0 : max; break;
    default: throw new TypeError("AFSimple_Calculate: unknown function " + cFunction);
  }
  event.value = r;
}

function AFSimple(cFunction, nValue1, nValue2) {
  var a = Number(nValue1), b = Number(nValue2);
  switch (String(cFunction).toUpperCase()) {
    case "AVG": return (a + b) / 2;
    case "SUM": return a + b;
    case "PRD": return a * b;
    case "MIN": return Math.min(a, b);
    case "MAX": return Math.max(a, b);
  }
  throw new TypeError("AFSimple: unknown function " + cFunction);
}

function AFRange_Validate(bGreaterThan, nGreaterThan, bLessThan, nLessThan) {
  var e = event, v = e.value;
  if (v === "" || v === null || v === undefined) return;
  var n = AFMakeNumber(v);
  if (n === null) return;
  var msg = "";
  if (bGreaterThan && bLessThan) {
    if (n < nGreaterThan || n > nLessThan)
      msg = "Invalid value: must be greater than or equal to " + nGreaterThan + " and less than or equal to " + nLessThan + ".";
  } else if (bGreaterThan) {
    if (n < nGreaterThan) msg = "Invalid value: must be greater than or equal to " + nGreaterThan + ".";
  } else if (bLessThan) {
    if (n > nLessThan) msg = "Invalid value: must be less than or equal to " + nLessThan + ".";
  }
  if (msg != "") {
    app.alert(msg, 0);
    e.rc = false;
  }
}
