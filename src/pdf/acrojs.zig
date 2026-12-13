//! The JavaScript of AcroForm forms: Acrobat's form scripting model, in the
//! sandbox. It runs when a form is filled (forms.setValues: `pdftools
//! fill`, pdftk's fill_form, the editor's fill operation), and for the
//! events of a user's interaction in the editor (forms.runEvent).
//!
//! Order of a fill:
//!   1. The document-level scripts (/Names /JavaScript, in name order) and
//!      the open action run once, after Acrobat's JavaScript library
//!      (acrojs.js: the constants, app and util, the AForm functions).
//!   2. For each value given, in the order of the data: the field's
//!      keystroke script (/AA /K) as Acrobat runs it when a value is
//!      committed (event.willCommit true, event.value the whole value), then
//!      its validate script (/AA /V). Either may change the value or reject
//!      it (event.rc = false): a rejected value is not set, the field keeps
//!      its own, and a note says why (what the script alerted). A check box
//!      or radio button the fill turns runs its mouse-up script (/AA /U)
//!      and action (/A), as a click does.
//!   3. Once the values are in, when anything changed, the calculate
//!      scripts (/AA /C) run once each in /AcroForm /CO order (fields with
//!      one that /CO leaves out follow in field order); a calculated value
//!      goes through the field's validate script before it is set.
//!   4. The format scripts (/AA /F) of the fields whose values changed set
//!      the text their appearances show (event.value), while /V keeps the
//!      value; those appearances, and those of fields whose look scripts
//!      changed (push button captions, check box styles, colours, fonts),
//!      are drawn again.
//! `this.calculateNow()` asks for the calculation of step 3, and
//! `this.calculate = false` turns it off unless asked.
//!
//! Events (the editor, Runner.dispatch): a field's focus and blur (/AA /Fo
//! /Bl), mouse enter, exit, down and up (/E /X /D /U, and on mouse up the
//! widget's action /A), keystrokes as the user types (event.willCommit
//! false: the script may change the change or reject it), a page's open
//! and close (the page's /AA /O /C), the document's WillSave, DidSave,
//! WillClose, WillPrint and DidPrint (the catalog's /AA) and the timers
//! scripts set. Of the other actions buttons carry, ResetForm and Hide
//! are done, the Named page actions move the editor to another page, and
//! those that would reach outside the document (SubmitForm, URI, Launch,
//! ...) are notes. Each event ends as a fill does, with steps 3 and 4
//! when a script changed a value.
//!
//! A Session holds a document's JavaScript context: the editor keeps one
//! per open document, so that the document's scripts run once (when it is
//! opened) and their functions and variables stay for the events and
//! fills that follow; a fill without one makes its own. A context's memory
//! is capped (Limits.run_memory): when it fills up, a new one is made and
//! the document's scripts run again in it quietly (what they would change,
//! say or ask is dropped), then the state of the scripts' objects is put
//! back. That state (a State: js.Saved, the graph of objects the scripts
//! reach, kept whole within its limits or not at all; the timers;
//! this.calculate) is kept after each run; the editor keeps it with each
//! revision of the document, and undo and redo take the scripts back to it
//! (Session.restore). A run dropped at a question leaves it as it was.
//! What could not be kept or put back is said in a note.
//!
//! Scripts see the Acrobat objects forms use: the document (`this`), its
//! fields, `event`, app, util, console, color, display and the other
//! constants (see the host functions below for the properties and
//! methods). doc.path and documentFileName are the document's file name
//! (no directories). Nothing that would reach outside the document runs
//! (submitForm, mailDoc, print, saveAs, importDataObject, app.launchURL,
//! app.openDoc, ...): each call is a note.
//!
//! Dialogs: in the editor (Request.interactive) alerts and app.response
//! are dialogs for the user. A run that comes to a question (an alert with
//! buttons to choose from, app.response) stops and is dropped, with what
//! it changed; the question goes to the user, and the run is made again
//! with the answers given so far (Request.answers, one for each question
//! in order; alerts with only OK take none). Scripts are deterministic, so
//! the run comes to the same dialogs. The document's scripts run before
//! the first request of a session; when that is not the Open event, their
//! questions take the default answer, and the answers are the request's.
//! Elsewhere (a fill from the command line)
//! alerts and console output are notes, an alert is answered with its
//! first button (OK or Yes) and app.response with null, unless answers are
//! given (Request.answers, one for each question).
//!
//! Timers (app.setTimeOut, app.setInterval) fire in the editor: the
//! Session keeps at most max_timers, the client schedules them (no more
//! often than every min_interval ms) and sends a Timer event, at most
//! max_firings in a session. Elsewhere they are notes.
//!
//! Every run is within sandbox.Limits (steps, calls, stack, memory);
//! script errors are notes and never stop the fill. The time scripts see
//! is the request's (Request.now), in UTC.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("sandbox.zig");
const js = @import("js.zig");
const obj = @import("object.zig");
const document = @import("document.zig");
const forms = @import("forms.zig");
const textstr = @import("textstr.zig");
const nametree = @import("nametree.zig");
const meta = @import("meta.zig");
const xfascript = @import("xfascript.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;
const HValue = sandbox.Value;
const Ref = sandbox.Ref;
const Diag = sandbox.Diag;

pub const Note = xfascript.Note;

/// What the functions behind the host objects fail with: a script error
/// or limit, or a damaged document (a script error for the script).
const Error = document.Error || sandbox.Error;

pub const SessionOptions = struct {
    limits: sandbox.Limits = .{},
    /// The document's file name (doc.documentFileName); directories are
    /// dropped.
    file_name: []const u8 = "document.pdf",
};

/// One fill or event.
pub const Request = struct {
    /// The time scripts see, in milliseconds since 1970 (UTC).
    now: i64 = 0,
    /// A user is there: alerts and questions are dialogs, timers are set.
    interactive: bool = false,
    /// Answers to the questions (alerts with a choice, app.response), in
    /// order; alerts with only OK take none.
    answers: []const Answer = &.{},
    /// The request is the document's Open event. In another interactive
    /// request that is the first (the document's scripts run before its
    /// own, as when a viewer loads the document), the questions of the
    /// document's scripts take their default answer, and the answers are
    /// for the request's scripts.
    open: bool = false,
};

/// An answer to a dialog: an alert's button (1 OK, 2 Cancel, 3 No, 4
/// Yes), or the text given to app.response (null: cancelled).
pub const Answer = union(enum) {
    button: u8,
    text: ?[]const u8,
};

/// An alert or a question for the user.
pub const Dialog = struct {
    pub const Kind = enum { alert, response };
    kind: Kind,
    message: []const u8,
    title: []const u8 = "",
    /// An alert's icon (0 error, 1 warning, 2 question, 3 status) and
    /// buttons (0 OK, 1 OK and Cancel, 2 Yes and No, 3 Yes, No and Cancel).
    icon: u8 = 0,
    buttons: u8 = 0,
    /// app.response: the text offered, the label before the entry, and
    /// whether it is a password.
    default: []const u8 = "",
    label: []const u8 = "",
    password: bool = false,
};

/// A timer a script set: the client sends a Timer event with its id
/// after `ms`, and again every `ms` when it repeats.
pub const Timer = struct { id: u32, ms: u32, repeat: bool };

pub const Result = struct {
    notes: []const Note = &.{},
    /// Fields whose values the scripts set (numbered as in the ScriptForm).
    changed: []const usize = &.{},
    /// The scripts changed the document.
    mutated: bool = false,
    /// Alerts to show, in order (interactive).
    dialogs: []const Dialog = &.{},
    /// The question the run stopped at (interactive): the document it
    /// changed is to be dropped, and the run made again with one more
    /// answer (after one for each of `dialogs`).
    ask: ?Dialog = null,
    /// Answers the run took.
    answers_used: usize = 0,
    /// Timers set, and timers no longer set (interactive).
    timers: []const Timer = &.{},
    cleared: []const u32 = &.{},
    /// The field a script gave the focus (Field.setFocus).
    focus: ?[]const u8 = null,
    /// The page a script went to (this.pageNum, Named actions).
    page: ?usize = null,
    /// The event's rc; for a keystroke, the field's text after the change
    /// and the caret (in UTF-16 code units, as in the browser).
    rc: bool = true,
    value: ?[]const u8 = null,
    sel_start: usize = 0,
    sel_end: usize = 0,
};

pub const EventKind = enum {
    open,
    keystroke,
    focus,
    blur,
    mouse_enter,
    mouse_exit,
    mouse_down,
    mouse_up,
    page_open,
    page_close,
    will_save,
    did_save,
    will_close,
    will_print,
    did_print,
    timer,
};

const event_names = [_]struct { []const u8, EventKind }{
    .{ "Open", .open },            .{ "Keystroke", .keystroke },    .{ "Focus", .focus },
    .{ "Blur", .blur },            .{ "MouseEnter", .mouse_enter }, .{ "MouseExit", .mouse_exit },
    .{ "MouseDown", .mouse_down }, .{ "MouseUp", .mouse_up },       .{ "PageOpen", .page_open },
    .{ "PageClose", .page_close }, .{ "WillSave", .will_save },     .{ "DidSave", .did_save },
    .{ "WillClose", .will_close }, .{ "WillPrint", .will_print },   .{ "DidPrint", .did_print },
    .{ "Timer", .timer },
};

/// The event a name stands for ("MouseUp", "PageOpen", "WillSave", ...).
pub fn eventKind(name: []const u8) ?EventKind {
    for (event_names) |e| if (eql(name, e[0])) return e[1];
    return null;
}

/// An event of the editor.
pub const EventIn = struct {
    kind: EventKind,
    /// The field (numbered as in the ScriptForm) and its widget.
    field: ?usize = null,
    widget: usize = 0,
    page: usize = 0,
    /// A keystroke: the field's text before it, the text typed (or
    /// pasted; empty for a deletion) and the part of the text it replaces
    /// (UTF-16 code units).
    value: []const u8 = "",
    change: []const u8 = "",
    sel_start: usize = 0,
    sel_end: usize = 0,
    /// A keystroke that picks an item of a combo box's or list box's list:
    /// the item's export value (event.changeEx; `change` is its text).
    change_ex: ?[]const u8 = null,
    /// A new selection in a list box that takes several items.
    picks: ?Picks = null,
    timer: u32 = 0,
};

/// A list box that takes several items (Ff MultiSelect) selected others:
/// the text of the items selected before, and the text and export values
/// of those selected now. Its keystroke script sees them as Acrobat gives
/// them: event.value the text before, event.change and event.changeEx the
/// items now, each a string for one item and an array for several.
pub const Picks = struct {
    before: []const []const u8 = &.{},
    change: []const []const u8 = &.{},
    change_ex: []const []const u8 = &.{},
};

/// Acrobat's JavaScript library for forms.
const library = @embedFile("acrojs.js");

/// Most notes reported; the rest are counted.
const max_notes = 100;
/// Longest note, in bytes.
const max_note = 400;
/// Longest dialog text, in bytes.
const max_dialog = 4000;
/// Most alerts shown after one run.
const max_dialogs = 32;
/// Most answers a request may give.
pub const max_answers = 64;
/// What scripts may set in all (values and properties, counted with an
/// overhead for each change), so a runaway script cannot fill memory with
/// field changes before its step budget is gone.
const max_set_bytes = 16 << 20;
const set_overhead = 256;
/// Longest script chain followed (/Next actions).
const max_actions = 32;
/// Most scripts this.addScript adds in one request.
const max_added_scripts = 1000;
/// Timers: most set at once, the shortest interval, most firings in a
/// session, longest script.
pub const max_timers = 16;
pub const min_interval = 200;
const max_firings = 1000;
const max_timer_script = 64 << 10;
/// Longest change a keystroke tries one character at a time when the
/// whole is rejected.
const max_split_change = 256;

const Trigger = enum {
    keystroke,
    validate,
    calculate,
    format,
    mouse_up,
    mouse_down,
    mouse_enter,
    mouse_exit,
    focus,
    blur,
    page_open,
    page_close,
    will_save,
    did_save,
    will_close,
    will_print,
    did_print,
    timer,

    fn text(t: Trigger) []const u8 {
        return switch (t) {
            .keystroke => "keystroke",
            .validate => "validate",
            .calculate => "calculate",
            .format => "format",
            .mouse_up => "mouse up",
            .mouse_down => "mouse down",
            .mouse_enter => "mouse enter",
            .mouse_exit => "mouse exit",
            .focus => "focus",
            .blur => "blur",
            .page_open => "open",
            .page_close => "close",
            .will_save => "WillSave",
            .did_save => "DidSave",
            .will_close => "WillClose",
            .will_print => "WillPrint",
            .did_print => "DidPrint",
            .timer => "timer",
        };
    }

    fn eventName(t: Trigger) []const u8 {
        return switch (t) {
            .keystroke => "Keystroke",
            .validate => "Validate",
            .calculate => "Calculate",
            .format => "Format",
            .mouse_up => "Mouse Up",
            .mouse_down => "Mouse Down",
            .mouse_enter => "Mouse Enter",
            .mouse_exit => "Mouse Exit",
            .focus => "Focus",
            .blur => "Blur",
            .page_open => "Open",
            .page_close => "Close",
            .will_save => "WillSave",
            .did_save => "DidSave",
            .will_close => "WillClose",
            .will_print => "WillPrint",
            .did_print => "DidPrint",
            .timer => "Exec",
        };
    }

    fn eventType(t: Trigger) []const u8 {
        return switch (t) {
            .page_open, .page_close => "Page",
            .will_save, .did_save, .will_close, .will_print, .did_print => "Doc",
            .timer => "App",
            else => "Field",
        };
    }

    fn onField(t: Trigger) bool {
        return eql(t.eventType(), "Field");
    }
};

/// A script of the document.
const Code = struct { text: []const u8 };

/// A script compiled in a context (null when it does not compile).
const Compiled = struct { script: ?js.Script, message: []const u8 = "", line: u32 = 0 };

const DocScript = struct { name: []const u8, code: *Code };

const FieldInfo = struct {
    index: usize,
    kind: forms.Kind,
    k: ?*Code = null,
    v: ?*Code = null,
    c: ?*Code = null,
    f: ?*Code = null,
    /// The value before the fill set it.
    before: ?[]const u8 = null,
    /// The fill set the value.
    given: bool = false,
    /// A script set the value.
    by_script: bool = false,
    /// A script changed how the field looks.
    restyled: bool = false,
    /// What the format script made of the value.
    shown: ?[]const u8 = null,
    /// Script errors already noted.
    reported: std.EnumSet(Trigger) = .empty,
};

/// A field, a widget of one (`getField("name.1")`) or a parent field, as
/// scripts hold them: by name, so that the objects outlive the document
/// a request opened (the context outlives them all).
const Handle = struct {
    name: []const u8,
    widget: usize = 0,
    /// The field's number in the request `gen` (ScriptForm numbering).
    gen: u64 = 0,
    index: usize = 0,
};

/// A field that is not terminal: its terminal fields.
const Group = struct { name: []const u8, members: []const usize };

const ref_doc: u8 = 1;
const ref_field: u8 = 2;
const ref_widget: u8 = 3;
const ref_group: u8 = 4;
const ref_event: u8 = 5;
const ref_info: u8 = 6;
const ref_host: u8 = 7;

const Event = struct {
    trigger: ?Trigger = null,
    target: ?usize = null,
    source: ?usize = null,
    value: HValue = .{ .string = "" },
    change: []const u8 = "",
    change_ex: []const u8 = "",
    /// event.change and event.changeEx of a list box's selection of
    /// several items (Picks).
    changes: ?HValue = null,
    changes_ex: ?HValue = null,
    will_commit: bool = false,
    rc: bool = true,
    sel_start: f64 = 0,
    sel_end: f64 = 0,
    commit_key: f64 = 0,
};

/// What is running, for notes.
const Where = union(enum) {
    library,
    doc: []const u8,
    open,
    field: struct { i: usize, t: Trigger },
    page: struct { p: usize, t: Trigger },
    event: Trigger,
};

const TimerEntry = struct { id: u32, ms: u32, repeat: bool, script: []u8 };

/// A context's state, kept with a revision of the document so that undo
/// and redo take the scripts back to it (Session.restore): the scripts'
/// objects (js.Saved: all they reach from the global scope; host objects
/// as references), the timers set and this.calculate. Shared: retain,
/// release.
pub const State = struct {
    gpa: Allocator,
    refs: u32 = 1,
    arena: std.heap.ArenaAllocator,
    /// The context's objects (js.Saved: whole, or nothing past its limits),
    /// in `block`.
    saved: js.Saved = .{},
    block: ?[]align(16) u8 = null,
    timers: []const TimerEntry = &.{},
    next_timer: u32 = 1,
    calc_enabled: bool = true,
    /// The memory it takes.
    bytes: usize = 0,
    /// When it was kept (state_clock): the oldest are dropped first.
    serial: u64 = 0,

    pub fn retain(st: *State) *State {
        st.refs += 1;
        return st;
    }

    pub fn release(st: *State) void {
        st.refs -= 1;
        if (st.refs > 0) return;
        if (st.block) |b| st.gpa.free(b);
        st.arena.deinit();
        st.gpa.destroy(st);
    }

    fn same(x: *const State, y: *const State) bool {
        if (x.next_timer != y.next_timer or x.calc_enabled != y.calc_enabled or x.timers.len != y.timers.len) return false;
        for (x.timers, y.timers) |t, u| {
            if (t.id != u.id or t.ms != u.ms or t.repeat != u.repeat or !eql(t.script, u.script)) return false;
        }
        return x.saved.eql(&y.saved);
    }

    /// Keep `draft` (a save in `tmp`, which takes up to `bound` bytes) in a
    /// block of its own, as small as it can be.
    fn keep(st: *State, draft: *const js.Saved, bound: usize, tmp: Allocator) Allocator.Error!void {
        if (!draft.complete) {
            st.saved = draft.*;
            return;
        }
        var measure: std.heap.FixedBufferAllocator = .init(try tmp.alignedAlloc(u8, .@"16", bound + 4096));
        _ = try draft.dupe(measure.allocator(), tmp);
        const block = try st.gpa.alignedAlloc(u8, .@"16", measure.end_index);
        st.block = block;
        var fba: std.heap.FixedBufferAllocator = .init(block);
        st.saved = try draft.dupe(fba.allocator(), tmp);
    }

    /// Why the context's objects were not kept (null: they were).
    pub fn notKept(st: *const State) ?[]const u8 {
        if (st.saved.complete) return null;
        return switch (st.saved.over orelse .values) {
            .values => state_values_text,
            .bytes => state_bytes_text,
            .unsupported => state_unsupported_text,
        };
    }

    fn hasTimer(st: *const State, id: u32) bool {
        for (st.timers) |t| if (t.id == id) return true;
        return false;
    }
};

/// Counts the states kept (State.serial).
var state_clock: std.atomic.Value(u64) = .init(0);

/// The limits of a state kept, as notes say them.
const state_limits: js.Saved.Limits = .{};
const state_values_text = std.fmt.comptimePrint("more than {d} values", .{state_limits.values});
const state_bytes_text = std.fmt.comptimePrint("more than {d} MB of text", .{state_limits.bytes >> 20});
const state_unsupported_text = "a generator was running, or a built-in function held a state that cannot be copied";

/// What a restore changed of the timers: those to set again (the client
/// schedules them) and those gone; and what it could not put back.
pub const Restored = struct {
    timers: []const Timer = &.{},
    cleared: []const u32 = &.{},
    notes: []const []const u8 = &.{},
};

/// What format scripts showed for a field: its last few values and their
/// text.
const Shown = struct {
    len: u8 = 0,
    items: [shown_kept]struct { value: []u8, text: []u8 } = undefined,
};
const shown_kept = 4;
const max_shown_fields = 4096;
const max_shown_text = 1024;
/// Most bytes the texts kept take in all (counted in Session.memory).
const max_shown_bytes = 4 << 20;
/// What a kept text costs besides its bytes.
const shown_overhead = 64;

/// The JavaScript context of a document, and what outlives one request:
/// the editor keeps one for each open document.
pub const Session = struct {
    gpa: Allocator,
    limits: sandbox.Limits,
    file_name: []u8,
    ctx: ?*js.Context = null,
    ctx_limit: sandbox.LimitedAllocator = undefined,
    ctx_arena: std.heap.ArenaAllocator = undefined,
    budget: sandbox.Budget = .{},
    d: Diag = .{},
    /// The field, widget and group objects of the context, by kind, widget
    /// and name, and the scripts compiled in it, by their text (both in
    /// the context's memory).
    handles: std.StringHashMapUnmanaged(*Handle) = .empty,
    compiled: std.StringHashMapUnmanaged(Compiled) = .empty,
    /// The context is being made (the library and document scripts run).
    building: bool = false,
    /// The runner of the request in progress.
    cur: ?*Runner = null,
    /// Requests made (Handle.gen).
    gen: u64 = 0,
    /// The document's scripts ran.
    started: bool = false,
    /// this.calculate.
    calc_enabled: bool = true,
    /// The page the user is on (this.pageNum).
    page: usize = 0,
    timers: std.ArrayList(TimerEntry) = .empty,
    next_timer: u32 = 1,
    fired: usize = 0,
    /// The text format scripts show for fields (the editor shows it in a
    /// field that does not have the focus), by field name.
    shown: std.StringHashMapUnmanaged(Shown) = .empty,
    shown_bytes: usize = 0,
    /// The context's state as the last run left it (or a restore): what
    /// a context made again gets back, what a dropped run's changes go
    /// back to, and what undo keeps with a revision (current).
    state: ?*State = null,
    /// The context was dropped to save memory (evict): the run that makes
    /// it again says so.
    evicted: bool = false,

    pub fn create(gpa: Allocator, o: SessionOptions) !*Session {
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .limits = o.limits, .file_name = try gpa.dupe(u8, baseName(o.file_name)) };
        return s;
    }

    pub fn destroy(s: *Session) void {
        s.dropContext();
        if (s.state) |st| st.release();
        for (s.timers.items) |t| s.gpa.free(t.script);
        s.timers.deinit(s.gpa);
        var it = s.shown.iterator();
        while (it.next()) |e| {
            for (e.value_ptr.items[0..e.value_ptr.len]) |x| {
                s.gpa.free(x.value);
                s.gpa.free(x.text);
            }
            s.gpa.free(e.key_ptr.*);
        }
        s.shown.deinit(s.gpa);
        s.gpa.free(s.file_name);
        s.gpa.destroy(s);
    }

    /// Memory the context takes (0 without one).
    pub fn memory(s: *const Session) usize {
        return (if (s.ctx != null) s.ctx_limit.used else 0) + s.shown_bytes;
    }

    /// Drop the context to save memory (for other documents' scripts): it
    /// is made again when the scripts next run, the document's scripts
    /// quietly, with the data of their variables put back, and that run
    /// says so in a note.
    pub fn evict(s: *Session) void {
        if (s.ctx == null or s.cur != null) return;
        s.dropContext();
        s.evicted = true;
    }

    /// The scripts' state now, for the caller to keep with the document as
    /// it is (release it): null before they first ran.
    pub fn current(s: *Session) ?*State {
        return if (s.state) |st| st.retain() else null;
    }

    /// Take the scripts back to `st` (undo, redo to the revision it was
    /// kept with): their variables' data, their timers (those set since
    /// are cleared, those cleared since set again) and this.calculate.
    /// The timers to set and clear are in `a`.
    pub fn restore(s: *Session, st: *State, a: Allocator) Allocator.Error!Restored {
        var set: std.ArrayList(Timer) = .empty;
        var cleared: std.ArrayList(u32) = .empty;
        for (s.timers.items) |t| if (!st.hasTimer(t.id)) try cleared.append(a, t.id);
        for (st.timers) |t| if (s.findTimer(t.id) == null) try set.append(a, .{ .id = t.id, .ms = t.ms, .repeat = t.repeat });
        var timers: std.ArrayList(TimerEntry) = try .initCapacity(s.gpa, st.timers.len);
        errdefer {
            for (timers.items) |t| s.gpa.free(t.script);
            timers.deinit(s.gpa);
        }
        for (st.timers) |t| timers.appendAssumeCapacity(.{ .id = t.id, .ms = t.ms, .repeat = t.repeat, .script = try s.gpa.dupe(u8, t.script) });
        for (s.timers.items) |t| s.gpa.free(t.script);
        s.timers.deinit(s.gpa);
        s.timers = timers;
        s.next_timer = @max(s.next_timer, st.next_timer);
        s.calc_enabled = st.calc_enabled;
        var notes: std.ArrayList([]const u8) = .empty;
        if (st.notKept()) |why| {
            try notes.append(a, try std.fmt.allocPrint(a, "the form scripts' objects at that point could not be kept ({s}): their variables were left as they are", .{why}));
        } else if (s.ctx) |ctx| {
            // A context that cannot take it back is made again, and gets it then.
            if (ctx.restore(&st.saved, a, s.hostNames())) |got| {
                if (try lostNote(a, got)) |n| try notes.append(a, n);
            } else |_| s.dropContext();
        }
        const keep = st.retain();
        if (s.state) |old| old.release();
        s.state = keep;
        return .{ .timers = set.items, .cleared = cleared.items, .notes = notes.items };
    }

    /// Keep the context's state as a run left it (unless it is the same).
    fn keepState(s: *Session) Allocator.Error!void {
        const ctx = s.ctx orelse return;
        const st = try s.gpa.create(State);
        st.* = .{ .gpa = s.gpa, .arena = .init(s.gpa), .next_timer = s.next_timer, .calc_enabled = s.calc_enabled };
        errdefer st.release();
        const a = st.arena.allocator();
        var tmp: std.heap.ArenaAllocator = .init(s.gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const draft = try ctx.save(ta, ta, state_limits, s.hostNames());
        try st.keep(&draft, tmp.queryCapacity(), ta);
        const timers = try a.alloc(TimerEntry, s.timers.items.len);
        for (s.timers.items, timers) |t, *o| o.* = .{ .id = t.id, .ms = t.ms, .repeat = t.repeat, .script = try a.dupe(u8, t.script) };
        st.timers = timers;
        if (s.state) |old| {
            if (old.same(st)) {
                st.release();
                return;
            }
            old.release();
        }
        st.bytes = st.arena.queryCapacity() + if (st.block) |b| b.len else 0;
        st.serial = state_clock.fetchAdd(1, .monotonic) + 1;
        s.state = st;
    }

    /// The timers set, in the order they were.
    pub fn activeTimers(s: *const Session, a: Allocator) ![]Timer {
        const out = try a.alloc(Timer, s.timers.items.len);
        for (s.timers.items, out) |t, *o| o.* = .{ .id = t.id, .ms = t.ms, .repeat = t.repeat };
        return out;
    }

    /// The text field `name`'s format script shows for `value`, when it
    /// formatted that value.
    pub fn displayText(s: *const Session, name: []const u8, value: []const u8) ?[]const u8 {
        const e = s.shown.getPtr(name) orelse return null;
        for (e.items[0..e.len]) |x| if (eql(x.value, value)) return x.text;
        return null;
    }

    fn setShown(s: *Session, name: []const u8, value: []const u8, text: []const u8) Allocator.Error!void {
        if (value.len > max_shown_text or text.len > max_shown_text) return;
        if (!s.shown.contains(name) and s.shown.count() >= max_shown_fields) return;
        const cost = value.len + text.len + name.len + shown_overhead;
        if (s.shown_bytes + cost > max_shown_bytes) return;
        const gpa = s.gpa;
        const v = try gpa.dupe(u8, value);
        errdefer gpa.free(v);
        const t = try gpa.dupe(u8, text);
        errdefer gpa.free(t);
        const gop = try s.shown.getOrPut(gpa, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = gpa.dupe(u8, name) catch |err| {
                _ = s.shown.remove(name);
                return err;
            };
            gop.value_ptr.* = .{};
        }
        const e = gop.value_ptr;
        // The newest first; a value formatted again moves to the front.
        var at: usize = e.len;
        for (e.items[0..e.len], 0..) |x, k| if (eql(x.value, value)) {
            at = k;
            break;
        };
        if (at == e.len and e.len == shown_kept) at = shown_kept - 1;
        if (at < e.len) {
            s.shown_bytes -|= e.items[at].value.len + e.items[at].text.len + name.len + shown_overhead;
            gpa.free(e.items[at].value);
            gpa.free(e.items[at].text);
        } else e.len += 1;
        s.shown_bytes += cost;
        var k = at;
        while (k > 0) : (k -= 1) e.items[k] = e.items[k - 1];
        e.items[0] = .{ .value = v, .text = t };
    }

    /// The object of a field, widget or parent field in the context (one
    /// for each, so identity holds); `a` for a long name's key.
    fn handle(s: *Session, a: Allocator, kind: u8, name: []const u8, widget: usize) !*Handle {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{d}:{d}:{s}", .{ kind, widget, name }) catch try std.fmt.allocPrint(a, "{d}:{d}:{s}", .{ kind, widget, name });
        if (s.handles.get(key)) |h| return h;
        const ca = s.ctx_arena.allocator();
        const h = try ca.create(Handle);
        h.* = .{ .name = try ca.dupe(u8, name), .widget = widget };
        try s.handles.put(ca, try ca.dupe(u8, key), h);
        return h;
    }

    /// How the context's host objects are named for another context (the
    /// state kept, js.Saved): the document, event and the like by kind,
    /// fields, widgets and parent fields by kind, widget and name.
    fn hostNames(s: *Session) js.Hosts {
        return .{ .ctx = s, .key = hostKey, .ref = hostRef, .lasting = hostLasting };
    }

    /// The script library is the program's own: a state does not copy it.
    fn hostLasting(_: *anyopaque, text: []const u8) ?[]const u8 {
        return if (eql(text, library)) library else null;
    }

    fn hostKey(ctx: *anyopaque, a: Allocator, r: Ref) Allocator.Error!?[]const u8 {
        const s: *Session = @ptrCast(@alignCast(ctx));
        return switch (r.kind) {
            ref_doc, ref_event, ref_info, ref_host => if (r.ptr == @as(*anyopaque, s)) try std.fmt.allocPrint(a, "{d}", .{r.kind}) else null,
            ref_field, ref_widget, ref_group => blk: {
                const h = Runner.handleOf(r);
                break :blk try std.fmt.allocPrint(a, "{d}:{d}:{s}", .{ r.kind, h.widget, h.name });
            },
            else => null,
        };
    }

    fn hostRef(ctx: *anyopaque, key: []const u8) Allocator.Error!?Ref {
        const s: *Session = @ptrCast(@alignCast(ctx));
        var parts = std.mem.splitScalar(u8, key, ':');
        const kind = std.fmt.parseInt(u8, parts.first(), 10) catch return null;
        const widget_text = parts.next() orelse return switch (kind) {
            ref_doc, ref_event, ref_info, ref_host => .{ .ptr = s, .kind = kind },
            else => null,
        };
        if (kind != ref_field and kind != ref_widget and kind != ref_group or s.ctx == null) return null;
        const widget = std.fmt.parseInt(usize, widget_text, 10) catch return null;
        const name = parts.rest();
        return .{ .ptr = try s.handle(s.ctx_arena.allocator(), kind, name, widget), .kind = kind };
    }

    fn dropContext(s: *Session) void {
        if (s.ctx == null) return;
        s.ctx_arena.deinit();
        s.ctx = null;
        s.handles = .empty;
        s.compiled = .empty;
    }

    fn host(s: *Session) sandbox.Host {
        return .{ .ctx = s, .vt = &Runner.vtable };
    }

    fn findTimer(s: *const Session, id: u32) ?usize {
        for (s.timers.items, 0..) |t, n| if (t.id == id) return n;
        return null;
    }

    fn removeTimer(s: *Session, id: u32) void {
        const n = s.findTimer(id) orelse return;
        s.gpa.free(s.timers.items[n].script);
        _ = s.timers.orderedRemove(n);
    }
};

/// The file name of a path: what follows the last slash or backslash.
fn baseName(path: []const u8) []const u8 {
    var p = path;
    if (std.mem.lastIndexOfAny(u8, p, "/\\")) |i| p = p[i + 1 ..];
    return if (p.len == 0) "document.pdf" else p;
}

pub const Runner = struct {
    sess: *Session,
    /// The session is the runner's own (a fill without one).
    own_session: bool = false,
    form: *forms.ScriptForm,
    doc: *Document,
    gpa: Allocator,
    /// Lives as long as the request.
    a: Allocator,
    req: Request,
    budget: *sandbox.Budget,
    d: *Diag,
    fields: []FieldInfo,
    /// Fields with calculate scripts, in calculation order.
    order: std.ArrayList(usize) = .empty,
    doc_scripts: []const DocScript,
    /// The JavaScript of the document's open action.
    open_code: ?*Code = null,
    ev: Event = .{},
    where: Where = .library,
    notes: std.ArrayList(Note) = .empty,
    noted: std.StringHashMapUnmanaged(void) = .empty,
    dropped: usize = 0,
    /// Alerts held back while a keystroke or validate script runs: the
    /// message of a rejection.
    holding: bool = false,
    alerts: std.ArrayList([]const u8) = .empty,
    stopped: bool = false,
    calc_requested: bool = false,
    in_calc: bool = false,
    /// The field the fill set last (event.source of calculations).
    source: ?usize = null,
    set_bytes: usize = 0,
    groups: std.StringHashMapUnmanaged(*Group) = .empty,
    /// The names of the parent fields (each prefix of a field's name
    /// before a dot), made when a name is first not found: a look-up of a
    /// name no field has is then no scan of the fields.
    parents: ?std.StringHashMapUnmanaged(void) = null,
    /// The text of `where` (whereText: notes ask for it on every call).
    where_text: ?struct { w: Where, text: []const u8 } = null,
    /// The scripts this.addScript added (the name tree is written once
    /// the scripts are done: writeScripts).
    added_scripts: std.ArrayHashMapUnmanaged([]const u8, Object, std.array_hash_map.StringContext, true) = .empty,
    /// The document's scripts run again in a new context: what they
    /// change, say and ask is dropped.
    quiet: bool = false,
    mutated: bool = false,
    answer_at: usize = 0,
    dialogs: std.ArrayList(Dialog) = .empty,
    ask: ?Dialog = null,
    timers_set: std.ArrayList(Timer) = .empty,
    timers_cleared: std.ArrayList(u32) = .empty,
    focus: ?[]const u8 = null,
    goto_page: ?usize = null,
    /// The document's scripts ran in this run (the session's first).
    opened: bool = false,
    /// Questions take their default answer (the document's scripts, run
    /// before the first request's own).
    defaults: bool = false,
    /// Format every field's value, to know what it shows (Open).
    format_all: bool = false,
    out: struct { rc: bool = true, value: ?[]const u8 = null, sel_start: usize = 0, sel_end: usize = 0 } = .{},

    pub fn deinit(r: *Runner) void {
        if (r.sess.cur == r) r.sess.cur = null;
        if (r.own_session) r.sess.destroy();
    }

    // Notes

    fn note(r: *Runner, level: Note.Level, comptime fmt: []const u8, args: anytype) !void {
        if (r.quiet) return;
        if (r.notes.items.len >= max_notes) {
            r.dropped += 1;
            return;
        }
        // Kept only when new: a script may say the same (or a megabyte)
        // on every call.
        var buf: [max_clean]u8 = undefined;
        const text = noteText(&buf, fmt, args);
        const gop = try r.noted.getOrPut(r.a, text);
        if (gop.found_existing) return;
        const kept = r.a.dupe(u8, text) catch |e| {
            _ = r.noted.remove(text);
            return e;
        };
        gop.key_ptr.* = kept;
        try r.notes.append(r.a, .{ .level = level, .text = kept });
    }

    /// "Total (calculate)", "document script 'init'" (the last one asked
    /// for kept).
    fn whereText(r: *Runner, w: Where) ![]const u8 {
        if (r.where_text) |c| if (std.meta.eql(c.w, w)) return c.text;
        const text = try r.whereTextOf(w);
        r.where_text = .{ .w = w, .text = text };
        return text;
    }

    fn whereTextOf(r: *Runner, w: Where) ![]const u8 {
        return switch (w) {
            .library => "the AcroForm script library",
            .doc => |name| try std.fmt.allocPrint(r.a, "document script '{s}'", .{name}),
            .open => "the document's open action",
            .field => |f| try std.fmt.allocPrint(r.a, "{s} ({s})", .{ r.form.name(f.i), f.t.text() }),
            .page => |p| try std.fmt.allocPrint(r.a, "page {d} ({s})", .{ p.p + 1, p.t.text() }),
            .event => |t| if (t == .timer) "a timer" else try std.fmt.allocPrint(r.a, "the document's {s} action", .{t.text()}),
        };
    }

    fn scriptError(r: *Runner, w: Where, msg: []const u8, line: u32) !void {
        switch (w) {
            .field => |f| {
                const fi = &r.fields[f.i];
                if (fi.reported.contains(f.t)) return;
                fi.reported.insert(f.t);
                if (line > 0) {
                    try r.note(.warning, "script error in {s} ({s}, line {d}): {s}", .{ r.form.name(f.i), f.t.text(), line, msg });
                } else try r.note(.warning, "script error in {s} ({s}): {s}", .{ r.form.name(f.i), f.t.text(), msg });
            },
            else => {
                const where = try r.whereText(w);
                if (line > 0) {
                    try r.note(.warning, "script error in {s}, line {d}: {s}", .{ where, line, msg });
                } else try r.note(.warning, "script error in {s}: {s}", .{ where, msg });
            },
        }
    }

    fn halt(r: *Runner, why: []const u8) !void {
        if (!r.stopped) try r.note(.warning, "scripts stopped: {s}", .{why});
        r.stopped = true;
    }

    /// Console output: held back while a keystroke or validate script
    /// runs (outside the editor), else a note.
    fn message(r: *Runner, text: []const u8) !void {
        if (r.quiet) return;
        if (r.holding and !r.req.interactive) {
            if (r.alerts.items.len < 8) try r.alerts.append(r.a, try cleanText(r.a, text));
            return;
        }
        try r.note(.info, "{s}: message: {s}", .{ try r.whereText(r.where), text });
    }

    /// After a keystroke or validate script accepted a value: what it
    /// alerted (notes, outside the editor, where alerts were dialogs).
    fn flushAlerts(r: *Runner) !void {
        if (!r.req.interactive) for (r.alerts.items) |t| try r.note(.info, "{s}: message: {s}", .{ try r.whereText(r.where), t });
        r.alerts.clearRetainingCapacity();
    }

    fn alertText(r: *Runner) ![]const u8 {
        if (r.alerts.items.len == 0) return "";
        return std.fmt.allocPrint(r.a, " ({s})", .{try std.mem.join(r.a, "; ", r.alerts.items)});
    }

    /// Before a script changes the document: false when the change is to
    /// be dropped (a quiet run); it counts against max_set_bytes.
    fn mutate(r: *Runner, len: usize) sandbox.Error!bool {
        if (r.quiet) return false;
        r.set_bytes += len + set_overhead;
        if (r.set_bytes > max_set_bytes) {
            r.halt("the scripts changed the form too often") catch {};
            r.d.message = "the scripts changed the form too often";
            return error.ScriptError;
        }
        r.mutated = true;
        return true;
    }

    // Dialogs

    fn nextAnswer(r: *Runner) ?Answer {
        if (r.answer_at >= r.req.answers.len) return null;
        defer r.answer_at += 1;
        return r.req.answers[r.answer_at];
    }

    /// Stop the run at a question: the request is made again with its
    /// answer.
    fn awaitAnswer(r: *Runner, dlg: Dialog) sandbox.Error {
        r.ask = dlg;
        r.stopped = true;
        r.d.message = "waiting for an answer";
        return error.StepLimit;
    }

    /// app.alert(cMsg, nIcon, nType, cTitle): the button pressed.
    fn alert(r: *Runner, a: Allocator, args: []const HValue) Error!HValue {
        const buttons = smallArg(args, 2, 3);
        const default: u8 = if (buttons >= 2) 4 else 1;
        if (r.quiet) return num(default);
        const msg = try r.textOf(a, arg(args, 0), 0);
        if (r.req.interactive) {
            if (r.holding and r.alerts.items.len < 8) try r.alerts.append(r.a, try cleanText(r.a, msg));
            if (buttons > 0 and r.defaults) {
                try r.note(.info, "{s}: message: {s} (answered {s})", .{ try r.whereText(r.where), msg, buttonName(default) });
                return num(default);
            }
            if (buttons > 0) if (r.nextAnswer()) |ans| return num(buttonAnswer(buttons, ans) orelse default);
            const dlg: Dialog = .{
                .kind = .alert,
                .message = try dialogText(r.a, msg),
                .title = try dialogText(r.a, try r.textOf(a, arg(args, 3), 0)),
                .icon = smallArg(args, 1, 3),
                .buttons = buttons,
            };
            if (buttons == 0) {
                if (r.dialogs.items.len < max_dialogs) try r.dialogs.append(r.a, dlg);
                return num(1);
            }
            return r.awaitAnswer(dlg);
        }
        var answer = default;
        if (buttons > 0) if (r.nextAnswer()) |ans| {
            answer = buttonAnswer(buttons, ans) orelse default;
        };
        const text = if (buttons > 0) try std.fmt.allocPrint(a, "{s} (answered {s})", .{ msg, buttonName(answer) }) else msg;
        if (r.holding) {
            if (r.alerts.items.len < 8) try r.alerts.append(r.a, try cleanText(r.a, text));
        } else try r.note(.info, "{s}: message: {s}", .{ try r.whereText(r.where), text });
        return num(answer);
    }

    /// app.response(cQuestion, cTitle, cDefault, bPassword, cLabel): the
    /// text given, null when cancelled.
    fn response(r: *Runner, a: Allocator, args: []const HValue) Error!HValue {
        if (r.quiet) return .null;
        const question = try r.textOf(a, arg(args, 0), 0);
        if (r.req.interactive) {
            if (r.defaults) {
                try r.note(.info, "{s}: question not answered (null): {s}", .{ try r.whereText(r.where), question });
                return .null;
            }
            if (r.nextAnswer()) |ans| return switch (ans) {
                .text => |t| if (t) |s| HValue{ .string = s } else .null,
                .button => .null,
            };
            return r.awaitAnswer(.{
                .kind = .response,
                .message = try dialogText(r.a, question),
                .title = try dialogText(r.a, try r.textOf(a, arg(args, 1), 0)),
                .default = try dialogText(r.a, try r.textOf(a, arg(args, 2), 0)),
                .password = truthy(arg(args, 3)),
                .label = try dialogText(r.a, try r.textOf(a, arg(args, 4), 0)),
            });
        }
        const where = try r.whereText(r.where);
        if (r.nextAnswer()) |ans| switch (ans) {
            .text => |t| if (t) |s| {
                try r.note(.info, "{s}: question answered: {s}", .{ where, question });
                return .{ .string = s };
            },
            .button => {},
        };
        try r.note(.info, "{s}: question not answered (null): {s}", .{ where, question });
        return .null;
    }

    // Timers

    /// app.setTimeOut, app.setInterval: the timer's id (0 when not set).
    fn setTimer(r: *Runner, a: Allocator, args: []const HValue) Error!HValue {
        if (r.quiet) return num(0);
        const what = try r.textOf(a, arg(args, 0), 0);
        const where = try r.whereText(r.where);
        if (!r.req.interactive) {
            try r.note(.info, "{s}: {s}: the script it schedules does not run", .{ where, what });
            return num(0);
        }
        const s = r.sess;
        const script = try r.textOf(a, arg(args, 1), 0);
        if (s.timers.items.len >= max_timers) {
            try r.note(.warning, "{s}: {s}: no more than {d} timers are kept; this one was not set", .{ where, what, max_timers });
            return num(0);
        }
        if (script.len > max_timer_script) {
            try r.note(.warning, "{s}: {s}: the script is too long; the timer was not set", .{ where, what });
            return num(0);
        }
        const ms_arg = number(arg(args, 2)) orelse 0;
        const ms: u32 = @intFromFloat(std.math.clamp(ms_arg, min_interval, 86_400_000));
        const id = s.next_timer;
        s.next_timer = if (s.next_timer == std.math.maxInt(u32)) 1 else s.next_timer + 1;
        const copy = try s.gpa.dupe(u8, script);
        errdefer s.gpa.free(copy);
        const repeat = truthy(arg(args, 3));
        try s.timers.append(s.gpa, .{ .id = id, .ms = ms, .repeat = repeat, .script = copy });
        try r.timers_set.append(r.a, .{ .id = id, .ms = ms, .repeat = repeat });
        return num(id);
    }

    /// app.clearTimeOut, app.clearInterval (done when the run is kept).
    fn clearTimer(r: *Runner, id_arg: HValue) !void {
        const x = number(id_arg) orelse return;
        if (!(x >= 1 and x <= std.math.maxInt(u32))) return;
        const id: u32 = @intFromFloat(x);
        if (r.sess.findTimer(id) == null) return;
        if (std.mem.indexOfScalar(u32, r.timers_cleared.items, id) == null) try r.timers_cleared.append(r.a, id);
    }

    // Running

    /// The JavaScript context, made (with the library and the document's
    /// scripts run in it) when first needed.
    fn context(r: *Runner) Allocator.Error!?*js.Context {
        const s = r.sess;
        if (s.ctx) |c| return c;
        if (r.stopped or s.building) return null;
        s.building = true;
        defer s.building = false;
        s.ctx_limit = .init(s.gpa, s.limits.run_memory);
        s.ctx_arena = .init(s.ctx_limit.allocator());
        s.ctx = js.Context.init(s.ctx_arena.allocator(), s.host(), &s.budget, &s.d) catch {
            s.ctx_arena.deinit();
            s.ctx = null;
            try r.halt("no memory for the scripts");
            return null;
        };
        var lib: Code = .{ .text = library };
        if (!try r.run(.library, &lib)) {
            s.dropContext();
            try r.halt("the AcroForm script library failed");
            return null;
        }
        // The document's scripts run once in a session: in a context made
        // again later, quietly.
        const saved = r.quiet;
        r.quiet = saved or s.started;
        defer r.quiet = saved;
        r.opened = !r.quiet;
        const saved_defaults = r.defaults;
        r.defaults = r.opened and r.req.interactive and !r.req.open;
        for (r.doc_scripts) |ds| _ = try r.run(.{ .doc = ds.name }, ds.code);
        if (r.open_code) |code| _ = try r.run(.open, code);
        r.defaults = saved_defaults;
        if (r.ask != null) {
            // Made again from the start, with the answer.
            s.dropContext();
            return null;
        }
        if (s.ctx == null) {
            r.quiet = saved;
            try r.halt("no memory for the scripts");
            return null;
        }
        s.started = true;
        // Made again: the objects the scripts had (said as the request's).
        r.quiet = saved;
        if (!r.opened) if (s.state) |st| r.putBack(st) catch {
            s.dropContext();
            try r.halt("no memory for the scripts");
            return null;
        };
        return s.ctx;
    }

    /// A context made again gets the state kept: the scripts' objects, or a
    /// note when they could not be kept.
    fn putBack(r: *Runner, st: *State) !void {
        const s = r.sess;
        if (st.notKept()) |why| {
            try r.note(.warning, "the form's scripts were loaded again, but their objects could not be kept ({s}): their variables are as the document's scripts set them", .{why});
            return;
        }
        const got = try s.ctx.?.restore(&st.saved, r.a, s.hostNames());
        if (try lostNote(r.a, got)) |n| try r.note(.warning, "{s}", .{n});
    }

    /// A script compiled in the context (once in a context), null when it
    /// does not compile (noted).
    fn compile(r: *Runner, w: Where, code: *Code) Allocator.Error!?js.Script {
        const s = r.sess;
        if (s.compiled.get(code.text)) |c| {
            if (c.script == null) try r.scriptError(w, c.message, c.line);
            return c.script;
        }
        const ca = s.ctx_arena.allocator();
        // The syntax tree points into its text, which stays with it.
        const key = ca.dupe(u8, code.text) catch return r.noMemory();
        // One a restore parsed: its template strings are those put back.
        if (s.ctx) |ctx| if (ctx.known(code.text) catch return r.noMemory()) |known| {
            s.compiled.put(ca, key, .{ .script = known, .message = "", .line = 0 }) catch return r.noMemory();
            return known;
        };
        var d: Diag = .{};
        const script: ?js.Script = js.parse(ca, key, &d) catch |e| switch (e) {
            error.OutOfMemory => return r.noMemory(),
            error.ScriptError => null,
        };
        const msg = if (script == null) (ca.dupe(u8, d.message) catch return r.noMemory()) else "";
        s.compiled.put(ca, key, .{ .script = script, .message = msg, .line = d.line }) catch return r.noMemory();
        if (script == null) try r.scriptError(w, d.message, d.line);
        return script;
    }

    /// The context ran out of memory: it is made again for the next script.
    fn noMemory(r: *Runner) Allocator.Error!?js.Script {
        r.sess.dropContext();
        try r.note(.warning, "scripts: the JavaScript context ran out of memory and was made again", .{});
        return null;
    }

    /// Run a script in the context; false when it failed (noted) or did
    /// not run.
    fn run(r: *Runner, w: Where, code: *Code) Allocator.Error!bool {
        if (r.stopped) return false;
        if (r.budget.exhausted()) {
            try r.halt("the form's scripts used up their step budget");
            return false;
        }
        const ctx = (try r.context()) orelse return false;
        const script = (try r.compile(w, code)) orelse return false;
        const saved = r.where;
        r.where = w;
        defer r.where = saved;
        r.d.* = .{};
        r.budget.begin();
        _ = ctx.run(script) catch |e| {
            if (r.stopped) return false;
            const msg = switch (e) {
                error.ScriptError => r.d.message,
                else => sandbox.describe(e),
            };
            try r.scriptError(w, msg, r.d.line);
            // A context out of memory is made again for the next script.
            if (e == error.OutOfMemory) r.sess.dropContext();
            return false;
        };
        return true;
    }

    /// Run a field's script for an event; null when it failed or did not
    /// run, else whether it accepted (event.rc).
    fn fire(r: *Runner, i: usize, t: Trigger, code: *Code, ev: Event) !?bool {
        r.ev = ev;
        r.ev.trigger = t;
        r.ev.target = i;
        r.ev.rc = true;
        if (!try r.run(.{ .field = .{ .i = i, .t = t } }, code)) return null;
        return r.ev.rc;
    }

    /// Run a page's, the document's or a timer's script.
    fn fireOther(r: *Runner, w: Where, t: Trigger, code: *Code) !void {
        r.ev = .{ .trigger = t };
        _ = try r.run(w, code);
    }

    // Values

    /// The value as text: a button's state ("Off" when off), several
    /// selections joined by commas.
    fn valueText(r: *Runner, a: Allocator, i: usize) ![]const u8 {
        const vals = try r.form.values(a, i);
        return switch (r.fields[i].kind) {
            .checkbox, .radio => if (vals.len > 0) vals[0] else "Off",
            else => switch (vals.len) {
                0 => "",
                1 => vals[0],
                else => try std.mem.join(a, ",", vals),
            },
        };
    }

    /// The value as scripts see it: a number when the text is one (text
    /// and choice fields), an array of several selections, else text.
    fn typedValue(r: *Runner, a: Allocator, i: usize) !HValue {
        const fi = &r.fields[i];
        const vals = try r.form.values(a, i);
        if (fi.kind == .list and vals.len > 1) {
            const out = try a.alloc(HValue, vals.len);
            for (vals, out) |v, *o| o.* = .{ .string = v };
            return .{ .array = out };
        }
        return typed(fi.kind, try r.valueText(a, i));
    }

    /// Text for a value a script gives, from `a`. An array's items
    /// joined are no longer than a script's string may be (a script error
    /// when they would be): an array of a megabyte string repeated would
    /// be far longer.
    fn textOf(r: *Runner, a: Allocator, v: HValue, depth: usize) Error![]const u8 {
        return switch (v) {
            .undefined, .null => "",
            .boolean => |b| if (b) "true" else "false",
            .number => |x| try js.numberToString(a, x),
            .string => |s| s,
            .array => |items| blk: {
                var out: std.ArrayList(u8) = .empty;
                try r.joinText(a, items, depth, &out);
                break :blk out.items;
            },
            .ref => |ref| if (r.fieldOf(ref)) |i| try r.valueText(a, i) else "[object Object]",
            .object => "[object Object]",
            .list, .method, .script => "",
        };
    }

    fn joinText(r: *Runner, a: Allocator, items: []const HValue, depth: usize, out: *std.ArrayList(u8)) Error!void {
        if (depth > 8) return;
        const max = r.budget.limits.max_string;
        for (items, 0..) |x, n| {
            if (n > 0) {
                if (out.items.len >= max) return r.fail("a value's text grew too long");
                try out.append(a, ',');
            }
            if (x == .array) {
                try r.joinText(a, x.array, depth + 1, out);
                continue;
            }
            const t = try r.textOf(a, x, depth + 1);
            if (t.len > max - out.items.len) return r.fail("a value's text grew too long");
            try out.appendSlice(a, t);
        }
    }

    /// Set a value from a script (drawn when the scripts are done).
    fn setValue(r: *Runner, a: Allocator, i: usize, v: HValue) !void {
        const fi = &r.fields[i];
        switch (fi.kind) {
            .pushbutton, .signature, .unknown => return,
            else => {},
        }
        var fv: forms.FieldValue = .{ .name = r.form.name(i), .value = "" };
        if (v == .array and fi.kind == .list) {
            const items = v.array;
            // Each item is looked for among the options.
            const opts = (try r.form.options(a, i)).len;
            try r.budget.step(items.len * (opts / 64 + 1));
            // Counted before they are kept.
            const texts = try a.alloc([]const u8, items.len);
            var len: usize = 0;
            for (items, texts) |x, *o| {
                o.* = try r.textOf(a, x, 0);
                len += o.len;
            }
            if (!try r.mutate(len + texts.len * 32)) return;
            const vals = try r.a.alloc([]const u8, texts.len);
            for (texts, vals) |t, *o| o.* = try r.a.dupe(u8, t);
            fv.values = vals;
            if (vals.len > 0) fv.value = vals[0];
        } else {
            const t = try r.textOf(a, v, 0);
            if (!try r.mutate(t.len)) return;
            fv.value = try r.a.dupe(u8, t);
        }
        if (fi.kind == .checkbox or fi.kind == .radio) {
            if (std.mem.eql(u8, fv.value, "true")) fv.checked = true;
            if (std.mem.eql(u8, fv.value, "false")) fv.checked = false;
        }
        try r.form.set(i, fv);
        fi.by_script = true;
    }

    // The fill

    /// Before a value given by the fill is set: the field's keystroke and
    /// validate scripts. The value to set, or null when a script rejected
    /// it (noted).
    pub fn commit(r: *Runner, i: usize, fv: forms.FieldValue) !?forms.FieldValue {
        const fi = &r.fields[i];
        fi.before = try r.valueText(r.a, i);
        r.source = i;
        if (fi.kind != .text and fi.kind != .combo and fi.kind != .list) return fv;
        if (fi.k == null and fi.v == null) return fv;
        if (fv.values.len > 1) {
            if (fi.kind == .list and (r.form.flags(i) catch 0) & forms.ff_multi_select != 0) return r.commitMany(i, fv);
            // Lines of a text field; a single item of other choice fields.
            if (fi.kind == .text) return fv;
        }
        var value = if (fv.values.len >= 1) fv.values[0] else fv.value;
        if (fi.k) |code| {
            r.holding = true;
            const ok = try r.fire(i, .keystroke, code, .{
                .source = i,
                .value = .{ .string = value },
                .will_commit = true,
                .commit_key = 2,
                .sel_start = @floatFromInt(units16(value)),
                .sel_end = @floatFromInt(units16(value)),
            });
            r.holding = false;
            if (ok) |accepted| {
                if (!accepted) {
                    try r.rejected(i, .keystroke, value);
                    return null;
                }
                value = try r.a.dupe(u8, try r.textOf(r.a, r.ev.value, 0));
            }
            r.where = .{ .field = .{ .i = i, .t = .keystroke } };
            try r.flushAlerts();
        }
        if (fi.v) |code| {
            if (!try r.validate(i, code, value, false)) return null;
        }
        var out = fv;
        out.value = value;
        out.values = &.{};
        return out;
    }

    /// Several items given a list box that takes them: its keystroke
    /// script (event.willCommit true) and validate script see them as an
    /// array, as field.value gives them; the items to set, or null when a
    /// script rejected them (noted).
    fn commitMany(r: *Runner, i: usize, fv: forms.FieldValue) !?forms.FieldValue {
        const fi = &r.fields[i];
        var vals = fv.values;
        if (fi.k) |code| {
            r.holding = true;
            const ok = try r.fire(i, .keystroke, code, .{
                .source = i,
                .value = try listItems(r.a, vals),
                .will_commit = true,
                .commit_key = 2,
            });
            r.holding = false;
            if (ok) |accepted| {
                if (!accepted) {
                    try r.rejected(i, .keystroke, try std.mem.join(r.a, ",", vals));
                    return null;
                }
                vals = try r.textsOf(r.ev.value);
            }
            r.where = .{ .field = .{ .i = i, .t = .keystroke } };
            try r.flushAlerts();
        }
        if (fi.v) |code| {
            if (!try r.validateAs(i, code, try std.mem.join(r.a, ",", vals), try listItems(r.a, vals), false)) return null;
        }
        var out = fv;
        out.values = vals;
        out.value = if (vals.len > 0) vals[0] else "";
        return out;
    }

    /// The items of a value a script gave a list box (an array, or one
    /// item), in the request's memory.
    fn textsOf(r: *Runner, v: HValue) ![]const []const u8 {
        const one = [1]HValue{v};
        const list: []const HValue = if (v == .array) v.array else &one;
        var out: std.ArrayList([]const u8) = .empty;
        for (list) |x| {
            const t = try r.textOf(r.a, x, 0);
            if (t.len > 0 or v == .array) try out.append(r.a, try r.a.dupe(u8, t));
        }
        return out.items;
    }

    /// Run a validate script on a new value; false when it was rejected
    /// (noted).
    fn validate(r: *Runner, i: usize, code: *Code, value: []const u8, calculated: bool) !bool {
        return r.validateAs(i, code, value, typed(r.fields[i].kind, value), calculated);
    }

    /// validate, with the value as scripts see it given.
    fn validateAs(r: *Runner, i: usize, code: *Code, value: []const u8, hv: HValue, calculated: bool) !bool {
        r.holding = true;
        const ok = try r.fire(i, .validate, code, .{
            .source = if (calculated) r.source else i,
            .value = hv,
            .will_commit = true,
        });
        r.holding = false;
        if (ok) |accepted| if (!accepted) {
            if (calculated) {
                try r.note(.warning, "{s}: the calculated value '{s}' was rejected by its validate script{s}; the field keeps its value", .{ r.form.name(i), value, try r.alertText() });
                r.alerts.clearRetainingCapacity();
            } else try r.rejected(i, .validate, value);
            return false;
        };
        r.where = .{ .field = .{ .i = i, .t = .validate } };
        try r.flushAlerts();
        return true;
    }

    fn rejected(r: *Runner, i: usize, t: Trigger, value: []const u8) !void {
        try r.note(.warning, "{s}: '{s}' was rejected by its {s} script{s}; the field keeps its value", .{ r.form.name(i), value, t.text(), try r.alertText() });
        r.alerts.clearRetainingCapacity();
    }

    /// After the fill set a value: a check box or radio button it turned
    /// runs its mouse-up script and action, as a click does.
    pub fn changed(r: *Runner, i: usize) !void {
        const fi = &r.fields[i];
        fi.given = true;
        if (fi.kind != .checkbox and fi.kind != .radio) return;
        const state = try r.valueText(r.a, i);
        if (fi.before) |b| if (std.mem.eql(u8, b, state)) return;
        var w: usize = 0;
        for (0..r.form.widgetCount(i)) |n| {
            if (try r.form.onState(r.a, i, n)) |on| if (std.mem.eql(u8, on, state)) {
                w = n;
                break;
            };
        }
        if (w >= r.form.widgetCount(i)) return;
        try r.mouseUp(i, w);
    }

    /// A click: the widget's mouse-up script (/AA /U), then its action
    /// (/A).
    fn mouseUp(r: *Runner, i: usize, w: usize) !void {
        try r.fieldEvent(i, w, .mouse_up, "U");
        if (r.stopped) return;
        const wd = r.form.widgetDict(i, w);
        const action = wd.get("A") orelse return;
        var count: usize = 0;
        try r.perform(.{ .field = .{ .i = i, .t = .mouse_up } }, action, &count);
    }

    /// The calculations, once: each calculate script in order.
    fn calculate(r: *Runner) !void {
        if (r.in_calc) return;
        r.in_calc = true;
        defer r.in_calc = false;
        r.calc_requested = false;
        var n: usize = 0;
        while (n < r.order.items.len) : (n += 1) {
            if (r.stopped) break;
            const i = r.order.items[n];
            const fi = &r.fields[i];
            const code = fi.c orelse continue;
            const before = try r.valueText(r.a, i);
            const accepted = (try r.fire(i, .calculate, code, .{
                .source = r.source,
                .value = try r.typedValue(r.a, i),
            })) orelse continue;
            if (!accepted) continue;
            const value = try r.a.dupe(u8, try r.textOf(r.a, r.ev.value, 0));
            if (std.mem.eql(u8, value, before)) continue;
            if (fi.v) |vcode| if (!try r.validate(i, vcode, value, true)) continue;
            if (!try r.mutate(value.len)) continue;
            try r.form.set(i, .{ .name = r.form.name(i), .value = value });
            fi.by_script = true;
        }
    }

    // Events

    /// Run the scripts of an event of the editor (then `finish`).
    pub fn dispatch(r: *Runner, e: EventIn) !void {
        switch (e.kind) {
            // The document's scripts ran when the runner started; what the
            // fields' format scripts show is found out.
            .open => r.format_all = true,
            .keystroke => if (e.field) |i| try r.keystroke(i, e),
            .focus, .blur, .mouse_enter, .mouse_exit, .mouse_down, .mouse_up => {
                const i = e.field orelse return;
                if (e.widget >= r.form.widgetCount(i)) return;
                r.source = i;
                switch (e.kind) {
                    .focus => try r.fieldEvent(i, e.widget, .focus, "Fo"),
                    .blur => try r.fieldEvent(i, e.widget, .blur, "Bl"),
                    .mouse_enter => try r.fieldEvent(i, e.widget, .mouse_enter, "E"),
                    .mouse_exit => try r.fieldEvent(i, e.widget, .mouse_exit, "X"),
                    .mouse_down => try r.fieldEvent(i, e.widget, .mouse_down, "D"),
                    else => try r.mouseUp(i, e.widget),
                }
            },
            .page_open, .page_close => {
                const count = r.doc.pageCount() catch 0;
                if (e.page >= count) return;
                const open = e.kind == .page_open;
                if (open) r.sess.page = e.page;
                const page = r.doc.pageDict(e.page) catch return;
                const aa = (r.doc.getDict(page, "AA") catch null) orelse return;
                const action = aa.get(if (open) "O" else "C") orelse return;
                var n: usize = 0;
                try r.perform(.{ .page = .{ .p = e.page, .t = if (open) .page_open else .page_close } }, action, &n);
            },
            .will_save, .did_save, .will_close, .will_print, .did_print => {
                const t: Trigger, const key: []const u8 = switch (e.kind) {
                    .will_save => .{ .will_save, "WS" },
                    .did_save => .{ .did_save, "DS" },
                    .will_close => .{ .will_close, "WC" },
                    .will_print => .{ .will_print, "WP" },
                    else => .{ .did_print, "DP" },
                };
                const cat = r.doc.catalog() catch return;
                const aa = (r.doc.getDict(cat, "AA") catch null) orelse return;
                const action = aa.get(key) orelse return;
                var n: usize = 0;
                try r.perform(.{ .event = t }, action, &n);
            },
            .timer => try r.timerEvent(e.timer),
        }
    }

    /// A field event's action: the widget's /AA entry, else the field's.
    fn fieldEvent(r: *Runner, i: usize, w: usize, t: Trigger, key: []const u8) !void {
        const wd = r.form.widgetDict(i, w);
        const fd = r.form.fieldDict(i);
        var action: ?Object = null;
        if (r.doc.getDict(wd, "AA") catch null) |aa| action = aa.get(key);
        if (action == null and fd != wd) if (r.doc.getDict(fd, "AA") catch null) |aa| {
            action = aa.get(key);
        };
        var count: usize = 0;
        if (action) |act| try r.perform(.{ .field = .{ .i = i, .t = t } }, act, &count);
    }

    /// Do an action and those after it (/Next): run JavaScript, reset or
    /// hide fields; note what would reach outside the document.
    fn perform(r: *Runner, w: Where, action: Object, count: *usize) Error!void {
        count.* += 1;
        if (count.* > max_actions or r.stopped) return;
        const d = ((r.doc.resolve(action) catch return).asDict()) orelse return;
        const saved = r.where;
        r.where = w;
        defer r.where = saved;
        const s = (r.doc.getName(d, "S") catch null) orelse "";
        if (eql(s, "JavaScript")) {
            if (try jsOf(r.doc, r.a, d)) |text| {
                const code = try r.a.create(Code);
                code.* = .{ .text = text };
                switch (w) {
                    .field => |f| {
                        _ = try r.fire(f.i, f.t, code, .{ .source = f.i, .value = try r.typedValue(r.a, f.i) });
                    },
                    .page => |p| try r.fireOther(w, p.t, code),
                    .event => |t| try r.fireOther(w, t, code),
                    else => {},
                }
            }
        } else if (eql(s, "ResetForm")) {
            try r.actionStep(r.resetAction(d));
        } else if (eql(s, "Hide")) {
            try r.actionStep(r.hideAction(d));
        } else if (eql(s, "Named")) {
            try r.actionStep(r.namedAction(d));
        } else if (eql(s, "GoTo") or eql(s, "Thread") or eql(s, "SetOCGState") or eql(s, "Trans") or eql(s, "Rendition") or eql(s, "Sound") or eql(s, "Movie")) {
            // What the view shows: nothing to do in a form.
        } else if (s.len > 0) {
            const detail = try actionDetail(r.doc, r.a, d, s);
            if (eql(s, "SubmitForm")) {
                try r.outside("submitForm", detail);
            } else try r.outside(try std.fmt.allocPrint(r.a, "the {s} action", .{s}), detail);
        }
        if (r.doc.getObj(d, "Next") catch null) |next| switch (next) {
            .array => |arr| for (arr.items) |x| try r.perform(w, x, count),
            else => try r.perform(w, next, count),
        };
    }

    /// An action's errors: a note for a script error, the request's error
    /// for no memory.
    fn actionStep(r: *Runner, res: Error!void) Allocator.Error!void {
        res catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ScriptError => if (r.d.message.len > 0) try r.scriptError(r.where, r.d.message, 0),
            else => {},
        };
    }

    /// The ResetForm action: /Fields (names or field references) reset,
    /// or all but them with /Flags bit 1, or all.
    fn resetAction(r: *Runner, d: *Dict) Error!void {
        const flags = (r.doc.getInt(d, "Flags") catch null) orelse 0;
        const listed = try r.actionFields(d, "Fields");
        var targets: std.ArrayList(usize) = .empty;
        if (listed == null) {
            for (0..r.form.count()) |i| try targets.append(r.a, i);
        } else if (flags & 1 != 0) {
            outer: for (0..r.form.count()) |i| {
                for (listed.?) |x| if (x == i) continue :outer;
                try targets.append(r.a, i);
            }
        } else try targets.appendSlice(r.a, listed.?);
        try r.resetFields(r.a, targets.items);
    }

    /// The Hide action: the fields of /T hidden, or shown with /H false.
    fn hideAction(r: *Runner, d: *Dict) Error!void {
        const hide = if (r.doc.getObj(d, "H") catch null) |h| (h.asBool() orelse true) else true;
        const listed = (try r.actionFields(d, "T")) orelse return;
        for (listed) |i| try r.setHidden(i, 0, r.form.widgetCount(i), hide);
    }

    /// The Named actions that go to a page (in the editor).
    fn namedAction(r: *Runner, d: *Dict) Error!void {
        const n = (r.doc.getName(d, "N") catch null) orelse return;
        const count = r.doc.pageCount() catch 0;
        if (count == 0) return;
        const cur = @min(r.sess.page, count - 1);
        const to: ?usize = if (eql(n, "NextPage")) @min(cur + 1, count - 1) else if (eql(n, "PrevPage")) (if (cur > 0) cur - 1 else 0) else if (eql(n, "FirstPage")) 0 else if (eql(n, "LastPage")) count - 1 else null;
        if (to) |p| {
            if (r.req.interactive) r.goto_page = p;
            return;
        }
        try r.outside(try std.fmt.allocPrint(r.a, "the menu item {s}", .{n}), "");
    }

    /// The fields an action names (/Fields, /T: a name, a field or widget,
    /// or an array of them), parent fields standing for their terminal
    /// fields; null when the entry is missing.
    fn actionFields(r: *Runner, d: *Dict, key: []const u8) Error!?[]const usize {
        const entry = d.get(key) orelse return null;
        const items: []const Object = switch (entry) {
            .array => |arr| arr.items,
            else => blk: {
                const one = try r.a.alloc(Object, 1);
                one[0] = entry;
                break :blk one;
            },
        };
        var out: std.ArrayList(usize) = .empty;
        for (items) |item| {
            try r.budget.step(1);
            const name: []const u8 = switch (item) {
                .string => |s| try forms.decodeText(r.a, s.bytes),
                else => blk: {
                    const fd = ((r.doc.resolve(item) catch continue).asDict()) orelse continue;
                    break :blk (try fullName(r.doc, r.a, fd)) orelse continue;
                },
            };
            if (r.form.indexOf(name)) |i| {
                try out.append(r.a, i);
            } else if (try r.group(name)) |g| try out.appendSlice(r.a, g.members);
        }
        return out.items;
    }

    /// A keystroke as the user types: the field's keystroke script with
    /// event.willCommit false, on the whole change, and when it rejects
    /// a change of several characters (a paste), on each. An item picked
    /// from a combo box's or list box's list is one keystroke, with its
    /// export value in event.changeEx, as in Acrobat.
    fn keystroke(r: *Runner, i: usize, e: EventIn) !void {
        const fi = &r.fields[i];
        r.source = i;
        if (e.picks) |p| return r.pickMany(i, p);
        var value = e.value;
        var from = @min(e.sel_start, units16(value));
        var to = std.math.clamp(e.sel_end, from, units16(value));
        const code = fi.k orelse {
            r.out = .{ .value = try merge(r.a, value, from, to, e.change), .sel_start = from + units16(e.change), .sel_end = from + units16(e.change) };
            return;
        };
        if (try r.typed1(i, code, value, from, to, e.change, e.change_ex orelse "")) |res| {
            r.out = .{ .value = res.value, .sel_start = res.caret, .sel_end = res.caret };
            return;
        }
        const n = std.unicode.utf8CountCodepoints(e.change) catch 0;
        if (e.change_ex != null or n < 2 or e.change.len > max_split_change) {
            r.out = .{ .rc = false, .value = value, .sel_start = from, .sel_end = to };
            return;
        }
        // Character by character: the first one accepted replaces the
        // selection.
        var any = false;
        const view = std.unicode.Utf8View.init(e.change) catch {
            r.out = .{ .rc = false, .value = value, .sel_start = from, .sel_end = to };
            return;
        };
        var it = view.iterator();
        while (it.nextCodepointSlice()) |ch| {
            if (r.stopped) break;
            if (try r.typed1(i, code, value, from, to, ch, "")) |res| {
                value = res.value;
                from = res.caret;
                to = res.caret;
                any = true;
            }
        }
        r.out = .{ .rc = any, .value = value, .sel_start = from, .sel_end = to };
    }

    /// A list box that takes several items selected others (Picks): its
    /// keystroke script, which may refuse them.
    fn pickMany(r: *Runner, i: usize, p: Picks) !void {
        const code = r.fields[i].k orelse return;
        const ok = try r.fire(i, .keystroke, code, .{
            .source = i,
            .value = try listItems(r.a, p.before),
            .change = if (p.change.len > 0) p.change[0] else "",
            .change_ex = if (p.change_ex.len > 0) p.change_ex[0] else "",
            .changes = try listItems(r.a, p.change),
            .changes_ex = try listItems(r.a, p.change_ex),
            .will_commit = false,
        });
        r.out = .{ .rc = ok orelse true };
    }

    const Typed = struct { value: []const u8, caret: usize };

    /// One keystroke: the text after it and the caret, null when the
    /// script rejected it.
    fn typed1(r: *Runner, i: usize, code: *Code, value: []const u8, from: usize, to: usize, change: []const u8, change_ex: []const u8) !?Typed {
        const ok = try r.fire(i, .keystroke, code, .{
            .source = i,
            .value = .{ .string = value },
            .change = change,
            .change_ex = change_ex,
            .will_commit = false,
            .sel_start = @floatFromInt(from),
            .sel_end = @floatFromInt(to),
        });
        // A script that fails does not stop the typing.
        const accepted = ok orelse return .{ .value = try merge(r.a, value, from, to, change), .caret = from + units16(change) };
        if (!accepted) return null;
        const new_change = try r.a.dupe(u8, r.ev.change);
        const len = units16(value);
        const s0 = if (r.ev.sel_start >= 0 and r.ev.sel_start <= @as(f64, @floatFromInt(len))) @as(usize, @intFromFloat(r.ev.sel_start)) else from;
        const s1 = if (r.ev.sel_end >= @as(f64, @floatFromInt(s0)) and r.ev.sel_end <= @as(f64, @floatFromInt(len))) @as(usize, @intFromFloat(r.ev.sel_end)) else @max(to, s0);
        return .{ .value = try merge(r.a, value, s0, s1, new_change), .caret = s0 + units16(new_change) };
    }

    /// A timer fires: its script runs in the document's context.
    fn timerEvent(r: *Runner, id: u32) !void {
        const s = r.sess;
        const n = s.findTimer(id) orelse {
            try r.timers_cleared.append(r.a, id);
            return;
        };
        if (s.fired >= max_firings) {
            for (s.timers.items) |t| try r.timers_cleared.append(r.a, t.id);
            try r.note(.warning, "timers stopped: they fired {d} times", .{max_firings});
            return;
        }
        s.fired += 1;
        const entry = s.timers.items[n];
        const code = try r.a.create(Code);
        code.* = .{ .text = try r.a.dupe(u8, entry.script) };
        if (!entry.repeat) try r.timers_cleared.append(r.a, id);
        try r.fireOther(.{ .event = .timer }, .timer, code);
    }

    /// The calculations, formats and appearances once the fill's values
    /// are set (or the event's scripts ran); the notes and what the
    /// client is to do.
    pub fn finish(r: *Runner) !Result {
        try r.writeScripts();
        var any = r.calc_requested;
        for (r.fields) |fi| any = any or fi.given or fi.by_script;
        if (any and (r.sess.calc_enabled or r.calc_requested)) try r.calculate();

        // Formats, and appearances.
        const Formatted = struct { i: usize, raw: []const u8, text: []const u8 };
        var formatted: std.ArrayList(Formatted) = .empty;
        for (r.fields, 0..) |*fi, i| {
            if (!(fi.given or fi.by_script or fi.restyled)) continue;
            switch (fi.kind) {
                .text, .combo => if (fi.f) |code| {
                    const raw = try r.valueText(r.a, i);
                    if (try r.fire(i, .format, code, .{ .source = r.source, .value = .{ .string = raw }, .will_commit = true })) |ok| {
                        if (ok) {
                            fi.shown = try r.a.dupe(u8, try r.textOf(r.a, r.ev.value, 0));
                            try formatted.append(r.a, .{ .i = i, .raw = raw, .text = fi.shown.? });
                        }
                    }
                },
                .list, .pushbutton, .checkbox, .radio => {},
                else => continue,
            }
            if (fi.shown != null or fi.restyled or (fi.by_script and fi.kind != .checkbox and fi.kind != .radio)) {
                try r.form.redraw(i, fi.shown);
                fi.restyled = false;
            }
        }
        // Looks a later format script changed.
        for (r.fields, 0..) |*fi, i| if (fi.restyled) {
            try r.form.redraw(i, fi.shown);
            fi.restyled = false;
        };
        // What the other fields show, without drawing them again.
        if (r.format_all) for (r.fields, 0..) |*fi, i| {
            if (fi.given or fi.by_script or fi.shown != null) continue;
            if (fi.kind != .text and fi.kind != .combo) continue;
            const code = fi.f orelse continue;
            const raw = try r.valueText(r.a, i);
            if (raw.len == 0) continue;
            if (try r.fire(i, .format, code, .{ .value = .{ .string = raw }, .will_commit = true })) |ok| {
                if (ok) try formatted.append(r.a, .{ .i = i, .raw = raw, .text = try r.a.dupe(u8, try r.textOf(r.a, r.ev.value, 0)) });
            }
        };

        // Timers: those a dropped run set are gone, those a kept run
        // cleared too.
        const s = r.sess;
        if (r.ask != null) {
            // The run is made again from the start, the document's scripts
            // too: their dialogs were shown, and take their answers again.
            if (r.opened) {
                s.dropContext();
                s.started = false;
            } else if (s.ctx) |ctx| if (s.state) |st| {
                // What the dropped run changed of the scripts' data goes.
                if (st.notKept()) |why| {
                    try r.note(.warning, "the form scripts' objects could not be kept ({s}): what the run asked again changed of them stays", .{why});
                } else if (ctx.restore(&st.saved, r.a, s.hostNames())) |got| {
                    if (try lostNote(r.a, got)) |n| try r.note(.warning, "{s}", .{n});
                } else |_| s.dropContext();
            };
            for (r.timers_set.items) |t| s.removeTimer(t.id);
            r.timers_set.clearRetainingCapacity();
            r.timers_cleared.clearRetainingCapacity();
        } else {
            for (r.timers_cleared.items) |id| s.removeTimer(id);
            for (formatted.items) |f| try s.setShown(r.form.name(f.i), f.raw, f.text);
            if (!r.own_session) s.keepState() catch {};
        }

        var changed_fields: std.ArrayList(usize) = .empty;
        var names: std.ArrayList(u8) = .empty;
        for (r.fields, 0..) |fi, i| if (fi.by_script) {
            if (changed_fields.items.len < 10) {
                if (changed_fields.items.len > 0) try names.appendSlice(r.a, ", ");
                try names.appendSlice(r.a, r.form.name(i));
            } else if (changed_fields.items.len == 10) try names.appendSlice(r.a, ", ...");
            try changed_fields.append(r.a, i);
        };
        // What the caller keeps lives with the document.
        const da = r.doc.allocator();
        var out: std.ArrayList(Note) = .empty;
        if (changed_fields.items.len > 0) {
            const t = try std.fmt.allocPrint(da, "scripts set {d} field(s): {s}", .{ changed_fields.items.len, names.items });
            try out.append(da, .{ .level = .info, .text = t });
        }
        for (r.notes.items) |n| try out.append(da, .{ .level = n.level, .text = try da.dupe(u8, n.text) });
        if (r.dropped > 0) try out.append(da, .{ .level = .info, .text = try std.fmt.allocPrint(da, "{d} more note(s) from scripts not shown", .{r.dropped}) });
        const dialogs = try da.alloc(Dialog, r.dialogs.items.len);
        for (r.dialogs.items, dialogs) |dlg, *o| o.* = try copyDialog(da, dlg);
        return .{
            .notes = out.items,
            .changed = try da.dupe(usize, changed_fields.items),
            .mutated = r.mutated,
            .dialogs = dialogs,
            .ask = if (r.ask) |q| try copyDialog(da, q) else null,
            .answers_used = r.answer_at,
            .timers = try da.dupe(Timer, r.timers_set.items),
            .cleared = try da.dupe(u32, r.timers_cleared.items),
            .focus = if (r.focus) |f| try da.dupe(u8, f) else null,
            .page = r.goto_page,
            .rc = r.out.rc,
            .value = if (r.out.value) |v| try da.dupe(u8, v) else null,
            .sel_start = r.out.sel_start,
            .sel_end = r.out.sel_end,
        };
    }

    // Host objects

    /// The object of a field, widget or parent field: one for each in the
    /// context (identity holds), by name.
    fn handle(r: *Runner, kind: u8, name: []const u8, widget: usize) !*Handle {
        return r.sess.handle(r.a, kind, name, widget);
    }

    fn fieldRef(r: *Runner, i: usize) !Ref {
        const h = try r.handle(ref_field, r.form.name(i), 0);
        h.gen = r.sess.gen;
        h.index = i;
        return .{ .ptr = h, .kind = ref_field };
    }

    fn selfRef(r: *Runner, kind: u8) Ref {
        return .{ .ptr = r.sess, .kind = kind };
    }

    fn handleOf(ref: Ref) *Handle {
        return @ptrCast(@alignCast(ref.ptr));
    }

    /// The field of a field or widget object; null when it is gone.
    fn fieldOf(r: *Runner, ref: Ref) ?usize {
        if (ref.kind != ref_field and ref.kind != ref_widget) return null;
        const h = handleOf(ref);
        if (h.gen == r.sess.gen) return h.index;
        const i = r.form.indexOf(h.name) orelse return null;
        h.gen = r.sess.gen;
        h.index = i;
        return i;
    }

    /// getField: a field, a widget ("name.0"), or a field's parent.
    fn getField(r: *Runner, name: []const u8) Error!HValue {
        if (r.form.indexOf(name)) |i| return .{ .ref = try r.fieldRef(i) };
        // Looking for a parent field goes through all fields.
        try r.budget.step(r.form.count() / 8 + name.len / 64);
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
            const n = std.fmt.parseInt(usize, name[dot + 1 ..], 10) catch null;
            if (n) |w| if (r.form.indexOf(name[0..dot])) |i| if (w < r.form.widgetCount(i)) {
                const h = try r.handle(ref_widget, name[0..dot], w);
                return .{ .ref = .{ .ptr = h, .kind = ref_widget } };
            };
        }
        if (try r.group(name) != null) return .{ .ref = .{ .ptr = try r.handle(ref_group, name, 0), .kind = ref_group } };
        return .null;
    }

    fn group(r: *Runner, name: []const u8) !?*Group {
        if (name.len == 0) return null;
        if (r.groups.get(name)) |g| return g;
        if (!(try r.parentNames()).contains(name)) return null;
        var members: std.ArrayList(usize) = .empty;
        for (0..r.form.count()) |i| {
            const n = r.form.name(i);
            if (n.len > name.len and std.mem.startsWith(u8, n, name) and n[name.len] == '.') try members.append(r.a, i);
        }
        // A parent field is a prefix of a field's name, so there are no
        // more of them than fields to remember.
        if (members.items.len == 0) return null;
        const key = try r.a.dupe(u8, name);
        const g = try r.a.create(Group);
        g.* = .{ .name = key, .members = members.items };
        try r.groups.put(r.a, key, g);
        return g;
    }

    /// The names of the parent fields: the prefixes of the fields' names
    /// before a dot.
    fn parentNames(r: *Runner) !*const std.StringHashMapUnmanaged(void) {
        if (r.parents == null) {
            var set: std.StringHashMapUnmanaged(void) = .empty;
            for (0..r.form.count()) |i| {
                const n = r.form.name(i);
                var at: usize = 0;
                while (std.mem.indexOfScalarPos(u8, n, at, '.')) |dot| : (at = dot + 1) try set.put(r.a, n[0..dot], {});
            }
            r.parents = set;
        }
        return &r.parents.?;
    }

    /// The runner of the request in progress (the host's context is the
    /// session).
    fn me(ctx: *anyopaque) ?*Runner {
        const s: *Session = @ptrCast(@alignCast(ctx));
        return s.cur;
    }

    /// A value scripts may keep: its text copied into the context's
    /// memory, as what it points to goes with the request.
    fn own(a: Allocator, v: ?HValue) Allocator.Error!?HValue {
        return try ownValue(a, v orelse return null, 0);
    }

    fn ownValue(a: Allocator, v: HValue, depth: usize) Allocator.Error!HValue {
        return switch (v) {
            .string => |s| .{ .string = try a.dupe(u8, s) },
            .array => |items| blk: {
                if (depth > 8) break :blk .undefined;
                const out = try a.alloc(HValue, items.len);
                for (items, out) |x, *o| o.* = try ownValue(a, x, depth + 1);
                break :blk .{ .array = out };
            },
            .object => |members| blk: {
                if (depth > 8) break :blk .undefined;
                const out = try a.alloc(sandbox.Member, members.len);
                for (members, out) |m, *o| o.* = .{ .key = try a.dupe(u8, m.key), .value = try ownValue(a, m.value, depth + 1) };
                break :blk .{ .object = out };
            },
            .method => |m| .{ .method = .{ .obj = m.obj, .name = try a.dupe(u8, m.name) } },
            else => v,
        };
    }

    const vtable: sandbox.Host.VTable = .{
        .this = struct {
            fn f(ctx: *anyopaque) ?Ref {
                return .{ .ptr = ctx, .kind = ref_doc };
            }
        }.f,
        .lookup = struct {
            fn f(ctx: *anyopaque, a: Allocator, name: []const u8, _: sandbox.Index) sandbox.Error!?HValue {
                const r = me(ctx) orelse return error.ScriptError;
                if (eql(name, "event")) return .{ .ref = r.selfRef(ref_event) };
                if (eql(name, "__pdftools")) return .{ .ref = r.selfRef(ref_host) };
                return own(a, r.docGet(a, name) catch |e| return r.hostErr(e));
            }
        }.f,
        .step = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: sandbox.Step) sandbox.Error![]const Ref {
                return &.{};
            }
        }.f,
        .get = struct {
            fn f(ctx: *anyopaque, a: Allocator, o: Ref, name: []const u8) sandbox.Error!?HValue {
                const r = me(ctx) orelse return error.ScriptError;
                try r.budget.step(1);
                const res = switch (o.kind) {
                    ref_doc => r.docGet(a, name),
                    ref_field, ref_widget => r.fieldGet(a, o, name),
                    ref_group => r.groupGet(a, o, name),
                    ref_event => r.eventGet(a, name),
                    ref_info => r.infoGet(a, name),
                    ref_host => return if (hostMethod(name)) .{ .method = .{ .obj = o, .name = try a.dupe(u8, name) } } else null,
                    else => return null,
                };
                return own(a, res catch |e| return r.hostErr(e));
            }
        }.f,
        .set = struct {
            fn f(ctx: *anyopaque, a: Allocator, o: Ref, name: []const u8, v: HValue) sandbox.Error!bool {
                const r = me(ctx) orelse return error.ScriptError;
                try r.budget.step(1);
                const res = switch (o.kind) {
                    ref_doc => r.docSet(name, v),
                    ref_field, ref_widget => r.fieldSet(a, o, name, v),
                    ref_group => r.groupSet(a, o, name, v),
                    ref_event => r.eventSet(a, name, v),
                    ref_info => r.infoSet(a, name, v),
                    else => return false,
                };
                return res catch |e| r.hostErr(e);
            }
        }.f,
        .value = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref) sandbox.Error!?HValue {
                return null;
            }
        }.f,
        .assign = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: HValue) sandbox.Error!bool {
                return false;
            }
        }.f,
        .call = struct {
            fn f(ctx: *anyopaque, a: Allocator, o: Ref, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
                const r = me(ctx) orelse return error.ScriptError;
                try r.budget.step(1);
                const res = switch (o.kind) {
                    ref_doc => r.docCall(a, name, args),
                    ref_field, ref_widget => r.fieldCall(a, o, name, args),
                    ref_group => r.groupCall(a, o, name, args),
                    ref_host => r.hostCall(a, name, args),
                    else => return null,
                };
                return own(a, res catch |e| return r.hostErr(e));
            }
        }.f,
        .now = struct {
            fn f(ctx: *anyopaque) i64 {
                return if (me(ctx)) |r| r.req.now else 0;
            }
        }.f,
        .diag = struct {
            fn f(ctx: *anyopaque) *Diag {
                const s: *Session = @ptrCast(@alignCast(ctx));
                return &s.d;
            }
        }.f,
        .note = struct {
            fn f(ctx: *anyopaque, t: []const u8) void {
                if (me(ctx)) |r| r.message(t) catch {};
            }
        }.f,
        .structured = true,
    };

    /// Host errors raise exceptions scripts can catch.
    fn fail(r: *Runner, msg: []const u8) sandbox.Error {
        r.d.message = msg;
        return error.ScriptError;
    }

    /// A host function's error for the script: its own, or a script error
    /// for a damaged document.
    fn hostErr(r: *Runner, e: Error) sandbox.Error {
        inline for (comptime @typeInfo(sandbox.Error).error_set.error_names.?) |n| {
            if (e == @field(anyerror, n)) return @field(sandbox.Error, n);
        }
        return r.fail("the document's form is damaged");
    }

    // The document

    fn docGet(r: *Runner, a: Allocator, name: []const u8) Error!?HValue {
        if (docMethod(name)) return .{ .method = .{ .obj = r.selfRef(ref_doc), .name = name } };
        if (eql(name, "numFields")) return num(r.form.count());
        if (eql(name, "numPages")) return num(r.doc.pageCount() catch 0);
        if (eql(name, "info")) return .{ .ref = r.selfRef(ref_info) };
        if (eql(name, "calculate")) return .{ .boolean = r.sess.calc_enabled };
        if (eql(name, "dirty")) return .{ .boolean = false };
        if (eql(name, "pageNum")) return num(r.sess.page);
        if (eql(name, "path")) return .{ .string = try std.fmt.allocPrint(a, "/{s}", .{r.sess.file_name}) };
        if (eql(name, "documentFileName")) return str(r.sess.file_name);
        if (eql(name, "URL")) return .{ .string = try std.fmt.allocPrint(a, "file:///{s}", .{r.sess.file_name}) };
        if (eql(name, "filesize")) return num(0);
        if (eql(name, "external") or eql(name, "hidden") or eql(name, "delay") or eql(name, "disclosed") or eql(name, "requiresFullSave")) return .{ .boolean = false };
        if (eql(name, "layout")) return str("SinglePage");
        if (eql(name, "zoom")) return num(100);
        if (eql(name, "zoomType")) return str("NoVary");
        if (eql(name, "numTemplates")) return num(0);
        if (eql(name, "baseURL") or eql(name, "metadata")) return str("");
        if (eql(name, "permStatusReady")) return .{ .boolean = true };
        if (eql(name, "mouseX") or eql(name, "mouseY")) return num(0);
        for (info_props) |p| if (eql(name, p[0])) return r.infoGet(a, p[1]);
        return null;
    }

    fn docSet(r: *Runner, name: []const u8, v: HValue) Error!bool {
        if (eql(name, "calculate")) {
            if (!r.quiet or !r.sess.started) r.sess.calc_enabled = truthy(v);
            return true;
        }
        if (eql(name, "pageNum")) {
            const x = number(v) orelse return true;
            const count = r.doc.pageCount() catch 0;
            if (x >= 0 and x < @as(f64, @floatFromInt(count)) and !r.quiet) {
                r.sess.page = @intFromFloat(x);
                if (r.req.interactive) r.goto_page = r.sess.page;
            }
            return true;
        }
        if (eql(name, "dirty") or eql(name, "zoom") or eql(name, "zoomType") or
            eql(name, "layout") or eql(name, "delay") or eql(name, "hidden") or eql(name, "disclosed")) return true;
        for (info_props) |p| if (eql(name, p[0])) return r.infoSet(r.a, p[1], v);
        return false;
    }

    fn docCall(r: *Runner, a: Allocator, name: []const u8, args: []const HValue) Error!?HValue {
        if (eql(name, "getField")) {
            const n = try r.textOf(a, arg(args, 0), 0);
            return try r.getField(n);
        }
        if (eql(name, "getNthFieldName")) {
            const x = number(arg(args, 0)) orelse return .null;
            if (!(x >= 0 and x < @as(f64, @floatFromInt(r.form.count())))) return .null;
            return str(r.form.name(@intFromFloat(x)));
        }
        if (eql(name, "calculateNow")) {
            r.calc_requested = true;
            return .undefined;
        }
        if (eql(name, "resetForm")) {
            try r.resetForm(a, arg(args, 0));
            return .undefined;
        }
        if (eql(name, "getPageBox")) return r.pageBox(a, args);
        if (eql(name, "getPageRotation")) {
            const p = r.pageArg(args, 0) orelse return num(0);
            const page = r.doc.pageDict(p) catch return num(0);
            return num(@as(f64, @floatFromInt(r.doc.pageRotation(page) catch 0)));
        }
        if (eql(name, "getPageNumWords")) return num(0);
        if (eql(name, "getPageNthWord")) return str("");
        if (eql(name, "getPageLabel")) {
            const p = r.pageArg(args, 0) orelse 0;
            return .{ .string = try std.fmt.allocPrint(a, "{d}", .{p + 1}) };
        }
        if (eql(name, "setAction")) {
            try r.docAction(try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        if (eql(name, "addScript")) {
            try r.addScript(try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        if (eql(name, "getLinks")) return .{ .array = &.{} };
        for (doc_null) |n| if (eql(name, n)) return .null;
        for (doc_quiet) |n| if (eql(name, n)) return .undefined;
        for (doc_outside) |n| if (eql(name, n)) {
            try r.outside(name, try r.detailOf(a, args));
            return if (eql(name, "addField") or eql(name, "createDataObject")) .null else .undefined;
        };
        return null;
    }

    /// The page a page number argument names (0 when not given).
    fn pageArg(r: *Runner, args: []const HValue, n: usize) ?usize {
        const x = number(arg(args, n)) orelse 0;
        const count = r.doc.pageCount() catch return null;
        if (!(x >= 0 and x < @as(f64, @floatFromInt(count)))) return null;
        return @intFromFloat(x);
    }

    /// getPageBox(cBox, nPage): [left, top, right, bottom].
    fn pageBox(r: *Runner, a: Allocator, args: []const HValue) Error!?HValue {
        const which = try r.textOf(a, arg(args, 0), 0);
        const p = r.pageArg(args, 1) orelse return .null;
        const page = r.doc.pageDict(p) catch return .null;
        const box = if (which.len == 0 or eql(which, "Crop")) r.doc.pageCropBox(page) catch return .null else r.doc.pageMediaBox(page) catch return .null;
        const out = try a.alloc(HValue, 4);
        out[0] = .{ .number = box[0] };
        out[1] = .{ .number = box[3] };
        out[2] = .{ .number = box[2] };
        out[3] = .{ .number = box[1] };
        return .{ .array = out };
    }

    /// A note for a call that would reach outside the document.
    fn outside(r: *Runner, name: []const u8, detail: []const u8) !void {
        if (detail.len > 0) {
            try r.note(.info, "{s}: {s} ({s}) was not performed", .{ try r.whereText(r.where), name, detail });
        } else try r.note(.info, "{s}: {s} was not performed", .{ try r.whereText(r.where), name });
    }

    /// What a call is about, for its note: a URL, address or path.
    fn detailOf(r: *Runner, a: Allocator, args: []const HValue) ![]const u8 {
        const first = arg(args, 0);
        switch (first) {
            .object => |members| for ([_][]const u8{ "cURL", "cTo", "cPath", "cDIPath", "cName" }) |key| {
                for (members) |m| if (eql(m.key, key)) {
                    const t = try r.textOf(a, m.value, 0);
                    if (t.len > 0) return t;
                };
            },
            .string => |s| return s,
            else => {},
        }
        return "";
    }

    /// this.resetForm(aFields): all fields, or those named (parent fields
    /// standing for their terminal fields).
    fn resetForm(r: *Runner, a: Allocator, which: HValue) !void {
        var targets: std.ArrayList(usize) = .empty;
        switch (which) {
            .undefined, .null => for (0..r.form.count()) |i| try targets.append(a, i),
            else => {
                var names: std.ArrayList([]const u8) = .empty;
                switch (which) {
                    .array => |items| for (items) |x| try names.append(a, try r.textOf(a, x, 0)),
                    else => {
                        var it = std.mem.splitScalar(u8, try r.textOf(a, which, 0), ',');
                        while (it.next()) |n| try names.append(a, std.mem.trim(u8, n, " "));
                    },
                }
                for (names.items) |n| {
                    if (r.form.indexOf(n)) |i| {
                        try targets.append(a, i);
                    } else if (try r.group(n)) |g| try targets.appendSlice(a, g.members);
                }
            },
        }
        // A step for each field put back.
        try r.budget.step(targets.items.len);
        try r.resetFields(a, targets.items);
    }

    /// Fields back to their default values (/DV).
    fn resetFields(r: *Runner, a: Allocator, targets: []const usize) !void {
        for (targets) |i| {
            const fi = &r.fields[i];
            const defaults = try r.form.defaults(a, i);
            var fv: forms.FieldValue = .{ .name = r.form.name(i), .value = if (defaults.len > 0) defaults[0] else "" };
            switch (fi.kind) {
                .pushbutton, .signature, .unknown => continue,
                .checkbox, .radio => if (defaults.len == 0) {
                    fv.value = "Off";
                },
                .list => if (defaults.len > 1) {
                    fv.values = defaults;
                },
                else => {},
            }
            if (std.mem.eql(u8, try r.valueText(a, i), try r.textOf(a, .{ .string = fv.value }, 0)) and fv.values.len == 0) continue;
            if (!try r.mutate(fv.value.len)) return;
            try r.form.set(i, fv);
            fi.by_script = true;
        }
        r.calc_requested = true;
    }

    /// this.setAction: a document action (WillClose, WillSave, DidSave,
    /// WillPrint, DidPrint) written into the catalog's /AA.
    fn docAction(r: *Runner, trigger: []const u8, script: []const u8) !void {
        const keys = [_][2][]const u8{ .{ "WillClose", "WC" }, .{ "WillSave", "WS" }, .{ "DidSave", "DS" }, .{ "WillPrint", "WP" }, .{ "DidPrint", "DP" } };
        for (keys) |k| if (eql(trigger, k[0])) {
            if (!try r.mutate(script.len)) return;
            const cat = r.doc.catalog() catch return r.fail("the document has no catalog");
            const aa = try ensureDict(r.doc, cat, "AA");
            try aa.put(r.doc.allocator(), k[1], try r.jsAction(script));
            return;
        };
        return r.fail("setAction: unknown trigger");
    }

    /// this.addScript: a document-level script written into /Names
    /// /JavaScript (it runs when the document is next opened).
    /// (Kept in the runner, and written once the scripts are done:
    /// writeScripts.)
    fn addScript(r: *Runner, name: []const u8, script: []const u8) !void {
        const doc = r.doc;
        const da = doc.allocator();
        _ = doc.catalog() catch return r.fail("the document has no catalog");
        const key = try textstr.fromUtf8(r.a, name);
        if (r.added_scripts.count() >= max_added_scripts and !r.added_scripts.contains(key))
            return r.fail("this.addScript: too many scripts added");
        if (!try r.mutate(script.len + name.len)) return;
        const gop = try r.added_scripts.getOrPut(r.a, key);
        if (!gop.found_existing) gop.key_ptr.* = try da.dupe(u8, key);
        gop.value_ptr.* = try r.jsAction(script);
    }

    /// The scripts this.addScript added, into the name tree: one for a
    /// name already there replaces it.
    fn writeScripts(r: *Runner) !void {
        if (r.added_scripts.count() == 0) return;
        defer r.added_scripts.clearRetainingCapacity();
        const doc = r.doc;
        const da = doc.allocator();
        const cat = doc.catalog() catch return;
        const names = try ensureDict(doc, cat, "Names");
        var entries: std.ArrayList(nametree.NameEntry) = .empty;
        if (doc.getDict(names, "JavaScript") catch null) |tree| {
            const old = nametree.flattenNames(doc, r.a, tree) catch &.{};
            try entries.appendSlice(r.a, old);
        }
        var replaced = try r.a.alloc(bool, r.added_scripts.count());
        @memset(replaced, false);
        for (entries.items) |*e| if (r.added_scripts.getIndex(e.key)) |k| {
            e.value = r.added_scripts.values()[k];
            replaced[k] = true;
        };
        for (r.added_scripts.keys(), r.added_scripts.values(), replaced) |key, action, done| {
            if (!done) try entries.append(r.a, .{ .key = key, .value = action });
        }
        const tree = nametree.buildNames(doc, entries.items) catch {
            try r.note(.warning, "the scripts this.addScript added could not be written", .{});
            return;
        };
        try names.put(da, "JavaScript", .{ .dict = tree });
    }

    fn jsAction(r: *Runner, script: []const u8) !Object {
        const da = r.doc.allocator();
        const d = try Dict.create(da);
        try d.put(da, "S", .{ .name = "JavaScript" });
        try d.put(da, "JS", Object.str(try textstr.fromUtf8(da, script)));
        return .{ .dict = d };
    }

    // Document information (this.info)

    fn infoKey(a: Allocator, name: []const u8) ![]const u8 {
        // info.title and info.Title are the same entry.
        if (name.len == 0 or !std.ascii.isLower(name[0])) return name;
        const k = try a.dupe(u8, name);
        k[0] = std.ascii.toUpper(k[0]);
        if (eql(k, "CreationDate") or eql(k, "ModDate")) return k;
        if (eql(k, "Creationdate")) return "CreationDate";
        if (eql(k, "Moddate")) return "ModDate";
        return k;
    }

    fn infoGet(r: *Runner, a: Allocator, name: []const u8) Error!?HValue {
        const key = try infoKey(a, name);
        const info = (r.doc.info() catch null) orelse return str("");
        const v = (r.doc.getObj(info, key) catch null) orelse return str("");
        const s = v.asString() orelse return str("");
        return .{ .string = try forms.decodeText(a, s) };
    }

    fn infoSet(r: *Runner, a: Allocator, name: []const u8, v: HValue) Error!bool {
        const key = try infoKey(a, name);
        const t = try r.textOf(a, v, 0);
        if (!try r.mutate(t.len)) return true;
        meta.setInfo(r.doc, key, t) catch return r.fail("cannot set the document information");
        return true;
    }

    // event

    fn eventGet(r: *Runner, a: Allocator, name: []const u8) Error!?HValue {
        _ = a;
        const ev = &r.ev;
        if (eql(name, "value")) return ev.value;
        if (eql(name, "rc")) return .{ .boolean = ev.rc };
        if (eql(name, "change")) return ev.changes orelse str(ev.change);
        if (eql(name, "changeEx")) return ev.changes_ex orelse str(ev.change_ex);
        if (eql(name, "willCommit")) return .{ .boolean = ev.will_commit };
        const on_field = if (ev.trigger) |t| t.onField() else false;
        if (eql(name, "name")) return str(if (ev.trigger) |t| t.eventName() else "Open");
        if (eql(name, "type")) return str(if (ev.trigger) |t| t.eventType() else "Doc");
        if (eql(name, "target")) return if (on_field) (if (ev.target) |i| HValue{ .ref = try r.fieldRef(i) } else .null) else .{ .ref = r.selfRef(ref_doc) };
        if (eql(name, "targetName")) return if (on_field) (if (ev.target) |i| str(r.form.name(i)) else str("")) else str("");
        if (eql(name, "source")) return if (ev.source) |i| HValue{ .ref = try r.fieldRef(i) } else .{ .ref = r.selfRef(ref_doc) };
        if (eql(name, "commitKey")) return .{ .number = ev.commit_key };
        if (eql(name, "selStart")) return .{ .number = ev.sel_start };
        if (eql(name, "selEnd")) return .{ .number = ev.sel_end };
        if (eql(name, "keyDown") or eql(name, "modifier") or eql(name, "shift") or eql(name, "fieldFull")) return .{ .boolean = false };
        if (eql(name, "richChange") or eql(name, "richChangeEx") or eql(name, "richValue")) return .{ .array = &.{} };
        return null;
    }

    fn eventSet(r: *Runner, a: Allocator, name: []const u8, v: HValue) Error!bool {
        const ev = &r.ev;
        if (eql(name, "value")) {
            // Its text is taken once the script is done: too long an
            // array's is an error now.
            if (v == .array) _ = try r.textOf(a, v, 0);
            ev.value = v;
            return true;
        }
        if (eql(name, "rc")) {
            ev.rc = truthy(v);
            return true;
        }
        if (eql(name, "change")) {
            ev.change = if (v == .string) v.string else "";
            ev.changes = null;
            return true;
        }
        if (eql(name, "selStart")) {
            ev.sel_start = number(v) orelse 0;
            return true;
        }
        if (eql(name, "selEnd")) {
            ev.sel_end = number(v) orelse 0;
            return true;
        }
        // The other properties are read-only.
        return (try r.eventGet(r.a, name)) != null;
    }

    // The helper of the script library (__pdftools)

    fn hostCall(r: *Runner, a: Allocator, name: []const u8, args: []const HValue) Error!?HValue {
        if (eql(name, "alert")) return try r.alert(a, args);
        if (eql(name, "response")) return try r.response(a, args);
        if (eql(name, "timer")) return try r.setTimer(a, args);
        if (eql(name, "clearTimer")) {
            try r.clearTimer(arg(args, 0));
            return .undefined;
        }
        if (eql(name, "outside")) {
            try r.outside(try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        return null;
    }

    // Fields

    /// The widgets a field or widget object stands for.
    const Widgets = struct { i: usize, from: usize, to: usize };

    fn widgetRange(r: *Runner, o: Ref) Error!Widgets {
        const i = r.fieldOf(o) orelse return r.fail("the field is no longer in the document");
        if (o.kind == ref_widget) {
            const w = handleOf(o).widget;
            if (w >= r.form.widgetCount(i)) return r.fail("the widget is no longer in the document");
            return .{ .i = i, .from = w, .to = w + 1 };
        }
        return .{ .i = i, .from = 0, .to = r.form.widgetCount(i) };
    }

    fn fieldGet(r: *Runner, a: Allocator, o: Ref, name: []const u8) Error!?HValue {
        const wr = try r.widgetRange(o);
        const i = wr.i;
        const fi = &r.fields[i];
        const w0 = if (wr.from < wr.to) wr.from else 0;
        if (fieldMethod(name)) return .{ .method = .{ .obj = o, .name = name } };
        if (eql(name, "name")) return str(r.form.name(i));
        if (eql(name, "type")) return str(typeName(fi.kind));
        if (eql(name, "value")) return try r.typedValue(a, i);
        if (eql(name, "valueAsString")) return .{ .string = try r.valueText(a, i) };
        if (eql(name, "defaultValue")) {
            const d = try r.form.defaults(a, i);
            return .{ .string = if (d.len > 0) d[0] else "" };
        }
        if (eql(name, "doc")) return .{ .ref = r.selfRef(ref_doc) };
        if (eql(name, "display")) return num(displayOf(r.annotFlags(i, w0)));
        if (eql(name, "hidden")) return .{ .boolean = displayOf(r.annotFlags(i, w0)) == 1 };
        if (eql(name, "print")) return .{ .boolean = r.annotFlags(i, w0) & af_print != 0 };
        for (flag_props) |p| if (eql(name, p.name)) {
            if (p.kinds.len > 0 and std.mem.indexOfScalar(forms.Kind, p.kinds, fi.kind) == null) return .{ .boolean = false };
            return .{ .boolean = (r.form.flags(i) catch 0) & p.bit != 0 };
        };
        if (eql(name, "charLimit")) {
            const v = (r.form.attr(i, "MaxLen") catch null) orelse return num(0);
            return num(@as(f64, @floatFromInt(@max(0, v.asInt() orelse 0))));
        }
        if (eql(name, "alignment")) {
            const q_obj: ?Object = r.form.widgetAttr(i, w0, "Q") catch null;
            const q = if (q_obj) |o_| o_.asInt() orelse 0 else 0;
            return str(switch (q) {
                1 => "center",
                2 => "right",
                else => "left",
            });
        }
        if (eql(name, "textSize")) return .{ .number = (try r.daOf(a, i, w0)).size };
        if (eql(name, "textFont")) {
            const f = (try r.daOf(a, i, w0)).font;
            for (font_names) |e| if (eql(e[0], f)) return str(e[1]);
            return .{ .string = f };
        }
        if (eql(name, "textColor") or eql(name, "fgColor")) return try daColor(a, (try r.daOf(a, i, w0)).color);
        if (eql(name, "fillColor") or eql(name, "bgColor")) return try r.mkColor(a, i, w0, "BG");
        if (eql(name, "strokeColor") or eql(name, "borderColor")) return try r.mkColor(a, i, w0, "BC");
        if (eql(name, "borderStyle")) {
            const wd = r.form.widgetDict(i, w0);
            const bs = (r.doc.getDict(wd, "BS") catch null) orelse return str("solid");
            const s = (r.doc.getName(bs, "S") catch null) orelse "S";
            for (border_styles) |e| if (eql(e[0], s)) return str(e[1]);
            return str("solid");
        }
        if (eql(name, "lineWidth")) {
            const wd = r.form.widgetDict(i, w0);
            const bs = (r.doc.getDict(wd, "BS") catch null) orelse return num(1);
            return .{ .number = (r.doc.getNumber(bs, "W") catch null) orelse 1 };
        }
        if (eql(name, "rect")) {
            const rect = (r.doc.getRect(r.form.widgetDict(i, w0), "Rect") catch null) orelse [4]f64{ 0, 0, 0, 0 };
            const out = try a.alloc(HValue, 4);
            out[0] = .{ .number = @min(rect[0], rect[2]) };
            out[1] = .{ .number = @max(rect[1], rect[3]) };
            out[2] = .{ .number = @max(rect[0], rect[2]) };
            out[3] = .{ .number = @min(rect[1], rect[3]) };
            return .{ .array = out };
        }
        if (eql(name, "page")) {
            if (wr.to - wr.from == 1) return num(@as(f64, @floatFromInt(r.form.widgetPage(i, wr.from) orelse 0)));
            const out = try a.alloc(HValue, wr.to - wr.from);
            for (out, wr.from..) |*p, w| p.* = num(@as(f64, @floatFromInt(r.form.widgetPage(i, w) orelse 0)));
            return .{ .array = out };
        }
        if (eql(name, "numItems")) return num((try r.form.options(a, i)).len);
        if (eql(name, "currentValueIndices")) return try r.currentIndices(a, i);
        if (eql(name, "exportValues")) {
            const opts = try r.form.options(a, i);
            var out: std.ArrayList(HValue) = .empty;
            if (opts.len > 0 and (fi.kind == .checkbox or fi.kind == .radio)) {
                for (opts) |op| try out.append(a, .{ .string = op.export_value });
            } else for (0..r.form.widgetCount(i)) |w| {
                if (r.form.onState(a, i, w) catch null) |s| try out.append(a, .{ .string = s });
            }
            return .{ .array = out.items };
        }
        if (eql(name, "calcOrderIndex")) {
            for (r.order.items, 0..) |x, n| if (x == i) return num(n);
            return num(-1);
        }
        if (eql(name, "userName")) return try r.textAttr(a, r.form.fieldDict(i), "TU");
        if (eql(name, "submitName")) return try r.textAttr(a, r.form.fieldDict(i), "TM");
        if (eql(name, "rotation")) {
            const mk = (r.doc.getDict(r.form.widgetDict(i, w0), "MK") catch null) orelse return num(0);
            return num(@as(f64, @floatFromInt((r.doc.getInt(mk, "R") catch null) orelse 0)));
        }
        if (eql(name, "style")) {
            const mk = (r.doc.getDict(r.form.widgetDict(i, w0), "MK") catch null) orelse return str("check");
            const ca = (r.doc.getString(mk, "CA") catch null) orelse return str("check");
            for (check_styles) |e| if (eql(e[0], ca)) return str(e[1]);
            return str("check");
        }
        if (eql(name, "highlight")) {
            const h = (r.doc.getName(r.form.widgetDict(i, w0), "H") catch null) orelse "I";
            for (highlights) |e| if (eql(e[0], h)) return str(e[1]);
            return str("invert");
        }
        if (eql(name, "delay") or eql(name, "buttonFitBounds") or eql(name, "richText")) return .{ .boolean = false };
        if (eql(name, "buttonAlignX") or eql(name, "buttonAlignY")) return num(50);
        if (eql(name, "buttonPosition") or eql(name, "buttonScaleHow") or eql(name, "buttonScaleWhen")) return num(0);
        if (eql(name, "richValue")) return .{ .array = &.{} };
        return null;
    }

    fn fieldSet(r: *Runner, a: Allocator, o: Ref, name: []const u8, v: HValue) Error!bool {
        const wr = try r.widgetRange(o);
        const i = wr.i;
        const fi = &r.fields[i];
        if (eql(name, "value")) {
            try r.setValue(a, i, v);
            return true;
        }
        try r.budget.step(4);
        if (fieldMethod(name) or eql(name, "name") or eql(name, "type") or eql(name, "doc") or eql(name, "numItems") or
            eql(name, "valueAsString") or eql(name, "page") or eql(name, "exportValues")) return true;
        if (!try r.mutate(0)) return true;
        if (eql(name, "display") or eql(name, "hidden") or eql(name, "print")) {
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                var fl = r.annotFlags(i, w);
                if (eql(name, "display")) {
                    fl = withDisplay(fl, number(v) orelse 0);
                } else if (eql(name, "hidden")) {
                    fl = withDisplay(fl, if (truthy(v)) 1 else 0);
                } else if (truthy(v)) fl |= af_print else fl &= ~af_print;
                try wd.put(r.doc.allocator(), "F", Object.int(fl));
            }
            return true;
        }
        for (flag_props) |p| if (eql(name, p.name)) {
            if (p.kinds.len > 0 and std.mem.indexOfScalar(forms.Kind, p.kinds, fi.kind) == null) return true;
            var ff: i64 = @intCast(r.form.flags(i) catch 0);
            if (truthy(v)) ff |= p.bit else ff &= ~@as(i64, p.bit);
            try r.form.fieldDict(i).put(r.doc.allocator(), "Ff", Object.int(ff));
            // Flags change how text and choice fields are drawn.
            if (fi.kind == .text or fi.kind == .combo or fi.kind == .list) fi.restyled = true;
            return true;
        };
        const da_alloc = r.doc.allocator();
        if (eql(name, "charLimit")) {
            const n = number(v) orelse 0;
            if (n >= 1 and n < 1e9) try r.form.fieldDict(i).put(da_alloc, "MaxLen", Object.int(@as(i64, @intFromFloat(n)))) else _ = r.form.fieldDict(i).remove("MaxLen");
            fi.restyled = true;
            return true;
        }
        if (eql(name, "alignment")) {
            const s = try r.textOf(a, v, 0);
            const q: i64 = if (eql(s, "center")) 1 else if (eql(s, "right")) 2 else 0;
            try r.form.fieldDict(i).put(da_alloc, "Q", Object.int(q));
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                if (wd != r.form.fieldDict(i) and wd.contains("Q")) try wd.put(da_alloc, "Q", Object.int(q));
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "textSize") or eql(name, "textFont") or eql(name, "textColor") or eql(name, "fgColor")) {
            var info = try r.daOf(a, i, wr.from);
            if (eql(name, "textSize")) {
                const n = number(v) orelse 0;
                info.size = if (n >= 0 and n <= 1000) n else 0;
            } else if (eql(name, "textFont")) {
                const f = try r.textOf(a, v, 0);
                info.font = f;
                for (font_names) |e| if (eql(e[1], f) or eql(e[0], f)) {
                    info.font = e[0];
                };
                if (info.font.len == 0 or info.font.len > 64) return true;
            } else {
                info.color = (try colorOp(a, v)) orelse return true;
            }
            try r.setDa(a, i, wr, info);
            fi.restyled = true;
            return true;
        }
        if (eql(name, "fillColor") or eql(name, "bgColor") or eql(name, "strokeColor") or eql(name, "borderColor")) {
            const key = if (eql(name, "fillColor") or eql(name, "bgColor")) "BG" else "BC";
            const comps = colorComponents(v) orelse return true;
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                const mk = try ensureDict(r.doc, wd, "MK");
                if (comps.len == 0) {
                    _ = mk.remove(key);
                } else {
                    var items: [4]Object = undefined;
                    for (comps.slice(), 0..) |c, n| items[n] = Object.num(c);
                    try mk.put(da_alloc, key, try Object.newArray(da_alloc, items[0..comps.len]));
                }
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "borderStyle") or eql(name, "lineWidth")) {
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                const bs = try ensureDict(r.doc, wd, "BS");
                if (eql(name, "lineWidth")) {
                    const n = number(v) orelse 1;
                    try bs.put(da_alloc, "W", Object.num(if (n >= 0 and n <= 12) n else 1));
                } else {
                    const s = try r.textOf(a, v, 0);
                    for (border_styles) |e| if (eql(e[1], s)) try bs.put(da_alloc, "S", .{ .name = e[0] });
                }
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "rect")) {
            const c = colorComponentsAny(v, 4) orelse return true;
            if (c.len != 4) return true;
            const x = c.slice();
            for (x) |n| if (!std.math.isFinite(n) or @abs(n) > 1e6) return true;
            for (wr.from..wr.to) |w| {
                try r.form.widgetDict(i, w).put(da_alloc, "Rect", try Object.rect(da_alloc, .{ @min(x[0], x[2]), @min(x[1], x[3]), @max(x[0], x[2]), @max(x[1], x[3]) }));
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "userName") or eql(name, "submitName")) {
            const t = try r.textOf(a, v, 0);
            if (!try r.mutate(t.len)) return true;
            try r.form.fieldDict(i).put(da_alloc, if (eql(name, "userName")) "TU" else "TM", Object.str(try textstr.fromUtf8(da_alloc, t)));
            return true;
        }
        if (eql(name, "defaultValue")) {
            const t = try r.textOf(a, v, 0);
            if (!try r.mutate(t.len)) return true;
            const dv: Object = switch (fi.kind) {
                .checkbox, .radio => .{ .name = try da_alloc.dupe(u8, if (t.len == 0) "Off" else t) },
                else => Object.str(try textstr.fromUtf8(da_alloc, t)),
            };
            try r.form.fieldDict(i).put(da_alloc, "DV", dv);
            return true;
        }
        if (eql(name, "currentValueIndices")) {
            try r.setIndices(a, i, v);
            return true;
        }
        if (eql(name, "calcOrderIndex")) {
            const n = number(v) orelse return true;
            var at: ?usize = null;
            for (r.order.items, 0..) |x, k| if (x == i) {
                at = k;
            };
            const from = at orelse return true;
            _ = r.order.orderedRemove(from);
            const to: usize = if (n <= 0) 0 else @min(@as(usize, @intFromFloat(@min(n, 1e9))), r.order.items.len);
            try r.order.insert(r.a, to, i);
            try r.writeCalcOrder();
            return true;
        }
        if (eql(name, "rotation")) {
            const n = number(v) orelse 0;
            const rot: i64 = @mod(@as(i64, @intFromFloat(std.math.clamp(@round(n / 90), -4, 4))) * 90, 360);
            for (wr.from..wr.to) |w| {
                const mk = try ensureDict(r.doc, r.form.widgetDict(i, w), "MK");
                try mk.put(da_alloc, "R", Object.int(rot));
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "style")) {
            const s = try r.textOf(a, v, 0);
            for (check_styles) |e| if (eql(e[1], s)) {
                for (wr.from..wr.to) |w| {
                    const mk = try ensureDict(r.doc, r.form.widgetDict(i, w), "MK");
                    try mk.put(da_alloc, "CA", Object.str(try da_alloc.dupe(u8, e[0])));
                }
                if (fi.kind == .checkbox or fi.kind == .radio) fi.restyled = true;
            };
            return true;
        }
        if (eql(name, "highlight")) {
            const s = try r.textOf(a, v, 0);
            for (highlights) |e| if (eql(e[1], s)) for (wr.from..wr.to) |w| {
                try r.form.widgetDict(i, w).put(da_alloc, "H", .{ .name = e[0] });
            };
            return true;
        }
        // Properties without an effect here.
        if (eql(name, "delay") or eql(name, "buttonAlignX") or eql(name, "buttonAlignY") or eql(name, "buttonFitBounds") or
            eql(name, "buttonPosition") or eql(name, "buttonScaleHow") or eql(name, "buttonScaleWhen") or eql(name, "richValue") or
            eql(name, "defaultStyle")) return true;
        return false;
    }

    fn fieldCall(r: *Runner, a: Allocator, o: Ref, name: []const u8, args: []const HValue) Error!?HValue {
        const wr = try r.widgetRange(o);
        const i = wr.i;
        const fi = &r.fields[i];
        if (eql(name, "getArray")) {
            const out = try a.alloc(HValue, 1);
            out[0] = .{ .ref = try r.fieldRef(i) };
            return .{ .array = out };
        }
        if (eql(name, "getItemAt")) {
            const opts = try r.form.options(a, i);
            if (opts.len == 0) return .null;
            const x = number(arg(args, 0)) orelse 0;
            const n: usize = if (x < 0 or x >= @as(f64, @floatFromInt(opts.len))) opts.len - 1 else @intFromFloat(x);
            const export_value = if (args.len > 1) truthy(args[1]) else true;
            return .{ .string = if (export_value) opts[n].export_value else opts[n].display };
        }
        if (eql(name, "setItems")) {
            var opts: std.ArrayList(forms.Option) = .empty;
            const items = switch (arg(args, 0)) {
                .array => |x| x,
                else => return r.fail("setItems needs an array"),
            };
            try r.budget.step(items.len);
            for (items) |item| switch (item) {
                .array => |pair| {
                    const disp = try r.textOf(a, arg(pair, 0), 0);
                    const ex = if (pair.len > 1) try r.textOf(a, pair[1], 0) else disp;
                    try opts.append(a, .{ .display = disp, .export_value = ex });
                },
                else => {
                    const t = try r.textOf(a, item, 0);
                    try opts.append(a, .{ .display = t, .export_value = t });
                },
            };
            try r.writeOptions(i, opts.items);
            return .undefined;
        }
        if (eql(name, "insertItemAt")) {
            var opts: std.ArrayList(forms.Option) = .empty;
            try opts.appendSlice(a, try r.form.options(a, i));
            const disp = try r.textOf(a, arg(args, 0), 0);
            const ex = if (args.len > 1 and args[1] != .undefined and args[1] != .null) try r.textOf(a, args[1], 0) else disp;
            const x = number(arg(args, 2)) orelse 0;
            const at: usize = if (x < 0 or x > @as(f64, @floatFromInt(opts.items.len))) opts.items.len else @intFromFloat(x);
            try opts.insert(a, at, .{ .display = disp, .export_value = ex });
            try r.writeOptions(i, opts.items);
            return .undefined;
        }
        if (eql(name, "deleteItemAt")) {
            var opts: std.ArrayList(forms.Option) = .empty;
            try opts.appendSlice(a, try r.form.options(a, i));
            if (opts.items.len == 0) return .undefined;
            var at: usize = 0;
            if (number(arg(args, 0))) |x| {
                if (x < 0 or x >= @as(f64, @floatFromInt(opts.items.len))) return .undefined;
                at = @intFromFloat(x);
            } else {
                // The selected item.
                const cur = try r.valueText(a, i);
                for (opts.items, 0..) |op, n| if (eql(op.export_value, cur)) {
                    at = n;
                };
            }
            _ = opts.orderedRemove(at);
            try r.writeOptions(i, opts.items);
            return .undefined;
        }
        if (eql(name, "clearItems")) {
            try r.writeOptions(i, &.{});
            return .undefined;
        }
        if (eql(name, "checkThisBox")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return r.fail("checkThisBox: no such widget");
            const check = if (args.len > 1) truthy(args[1]) else true;
            const on = (r.form.onState(a, i, w) catch null) orelse return .undefined;
            if (check) {
                try r.setValue(a, i, .{ .string = on });
            } else if (eql(try r.valueText(a, i), on)) {
                // A radio button only turns off when the group allows it.
                if (fi.kind == .radio and (r.form.flags(i) catch 0) & forms.ff_no_toggle_to_off != 0) return .undefined;
                try r.setValue(a, i, .{ .string = "Off" });
            }
            return .undefined;
        }
        if (eql(name, "isBoxChecked")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return .{ .boolean = false };
            const on = (r.form.onState(a, i, w) catch null) orelse return .{ .boolean = false };
            return .{ .boolean = eql(try r.valueText(a, i), on) };
        }
        if (eql(name, "isDefaultChecked")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return .{ .boolean = false };
            const on = (r.form.onState(a, i, w) catch null) orelse return .{ .boolean = false };
            const d = try r.form.defaults(a, i);
            return .{ .boolean = d.len > 0 and eql(d[0], on) };
        }
        if (eql(name, "defaultIsChecked")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return .{ .boolean = false };
            const on = (r.form.onState(a, i, w) catch null) orelse return .{ .boolean = false };
            const check = if (args.len > 1) truthy(args[1]) else true;
            const da_alloc = r.doc.allocator();
            if (!try r.mutate(on.len)) return .{ .boolean = true };
            try r.form.fieldDict(i).put(da_alloc, "DV", .{ .name = try da_alloc.dupe(u8, if (check) on else "Off") });
            return .{ .boolean = true };
        }
        if (eql(name, "setAction")) {
            try r.fieldAction(wr, try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        if (eql(name, "buttonGetCaption")) {
            const mk = (r.doc.getDict(r.form.widgetDict(i, if (wr.from < wr.to) wr.from else 0), "MK") catch null) orelse return str("");
            const ca = (r.doc.getString(mk, "CA") catch null) orelse return str("");
            return .{ .string = try forms.decodeText(a, ca) };
        }
        if (eql(name, "buttonSetCaption")) {
            const t = try r.textOf(a, arg(args, 0), 0);
            if (!try r.mutate(t.len)) return .undefined;
            const da_alloc = r.doc.allocator();
            for (wr.from..wr.to) |w| {
                const mk = try ensureDict(r.doc, r.form.widgetDict(i, w), "MK");
                try mk.put(da_alloc, "CA", Object.str(try textstr.fromUtf8(da_alloc, t)));
            }
            if (fi.kind == .pushbutton) fi.restyled = true;
            return .undefined;
        }
        if (eql(name, "setFocus")) {
            if (r.req.interactive and !r.quiet) r.focus = try r.a.dupe(u8, r.form.name(i));
            return .undefined;
        }
        if (eql(name, "signatureSetSeedValue")) return .undefined;
        if (eql(name, "buttonGetIcon") or eql(name, "getLock") or eql(name, "signatureGetSeedValue") or eql(name, "signatureInfo")) return .null;
        if (eql(name, "setLock")) return .{ .boolean = false };
        if (eql(name, "signatureValidate")) return num(0);
        if (eql(name, "buttonSetIcon") or eql(name, "buttonImportIcon") or eql(name, "browseForFileToSubmit") or eql(name, "signatureSign")) {
            try r.outside(name, "");
            return if (eql(name, "buttonImportIcon")) num(-1) else if (eql(name, "signatureSign")) HValue{ .boolean = false } else .undefined;
        }
        return null;
    }

    fn groupOf(r: *Runner, o: Ref) Error!*Group {
        return (try r.group(handleOf(o).name)) orelse r.fail("the field is no longer in the document");
    }

    /// A parent field: its name and children; other properties are its
    /// first child's, and setting one sets it on all children.
    fn groupGet(r: *Runner, a: Allocator, o: Ref, name: []const u8) Error!?HValue {
        const g = try r.groupOf(o);
        if (eql(name, "name")) return str(g.name);
        if (eql(name, "getArray")) return .{ .method = .{ .obj = o, .name = name } };
        return r.fieldGet(a, try r.fieldRef(g.members[0]), name);
    }

    fn groupSet(r: *Runner, a: Allocator, o: Ref, name: []const u8, v: HValue) Error!bool {
        const g = try r.groupOf(o);
        if (eql(name, "name")) return true;
        var any = false;
        for (g.members) |i| any = (try r.fieldSet(a, try r.fieldRef(i), name, v)) or any;
        return any;
    }

    fn groupCall(r: *Runner, a: Allocator, o: Ref, name: []const u8, args: []const HValue) Error!?HValue {
        const g = try r.groupOf(o);
        if (eql(name, "getArray")) {
            const out = try a.alloc(HValue, g.members.len);
            for (g.members, out) |i, *x| x.* = .{ .ref = try r.fieldRef(i) };
            return .{ .array = out };
        }
        return r.fieldCall(a, try r.fieldRef(g.members[0]), name, args);
    }

    // Field properties in the document

    fn annotFlags(r: *Runner, i: usize, w: usize) i64 {
        if (w >= r.form.widgetCount(i)) return af_print;
        return (r.doc.getInt(r.form.widgetDict(i, w), "F") catch null) orelse 0;
    }

    fn daOf(r: *Runner, a: Allocator, i: usize, w: usize) !forms.DaInfo {
        const v = (r.form.widgetAttr(i, w, "DA") catch null) orelse return forms.parseDa(a, "/Helv 0 Tf 0 g");
        return forms.parseDa(a, v.asString() orelse "/Helv 0 Tf 0 g");
    }

    /// Write a field's /DA (and that of widgets with their own).
    fn setDa(r: *Runner, a: Allocator, i: usize, wr: anytype, info: forms.DaInfo) !void {
        _ = a;
        const da_alloc = r.doc.allocator();
        var aw: std.Io.Writer.Allocating = .init(da_alloc);
        obj.writeName(&aw.writer, info.font) catch return error.OutOfMemory;
        aw.writer.writeByte(' ') catch return error.OutOfMemory;
        obj.writeReal(&aw.writer, info.size) catch return error.OutOfMemory;
        aw.writer.print(" Tf {s}", .{info.color}) catch return error.OutOfMemory;
        const text_da = Object.str(aw.written());
        const fd = r.form.fieldDict(i);
        const whole = wr.from == 0 and wr.to == r.form.widgetCount(i);
        if (whole) try fd.put(da_alloc, "DA", text_da);
        for (wr.from..wr.to) |w| {
            const wd = r.form.widgetDict(i, w);
            if (wd != fd and (wd.contains("DA") or !whole)) try wd.put(da_alloc, "DA", text_da);
        }
    }

    fn mkColor(r: *Runner, a: Allocator, i: usize, w: usize, key: []const u8) !HValue {
        const mk = (r.doc.getDict(r.form.widgetDict(i, w), "MK") catch null) orelse return colorValue(a, &.{});
        const arr = (r.doc.getArray(mk, key) catch null) orelse return colorValue(a, &.{});
        var c: [4]f64 = undefined;
        const n = @min(arr.items.len, 4);
        for (arr.items[0..n], 0..) |x, k| c[k] = ((r.doc.resolve(x) catch Object.num(0)).asNumber()) orelse 0;
        return colorValue(a, c[0..n]);
    }

    fn textAttr(r: *Runner, a: Allocator, d: *Dict, key: []const u8) !HValue {
        const s = (r.doc.getString(d, key) catch null) orelse return str("");
        return .{ .string = try forms.decodeText(a, s) };
    }

    fn currentIndices(r: *Runner, a: Allocator, i: usize) !HValue {
        const opts = try r.form.options(a, i);
        const vals = try r.form.values(a, i);
        var found: std.ArrayList(HValue) = .empty;
        for (opts, 0..) |op, n| for (vals) |v| if (eql(op.export_value, v)) {
            try found.append(a, num(n));
            break;
        };
        if (r.fields[i].kind == .list and (r.form.flags(i) catch 0) & forms.ff_multi_select != 0 and found.items.len != 1)
            return .{ .array = found.items };
        return if (found.items.len > 0) found.items[0] else num(-1);
    }

    fn setIndices(r: *Runner, a: Allocator, i: usize, v: HValue) !void {
        const opts = try r.form.options(a, i);
        var vals: std.ArrayList(HValue) = .empty;
        const one = [1]HValue{v};
        const list: []const HValue = switch (v) {
            .array => |x| x,
            else => &one,
        };
        for (list) |x| {
            const n = number(x) orelse continue;
            if (n >= 0 and n < @as(f64, @floatFromInt(opts.len))) try vals.append(a, .{ .string = opts[@intFromFloat(n)].export_value });
        }
        if (vals.items.len == 1 or r.fields[i].kind != .list) {
            try r.setValue(a, i, if (vals.items.len > 0) vals.items[0] else HValue{ .string = "" });
        } else try r.setValue(a, i, .{ .array = vals.items });
    }

    /// Replace a choice field's options (setItems and friends).
    fn writeOptions(r: *Runner, i: usize, opts: []const forms.Option) !void {
        const fi = &r.fields[i];
        if (fi.kind != .combo and fi.kind != .list) return r.fail("only list and combo boxes have items");
        const da_alloc = r.doc.allocator();
        var len: usize = 0;
        for (opts) |o| len += o.display.len + o.export_value.len;
        if (!try r.mutate(len + opts.len * 64)) return;
        var items: std.ArrayList(Object) = .empty;
        try items.ensureTotalCapacityPrecise(da_alloc, opts.len);
        for (opts) |o| {
            const ev = Object.str(try textstr.fromUtf8(da_alloc, o.export_value));
            if (eql(o.export_value, o.display)) {
                items.appendAssumeCapacity(ev);
            } else {
                const pair = [2]Object{ ev, Object.str(try textstr.fromUtf8(da_alloc, o.display)) };
                items.appendAssumeCapacity(try Object.newArray(da_alloc, &pair));
            }
        }
        const fd = r.form.fieldDict(i);
        try fd.put(da_alloc, "Opt", try Object.newArray(da_alloc, items.items));
        _ = fd.remove("I");
        _ = fd.remove("TI");
        fi.restyled = true;
    }

    /// Field.setAction: the script written into the field's (or its
    /// widgets') /AA, and used from now on.
    fn fieldAction(r: *Runner, wr: anytype, trigger: []const u8, script: []const u8) !void {
        const i = wr.i;
        const fi = &r.fields[i];
        const map = [_][2][]const u8{
            .{ "Keystroke", "K" }, .{ "Validate", "V" },  .{ "Calculate", "C" },  .{ "Format", "F" },
            .{ "MouseUp", "U" },   .{ "MouseDown", "D" }, .{ "MouseEnter", "E" }, .{ "MouseExit", "X" },
            .{ "OnFocus", "Fo" },  .{ "OnBlur", "Bl" },
        };
        var key: ?[]const u8 = null;
        for (map) |m| if (eql(trigger, m[0])) {
            key = m[1];
        };
        const k = key orelse return r.fail("setAction: unknown trigger");
        if (!try r.mutate(script.len)) return;
        const action = try r.jsAction(script);
        const field_level = k.len == 1 and std.mem.indexOfScalar(u8, "KVCF", k[0]) != null;
        if (field_level) {
            const aa = try ensureDict(r.doc, r.form.fieldDict(i), "AA");
            try aa.put(r.doc.allocator(), k, action);
            const code = try r.a.create(Code);
            code.* = .{ .text = try r.a.dupe(u8, script) };
            switch (k[0]) {
                'K' => fi.k = code,
                'V' => fi.v = code,
                'F' => fi.f = code,
                'C' => {
                    fi.c = code;
                    if (std.mem.indexOfScalar(usize, r.order.items, i) == null) {
                        try r.order.append(r.a, i);
                        try r.addToCalcOrder(i);
                    }
                },
                else => {},
            }
            return;
        }
        for (wr.from..wr.to) |w| {
            const aa = try ensureDict(r.doc, r.form.widgetDict(i, w), "AA");
            try aa.put(r.doc.allocator(), k, action);
        }
    }

    /// The calculation order (calcOrderIndex) written into /AcroForm /CO,
    /// when all the fields in it have references.
    fn writeCalcOrder(r: *Runner) !void {
        const af = r.form.acroform() orelse return;
        const da_alloc = r.doc.allocator();
        var items: std.ArrayList(Object) = .empty;
        for (r.order.items) |i| {
            const ref = r.refOf(r.form.fieldDict(i)) orelse return;
            try items.append(r.a, .{ .ref = ref });
        }
        try af.put(da_alloc, "CO", try Object.newArray(da_alloc, items.items));
    }

    /// Show or hide a field's widgets (display, the Hide action).
    fn setHidden(r: *Runner, i: usize, from: usize, to: usize, hidden: bool) !void {
        if (!try r.mutate(0)) return;
        for (from..to) |w| {
            const wd = r.form.widgetDict(i, w);
            try wd.put(r.doc.allocator(), "F", Object.int(withDisplay(r.annotFlags(i, w), if (hidden) 1 else 0)));
        }
    }

    fn addToCalcOrder(r: *Runner, i: usize) !void {
        const af = r.form.acroform() orelse return;
        const da_alloc = r.doc.allocator();
        const fd = r.form.fieldDict(i);
        const co = (r.doc.getArray(af, "CO") catch null) orelse blk: {
            const arr = try Object.newArray(da_alloc, &.{});
            try af.put(da_alloc, "CO", arr);
            break :blk arr.array;
        };
        // /CO holds references; a field without one cannot be listed.
        const ref = r.refOf(fd) orelse return;
        try co.append(da_alloc, .{ .ref = ref });
    }

    /// The reference of a field dictionary, when it has one.
    fn refOf(r: *Runner, d: *Dict) ?obj.Ref {
        const af = r.form.acroform() orelse return null;
        const fields = (r.doc.getArray(af, "Fields") catch null) orelse return null;
        var stack: std.ArrayList(Object) = .empty;
        stack.appendSlice(r.a, fields.items) catch return null;
        var n: usize = 0;
        while (stack.pop()) |o| {
            n += 1;
            if (n > 100_000) return null;
            const ref = o.asRef() orelse continue;
            const kd = (r.doc.resolve(o) catch continue).asDict() orelse continue;
            if (kd == d) return ref;
            if (r.doc.getArray(kd, "Kids") catch null) |kids| stack.appendSlice(r.a, kids.items) catch return null;
        }
        return null;
    }
};

// Starting

/// Where a runner's context comes from: a session that outlives the
/// request (the editor's), or one made for it.
pub const Context = union(enum) {
    session: *Session,
    own: SessionOptions,
};

/// The runner of a form's AcroForm scripts for one fill or event, after
/// the document's scripts ran (when they had not in the session); null
/// when the form has no JavaScript, unless `always` (an event: buttons
/// have other actions too). `a` lives as long as the request.
pub fn start(form: *forms.ScriptForm, gpa: Allocator, a: Allocator, req: Request, from: Context, always: bool) !?*Runner {
    const doc = form.doc;
    const n = form.count();
    const fields = try a.alloc(FieldInfo, n);
    var any = false;
    for (fields, 0..) |*fi, i| {
        fi.* = .{ .index = i, .kind = try form.kind(i) };
        const fd = form.fieldDict(i);
        const nw = form.widgetCount(i);
        // K, V, C, F are the field's; on a widget dictionary when it is
        // also the field.
        var dicts: [2]?*Dict = .{ fd, if (nw > 0) form.widgetDict(i, 0) else null };
        if (dicts[1] == fd) dicts[1] = null;
        for (dicts) |dm| {
            const d = dm orelse continue;
            const aa = (doc.getDict(d, "AA") catch null) orelse continue;
            if (fi.k == null) fi.k = try actionCode(doc, a, aa, "K");
            if (fi.v == null) fi.v = try actionCode(doc, a, aa, "V");
            if (fi.c == null) fi.c = try actionCode(doc, a, aa, "C");
            if (fi.f == null) fi.f = try actionCode(doc, a, aa, "F");
        }
        // A fill turns check boxes and radio buttons as clicks do.
        if (!any and (fi.kind == .checkbox or fi.kind == .radio)) for (0..nw) |w| {
            const wd = form.widgetDict(i, w);
            if (wd.get("A") != null) any = true;
            if (doc.getDict(wd, "AA") catch null) |aa| if (aa.get("U") != null) {
                any = true;
            };
        };
        if (fi.k != null or fi.v != null or fi.c != null or fi.f != null) any = true;
    }
    const doc_scripts = try docScripts(doc, a);
    const open_code = try openAction(doc, a);
    const scripts = any or doc_scripts.len > 0 or open_code != null;
    if (!scripts and !always) return null;

    const sess = switch (from) {
        .session => |s| s,
        .own => |o| try Session.create(gpa, o),
    };
    errdefer if (from == .own) sess.destroy();
    const r = try a.create(Runner);
    r.* = .{
        .sess = sess,
        .own_session = from == .own,
        .form = form,
        .doc = doc,
        .gpa = gpa,
        .a = a,
        .req = req,
        .budget = &sess.budget,
        .d = &sess.d,
        .fields = fields,
        .doc_scripts = doc_scripts,
        .open_code = open_code,
    };
    sess.cur = r;
    sess.gen +%= 1;
    sess.budget = .{ .limits = sess.limits };
    try calcOrder(r);
    // A context that grew big is made again (the document's scripts run
    // in it quietly) before it runs out in the middle of a script.
    if (sess.ctx != null and sess.ctx_limit.used > sess.limits.run_memory / 4 * 3) sess.dropContext();
    // The document's scripts run first.
    if (scripts) _ = try r.context();
    if (sess.evicted and sess.ctx != null) {
        sess.evicted = false;
        const kept = if (sess.state) |st| st.saved.complete else true;
        try r.note(.info, "the form's scripts were unloaded to save memory for other documents, and loaded again{s}", .{if (kept) " (their variables kept)" else ""});
    }
    return r;
}

/// /AcroForm /CO first, then the other fields with calculate scripts.
fn calcOrder(r: *Runner) !void {
    const doc = r.doc;
    var by_dict: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    for (r.fields, 0..) |fi, i| if (fi.c != null) try by_dict.put(r.a, @intFromPtr(r.form.fieldDict(i)), i);
    var listed: std.AutoHashMapUnmanaged(usize, void) = .empty;
    if (r.form.acroform()) |af| if (doc.getArray(af, "CO") catch null) |co| {
        for (co.items) |o| {
            const d = ((doc.resolve(o) catch continue).asDict()) orelse continue;
            const i = by_dict.get(@intFromPtr(d)) orelse continue;
            if ((try listed.getOrPut(r.a, i)).found_existing) continue;
            try r.order.append(r.a, i);
        }
    };
    for (r.fields, 0..) |fi, i| if (fi.c != null and !listed.contains(i)) try r.order.append(r.a, i);
}

/// The JavaScript of a document's /Names /JavaScript tree.
fn docScripts(doc: *Document, a: Allocator) ![]const DocScript {
    const cat = doc.catalog() catch return &.{};
    const names = (doc.getDict(cat, "Names") catch null) orelse return &.{};
    const tree = (doc.getDict(names, "JavaScript") catch null) orelse return &.{};
    const entries = nametree.flattenNames(doc, a, tree) catch return &.{};
    var out: std.ArrayList(DocScript) = .empty;
    for (entries) |e| {
        var count: usize = 0;
        const text = (try scriptText(doc, a, e.value, &count)) orelse continue;
        const code = try a.create(Code);
        code.* = .{ .text = text };
        try out.append(a, .{ .name = try cleanText(a, try forms.decodeText(a, e.key)), .code = code });
    }
    return out.items;
}

/// The JavaScript of the catalog's /OpenAction (when it is an action, not
/// a destination).
fn openAction(doc: *Document, a: Allocator) !?*Code {
    const cat = doc.catalog() catch return null;
    const action = cat.get("OpenAction") orelse return null;
    var count: usize = 0;
    const text = (try scriptText(doc, a, action, &count)) orelse return null;
    const code = try a.create(Code);
    code.* = .{ .text = text };
    return code;
}

fn actionCode(doc: *Document, a: Allocator, aa: *Dict, key: []const u8) !?*Code {
    const action = aa.get(key) orelse return null;
    var count: usize = 0;
    const text = (try scriptText(doc, a, action, &count)) orelse return null;
    const code = try a.create(Code);
    code.* = .{ .text = text };
    return code;
}

/// The JavaScript of an action and the actions after it (/Next), joined
/// by line breaks; null when there is none.
fn scriptText(doc: *Document, a: Allocator, action: Object, count: *usize) document.Error!?[]const u8 {
    count.* += 1;
    if (count.* > max_actions) return null;
    const d = ((doc.resolve(action) catch return null).asDict()) orelse return null;
    var parts: std.ArrayList([]const u8) = .empty;
    if (try jsOf(doc, a, d)) |x| try parts.append(a, x);
    if (doc.getObj(d, "Next") catch null) |next| switch (next) {
        .array => |arr| for (arr.items) |x| {
            if (try scriptText(doc, a, x, count)) |t| try parts.append(a, t);
        },
        else => if (try scriptText(doc, a, next, count)) |t| try parts.append(a, t),
    };
    if (parts.items.len == 0) return null;
    if (parts.items.len == 1) return parts.items[0];
    return try std.mem.join(a, "\n", parts.items);
}

/// The JavaScript of one action (not those after it); null when it is
/// not a JavaScript action or has none.
fn jsOf(doc: *Document, a: Allocator, d: *Dict) Allocator.Error!?[]const u8 {
    const s = (doc.getName(d, "S") catch null) orelse return null;
    if (!eql(s, "JavaScript")) return null;
    const js_obj = (doc.getObj(d, "JS") catch null) orelse return null;
    const t: []const u8 = switch (js_obj) {
        .string => |str_| try forms.decodeText(a, str_.bytes),
        .stream => |st| blk: {
            const bytes = doc.decodeStream(st) catch return null;
            break :blk try forms.decodeText(a, bytes);
        },
        else => return null,
    };
    if (std.mem.trim(u8, t, " \t\r\n").len == 0) return null;
    return t;
}

/// What an action that is not done is about, for its note: a URL or a
/// file name.
fn actionDetail(doc: *Document, a: Allocator, d: *Dict, s: []const u8) ![]const u8 {
    const key: []const u8 = if (eql(s, "URI")) "URI" else "F";
    const v = (doc.getObj(d, key) catch null) orelse return "";
    switch (v) {
        .string => |x| return forms.decodeText(a, x.bytes),
        .dict => |fs| {
            for ([_][]const u8{ "UF", "F" }) |k| if (doc.getString(fs, k) catch null) |x| return forms.decodeText(a, x);
            if (doc.getDict(fs, "FS") catch null) |_| return "";
        },
        else => {},
    }
    return "";
}

/// The full name of a field (or widget) dictionary: its /T and its
/// parents', joined by periods; null for a widget without a name of its
/// own whose parent has none either.
fn fullName(doc: *Document, a: Allocator, d0: *Dict) !?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var d = d0;
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        if (doc.getString(d, "T") catch null) |t| try parts.append(a, try forms.decodeText(a, t));
        d = (doc.getDict(d, "Parent") catch null) orelse break;
    }
    if (parts.items.len == 0) return null;
    std.mem.reverse([]const u8, parts.items);
    return try std.mem.join(a, ".", parts.items);
}

// Helpers

/// UTF-16 code units of a text (JavaScript's length).
fn units16(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i += @min(len, s.len - i);
    }
    return n;
}

