// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Getting pixels on screen: buffers to draw into, and a presenter that puts
//! them on a surface at the compositor's pace.
//!
//! It does not care what drew the pixels. A CPU renderer draws straight into
//! `Buffer.pixels`; a GPU renderer that reads back does the same with what it
//! read. Buffers live in shared memory for now; `Buffer.Storage` is where a
//! dma-buf backing will go, behind the same `acquire` and `present`.
//!
//! ```zig
//! const shm = try present.Shm.create(gpa, &conn, wl_shm);
//! try conn.roundtrip(); // for the formats
//! const pool = try present.BufferPool.create(gpa, &conn, shm, .{});
//! const presenter = try present.Presenter.create(gpa, &conn, surface);
//!
//! while (running) {
//!     if (presenter.ready()) {
//!         if (try pool.acquire(width, height, .xrgb8888)) |buffer| {
//!             draw(buffer.pixels(), buffer.stride);
//!             try presenter.present(buffer, .{});
//!         }
//!     }
//!     _ = try conn.dispatch();
//! }
//! ```
//!
//! This module imports the consumer's generated bindings, so its `wl.Buffer`
//! and `wl.Surface` are the consumer's own types; `addPresent` in `build.zig`
//! wires that up. Like `client`, it is Linux-only.

const format = @import("format.zig");

pub const Format = format.Format;
pub const fourcc = format.fourcc;
pub const Shm = @import("Shm.zig");
pub const BufferPool = @import("BufferPool.zig");
pub const Buffer = BufferPool.Buffer;
pub const Presenter = @import("Presenter.zig");

test {
    _ = format;
    _ = Shm;
    _ = BufferPool;
    _ = Presenter;
}
