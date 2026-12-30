// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Turns Wayland protocol descriptions into Zig bindings.
//!
//! `parse` reads one XML file into a `model.Protocol`; `render` writes Zig for
//! a set of them at once, so that an interface in one protocol can name one
//! in another -- `xdg_surface.get_toplevel` taking a `wl_surface`, say. The
//! output imports a module named `protocol`, which is this package's
//! `protocol` module, and nothing else.
//!
//! `tools/scanner.zig` is the command-line wrapper the build uses; see
//! `addProtocols` in `build.zig` for the usual way in.

const parse_ = @import("parse.zig");
const render_ = @import("render.zig");

/// The arena-backed parsed protocol model.
pub const model = @import("model.zig");
/// Parse one protocol XML document.
pub const parse = parse_.parse;
/// Failures reported by the XML and protocol parser.
pub const ParseError = parse_.Error;
/// Render a mutually referenced set of protocols into Zig bindings.
pub const render = render_.render;
/// Failures reported while constructing the bindings.
pub const RenderError = render_.Error;
/// Bounded caller-owned diagnostic text shared by parse and render.
pub const Diagnostic = parse_.Diagnostic;

test {
    // zig-audit: acknowledge discard
    // reason: Collect parser tests from the imported module.
    _ = parse_;
    // zig-audit: acknowledge discard
    // reason: Collect renderer tests from the imported module.
    _ = render_;
}