/// The byte offset of UTF-16 index `units` in `s` (its end when beyond).
fn byteAt(s: []const u8, units: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < units) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i += @min(len, s.len - i);
    }
    return i;
}

/// `value` with the part from `start` to `end` (UTF-16 code units)
/// replaced by `change`.
fn merge(a: Allocator, value: []const u8, from: usize, to: usize, change: []const u8) ![]const u8 {
    const b0 = byteAt(value, from);
    const b1 = @max(b0, byteAt(value, to));
    return std.mem.concat(a, u8, &.{ value[0..b0], change, value[b1..] });
}

/// A small whole-number argument, 0 to max.
fn smallArg(args: []const HValue, i: usize, max: u8) u8 {
    const x = number(arg(args, i)) orelse return 0;
    if (!(x >= 0)) return 0;
    return @intFromFloat(@min(@trunc(x), @as(f64, @floatFromInt(max))));
}

/// The button an answer names, when the alert has it.
/// Answers to the scripts' dialogs from JSON (`pdftools fill --answers`,
/// the API's `answers`): a number is a button (1 OK, 2 Cancel, 3 No,
/// 4 Yes), a string the text of a response or a button's name, null a
/// response cancelled. Null for anything else, or more than max_answers.
pub fn answersFromJson(a: Allocator, v: std.json.Value) Allocator.Error!?[]const Answer {
    if (v != .array or v.array.items.len > max_answers) return null;
    const out = try a.alloc(Answer, v.array.items.len);
    for (v.array.items, out) |item, *o| o.* = switch (item) {
        .integer => |n| .{ .button = if (n >= 1 and n <= 4) @intCast(n) else 0 },
        .float => |f| .{ .button = if (f >= 1 and f <= 4) @intFromFloat(f) else 0 },
        .string => |t| .{ .text = t },
        .null => .{ .text = null },
        else => return null,
    };
    return out;
}

