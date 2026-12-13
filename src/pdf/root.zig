//! pdf — a pure-Zig PDF library.
//!
//! Core: `Document` (parse, lazy load, repair, decrypt, modify) and
//! `writer` (full rewrite with renumbering, compression, object streams,
//! encryption). Higher-level operations live in their own modules.

pub const object = @import("object.zig");
pub const lexer = @import("lexer.zig");
pub const parser = @import("parser.zig");
pub const filters = @import("filters.zig");
pub const crypt = @import("crypt.zig");
pub const textstr = @import("textstr.zig");
pub const document = @import("document.zig");
pub const writer = @import("writer.zig");
pub const importer = @import("importer.zig");
pub const pagespec = @import("pagespec.zig");
pub const ops = @import("ops.zig");
pub const forms = @import("forms.zig");
pub const xml = @import("xml.zig");
pub const xfa = @import("xfa.zig");
pub const xfalayout = @import("xfalayout.zig");
pub const xfapages = @import("xfapages.zig");
pub const xfafont = @import("xfafont.zig");
pub const fontembed = @import("fontembed.zig");
pub const sysfonts = @import("sysfonts.zig");
pub const xfatext = @import("xfatext.zig");
pub const sandbox = @import("sandbox.zig");
pub const picture = @import("picture.zig");
pub const formcalc = @import("formcalc.zig");
pub const js = @import("js.zig");
pub const xfascript = @import("xfascript.zig");
pub const xfastate = @import("xfastate.zig");
pub const xfachecksum = @import("xfachecksum.zig");
pub const xfaproto = @import("xfaproto.zig");
pub const xfadd = @import("xfadd.zig");
pub const acrojs = @import("acrojs.zig");
pub const formedit = @import("formedit.zig");
pub const der = @import("der.zig");
pub const x509 = @import("x509.zig");
pub const keys = @import("keys.zig");
pub const pbe = @import("pbe.zig");
pub const pkcs12 = @import("pkcs12.zig");
pub const cms = @import("cms.zig");
pub const net = @import("net.zig");
pub const tsp = @import("tsp.zig");
pub const revocation = @import("revocation.zig");
pub const signature = @import("signature.zig");
pub const mdp = @import("mdp.zig");
pub const sign = @import("sign.zig");
pub const text = @import("text.zig");
pub const pagecontent = @import("pagecontent.zig");
pub const cjk = @import("cjk.zig");
pub const sfnt = @import("sfnt.zig");
pub const image = @import("image.zig");
pub const barcode = @import("barcode.zig");
pub const meta = @import("meta.zig");
pub const attach = @import("attach.zig");
pub const render = @import("render/render.zig");

pub const Object = object.Object;
pub const Ref = object.Ref;
pub const Dict = object.Dict;
pub const Array = object.Array;
pub const Stream = object.Stream;
pub const Document = document.Document;
pub const SaveOptions = writer.SaveOptions;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("testserver.zig");
    _ = @import("des.zig");
    _ = @import("rc2.zig");
}