test "answers from JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "[4, \"No\", null, 2.0, 9]", .{});
    const got = (try answersFromJson(a, v)).?;
    try testing.expectEqual(@as(u8, 4), got[0].button);
    try testing.expectEqualStrings("No", got[1].text.?);
    try testing.expectEqual(@as(?[]const u8, null), got[2].text);
    try testing.expectEqual(@as(u8, 2), got[3].button);
    try testing.expectEqual(@as(u8, 0), got[4].button);
    try testing.expectEqual(@as(?u8, 3), buttonAnswer(2, got[1]));
    try testing.expectEqual(@as(?u8, null), buttonAnswer(0, got[0]));
    try testing.expect((try answersFromJson(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "[{}]", .{}))) == null);
    try testing.expect((try answersFromJson(a, .{ .string = "Yes" })) == null);
}

fn buttonAnswer(buttons: u8, ans: Answer) ?u8 {
    const b: u8 = switch (ans) {
        .button => |x| x,
        .text => |t| blk: {
            const s = t orelse return null;
            const names = [_][]const u8{ "", "OK", "Cancel", "No", "Yes" };
            for (names, 0..) |nm, k| if (k > 0 and std.ascii.eqlIgnoreCase(s, nm)) break :blk @intCast(k);
            return null;
        },
    };
    const ok = switch (buttons) {
        0 => b == 1,
        1 => b == 1 or b == 2,
        2 => b == 3 or b == 4,
        else => b >= 2 and b <= 4,
    };
    return if (ok) b else null;
}

fn buttonName(b: u8) []const u8 {
    return switch (b) {
        2 => "Cancel",
        3 => "No",
        4 => "Yes",
        else => "OK",
    };
}

/// Text for a dialog: valid UTF-8 with line breaks and tabs kept, other
/// control characters as spaces, cut at max_dialog bytes.
fn dialogText(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (out.items.len >= max_dialog) {
            try out.appendSlice(a, "...");
            break;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
            continue;
        }
        if (n == 1 and s[i] == '\r') {
            try out.append(a, '\n');
            if (i + 1 < s.len and s[i + 1] == '\n') i += 1;
        } else if (n == 1 and (s[i] < 0x20 or s[i] == 0x7f) and s[i] != '\n' and s[i] != '\t') {
            try out.append(a, ' ');
        } else try out.appendSlice(a, s[i .. i + n]);
        i += n;
    }
    return out.items;
}

fn copyDialog(a: Allocator, d: Dialog) !Dialog {
    var out = d;
    out.message = try a.dupe(u8, d.message);
    out.title = try a.dupe(u8, d.title);
    out.default = try a.dupe(u8, d.default);
    out.label = try a.dupe(u8, d.label);
    return out;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn str(s: []const u8) HValue {
    return .{ .string = s };
}

fn num(x: anytype) HValue {
    return .{ .number = switch (@typeInfo(@TypeOf(x))) {
        .float, .comptime_float => x,
        else => @floatFromInt(x),
    } };
}

fn arg(args: []const HValue, i: usize) HValue {
    return if (i < args.len) args[i] else .undefined;
}

/// A number argument; null for NaN and what is not a number.
fn number(v: HValue) ?f64 {
    return switch (v) {
        .number => |x| if (std.math.isNan(x)) null else x,
        .boolean => |b| if (b) 1 else 0,
        .string => |s| numeric(s),
        else => null,
    };
}

fn truthy(v: HValue) bool {
    return switch (v) {
        .undefined, .null => false,
        .boolean => |b| b,
        .number => |x| !(x == 0 or std.math.isNan(x)),
        .string => |s| s.len > 0,
        else => true,
    };
}

/// A widget number argument (0 when not given).
fn widgetArg(args: []const HValue, i: usize, count: usize) ?usize {
    const x = number(arg(args, i)) orelse 0;
    if (!(x >= 0 and x < @as(f64, @floatFromInt(count)))) return null;
    return @intFromFloat(x);
}

/// A note of what a restore of the scripts' objects could not put back.
fn lostNote(a: Allocator, got: js.Restore) !?[]const u8 {
    if (got.hosts_gone == 0 and got.functions_gone == 0 and got.templates_gone == 0) return null;
    const note = try std.fmt.allocPrint(a, "the form scripts' objects were put back without {d} field object(s) that are gone and {d} function(s) whose script is gone", .{ got.hosts_gone, got.functions_gone });
    if (got.templates_gone == 0) return note;
    return try std.fmt.allocPrint(a, "{s}, and {d} template strings object(s) no longer tied to their script", .{ note, got.templates_gone });
}

/// Items of a list box as scripts see them: a string for one item (empty
/// for none), an array for several.
fn listItems(a: Allocator, list: []const []const u8) !HValue {
    if (list.len <= 1) return .{ .string = if (list.len == 1) list[0] else "" };
    const out = try a.alloc(HValue, list.len);
    for (list, out) |x, *o| o.* = .{ .string = x };
    return .{ .array = out };
}

/// A field's text as scripts see it: a number when it is one (text and
/// choice fields), else the text.
fn typed(kind: forms.Kind, s: []const u8) HValue {
    switch (kind) {
        .text, .combo, .list => if (numeric(s)) |x| return .{ .number = x },
        else => {},
    }
    return .{ .string = s };
}

/// A decimal number as JavaScript writes one ("12", "-3.5", "1e3",
/// "007"); null for anything else.
fn numeric(s0: []const u8) ?f64 {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    if (s.len == 0 or s.len > 64) return null;
    var i: usize = 0;
    if (s[i] == '+' or s[i] == '-') i += 1;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_at = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == exp_at) return null;
    }
    if (i != s.len) return null;
    const x = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(x)) x else null;
}

fn typeName(k: forms.Kind) []const u8 {
    return switch (k) {
        .text => "text",
        .checkbox => "checkbox",
        .radio => "radiobutton",
        .combo => "combobox",
        .list => "listbox",
        .pushbutton => "button",
        .signature => "signature",
        .unknown => "",
    };
}

// Annotation flags (ISO 32000 12.5.3).
const af_hidden: i64 = 2;
const af_print: i64 = 4;
const af_noview: i64 = 32;

/// display.visible, hidden, noPrint, noView from annotation flags.
fn displayOf(fl: i64) usize {
    if (fl & af_hidden != 0) return 1;
    if (fl & af_noview != 0) return 3;
    if (fl & af_print == 0) return 2;
    return 0;
}

fn withDisplay(fl0: i64, d: f64) i64 {
    var fl = fl0 & ~(af_hidden | af_noview | af_print);
    switch (@as(i64, @intFromFloat(std.math.clamp(@trunc(d), -1, 4)))) {
        1 => fl |= af_hidden,
        2 => {},
        3 => fl |= af_noview | af_print,
        else => fl |= af_print,
    }
    return fl;
}

const FlagProp = struct { name: []const u8, bit: u32, kinds: []const forms.Kind = &.{} };

const flag_props = [_]FlagProp{
    .{ .name = "readonly", .bit = forms.ff_read_only },
    .{ .name = "required", .bit = forms.ff_required },
    .{ .name = "multiline", .bit = forms.ff_multiline, .kinds = &.{.text} },
    .{ .name = "password", .bit = forms.ff_password, .kinds = &.{.text} },
    .{ .name = "fileSelect", .bit = forms.ff_file_select, .kinds = &.{.text} },
    .{ .name = "doNotSpellCheck", .bit = forms.ff_do_not_spell_check, .kinds = &.{ .text, .combo } },
    .{ .name = "doNotScroll", .bit = forms.ff_do_not_scroll, .kinds = &.{.text} },
    .{ .name = "comb", .bit = forms.ff_comb, .kinds = &.{.text} },
    .{ .name = "editable", .bit = forms.ff_edit, .kinds = &.{.combo} },
    .{ .name = "multipleSelection", .bit = forms.ff_multi_select, .kinds = &.{.list} },
    .{ .name = "commitOnSelChange", .bit = 1 << 26, .kinds = &.{ .combo, .list } },
    .{ .name = "radiosInUnison", .bit = forms.ff_radios_in_unison, .kinds = &.{.radio} },
};

const font_names = [_][2][]const u8{
    .{ "Helv", "Helvetica" },             .{ "HeBo", "Helvetica-Bold" },      .{ "HeOb", "Helvetica-Oblique" },
    .{ "HeBO", "Helvetica-BoldOblique" }, .{ "Cour", "Courier" },             .{ "CoBo", "Courier-Bold" },
    .{ "CoOb", "Courier-Oblique" },       .{ "CoBO", "Courier-BoldOblique" }, .{ "TiRo", "Times-Roman" },
    .{ "TiBo", "Times-Bold" },            .{ "TiIt", "Times-Italic" },        .{ "TiBI", "Times-BoldItalic" },
    .{ "Symb", "Symbol" },                .{ "ZaDb", "ZapfDingbats" },
};

const border_styles = [_][2][]const u8{ .{ "S", "solid" }, .{ "D", "dashed" }, .{ "B", "beveled" }, .{ "I", "inset" }, .{ "U", "underline" } };
const check_styles = [_][2][]const u8{ .{ "4", "check" }, .{ "8", "cross" }, .{ "u", "diamond" }, .{ "l", "circle" }, .{ "H", "star" }, .{ "n", "square" } };
const highlights = [_][2][]const u8{ .{ "N", "none" }, .{ "I", "invert" }, .{ "P", "push" }, .{ "O", "outline" } };

/// The document's properties that are its information entries.
const info_props = [_][2][]const u8{
    .{ "title", "Title" },     .{ "author", "Author" },     .{ "subject", "Subject" },           .{ "keywords", "Keywords" },
    .{ "creator", "Creator" }, .{ "producer", "Producer" }, .{ "creationDate", "CreationDate" }, .{ "modDate", "ModDate" },
};

const doc_methods = [_][]const u8{
    "getField",       "getNthFieldName", "calculateNow", "resetForm", "getPageBox", "getPageRotation", "getPageNumWords",
    "getPageNthWord", "getPageLabel",    "setAction",    "addScript", "getLinks",
};

/// Document methods that find nothing here.
const doc_null = [_][]const u8{
    "getAnnots",      "getAnnot",       "getAnnots3D", "getOCGs",               "getTemplate",     "getIcon",           "getDataObject", "getSound",
    "getNthTemplate", "getPrintParams", "getOCGOrder", "getColorConvertAction", "getUserUnitSize", "selectPageNthWord",
};

/// Document methods without an effect on a fill.
const doc_quiet = [_][]const u8{
    "syncAnnotScan", "scroll",         "bringToFront",      "gotoNamedDest", "setPageTabOrder",  "setPageLabels",      "setPageAction",
    "setOCGOrder",   "addRequirement", "removeRequirement", "setPageBoxes",  "setPageRotations", "setPageTransitions",
};

/// Document methods that would reach outside the document, or change it
/// beyond its fields: never performed, each call a note.
const doc_outside = [_][]const u8{
    "submitForm",            "mailDoc",                     "mailForm",           "print",                 "saveAs",               "exportAsFDF",
    "exportAsXFDF",          "exportAsText",                "exportXFAData",      "exportAsFDFStr",        "exportAsXFDFStr",      "importAnFDF",
    "importAnXFDF",          "importDataObject",            "importIcon",         "importSound",           "importTextData",       "importXFAData",
    "getURL",                "closeDoc",                    "openDataObject",     "exportDataObject",      "createDataObject",     "removeDataObject",
    "setDataObjectContents", "addField",                    "removeField",        "spawnPageFromTemplate", "createTemplate",       "removeTemplate",
    "insertPages",           "replacePages",                "deletePages",        "extractPages",          "newPage",              "movePage",
    "addWatermarkFromFile",  "addWatermarkFromText",        "flattenPages",       "addLink",               "removeLinks",          "addAnnot",
    "addIcon",               "removeIcon",                  "addThumbnails",      "removeThumbnails",      "addWeblinks",          "removeWeblinks",
    "encryptForRecipients",  "addRecipientListCryptFilter", "encryptUsingPolicy", "applyRedactions",       "embedDocAsDataObject", "removeScript",
    "createIcon",            "applyRedactions",
};

fn docMethod(name: []const u8) bool {
    for (doc_methods) |n| if (eql(name, n)) return true;
    for (doc_null) |n| if (eql(name, n)) return true;
    for (doc_quiet) |n| if (eql(name, n)) return true;
    for (doc_outside) |n| if (eql(name, n)) return true;
    return false;
}

const field_methods = [_][]const u8{
    "getItemAt",             "setItems",         "insertItemAt",     "deleteItemAt",  "clearItems",        "checkThisBox",
    "isBoxChecked",          "isDefaultChecked", "defaultIsChecked", "setAction",     "getArray",          "setFocus",
    "buttonGetCaption",      "buttonSetCaption", "buttonGetIcon",    "buttonSetIcon", "buttonImportIcon",  "browseForFileToSubmit",
    "getLock",               "setLock",          "signatureInfo",    "signatureSign", "signatureValidate", "signatureGetSeedValue",
    "signatureSetSeedValue",
};

fn fieldMethod(name: []const u8) bool {
    for (field_methods) |n| if (eql(name, n)) return true;
    return false;
}

fn hostMethod(name: []const u8) bool {
    return eql(name, "alert") or eql(name, "response") or eql(name, "timer") or eql(name, "clearTimer") or eql(name, "outside");
}

/// A colour array (["RGB", 1, 0, 0]) for colour components: none
/// transparent, one gray, three RGB, four CMYK.
fn colorValue(a: Allocator, c: []const f64) !HValue {
    const space: []const u8 = switch (c.len) {
        1 => "G",
        3 => "RGB",
        4 => "CMYK",
        else => "T",
    };
    const n: usize = if (eql(space, "T")) 0 else c.len;
    const out = try a.alloc(HValue, 1 + n);
    out[0] = .{ .string = space };
    for (c[0..n], 1..) |x, k| out[k] = .{ .number = x };
    return .{ .array = out };
}

/// The colour of a /DA colour operator ("1 0 0 rg").
fn daColor(a: Allocator, op: []const u8) !HValue {
    var c: [4]f64 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, op, " \t\r\n");
    while (it.next()) |t| {
        const x = std.fmt.parseFloat(f64, t) catch continue;
        if (n < 4) c[n] = x;
        n += 1;
    }
    return colorValue(a, c[0..@min(n, 4)]);
}

const Comps = struct {
    buf: [4]f64 = undefined,
    len: usize = 0,

    fn slice(c: *const Comps) []const f64 {
        return c.buf[0..c.len];
    }
};

/// Colour components of a colour array; none for transparent; null when
/// it is not a colour.
fn colorComponents(v: HValue) ?Comps {
    const items = switch (v) {
        .array => |x| x,
        else => return null,
    };
    if (items.len == 0 or items[0] != .string) return null;
    const space = items[0].string;
    const want: usize = if (eql(space, "T")) 0 else if (eql(space, "G")) 1 else if (eql(space, "RGB")) 3 else if (eql(space, "CMYK")) 4 else return null;
    if (items.len < want + 1) return null;
    var c: Comps = .{ .len = want };
    for (0..want) |k| {
        const x = number(items[k + 1]) orelse return null;
        c.buf[k] = std.math.clamp(x, 0, 1);
    }
    return c;
}

/// Up to `max` numbers of an array.
fn colorComponentsAny(v: HValue, max: usize) ?Comps {
    const items = switch (v) {
        .array => |x| x,
        else => return null,
    };
    var c: Comps = .{};
    for (items[0..@min(items.len, max)]) |x| {
        c.buf[c.len] = number(x) orelse return null;
        c.len += 1;
    }
    return c;
}

/// A /DA colour operator for a colour array; null when it is not one or
/// transparent.
fn colorOp(a: Allocator, v: HValue) !?[]const u8 {
    const c = colorComponents(v) orelse return null;
    const op: []const u8 = switch (c.len) {
        1 => "g",
        3 => "rg",
        4 => "k",
        else => return null,
    };
    var aw: std.Io.Writer.Allocating = .init(a);
    for (c.slice()) |x| {
        obj.writeReal(&aw.writer, x) catch return error.OutOfMemory;
        aw.writer.writeByte(' ') catch return error.OutOfMemory;
    }
    aw.writer.writeAll(op) catch return error.OutOfMemory;
    return aw.written();
}

/// A dictionary entry of `d`, made when missing.
fn ensureDict(doc: *Document, d: *Dict, key: []const u8) !*Dict {
    if (doc.getDict(d, key) catch null) |x| return x;
    const da = doc.allocator();
    const x = try Dict.create(da);
    try d.put(da, key, .{ .dict = x });
    return x;
}

/// Text for a note: valid UTF-8 (other bytes become U+FFFD, as do lone
/// surrogates from JavaScript strings), without control characters, cut
/// at max_note bytes.
fn cleanText(a: Allocator, s: []const u8) ![]const u8 {
    var buf: [max_clean]u8 = undefined;
    return a.dupe(u8, cleanInto(&buf, s));
}

/// cleanText's longest: max_note, a character more, and "...".
const max_clean = max_note + 4 + 3;

fn cleanInto(buf: *[max_clean]u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (n >= max_note) {
            @memcpy(buf[n..][0..3], "...");
            n += 3;
            break;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (len == 0 or i + len > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + len])) {
            @memcpy(buf[n..][0..3], "\u{fffd}");
            n += 3;
            i += 1;
            continue;
        }
        if (len == 1 and (s[i] < 0x20 or s[i] == 0x7f)) {
            buf[n] = ' ';
            n += 1;
        } else {
            @memcpy(buf[n..][0..len], s[i..][0..len]);
            n += len;
        }
        i += len;
    }
    return buf[0..n];
}

/// A note's text (cleanText's), formatted no further than a note keeps:
/// the texts a script gives may be a megabyte long.
fn noteText(buf: *[max_clean]u8, comptime fmt: []const u8, args: anytype) []const u8 {
    // cleanInto writes a byte at least for each it reads, and stops at
    // max_note: what it reads past that does not change what it gives.
    var raw: [max_note + 8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&raw);
    w.print(fmt, args) catch {};
    return cleanInto(buf, w.buffered());
}

// Tests

const testing = std.testing;

const TestField = struct {
    name: []const u8,
    /// Field type and flags.
    ft: []const u8 = "/FT /Tx",
    k: ?[]const u8 = null,
    v: ?[]const u8 = null,
    c: ?[]const u8 = null,
    f: ?[]const u8 = null,
    extra: []const u8 = "",
    /// More /AA entries: the event's key and its JavaScript.
    events: []const [2][]const u8 = &.{},
    /// The JavaScript of the widget's action (/A).
    action: ?[]const u8 = null,
};

const TestDoc = struct {
    doc_js: ?[]const u8 = null,
    co: []const usize = &.{},
    /// /AA entries of the page and of the catalog.
    page_events: []const [2][]const u8 = &.{},
    doc_events: []const [2][]const u8 = &.{},
};

fn testEvents(w: *std.Io.Writer, list: []const [2][]const u8) !void {
    for (list) |e| {
        try w.print(" /{s} << /S /JavaScript /JS ", .{e[0]});
        try testString(w, e[1]);
        try w.writeAll(" >>");
    }
}

/// A PDF string for test scripts.
fn testString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('(');
    for (s) |ch| {
        if (ch == '(' or ch == ')' or ch == '\\') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeByte(')');
}

/// A one-page form with `fields` (objects 10 on), the document-level
/// script `doc_js` and the calculation order `co` (field numbers).
fn testPdf(gpa: Allocator, fields: []const TestField, doc_js: ?[]const u8, co: []const usize) ![]u8 {
    return testPdfEx(gpa, fields, .{ .doc_js = doc_js, .co = co });
}

fn testPdfEx(gpa: Allocator, fields: []const TestField, o: TestDoc) ![]u8 {
    const doc_js = o.doc_js;
    const co = o.co;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [");
    for (fields, 0..) |_, i| try w.print("{d} 0 R ", .{10 + i});
    try w.writeAll("] /DR << /Font << /Helv 4 0 R >> >> /DA (/Helv 0 Tf 0 g) /CO [");
    for (co) |i| try w.print("{d} 0 R ", .{10 + i});
    try w.writeAll("] >>");
    if (doc_js) |src| {
        try w.writeAll(" /Names << /JavaScript << /Names [(init) << /S /JavaScript /JS ");
        try testString(w, src);
        try w.writeAll(" >>] >> >>");
    }
    if (o.doc_events.len > 0) {
        try w.writeAll(" /AA <<");
        try testEvents(w, o.doc_events);
        try w.writeAll(" >>");
    }
    try w.writeAll(" >> endobj\n2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300]");
    if (o.page_events.len > 0) {
        try w.writeAll(" /AA <<");
        try testEvents(w, o.page_events);
        try w.writeAll(" >>");
    }
    try w.writeAll(" /Annots [");
    for (fields, 0..) |_, i| try w.print("{d} 0 R ", .{10 + i});
    try w.writeAll("] >> endobj\n4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    for (fields, 0..) |f, i| {
        try w.print("{d} 0 obj << /Type /Annot /Subtype /Widget {s} /T ", .{ 10 + i, f.ft });
        try testString(w, f.name);
        try w.print(" /Rect [10 {d} 200 {d}] /P 3 0 R /DA (/Helv 10 Tf 0 g) {s} /AA <<", .{ 10 + 20 * i, 28 + 20 * i, f.extra });
        const scripts = [4]?[]const u8{ f.k, f.v, f.c, f.f };
        for (scripts, [4][]const u8{ "K", "V", "C", "F" }) |src, key| if (src) |x| {
            try w.print(" /{s} << /S /JavaScript /JS ", .{key});
            try testString(w, x);
            try w.writeAll(" >>");
        };
        try testEvents(w, f.events);
        try w.writeAll(" >>");
        if (f.action) |src| {
            try w.writeAll(" /A << /S /JavaScript /JS ");
            try testString(w, src);
            try w.writeAll(" >>");
        }
        try w.writeAll(" >> endobj\n");
    }
    try w.writeAll("trailer << /Root 1 0 R >>\n%%EOF\n");
    return aw.toOwnedSlice();
}

/// A field's value as text, "" when it has none.
fn testValue(doc: *Document, name: []const u8) ![]const u8 {
    const fields = try forms.listFields(doc, doc.allocator());
    for (fields) |f| if (eql(f.name, name)) return if (f.values.len > 0) f.values[0] else "";
    return error.TestUnexpectedResult;
}

/// The content of a field's (first widget's) normal appearance.
fn testAppearance(doc: *Document, name: []const u8) ![]const u8 {
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    const fields = (try doc.getArray(af, "Fields")).?;
    for (fields.items) |o| {
        const d = (try doc.resolveDict(o)) orelse continue;
        const t = (try doc.getString(d, "T")) orelse continue;
        if (!eql(t, name)) continue;
        const ap = (try doc.getDict(d, "AP")) orelse return "";
        const n = (try doc.getStream(ap, "N")) orelse return "";
        return doc.decodeStream(n);
    }
    return error.TestUnexpectedResult;
}

fn testHasNote(notes: []const Note, part: []const u8) bool {
    for (notes) |n| if (std.mem.indexOf(u8, n.text, part) != null) return true;
    return false;
}

test "calculations in /CO order, formats and document scripts" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "total", .c = "event.value = sumOf([\"sub\", \"tax\"]);", .f = "AFNumber_Format(2, 0, 0, 0, \"$\", true);" },
        .{ .name = "qty", .k = "AFNumber_Keystroke(0, 0, 0, 0, \"\", true);" },
        .{ .name = "price", .k = "AFNumber_Keystroke(2, 0, 0, 0, \"$\", true);", .f = "AFNumber_Format(2, 0, 0, 0, \"$\", true);" },
        .{ .name = "sub", .c = "AFSimple_Calculate(\"PRD\", new Array(\"qty\", \"price\"));" },
        .{ .name = "tax", .c = "event.value = this.getField(\"sub\").value * RATE;" },
    };
    const co = [_]usize{ 3, 4, 0 };
    const bytes = try testPdf(gpa, &fields, "var RATE = 0.5;\nfunction sumOf(n) { var t = 0; for (var i = 0; i < n.length; i++) t += this.getField(n[i]).value; return t; }", &co);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{ .{ .name = "qty", .value = "3" }, .{ .name = "price", .value = "$1,234.50" } };
    const rep = try forms.setValues(doc, gpa, &values, .{});
    try testing.expectEqual(@as(usize, 2), rep.filled);
    try testing.expectEqual(@as(usize, 3), rep.calculated);
    try testing.expectEqualStrings("1234.5", try testValue(doc, "price"));
    try testing.expectEqualStrings("3703.5", try testValue(doc, "sub"));
    try testing.expectEqualStrings("1851.75", try testValue(doc, "tax"));
    try testing.expectEqualStrings("5555.25", try testValue(doc, "total"));
    // The format script's text is drawn; the value stays a number.
    try testing.expect(std.mem.indexOf(u8, try testAppearance(doc, "total"), "($5,555.25) Tj") != null);
    try testing.expect(std.mem.indexOf(u8, try testAppearance(doc, "price"), "($1,234.50) Tj") != null);
    try testing.expect(testHasNote(rep.notes, "scripts set 3 field(s)"));

    // Without scripts nothing is calculated.
    const doc2 = try Document.open(gpa, bytes, .{});
    defer doc2.deinit();
    const rep2 = try forms.setValues(doc2, gpa, &values, .{ .scripts = false });
    try testing.expectEqual(@as(usize, 0), rep2.calculated);
    try testing.expectEqualStrings("", try testValue(doc2, "total"));
}

test "keystroke and validate scripts reject values" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "age", .k = "AFNumber_Keystroke(0, 0, 0, 0, \"\", true);", .v = "AFRange_Validate(true, 0, true, 120);", .extra = "/V (30)" },
        .{ .name = "code", .k = "if (event.willCommit && !/^[A-Z]+$/.test(event.value)) { app.alert(\"Capitals only.\"); event.rc = false; }" },
        .{ .name = "date", .k = "AFDate_KeystrokeEx(\"dd mmm yyyy\");", .f = "AFDate_FormatEx(\"dd mmm yyyy\");" },
        .{ .name = "zip", .k = "AFSpecial_Keystroke(0);" },
        .{ .name = "upper", .k = "if (event.willCommit) event.value = event.value.toUpperCase();" },
    };
    const bytes = try testPdf(gpa, &fields, null, &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{
        .{ .name = "age", .value = "130" },
        .{ .name = "code", .value = "abc" },
        .{ .name = "date", .value = "30 Feb 2024" },
        .{ .name = "zip", .value = "1234" },
        .{ .name = "upper", .value = "shout" },
    };
    const rep = try forms.setValues(doc, gpa, &values, .{});
    try testing.expectEqual(@as(usize, 4), rep.rejected);
    try testing.expectEqual(@as(usize, 1), rep.filled);
    try testing.expectEqualStrings("30", try testValue(doc, "age"));
    try testing.expectEqualStrings("", try testValue(doc, "code"));
    try testing.expectEqualStrings("SHOUT", try testValue(doc, "upper"));
    try testing.expect(testHasNote(rep.notes, "age: '130' was rejected by its validate script (Invalid value: must be greater than or equal to 0 and less than or equal to 120.)"));
    try testing.expect(testHasNote(rep.notes, "code: 'abc' was rejected by its keystroke script (Capitals only.)"));
    try testing.expect(testHasNote(rep.notes, "date: '30 Feb 2024' was rejected"));

    const ok = [_]forms.FieldValue{ .{ .name = "date", .value = "29 february 2024" }, .{ .name = "zip", .value = "12345" } };
    const rep2 = try forms.setValues(doc, gpa, &ok, .{});
    try testing.expectEqual(@as(usize, 0), rep2.rejected);
    try testing.expect(std.mem.indexOf(u8, try testAppearance(doc, "date"), "(29 Feb 2024) Tj") != null);
}

test "the AForm functions" {
    const gpa = testing.allocator;
    // Each check alerts its result; the notes are compared.
    const checks =
        \\function show(x) { app.alert(String(x)); }
        \\show(util.printd("yyyy-mm-dd", AFParseDateEx("3/5/24", "mm/dd/yy")));
        \\show(util.printd("yyyy-mm-dd", AFParseDateEx("March 5, 2024", "mmmm d, yyyy")));
        \\show(AFParseDateEx("13/40/2024", "mm/dd/yyyy") === null);
        \\show(AFMakeNumber("1,234.5") + "|" + AFMakeNumber("12,5") + "|" + AFMakeNumber("x"));
        \\show(AFMergeChange({value: "abc", change: "X", selStart: 1, selEnd: 2, willCommit: false}));
        \\show(AFExtractNums("a12b3.5c").join("/"));
        \\var e = {value: 1234567.891, target: {}}; event.value = 1234567.891;
        \\AFNumber_Format(2, 1, 0, 0, "", false); show(event.value);
        \\event.value = -42; AFNumber_Format(0, 0, 2, 0, "EUR ", true); show(event.value);
        \\event.value = 0.256; AFPercent_Format(1, 0); show(event.value);
        \\event.value = "5551234567"; AFSpecial_Format(2); show(event.value);
        \\event.value = "123456789"; AFSpecial_Format(1); show(event.value);
        \\event.value = "14:05"; AFTime_Format(2); show(event.value);
        \\show(util.printf("%,0.2f|%05d|%s|%x", 1234.5, 42, "hi", 255));
        \\show(util.printx("(999) 999-9999", "5551234567"));
        \\show(color.equal(color.convert(["RGB", 1, 0, 0], "CMYK"), ["CMYK", 0, 1, 1, 0]));
        \\show(typeof AFDate_FormatEx + typeof AFTime_KeystrokeEx + typeof AFSpecial_KeystrokeEx + typeof AFSimple);
    ;
    const fields = [_]TestField{.{ .name = "x" }};
    const bytes = try testPdf(gpa, &fields, checks, &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "x", .value = "1" }};
    const rep = try forms.setValues(doc, gpa, &values, .{ .now = 1_700_000_000_000 });
    const want = [_][]const u8{
        "message: 2024-03-05",
        "message: 2024-03-05",
        "message: true",
        "message: 1234.5|12.5|null",
        "message: aXc",
        "message: 12/3/5",
        "message: 1234567.89",
        "message: (EUR 42)",
        "message: 25.6%",
        "message: (555) 123-4567",
        "message: 12345-6789",
        "message: 14:05:00",
        "message: 1,234.50|00042|hi|ff",
        "message: (555) 123-4567",
        "message: true",
        "message: functionfunctionfunctionfunction",
    };
    for (want) |part| {
        if (!testHasNote(rep.notes, part)) {
            for (rep.notes) |n| std.debug.print("note: {s}\n", .{n.text});
            std.debug.print("missing: {s}\n", .{part});
            return error.TestUnexpectedResult;
        }
    }
}

test "outside actions, alerts, runaway scripts and errors are notes" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "a" },
        .{ .name = "loop", .c = "while (true) {}" },
        .{ .name = "bad", .c = "event.value = nosuch.thing;" },
        .{ .name = "flood", .c = "for (;;) this.getField(\"a\").value = \"0123456789012345678901234567890123456789\";" },
        .{ .name = "look", .c = "var f = this.getField(\"a\"); f.textColor = color.blue; f.display = display.hidden; f.readonly = true; event.value = f.textColor[0] + f.display;" },
        .{ .name = "list", .ft = "/FT /Ch /Ff 131072", .c = "if (event.source && event.source.name == \"a\") { event.target.setItems([[\"One\", \"1\"], \"Two\"]); }" },
    };
    const bytes = try testPdf(gpa, &fields, "this.submitForm({cURL: \"https://example.com/in\"}); app.launchURL(\"https://example.com/x\"); this.print(); app.setTimeOut(\"x()\", 10); app.alert(\"Hello\"); console.println(\"logged\"); var r = app.response(\"Name?\");", &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "a", .value = "1" }};
    const rep = try forms.setValues(doc, gpa, &values, .{});
    const want = [_][]const u8{
        "submitForm (https://example.com/in) was not performed",
        "launchURL (https://example.com/x) was not performed",
        "print was not performed",
        "the script it schedules does not run",
        "message: Hello",
        "message: logged",
        "question not answered",
        "script error in loop (calculate",
        "script error in bad (calculate, line 1)",
        "scripts stopped: the scripts changed the form too often",
    };
    for (want) |part| {
        if (!testHasNote(rep.notes, part)) {
            for (rep.notes) |n| std.debug.print("note: {s}\n", .{n.text});
            std.debug.print("missing: {s}\n", .{part});
            return error.TestUnexpectedResult;
        }
    }
}

test "long texts, said or given over and over, take little memory" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "a" },
        // Items of a megabyte each, as a value: too long.
        .{ .name = "arr", .c = "var s = 'x'.repeat((1 << 20) - 100), a = []; for (var i = 0; i < 100; i++) a.push(s); event.value = a;" },
        // The same alert and outside call, over and over: one note each, cut.
        .{ .name = "alerts", .c = "var s = 'y'.repeat((1 << 20) - 100); for (var i = 0; i < 40; i++) { app.alert(s); this.submitForm(s); } event.value = 'done';" },
        .{ .name = "short", .c = "event.value = [1, [2, 'three'], true].length + ':' + this.getField('nothing.like.it');" },
        // Counted before it is copied: more than scripts may set.
        .{ .name = "list", .ft = "/FT /Ch /Ff 2097152", .c = "var s = 'x'.repeat((1 << 20) - 100), a = []; for (var i = 0; i < 100; i++) a.push(s); event.target.value = a;" },
    };
    const bytes = try testPdf(gpa, &fields, null, &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "a", .value = "1" }};
    const rep = try forms.setValues(doc, gpa, &values, .{});
    try testing.expect(testHasNote(rep.notes, "script error in arr (calculate, line 1): Error: a value's text grew too long"));
    try testing.expect(testHasNote(rep.notes, "scripts stopped: the scripts changed the form too often"));
    try testing.expectEqualStrings("done", try testValue(doc, "alerts"));
    try testing.expectEqualStrings("3:null", try testValue(doc, "short"));
    var alerts: usize = 0;
    var outside: usize = 0;
    for (rep.notes) |n| {
        try testing.expect(n.text.len <= max_clean);
        if (std.mem.indexOf(u8, n.text, "message: yyyy") != null) alerts += 1;
        if (std.mem.indexOf(u8, n.text, "submitForm (yyyy") != null) outside += 1;
    }
    try testing.expectEqual(@as(usize, 1), alerts);
    try testing.expectEqual(@as(usize, 1), outside);
}

test "this.addScript: scripts written once the scripts are done, within a limit" {
    const gpa = testing.allocator;
    const fields = [_]TestField{.{ .name = "a" }};
    // Each name again replaces its script; the tree is written once.
    const bytes = try testPdf(gpa, &fields, "for (var i = 0; i < 3000; i++) this.addScript('n' + (i % 500), 'x = ' + i + ';'); this.addScript('init', 'y = 1;');", &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "a", .value = "1" }};
    _ = try forms.setValues(doc, gpa, &values, .{});
    const tree = (try doc.getDict((try doc.getDict(try doc.catalog(), "Names")).?, "JavaScript")).?;
    const entries = try nametree.flattenNames(doc, doc.allocator(), tree);
    try testing.expectEqual(@as(usize, 501), entries.len);
    for (entries) |e| {
        const js_text = (try doc.getString((try doc.resolveDict(e.value)).?, "JS")).?;
        if (eql(e.key, "n7")) try testing.expectEqualStrings("x = 2507;", js_text);
        if (eql(e.key, "init")) try testing.expectEqualStrings("y = 1;", js_text);
    }

    const many = try testPdf(gpa, &fields, "for (var i = 0; i < 2000; i++) this.addScript('n' + i, 'x = 1;');", &.{});
    defer gpa.free(many);
    const doc2 = try Document.open(gpa, many, .{});
    defer doc2.deinit();
    const rep = try forms.setValues(doc2, gpa, &values, .{});
    try testing.expect(testHasNote(rep.notes, "too many scripts added"));
    const tree2 = (try doc2.getDict((try doc2.getDict(try doc2.catalog(), "Names")).?, "JavaScript")).?;
    try testing.expectEqual(@as(usize, 1 + max_added_scripts), (try nametree.flattenNames(doc2, doc2.allocator(), tree2)).len);
}

test "the texts format scripts show count in the session's memory, within a limit" {
    const s = try Session.create(testing.allocator, .{ .file_name = "x.pdf" });
    defer s.destroy();
    try s.setShown("f", "1", "$1.00");
    const one = s.memory();
    try testing.expect(one > 0);
    try s.setShown("f", "1", "$1.00");
    try testing.expectEqual(one, s.memory());
    var name: [16]u8 = undefined;
    const long: []const u8 = &(@as([max_shown_text]u8, @splat('9')));
    for (0..max_shown_fields) |i| try s.setShown(try std.fmt.bufPrint(&name, "f{d}", .{i}), long, long);
    try testing.expect(s.memory() <= max_shown_bytes);
    try testing.expect(s.memory() > max_shown_bytes / 2);
    try testing.expectEqualStrings("$1.00", s.displayText("f", "1").?);
}

test "field properties scripts change" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "a" },
        .{ .name = "look", .c = "var f = this.getField(\"a\"); f.textColor = color.blue; f.textSize = 14; f.display = display.hidden; f.readonly = true; f.fillColor = [\"G\", 0.5]; event.value = f.textColor[0] + f.display + f.readonly;" },
        .{ .name = "list", .ft = "/FT /Ch /Ff 131072", .c = "event.target.setItems([[\"One\", \"1\"], \"Two\"]); event.value = \"1\";" },
        .{ .name = "box", .ft = "/FT /Btn /V /Off", .extra = "/AP << /N << /Yes 4 0 R /Off 4 0 R >> >>" },
        .{ .name = "check", .c = "this.getField(\"box\").checkThisBox(0, true); event.value = this.getField(\"box\").isBoxChecked(0) + \"/\" + this.getField(\"list\").numItems + \"/\" + this.getField(\"list\").getItemAt(0, false);" },
    };
    const bytes = try testPdf(gpa, &fields, null, &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "a", .value = "1" }};
    const rep = try forms.setValues(doc, gpa, &values, .{});
    _ = rep;
    try testing.expectEqualStrings("RGB1true", try testValue(doc, "look"));
    try testing.expectEqualStrings("1", try testValue(doc, "list"));
    try testing.expectEqualStrings("Yes", try testValue(doc, "box"));
    try testing.expectEqualStrings("true/2/One", try testValue(doc, "check"));
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    const a_dict = (try doc.resolveDict((try doc.getArray(af, "Fields")).?.items[0])).?;
    try testing.expectEqualStrings("/Helv 14 Tf 0 0 1 rg", (try doc.getString(a_dict, "DA")).?);
    try testing.expectEqual(@as(?i64, 2 | 4 * 0), try doc.getInt(a_dict, "F"));
    try testing.expectEqual(@as(?i64, 1), try doc.getInt(a_dict, "Ff"));
}

test "notes text is clean" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const t = try cleanText(arena.allocator(), "a\x00b\xffc\n\u{e9}");
    try testing.expectEqualStrings("a b\u{fffd}c \u{e9}", t);
    try testing.expectEqual(@as(?f64, 12.5), numeric(" 12.5 "));
    try testing.expectEqual(@as(?f64, null), numeric("12,5"));
    try testing.expectEqual(@as(?f64, null), numeric("Infinity"));
    try testing.expectEqual(@as(?f64, -3e2), numeric("-3e2"));
}

/// A document as the editor keeps it: its bytes, from which each event
/// opens it again, and the scripts' session.
const TestEditor = struct {
    gpa: Allocator,
    bytes: []u8,
    sess: *Session,
    doc: ?*Document = null,
    /// The bytes `doc` was opened from, when they are no longer `bytes`.
    old: ?[]u8 = null,

    fn init(gpa: Allocator, bytes: []u8, o: SessionOptions) !TestEditor {
        return .{ .gpa = gpa, .bytes = bytes, .sess = try Session.create(gpa, o) };
    }

    fn close(t: *TestEditor) void {
        if (t.doc) |d| d.deinit();
        t.doc = null;
        if (t.old) |b| t.gpa.free(b);
        t.old = null;
    }

    fn deinit(t: *TestEditor) void {
        t.close();
        t.sess.destroy();
        t.gpa.free(t.bytes);
    }

    /// Run an event; the document it made stays open (`doc`) until the next.
    fn event(t: *TestEditor, ev: forms.FormEvent, answers: []const Answer) !Result {
        t.close();
        const doc = try Document.open(t.gpa, t.bytes, .{});
        t.doc = doc;
        const res = try forms.runEvent(doc, t.gpa, t.sess, ev, .{ .interactive = true, .answers = answers });
        if (res.ask == null and res.mutated) {
            const nb = try @import("writer.zig").saveToBytes(doc, t.gpa, .{});
            t.old = t.bytes;
            t.bytes = nb;
        }
        return res;
    }

    fn value(t: *TestEditor, name: []const u8) ![]const u8 {
        return testValue(t.doc.?, name);
    }

    /// The dictionary of field `name` (its only widget).
    fn field(t: *TestEditor, name: []const u8) !*obj.Dict {
        const doc = t.doc.?;
        const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
        for ((try doc.getArray(af, "Fields")).?.items) |o| {
            const d = (try doc.resolveDict(o)) orelse continue;
            if (eql((try doc.getString(d, "T")) orelse "", name)) return d;
        }
        return error.TestUnexpectedResult;
    }

    /// The content of an appearance stream of field `name`: /N, or the
    /// state `state` of /N.
    fn appearance(t: *TestEditor, name: []const u8, state: ?[]const u8) ![]const u8 {
        const doc = t.doc.?;
        const ap = (try doc.getDict(try t.field(name), "AP")).?;
        const n = if (state) |st| (try doc.getStream((try doc.getDict(ap, "N")).?, st)).? else (try doc.getStream(ap, "N")).?;
        return doc.decodeStream(n);
    }
};

fn testContains(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("'{s}' is not in:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

test "a session runs the document's scripts once, and knows the file's name" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "a" },
        .{ .name = "runs" },
        .{ .name = "file", .c = "event.value = this.documentFileName + \"|\" + this.path + \"|\" + typeof n;" },
    };
    const bytes = try testPdfEx(gpa, &fields, .{ .doc_js = "var n = (typeof n == \"number\" ? n : 0) + 1; this.getField(\"runs\").value = n; app.alert(\"Welcome\");" });
    defer gpa.free(bytes);
    const sess = try Session.create(gpa, .{ .file_name = "/home/someone/forms/f.pdf" });
    defer sess.destroy();
    const values = [_]forms.FieldValue{.{ .name = "a", .value = "1" }};
    for (0..3) |round| {
        // Each edit opens the document again from its bytes; the scripts'
        // context stays. The third has a context made again (as after it
        // ran out of memory): the document's scripts run in it quietly.
        if (round == 2) sess.dropContext();
        const doc = try Document.open(gpa, bytes, .{});
        defer doc.deinit();
        const rep = try forms.setValues(doc, gpa, &values, .{ .session = sess, .interactive = true });
        try testing.expectEqual(@as(usize, if (round == 0) 1 else 0), rep.script.dialogs.len);
        if (round == 0) try testing.expectEqualStrings("Welcome", rep.script.dialogs[0].message);
        try testing.expectEqualStrings(if (round == 0) "1" else "", try testValue(doc, "runs"));
        try testing.expectEqualStrings("f.pdf|/f.pdf|number", try testValue(doc, "file"));
    }
}

test "alerts and questions: answered in a fill, asked and replayed in an event" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "q", .c = "event.value = app.alert(\"Go?\", 2, 2) + \"/\" + app.response(\"Who?\") + \"/\" + app.alert(\"Done\");" },
        .{ .name = "who" },
    };
    const values = [_]forms.FieldValue{.{ .name = "who", .value = "x" }};
    {
        // Not interactive: the first button, no answer; or the answers given.
        const bytes = try testPdf(gpa, &fields, null, &.{});
        defer gpa.free(bytes);
        const doc = try Document.open(gpa, bytes, .{});
        defer doc.deinit();
        const rep = try forms.setValues(doc, gpa, &values, .{});
        try testing.expectEqualStrings("4/null/1", try testValue(doc, "q"));
        try testing.expect(testHasNote(rep.notes, "message: Go? (answered Yes)"));
        try testing.expect(testHasNote(rep.notes, "question not answered"));
        const answers = [_]Answer{ .{ .button = 3 }, .{ .text = "Zed" } };
        const rep2 = try forms.setValues(doc, gpa, &values, .{ .answers = &answers });
        try testing.expectEqualStrings("3/Zed/1", try testValue(doc, "q"));
        try testing.expect(testHasNote(rep2.notes, "message: Go? (answered No)"));
        try testing.expect(testHasNote(rep2.notes, "question answered: Who?"));
    }
    // In the editor, a question stops the run; it is made again with the answers.
    const buttons = [_]TestField{
        .{ .name = "who" },
        .{ .name = "ask", .ft = "/FT /Btn /Ff 65536", .action = "var n = app.response({cQuestion: \"Name?\", cTitle: \"T\", cDefault: \"Bob\"}); app.alert(\"Thanks\"); if (n !== null && app.alert(\"Use \" + n + \"?\", 2, 2) == 4) this.getField(\"who\").value = n;" },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &buttons, "app.alert(\"Hi\");", &.{}), .{});
    defer ed.deinit();
    const click: forms.FormEvent = .{ .kind = .mouse_up, .field = "ask" };
    // The first run has the document's scripts: until it is done, they run
    // again with it (an alert with only OK takes no answer).
    var res = try ed.event(click, &.{});
    try testing.expectEqualStrings("Hi", res.dialogs[0].message);
    try testing.expectEqual(Dialog.Kind.response, res.ask.?.kind);
    res = try ed.event(click, &.{.{ .text = null }});
    try testing.expect(res.ask == null and res.dialogs.len == 2);
    try testing.expectEqualStrings("Hi", res.dialogs[0].message);
    try testing.expectEqualStrings("Thanks", res.dialogs[1].message);
    // Now they ran: the next click has its own answers.
    res = try ed.event(click, &.{});
    try testing.expectEqual(@as(usize, 0), res.dialogs.len);
    try testing.expectEqual(Dialog.Kind.response, res.ask.?.kind);
    try testing.expectEqualStrings("Name?", res.ask.?.message);
    try testing.expectEqualStrings("Bob", res.ask.?.default);
    try testing.expect(!res.mutated);
    res = try ed.event(click, &.{.{ .text = "Ann" }});
    // The alert before the next question is shown, then it is asked.
    try testing.expectEqual(@as(usize, 1), res.dialogs.len);
    try testing.expectEqualStrings("Thanks", res.dialogs[0].message);
    try testing.expectEqual(@as(u8, 2), res.ask.?.buttons);
    res = try ed.event(click, &.{ .{ .text = "Ann" }, .{ .button = 3 } });
    try testing.expect(res.ask == null);
    try testing.expectEqualStrings("", try ed.value("who"));
    res = try ed.event(click, &.{ .{ .text = "Ann" }, .{ .button = 4 } });
    try testing.expect(res.ask == null and res.mutated);
    try testing.expectEqualStrings("Ann", try ed.value("who"));
}

test "events: focus, the mouse, buttons and their actions, pages and saving" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "a", .events = &.{ .{ "Fo", "this.getField(\"status\").value = \"in a\";" }, .{ "Bl", "this.getField(\"status\").value = \"out\";" }, .{ "E", "this.getField(\"status\").value = \"over a\";" } } },
        .{ .name = "status" },
        .{ .name = "calc", .ft = "/FT /Btn /Ff 65536", .extra = "/MK << /CA (Go) >>", .action = "this.getField(\"a\").value = 6 * 7; this.getField(\"calc\").buttonSetCaption(\"Again\");" },
        .{ .name = "reset", .ft = "/FT /Btn /Ff 65536", .extra = "/A << /S /ResetForm /Fields [(a)] >>" },
        .{ .name = "hide", .ft = "/FT /Btn /Ff 65536", .extra = "/A << /S /Hide /T (status) /Next << /S /Named /N /FirstPage >> >>" },
        .{ .name = "box", .ft = "/FT /Btn /V /Off", .extra = "/MK << /CA (4) >> /AP << /N << /Yes 4 0 R /Off 4 0 R >> >>" },
        .{ .name = "star", .ft = "/FT /Btn /Ff 65536", .action = "var c = this.getField(\"box\"); c.style = style.st; c.textColor = color.red; this.getField(\"a\").setFocus();" },
    };
    var ed = try TestEditor.init(gpa, try testPdfEx(gpa, &fields, .{
        .page_events = &.{ .{ "O", "this.getField(\"status\").value = \"page \" + this.pageNum;" }, .{ "C", "this.getField(\"status\").value = \"left\";" } },
        .doc_events = &.{ .{ "WS", "this.getField(\"status\").value = \"saving\";" }, .{ "DS", "app.alert(\"Saved \" + this.documentFileName);" } },
    }), .{ .file_name = "C:\\forms\\x.pdf" });
    defer ed.deinit();

    var res = try ed.event(.{ .kind = .focus, .field = "a" }, &.{});
    try testing.expect(res.mutated);
    try testing.expectEqualStrings("in a", try ed.value("status"));
    _ = try ed.event(.{ .kind = .mouse_enter, .field = "a" }, &.{});
    try testing.expectEqualStrings("over a", try ed.value("status"));
    _ = try ed.event(.{ .kind = .blur, .field = "a" }, &.{});
    try testing.expectEqualStrings("out", try ed.value("status"));
    // An event without a script changes nothing.
    res = try ed.event(.{ .kind = .mouse_down, .field = "a" }, &.{});
    try testing.expect(!res.mutated);

    _ = try ed.event(.{ .kind = .mouse_up, .field = "calc" }, &.{});
    try testing.expectEqualStrings("42", try ed.value("a"));
    try testing.expectEqualStrings("Again", (try ed.doc.?.getString((try ed.doc.?.getDict(try ed.field("calc"), "MK")).?, "CA")).?);
    try testContains(try ed.appearance("calc", null), "(Again) Tj");
    _ = try ed.event(.{ .kind = .mouse_up, .field = "reset" }, &.{});
    try testing.expectEqualStrings("", try ed.value("a"));
    res = try ed.event(.{ .kind = .mouse_up, .field = "hide" }, &.{});
    try testing.expectEqual(@as(?i64, 2), try ed.doc.?.getInt(try ed.field("status"), "F"));
    try testing.expectEqual(@as(?usize, 0), res.page);

    res = try ed.event(.{ .kind = .mouse_up, .field = "star" }, &.{});
    try testing.expectEqualStrings("a", res.focus.?);
    const on = try ed.appearance("box", "Yes");
    try testContains(on, "(H) Tj");
    try testContains(on, "1 0 0 rg");

    _ = try ed.event(.{ .kind = .page_open, .page = 0 }, &.{});
    try testing.expectEqualStrings("page 0", try ed.value("status"));
    _ = try ed.event(.{ .kind = .page_close, .page = 0 }, &.{});
    try testing.expectEqualStrings("left", try ed.value("status"));
    _ = try ed.event(.{ .kind = .will_save }, &.{});
    try testing.expectEqualStrings("saving", try ed.value("status"));
    res = try ed.event(.{ .kind = .did_save }, &.{});
    try testing.expectEqualStrings("Saved x.pdf", res.dialogs[0].message);
    try testing.expectError(error.FieldNotFound, ed.event(.{ .kind = .focus, .field = "nope" }, &.{}));
}

test "keystrokes as they are typed" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "qty", .k = "AFNumber_Keystroke(0, 0, 0, 0, \"\", true);" },
        .{ .name = "up", .k = "if (!event.willCommit) event.change = event.change.toUpperCase();" },
        .{ .name = "bad", .k = "nosuch();" },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, null, &.{}), .{});
    defer ed.deinit();
    var res = try ed.event(.{ .kind = .keystroke, .field = "qty", .value = "12", .change = "a", .sel_start = 2, .sel_end = 2 }, &.{});
    try testing.expect(!res.rc);
    try testing.expectEqualStrings("12", res.value.?);
    res = try ed.event(.{ .kind = .keystroke, .field = "qty", .value = "12", .change = "3", .sel_start = 2, .sel_end = 2 }, &.{});
    try testing.expect(res.rc);
    try testing.expectEqualStrings("123", res.value.?);
    try testing.expectEqual(@as(usize, 3), res.sel_start);
    // A paste: what the script refuses of it is left out.
    res = try ed.event(.{ .kind = .keystroke, .field = "qty", .value = "12", .change = "4x5", .sel_start = 1, .sel_end = 2 }, &.{});
    try testing.expectEqualStrings("145", res.value.?);
    try testing.expectEqual(@as(usize, 3), res.sel_start);
    res = try ed.event(.{ .kind = .keystroke, .field = "up", .value = "\u{e9}b", .change = "c", .sel_start = 2, .sel_end = 2 }, &.{});
    try testing.expectEqualStrings("\u{e9}bC", res.value.?);
    try testing.expectEqual(@as(usize, 3), res.sel_start);
    // A script that fails takes the text as it is.
    res = try ed.event(.{ .kind = .keystroke, .field = "bad", .value = "", .change = "z", .sel_start = 0, .sel_end = 0 }, &.{});
    try testing.expectEqualStrings("z", res.value.?);
    try testing.expect(!res.mutated);
}

test "keystrokes of combo boxes and list boxes: typed, and items picked from the list" {
    const gpa = testing.allocator;
    const log = "this.getField(\"log\").value = [event.value, event.change, event.changeEx, event.willCommit, event.commitKey].join(\"|\");";
    const fields = [_]TestField{
        .{ .name = "log" },
        .{ .name = "size", .ft = "/FT /Ch /Ff 393216", .extra = "/Opt [(Small) (Medium) (Large)]", .k = "if (event.willCommit) {} else if (!event.changeEx && /[0-9]/.test(event.change)) event.rc = false; else " ++ log, .v = "if (event.value == \"Huge\") event.rc = false;", .f = "event.value = \"Size: \" + event.value;" },
        .{ .name = "color", .ft = "/FT /Ch", .extra = "/Opt [[(R) (Red)] [(G) (Green)]]", .k = "if (event.willCommit) {} else if (event.change == \"Green\") event.rc = false; else " ++ log },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, null, &.{}), .{});
    defer ed.deinit();
    // Typed into an editable combo box, as into a text field.
    var res = try ed.event(.{ .kind = .keystroke, .field = "size", .value = "Sm", .change = "1", .sel_start = 2, .sel_end = 2 }, &.{});
    try testing.expect(!res.rc);
    res = try ed.event(.{ .kind = .keystroke, .field = "size", .value = "Sm", .change = "a", .sel_start = 2, .sel_end = 2 }, &.{});
    try testing.expect(res.rc);
    try testing.expectEqualStrings("Sma", res.value.?);
    try testing.expectEqualStrings("Sm|a||false|0", try ed.value("log"));
    // Picked from the list: one keystroke, with the export value.
    res = try ed.event(.{ .kind = .keystroke, .field = "size", .value = "Small", .change = "Large", .change_ex = "Large", .sel_start = 0, .sel_end = 5 }, &.{});
    try testing.expect(res.rc);
    try testing.expectEqualStrings("Large", res.value.?);
    try testing.expectEqualStrings("Small|Large|Large|false|0", try ed.value("log"));
    res = try ed.event(.{ .kind = .keystroke, .field = "color", .value = "Red", .change = "Green", .change_ex = "G", .sel_start = 0, .sel_end = 3 }, &.{});
    try testing.expect(!res.rc);
    try testing.expectEqualStrings("Red", res.value.?);
    res = try ed.event(.{ .kind = .keystroke, .field = "color", .value = "", .change = "Red", .change_ex = "R", .sel_start = 0, .sel_end = 0 }, &.{});
    try testing.expect(res.rc);
    try testing.expectEqualStrings("|Red|R|false|0", try ed.value("log"));
    // The commit: validate, then format.
    const doc = try Document.open(gpa, ed.bytes, .{});
    defer doc.deinit();
    var r = try forms.setValues(doc, gpa, &.{.{ .name = "size", .value = "Huge" }}, .{ .session = ed.sess, .interactive = true });
    try testing.expectEqual(@as(usize, 1), r.rejected);
    r = try forms.setValues(doc, gpa, &.{.{ .name = "size", .value = "Medium" }}, .{ .session = ed.sess, .interactive = true });
    try testing.expectEqualStrings("Size: Medium", ed.sess.displayText("size", "Medium").?);
}

test "a list box that takes several items: its scripts see arrays, as Acrobat gives them" {
    const gpa = testing.allocator;
    const log = "this.getField(\"log\").value = [typeof event.value, event.value, typeof event.change, event.change, event.changeEx, event.willCommit].join(\"|\");";
    const fields = [_]TestField{
        .{ .name = "log" },
        .{
            .name = "top",
            .ft = "/FT /Ch /Ff 2097152",
            .extra = "/Opt [[(ch) (Cheese)] [(ol) (Olives)] [(an) (Anchovies)]]",
            .k = "if (event.willCommit) { this.getField(\"log\").value = \"commit \" + typeof event.value + \" \" + event.value; if (event.value.length == 3) event.value = [\"ch\", \"ol\"]; } else if (typeof event.changeEx == \"object\" && event.changeEx.length > 2) event.rc = false; else " ++ log,
            .v = "var v = [].concat(event.value); if (v.indexOf(\"an\") >= 0 && v.indexOf(\"ch\") >= 0) event.rc = false;",
        },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, null, &.{}), .{});
    defer ed.deinit();
    // Several items selected: event.change and event.changeEx are arrays.
    var res = try ed.event(.{ .kind = .keystroke, .field = "top", .picks = .{ .before = &.{"Cheese"}, .change = &.{ "Cheese", "Olives" }, .change_ex = &.{ "ch", "ol" } } }, &.{});
    try testing.expect(res.rc);
    try testing.expectEqualStrings("string|Cheese|object|Cheese,Olives|ch,ol|false", try ed.value("log"));
    res = try ed.event(.{ .kind = .keystroke, .field = "top", .picks = .{ .before = &.{ "Cheese", "Olives" }, .change = &.{ "Cheese", "Olives", "Anchovies" }, .change_ex = &.{ "ch", "ol", "an" } } }, &.{});
    try testing.expect(!res.rc);
    // One item: strings; none: empty.
    res = try ed.event(.{ .kind = .keystroke, .field = "top", .picks = .{ .before = &.{ "Cheese", "Olives" }, .change = &.{"Olives"}, .change_ex = &.{"ol"} } }, &.{});
    try testing.expectEqualStrings("object|Cheese,Olives|string|Olives|ol|false", try ed.value("log"));
    res = try ed.event(.{ .kind = .keystroke, .field = "top", .picks = .{ .before = &.{"Olives"} } }, &.{});
    try testing.expectEqualStrings("string|Olives|string|||false", try ed.value("log"));

    // The fill: the keystroke script (willCommit) and validate see the
    // export values as an array; what the keystroke script leaves is set.
    const doc = try Document.open(gpa, ed.bytes, .{});
    defer doc.deinit();
    var r = try forms.setValues(doc, gpa, &.{.{ .name = "top", .value = "ch", .values = &.{ "ch", "ol", "an" } }}, .{ .session = ed.sess, .interactive = true });
    try testing.expectEqual(@as(usize, 0), r.rejected);
    try testing.expectEqualStrings("commit object ch,ol,an", try testValue(doc, "log"));
    const list = try forms.listFields(doc, doc.allocator());
    for (list) |f| if (eql(f.name, "top")) {
        try testing.expectEqual(@as(usize, 2), f.values.len);
        try testing.expectEqualStrings("ol", f.values[1]);
    };
    r = try forms.setValues(doc, gpa, &.{.{ .name = "top", .value = "ch", .values = &.{ "ch", "an" } }}, .{ .session = ed.sess, .interactive = true });
    try testing.expectEqual(@as(usize, 1), r.rejected);
    try testing.expectEqualStrings("ol", (try forms.listFields(doc, doc.allocator()))[1].values[1]);
}

test "timers fire in the editor, within their limits" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "n" },
        .{ .name = "start", .ft = "/FT /Btn /Ff 65536", .action = "ticks = 0; t = app.setInterval(\"ticks++; this.getField('n').value = ticks; if (ticks >= 2) app.clearInterval(t);\", 10);" },
        .{ .name = "many", .ft = "/FT /Btn /Ff 65536", .action = "for (var i = 0; i < 40; i++) app.setTimeOut(\"1\", 1000);" },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, null, &.{}), .{});
    defer ed.deinit();
    var res = try ed.event(.{ .kind = .mouse_up, .field = "start" }, &.{});
    try testing.expectEqual(@as(usize, 1), res.timers.len);
    const id = res.timers[0].id;
    try testing.expectEqual(@as(u32, min_interval), res.timers[0].ms);
    try testing.expect(res.timers[0].repeat);
    res = try ed.event(.{ .kind = .timer, .timer = id }, &.{});
    try testing.expectEqualStrings("1", try ed.value("n"));
    res = try ed.event(.{ .kind = .timer, .timer = id }, &.{});
    try testing.expectEqualStrings("2", try ed.value("n"));
    try testing.expectEqualSlices(u32, &.{id}, res.cleared);
    // A timer no longer set does nothing.
    res = try ed.event(.{ .kind = .timer, .timer = id }, &.{});
    try testing.expect(!res.mutated);
    try testing.expectEqualSlices(u32, &.{id}, res.cleared);
    res = try ed.event(.{ .kind = .mouse_up, .field = "many" }, &.{});
    try testing.expectEqual(@as(usize, max_timers), res.timers.len);
    try testing.expectEqual(@as(usize, max_timers), ed.sess.timers.items.len);
}

test "what format scripts show is kept in the session" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "price", .f = "AFNumber_Format(2, 0, 0, 0, \"$\", true);", .extra = "/V (1234.5)" },
        .{ .name = "total", .c = "event.value = this.getField(\"price\").value * 2;", .f = "AFNumber_Format(2, 0, 0, 0, \"$\", true);" },
        .{ .name = "plain", .extra = "/V (x)" },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, null, &.{}), .{});
    defer ed.deinit();
    // Open finds out what the fields show, without drawing them again.
    const res = try ed.event(.{ .kind = .open }, &.{});
    try testing.expect(!res.mutated);
    try testing.expectEqualStrings("$1,234.50", ed.sess.displayText("price", "1234.5").?);
    try testing.expect(ed.sess.displayText("price", "7") == null);
    try testing.expect(ed.sess.displayText("plain", "x") == null);
    try testing.expect(ed.sess.displayText("total", "") == null);
    // A fill: what the new values show; the old ones are kept (undo).
    const doc = try Document.open(gpa, ed.bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "price", .value = "3" }};
    _ = try forms.setValues(doc, gpa, &values, .{ .session = ed.sess, .interactive = true });
    try testing.expectEqualStrings("$3.00", ed.sess.displayText("price", "3").?);
    try testing.expectEqualStrings("$6.00", ed.sess.displayText("total", "6").?);
    try testing.expectEqualStrings("$1,234.50", ed.sess.displayText("price", "1234.5").?);
    // The last four values of a field.
    for ([_][]const u8{ "1", "2", "3", "4", "5" }) |v| try ed.sess.setShown("x", v, v);
    try testing.expect(ed.sess.displayText("x", "1") == null);
    try ed.sess.setShown("x", "3", "three");
    try testing.expectEqualStrings("three", ed.sess.displayText("x", "3").?);
    try testing.expectEqualStrings("5", ed.sess.displayText("x", "5").?);
    try testing.expectEqualStrings("2", ed.sess.displayText("x", "2").?);
}

test "a first event that is not Open: the document's scripts run first, the answers are the event's" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "who" },
        .{ .name = "doc" },
        .{ .name = "hello", .ft = "/FT /Btn /Ff 65536", .action = "var n = app.response(\"Name?\"); if (n !== null && app.alert(\"Use \" + n + \"?\", 2, 2) == 4) this.getField(\"who\").value = n;" },
    };
    const doc_js = "app.alert(\"Welcome\"); var q = app.response(\"Code?\"); this.getField(\"doc\").value = String(q) + \"/\" + app.alert(\"Sure?\", 2, 2);";
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, doc_js, &.{}), .{});
    defer ed.deinit();
    const res = try ed.event(.{ .kind = .mouse_up, .field = "hello" }, &.{ .{ .text = "Ada" }, .{ .button = 4 } });
    try testing.expect(res.ask == null);
    try testing.expectEqualStrings("Welcome", res.dialogs[0].message);
    try testing.expectEqualStrings("Ada", try ed.value("who"));
    try testing.expectEqualStrings("null/4", try ed.value("doc"));
    try testing.expect(testHasNote(res.notes, "question not answered (null): Code?"));
    try testing.expect(testHasNote(res.notes, "message: Sure? (answered Yes)"));

    // Open asks the document's questions.
    var ed2 = try TestEditor.init(gpa, try testPdf(gpa, &fields, doc_js, &.{}), .{});
    defer ed2.deinit();
    var r2 = try ed2.event(.{ .kind = .open }, &.{});
    try testing.expectEqualStrings("Code?", r2.ask.?.message);
    r2 = try ed2.event(.{ .kind = .open }, &.{ .{ .text = "X1" }, .{ .button = 3 } });
    try testing.expect(r2.ask == null);
    try testing.expectEqualStrings("X1/3", try ed2.value("doc"));
}

test "the scripts' state: kept with revisions, put back by undo, after a dropped run and in a new context" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "counted" },
        .{ .name = "count", .ft = "/FT /Btn /Ff 65536", .action = "count++; this.getField(\"counted\").value = \"clicked \" + count;" },
        .{ .name = "ask", .ft = "/FT /Btn /Ff 65536", .action = "count += 10; if (app.response(\"Sure?\") !== null) this.getField(\"counted\").value = \"asked \" + count;" },
        .{ .name = "clock", .ft = "/FT /Btn /Ff 65536", .action = "t = app.setInterval(\"1\", 1000);" },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, "var count = 0;", &.{}), .{});
    defer ed.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try ed.event(.{ .kind = .open }, &.{});
    const at0 = ed.sess.current().?;
    defer at0.release();
    _ = try ed.event(.{ .kind = .mouse_up, .field = "count" }, &.{});
    try testing.expectEqualStrings("clicked 1", try ed.value("counted"));
    const at1 = ed.sess.current().?;
    defer at1.release();
    // A run dropped at a question leaves no trace.
    var res = try ed.event(.{ .kind = .mouse_up, .field = "ask" }, &.{});
    try testing.expect(res.ask != null);
    _ = try ed.event(.{ .kind = .mouse_up, .field = "ask" }, &.{.{ .text = "y" }});
    try testing.expectEqualStrings("asked 11", try ed.value("counted"));
    // Back to the first click: count is 1 again, and the timer set since goes.
    res = try ed.event(.{ .kind = .mouse_up, .field = "clock" }, &.{});
    try testing.expectEqual(@as(usize, 1), res.timers.len);
    const at2 = ed.sess.current().?;
    defer at2.release();
    var r = try ed.sess.restore(at1, a);
    try testing.expectEqualSlices(u32, &.{res.timers[0].id}, r.cleared);
    _ = try ed.event(.{ .kind = .mouse_up, .field = "count" }, &.{});
    try testing.expectEqualStrings("clicked 2", try ed.value("counted"));
    // Forward again (redo): count 11 and the timer.
    r = try ed.sess.restore(at2, a);
    try testing.expectEqual(@as(usize, 1), r.timers.len);
    // A context made again gets the data back.
    ed.sess.dropContext();
    _ = try ed.event(.{ .kind = .mouse_up, .field = "count" }, &.{});
    try testing.expectEqualStrings("clicked 12", try ed.value("counted"));
    _ = try ed.sess.restore(at0, a);
    _ = try ed.event(.{ .kind = .mouse_up, .field = "count" }, &.{});
    try testing.expectEqualStrings("clicked 1", try ed.value("counted"));
}

test "undo puts back the whole state: objects made by constructors, functions, field objects" {
    const gpa = testing.allocator;
    const doc_js =
        \\function Cart() { this.items = []; }
        \\Cart.prototype.add = function (x) { this.items.push(x); return this.items.length; };
        \\var cart = new Cart(), out = this.getField("out");
        \\function say(x) { out.value = "v1 " + x; }
    ;
    const fields = [_]TestField{
        .{ .name = "out" },
        .{ .name = "add", .ft = "/FT /Btn /Ff 65536", .action = "say(cart.add('x') + ' ' + (cart instanceof Cart) + ' ' + (typeof later));" },
        .{ .name = "change", .ft = "/FT /Btn /Ff 65536", .action = "say = function (x) { out.value = 'v2 ' + x; }; later = function () {}; Cart.prototype.add = function () { return -1; };" },
        .{ .name = "big", .ft = "/FT /Btn /Ff 65536", .action = "huge = []; for (var i = 0; i < 70000; i++) huge.push(i);" },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, doc_js, &.{}), .{});
    defer ed.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try ed.event(.{ .kind = .open }, &.{});
    _ = try ed.event(.{ .kind = .mouse_up, .field = "add" }, &.{});
    try testing.expectEqualStrings("v1 1 true undefined", try ed.value("out"));
    const at1 = ed.sess.current().?;
    defer at1.release();
    try testing.expect(at1.saved.complete);
    try testing.expect(at1.bytes > 0);
    _ = try ed.event(.{ .kind = .mouse_up, .field = "change" }, &.{});
    _ = try ed.event(.{ .kind = .mouse_up, .field = "add" }, &.{});
    try testing.expectEqualStrings("v2 -1 true function", try ed.value("out"));
    // Undo: the function redefined is the first again, the one defined
    // since is gone, the object made by the constructor has its items.
    var r = try ed.sess.restore(at1, a);
    try testing.expectEqual(@as(usize, 0), r.notes.len);
    _ = try ed.event(.{ .kind = .mouse_up, .field = "add" }, &.{});
    try testing.expectEqualStrings("v1 2 true undefined", try ed.value("out"));
    // In a context made again (the field object in a variable too).
    ed.sess.evict();
    _ = try ed.sess.restore(at1, a);
    const res = try ed.event(.{ .kind = .mouse_up, .field = "add" }, &.{});
    try testing.expect(!testHasNote(res.notes, "without"));
    try testing.expectEqualStrings("v1 2 true undefined", try ed.value("out"));
    // Too large to keep: undo to it says so, and leaves the variables.
    _ = try ed.event(.{ .kind = .mouse_up, .field = "big" }, &.{});
    const big = ed.sess.current().?;
    defer big.release();
    try testing.expect(!big.saved.complete);
    try testing.expect(big.notKept() != null);
    _ = try ed.sess.restore(at1, a);
    r = try ed.sess.restore(big, a);
    try testing.expectEqual(@as(usize, 1), r.notes.len);
    try testing.expect(std.mem.indexOf(u8, r.notes[0], "could not be kept (more than 65536 values)") != null);
    _ = try ed.event(.{ .kind = .mouse_up, .field = "add" }, &.{});
    try testing.expectEqualStrings("v1 2 true undefined", try ed.value("out"));
    // A context made again when the state was too large to keep: the
    // document's scripts set the variables, and the reply says so.
    _ = try ed.event(.{ .kind = .mouse_up, .field = "big" }, &.{});
    ed.sess.evict();
    const again = try ed.event(.{ .kind = .mouse_up, .field = "add" }, &.{});
    try testing.expect(testHasNote(again.notes, "could not be kept"));
    try testing.expect(!testHasNote(again.notes, "variables kept"));
    try testing.expectEqualStrings("v1 1 true undefined", try ed.value("out"));
}

test "a context unloaded to save memory is loaded again with its variables, and says so" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "counted" },
        .{ .name = "count", .ft = "/FT /Btn /Ff 65536", .action = "count++; this.getField(\"counted\").value = \"clicked \" + count;" },
    };
    var ed = try TestEditor.init(gpa, try testPdf(gpa, &fields, "var count = 0; app.alert(\"Welcome\");", &.{}), .{});
    defer ed.deinit();
    var res = try ed.event(.{ .kind = .open }, &.{});
    try testing.expectEqual(@as(usize, 1), res.dialogs.len);
    _ = try ed.event(.{ .kind = .mouse_up, .field = "count" }, &.{});
    try testing.expect(ed.sess.memory() > 0);
    ed.sess.evict();
    try testing.expectEqual(@as(usize, 0), ed.sess.memory());
    res = try ed.event(.{ .kind = .mouse_up, .field = "count" }, &.{});
    try testing.expect(testHasNote(res.notes, "unloaded to save memory"));
    try testing.expectEqual(@as(usize, 0), res.dialogs.len);
    try testing.expectEqualStrings("clicked 2", try ed.value("counted"));
    res = try ed.event(.{ .kind = .mouse_up, .field = "count" }, &.{});
    try testing.expect(!testHasNote(res.notes, "unloaded to save memory"));
}
