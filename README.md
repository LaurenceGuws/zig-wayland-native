<!--
SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>

SPDX-License-Identifier: MIT
-->

# zig-wayland-native

A Wayland client for Zig 0.17 with no libwayland in it: a scanner that turns
protocol XML into Zig bindings at build time, the wire protocol with the I/O
taken out, and a client that speaks it over a Unix socket, file descriptors
and all.

This maintained fork combines the upstream transport with Wattle's bounded
connection, descriptor and object-lifetime work. See [UPSTREAM.md](UPSTREAM.md)
for the exact provenance and retained upstream history. Generate current API
documentation with `zig build docs`; the upstream documentation describes
its own revision.

## Modules

The package is named `wayland` and exports `scanner`, which the build runs;
`protocol`, which needs nothing but the standard library; `client`, which
builds on `protocol`. The `server` and `present` modules are built
against the consumer's own bindings.

| Module | Depends on | What it does |
| --- | --- | --- |
| `scanner` | [zxml][zxml] | Reads protocol XML into a model and renders Zig bindings from it |
| `protocol` | the standard library | Encodes requests and decodes events, tracks which object each id names, and handles `wl_display.error` and `delete_id` — with no I/O at all |
| [`socket`](src/socket.zig) | the standard library | Checks connected Unix streams for both transports. The caller closes the descriptor if admission fails. Linux only |
| `client` | `protocol`, `socket` | Finds and connects the socket, sends and receives with `SCM_RIGHTS`, and dispatches events to listeners. Linux only |
| `server` | `protocol`, `socket` and the consumer's bindings | Connected-peer display and registry transport. Linux only |
| `present` | `client` and the consumer's bindings | Buffers — in shared memory, or dma-bufs from a GPU allocator — that are never handed out while the compositor holds them; a presenter that puts them on a `wl_surface` at the pace of its frame callbacks, with explicit sync if asked; and linux-dmabuf feedback. Linux only |

The bindings the scanner generates are one more module, built in the
consumer's own build, which imports only `protocol`. Each interface becomes a
struct holding an object ID and process-local occurrence stamp: `wl_surface` is `wl.Surface`, `xdg_toplevel` is
`xdg.Toplevel`. Each has its enums, as open `enum(u32)` types or, for a
bitfield, a `packed struct(u32)` of flags; an `Event` union with a `decode`;
and a method per request, which queues it through the connection's `protocol.Requests` borrow. A request
that creates an object returns it, typed, and `wl_registry.bind` takes the
type to bind as a parameter.

The same scanner generates a server-side `Request` union and
`Request.decode(opcode, version, payload, fds)` for each interface. It checks
the negotiated version, exact payload and descriptor count, and exposes the
request's named fields. Object arguments and newly allocated IDs remain raw
wire IDs until the server admits them against its own resources; the dynamic
`new_id` form includes the interface name and version. Strings, arrays and
descriptors borrow from the supplied message; the decoder does not transfer
ownership or perform I/O.

Each interface also has generated `sendEventName` methods for the server.
They accept a typed exact receiver and typed event arguments (including an
explicit `SendFd` duplicate or move). Events that introduce an object take
the child's context and handlers, use the same atomic admission transaction,
and return the child's typed handle. There is no hand-authored opcode or
second descriptor lifetime path.

## Experimental server

The `server` module is a separate Linux-only role, **not a compositor**.
Build it from the exact same generated protocol module used by the consumer:

```zig
const server = wayland.addServer(b, wayland_dep, protocols);
exe.root_module.addImport("wayland-server", server);
```

Core resources and extension resources share interface identity; no second set
of generated bindings is embedded in the server.
It takes exclusive ownership of a connected Unix stream explicitly supplied
by its caller (`server.Peer.adopt(source, allocator, &display_sequence, limits)`). `server.Listener.open` binds an explicitly
named local Unix path in the caller's trusted runtime directory; it refuses
an existing path, accepts one nonblocking CLOEXEC descriptor at a time, and
removes only its unchanged bound socket inode. The caller owns readiness and
every peer's stable slot, not a hidden thread or reactor. All peers of one
display borrow a single caller-owned `DisplaySequence`, so matching wire
IDs and interfaces in different clients cannot accidentally share an
occurrence identity, and share its protocol serial counter. Kernel Unix peer credentials are exposed for caller-owned admission policy. Keep the peer at
that address, do not copy it or retain descriptor aliases, and close it when
finished. Each peer has explicit, allocator-backed client ID, server ID and
global limits (qualification defaults: 255 addressable client IDs, 64 server
IDs and 16 globals). The lists grow only for admitted entries, never eagerly
to their limits; a real 300-resource client and allocation-refusal witnesses
exercise the ownership. Each peer has one 4 KiB incoming buffer and an allocator-backed outgoing queue with an
explicit byte limit (8 KiB by default). The server reuses the protocol codec and generated interface
metadata, not the client's connection or object lifecycle. Each admitted
resource records its actual interface, negotiated version and display-wide
occurrence stamp; a retiring ID is unavailable until its ordered delete_id
has been sent. All supported requests use the generated typed decoder.

A caller declares each global once with `server.Global.init(name, Type,
version, context, callbacks)` and registers that same declaration on each
authorized peer. The caller chooses increasing, never-reused names;
registration announces the global to every existing live registry of that peer, with
queue capacity reserved for the complete batch before publication. The actual
interface, advertised version, typed request handler and optional bind/cleanup
callbacks form the registration; a bind
installs the negotiated resource before invoking the named `.bound` callback.
A context is a caller-owned stable pointer, absent for handlers that do not
need one. When a global allocates per-binding state, `replaceImplementation`
installs its actual handler and context without replacing the resource ID,
version or stamp. An optional explicit `ContextKey(T)` lets
`resourceContext(handle, Type, key)` borrow the exact implementation's typed
state rather than treating every resource with the same wire interface as
the same role. An inert handler can replace retired domain state without
prematurely deleting the client's wire object. Child resources use
`admitResource` with the named `.request` and optional `.destroy` callbacks.
Cleanup receives the exact retired occurrence and reason after it has become
unavailable, once on explicit retirement or disconnect. Resolve incoming raw
IDs with `peer.resolve(id, Type)` before using typed objects; retained objects
keep their exact stamp. A close requested
inside a handler is deferred until its borrowed message is returned.
Checked events and
explicit retirement use `sendEvent` and `retireResource` with the exact occurrence
stamp. Object event arguments refer to exact live stamps. A caller introduces
one server-created child and its typed handler atomically with the event's
new ID using `introduce`; failed admission leaves no reservation or ID gap.
Server-owned IDs are retired by the protocol destructor (no client delete_id)
and only reused after any queued events drain. Native and system clients both
exercise actual data-offer creation, selection references and ID reuse.
Event descriptors
use the shared duplicate/move transaction, committed only after capacity and
argument admission. The client and server use the same nonblocking SCM_RIGHTS
send operation: a positive send retires the descriptor prefix, an interrupted
or blocked send transfers nothing. Withdrawal sends global_remove to all
existing registries, excludes the global from fresh registries, and preserves
its bind target for racing client requests. The protocol owner handles inert
resources and explicitly destroys the withdrawn global only when no further
bind may arrive; bound resources retain their separate cleanup ownership.
Native XDG ping/pong and an
independent libwayland-client compositor/region actor exercise the same
registration and dispatch path as the caller-owned private fixtures.

The transport itself implements only display sync and registry creation, discovery
and version-1 binding of `wl_fixes`, its destroy and destroy_registry requests,
ordered callback completion and delete_id, protocol refusal and disconnect.
Both the native typed client and independent system libwayland-client
exercise ordered registry retirement and actual ID reuse.

The caller-owned test fixture in `tests/server_fixture.zig` registers `wl_shm` version 1 with exactly ARGB8888 and XRGB8888 formats.
It takes ownership of SCM_RIGHTS descriptors in request order (independent
of recvmsg boundaries), validates regular read/write-mappable backing and
extent, and supports `wl_shm_pool` creation, growth, buffer creation and
destruction, and `wl_buffer.destroy`. Buffer geometry and the full
offset + stride × height extent are checked before object admission; the
stride must cover the pixel width. A buffer holds an independent reference
to the exact backing slot, so destroying a pool resource or reusing its
numeric ID does not retire that backing. Growth remaps the same FD without
changing earlier buffer offsets; this role never accesses mapped bytes.
The final pool/buffer reference retires the actual map and descriptor, as
does terminal protocol refusal or disconnect.

The transport permits at most 28 queued descriptors; the SHM fixture uses
eight retained backing slots (even
after the pool resource is destroyed), 16 MiB per backing and 64 buffers.
Malformed requests, truncation and surplus descriptors on refusal/disconnect
are cleaned up. The default peer rejects descriptors unless explicitly
configured with `permitRequestDescriptors` before exposing a registry. A
caller-owned request handler transfers a descriptor only through `takeFd` for
its current request; unclaimed descriptors close when that request returns.
Actual native and system clients exercise keyboard keymap descriptor events;
a saturated private Unix socket proves a blocked send retains ownership
until disconnect. No additional SHM pixel formats are provided.

The same private fixture advertises `wl_compositor` version 1 for
`wl_surface` creation, attach, commit and destruction only. At most 32 live
surfaces hold distinct pending and committed references to exact buffer
records; an absent attach on commit retains committed content, a null attach
detaches only on commit, and an overwritten pending attachment never signals
release. Attach records version-1 x/y offsets. Committed references retain
backing even after the associated wire buffer is destroyed, without binding
to a reused numeric ID. Destroying a pending buffer selects detach at its
next commit (the protocol leaves this case unspecified). A still-live wire
buffer receives release only when its final committed use ends on replacement,
detach or surface destruction. This is a storage-lifetime event, not rendering
or presentation; recommit of the same buffer and uncommitted destruction do
not signal release. Peer disconnect retires all remaining storage.

Region, damage, frame and region-state requests are refused in this private
surface subset. No renderer, rendering release or presentation simulation,
input, seat or Wattle dependency is provided by the private fixture.
The turn is nonblocking. Listener and peer expose level-triggered
`pollInterest`; when the previous output batch drains, the peer dispatches
its buffered request suffix before waiting for further ingress. Actual
pathname clients prove multiple peer progress while a different peer's
write is blocked. The caller supplies its own reactor; production event-loop and compositor integration remain work to do. SHM and surface policy live only in the caller-owned test fixture, not the
server module or a compositor implementation.

```console
zig build test-server
zig build test-server-system  # optional independent system libwayland-client
```

## Usage

```console
$ zig fetch --save git+https://github.com/LaurenceGuws/zig-wayland-native.git#<reviewed-commit>
```

In `build.zig`, `addProtocols` runs the scanner over the core protocol,
`xdg-shell`, and whatever else is asked for, and returns the bindings as a
module:

```zig
const wayland = @import("wayland");

const wayland_dep = b.dependency("wayland", .{});
const protocols = wayland.addProtocols(b, wayland_dep, .{
    .target = target,
    .optimize = optimize,
    .extra = &.{
        wayland_dep.namedLazyPath("wayland-protocols").path(b, "staging/fractional-scale/fractional-scale-v1.xml"),
    },
});
exe.root_module.addImport("wayland-protocols", protocols);
exe.root_module.addImport("wayland-client", wayland_dep.module("client"));
```

and, to draw into shared memory and present it, `addPresent` builds the
`present` module against those same bindings, so that its `wl.Buffer` and
`wl.Surface` are the consumer's types rather than a copy of them:

```zig
exe.root_module.addImport("wayland-present", wayland.addPresent(b, wayland_dep, protocols));
```

and then:

```zig
const std = @import("std");
const client = @import("wayland-client");
const Connection = client.Connection;
const wl = @import("wayland-protocols").wl;

pub fn main(init: std.process.Init) !void {
    var domain = client.Domain.init(1);
    defer domain.deinit() catch unreachable;
    var owner: client.Owner = .{};
    const conn = try owner.connect(&domain, init.gpa, init.environ_map, .{});
    defer owner.close() catch unreachable;

    const display: wl.Display = .{ .id = .display, .stamp = conn.requests().display().stamp };
    const registry = try display.getRegistry(conn.requests());
    try conn.setListener(registry, {}, onRegistryEvent);
    try conn.roundtrip();
}

fn onRegistryEvent(_: void, _: *Connection, _: wl.Registry, event: wl.Registry.Event) void {
    switch (event) {
        .global => |g| std.debug.print("{s} v{d}\n", .{ g.interface, g.version }),
        .global_remove => {},
    }
}
```

`examples/globals.zig` is that, and `examples/window.zig` puts an
`xdg_toplevel` on the screen with a moving gradient, drawn by the CPU into
buffers from the `present` module. `examples/dmabuf.zig` does the same with
dma-bufs made from memfds through `/dev/udmabuf`, which needs a compositor
with a GPU renderer and access to that device. With `--explicit-sync` it
gives each buffer a DRM syncobj timeline, made with the kernel's syncobj
ioctls on the compositor's render node, signals acquire points from the CPU,
and waits on release points; still no GPU API anywhere:

```console
$ zig build run-globals
$ zig build run-window
$ zig build run-dmabuf
$ zig build run-dmabuf -- --explicit-sync
```

`window` and `dmabuf` run until the window is closed, or take `--frames N`
to exit once the compositor has N frames.

### Presenting frames

`present` does not care what drew the pixels. A CPU renderer draws straight
into the mapped memory; a GPU renderer that renders off-screen and reads back
copies what it read. The loop is:

```zig
const shm = try present.Shm.create(gpa, conn, wl_shm);
try conn.roundtrip(); // wl_shm announces its formats
const pool = try present.BufferPool.create(gpa, conn, shm, .{});
const presenter = try present.Presenter.create(gpa, conn, surface);

while (running) {
    if (presenter.ready()) {
        if (try pool.acquire(width, height, .xrgb8888)) |buffer| {
            draw(buffer.pixels(), buffer.stride);
            try presenter.present(buffer, .{ .damage = &.{changed}, .scale = 2 });
        }
    }
    _ = try conn.dispatch();
}
```

- `BufferPool.acquire` hands out a buffer the compositor is not using, or
  null when none are free at the pool-wide `Options.max_buffers` limit
  (default three). Resizing destroys free buffers of the old shape. Old
  buffers still in use count against the limit until released by the
  compositor or cancelled by the caller. Retry acquisition after either.
  Allow at least two slots if the compositor holds a buffer until replaced.
- `Presenter.present` attaches, sets the buffer scale when it changes,
  damages with `damage_buffer` (or `damage` in surface coordinates before
  `wl_surface` version 4), commits, and flushes. `ready` is false until the
  compositor answers the frame callback, and `on_frame` is called when it
  does.
- Formats are DRM fourcc codes, as `present.Format`, the same values
  whether a buffer is in shared memory or a dma-buf.

### dma-buf and explicit sync

A GPU renderer that exports its images hands them to the compositor with no
copy through the same `acquire` and `present`. It needs two more protocols in
the bindings, passed to `addProtocols` in `extra`:
`stable/linux-dmabuf/linux-dmabuf-v1.xml` and
`staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml`, under the
`wayland-protocols` lazy path. Without them `present` still compiles, and
`present.has_dmabuf` and `present.has_syncobj` are false.

- `present.Dmabuf` takes over a bound `zwp_linux_dmabuf_v1`. From version 4
  it reads the default feedback: the main device, the format table, and the
  tranches of format and modifier pairs in the compositor's order of
  preference. `modifiers(gpa, format)` gives them in that order, in a slice
  the caller owns. At version 3 it reads the `modifier` events instead, and
  `mainDevice()` is null, because such a compositor never says.
- `present.Feedback` holds one answer: `feedback()` is the default one, and
  `surfaceFeedback` makes one surface's own. A new batch mid-session
  replaces the old one whole, sets `changed`, and calls `on_change`.
- `BufferPool.createDmabuf` takes a `Dmabuf.BufferAllocator`: `allocate` is
  offered the compositor's modifiers for the format and returns up to four
  planes, and `free` gets its handle back when the pool retires the buffer.
  The pool builds the `wl_buffer` with `zwp_linux_buffer_params_v1`'s
  asynchronous `create`, so a refusal is `error.BufferCreationFailed` rather
  than a protocol error. The plane descriptors stay the allocator's: sent
  and flushed before `acquire` returns, never closed by the pool.
- `present.Syncobj` imports DRM syncobj timelines, and
  `Presenter.enableExplicitSync` turns explicit sync on for a surface. From
  then on every `present` needs `.sync`, an acquire and a release point,
  and only a dma-buf may be presented — the protocol would end the
  connection over either, so `present` refuses first. The compositor no
  longer promises `wl_buffer.release` then, and the consumer calls
  `BufferPool.released` once the release point has signalled.

### Where the protocol XML comes from

The Zig build system fetches it. The `wayland` and `wayland-protocols`
release tarballs are dependencies in `build.zig.zon`, pinned by hash like any
other package, so nothing is read from the system and the build is the same
everywhere. A consumer reaches them through two named lazy paths:
`wayland-core`, the directory holding `wayland.xml`, and `wayland-protocols`,
the root of that release. A protocol file of the consumer's own is any
`LazyPath`.

## Design

**The protocol has no socket I/O in it.** `protocol.Session` decodes input
and queues requests. The Linux connection supplies narrow descriptor
operations; socketless fixtures use synthetic descriptors. Production
callers borrow `Requests` rather than the session's internal state.

**Connection and descriptor ownership are explicit.** A stable `Domain` and
`Owner` admit one live connection occurrence per owner. Generated FD
requests take `SendFd`: `.duplicate` borrows the original only during
admission, `.move` transfers an exclusively owned slot on successful
admission and clears it to -1, and `.fixture` is socketless-only.
Queued live references belong to the connection until transfer or teardown.
A received descriptor belongs to the listener that accepts it; abandoned
or discarded descriptors are closed by the wire owner.

**Ids are not reused early.** An object the client destroys stays a zombie
until the compositor confirms with `delete_id`, so that events already on
their way to it are recognized and dropped rather than delivered to whatever
took the id next. A listener lives in the object's exact stamped occurrence. Selected one-new-id late events have explicit bounded retirement policy, independent of generic zombie behavior.

**The input is hostile.** Every length the compositor sends is checked
against what arrived before it is used; a server id out of sequence is
refused rather than allocated up to; a malformed message fails the session
with an error, never a panic.

**The standard library's `sendmsg` cannot be used.** `std.Io.net` can carry
ancillary data, but always names a destination address, and Linux refuses one
on a connected stream socket with `EISCONN`. The Linux client owns socket admission and one-attempt nonblocking
`sendmsg(2)` / `recvmsg(2)`; the caller owns readiness, deadlines and cancellation.

**libwayland's limits are kept.** A message is at most 4096 bytes, and one
`sendmsg` carries at most 28 descriptors, split at a message boundary when
more are queued, because a compositor built on libwayland accepts no more.

## Testing

```console
$ zig build test
$ ./tools/headless.sh
```

`zig build test` runs the modules' own tests and the suites beside them:

- `tests/bindings.zig` drives the generated core and `xdg-shell` bindings
  through a session with no socket, checking requests as the bytes they
  become.
- `tests/client.zig` plays the compositor at the other end of a socketpair:
  globals, a round trip, descriptors in both directions — including more than
  one `sendmsg` carries — protocol errors, and a compositor that goes away.
  The client suite runs with and without libc.
- `tests/present.zig` does the same for presentation: formats, the pixels
  the compositor maps, buffers held and released, resizing, damage and
  scale, and frame pacing.
- `tests/dmabuf.zig`: linux-dmabuf feedback read from a real format table
  and replaced mid-session, the version 3 fallback, the params requests
  byte for byte down to the modifier's split and the plane order, a refused
  buffer, and the rules of explicit sync.
- The generated bindings themselves, for the default set and for every
  protocol in the wayland-protocols release at once — the real test of the
  scanner.
- The documentation server in `tools/docs_server.zig`.

`present`'s own tests run twice, built against bindings with and without
linux-dmabuf and linux-drm-syncobj, so that neither configuration can stop
compiling unnoticed.

Zig analyses only what is referenced, so a binding nobody calls could fail
to compile unnoticed. Every generated file therefore ends with a test that
walks all of its declarations, and it runs whenever the bindings are a test's
root module. A consumer gets the same check for the protocols it generated:

```zig
const protocols_test = b.addTest(.{ .root_module = protocols });
test_step.dependOn(&b.addRunArtifact(protocols_test).step);
```

`tools/headless.sh` runs the examples against a headless weston, from the
devshell — the window for ten frames — so that the client meets a real
compositor without a display. Where `/dev/udmabuf` and a render node are
available it runs the dma-buf example under weston's GL renderer as well,
and then with explicit sync under a headless sway on GLES, which offers
`wp_linux_drm_syncobj_manager_v1` where headless weston does not: sixty
frames from two buffers, which only works if the compositor signals the
release points. Each of those stages says so when it is skipped, as it is on
a runner with no GPU.

## Documentation

```console
$ zig build docs         # into zig-out/docs
$ zig build docs-serve   # and read it at http://127.0.0.1:8000
```

It has to be served rather than opened: the viewer fetches its sources and its
WebAssembly at runtime, which a browser refuses to do from a `file://` page.

## Repository

The canonical maintained fork is
[LaurenceGuws/zig-wayland-native](https://github.com/LaurenceGuws/zig-wayland-native).
The original upstream is Jeffrey C. Ollie's
[zig-wayland-native](https://git.jcollie.dev/jeff/zig-wayland-native).
The upstream lineage and license remain intact.

```console
$ git clone https://github.com/LaurenceGuws/zig-wayland-native.git
```

The upstream mirror on [Tangled](https://tangled.org/jcollie.dev/zig-wayland-native)
and its original Radicle identity retain the upstream project, not this fork's local changes.

## License

MIT. The upstream notices and licensing metadata are retained.

[zxml]: https://git.jcollie.dev/jeff/zxml

## References cited

- The Linux man-pages project. *cmsg(3) — access ancillary
  data*. Linux manual pages. <https://man7.org/linux/man-pages/man3/cmsg.3.html>
- The Linux man-pages project. *memfd_create(2) — create an anonymous file*.
  Linux manual pages. <https://man7.org/linux/man-pages/man2/memfd_create.2.html>
- The Linux man-pages project. *recvmsg(2) — receive a message from a
  socket*. Linux manual pages. <https://man7.org/linux/man-pages/man2/recvmsg.2.html>
- The Linux man-pages project. *sendmsg(2) — send a message on a socket*.
  Linux manual pages. <https://man7.org/linux/man-pages/man2/sendmsg.2.html>
- The Linux man-pages project. *unix(7) — sockets for local interprocess
  communication*. Linux manual pages. <https://man7.org/linux/man-pages/man7/unix.7.html>
- The Linux kernel developers. *Buffer Sharing and Synchronization
  (dma-buf)*. The Linux Kernel documentation.
  <https://docs.kernel.org/driver-api/dma-buf.html>
- The Linux kernel developers. *drm.h*. Linux kernel source.
  <https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/include/uapi/drm/drm.h>
- The Linux kernel developers. *drm_fourcc.h*. Linux kernel source.
  <https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/include/uapi/drm/drm_fourcc.h>
- The Linux kernel developers. *udmabuf.h*. Linux kernel source.
  <https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/include/uapi/linux/udmabuf.h>
- Ollie, J. C. *zxml* [Computer software]. <https://git.jcollie.dev/jeff/zxml>
- The Wayland project. *The Wayland Protocol*. Wayland.
  <https://wayland.freedesktop.org/docs/book/>
- The Wayland project. *Wire Format*. In *The Wayland Protocol*.
  <https://wayland.freedesktop.org/docs/book/Protocol.html#wire-format>
- The Wayland project. *Wayland* (Version 1.26.0) [Computer software].
  freedesktop.org. <https://gitlab.freedesktop.org/wayland/wayland/-/releases/1.26.0/downloads/wayland-1.26.0.tar.xz>
- The Wayland project. *wayland-protocols* (Version 1.49) [Computer software].
  freedesktop.org. <https://gitlab.freedesktop.org/wayland/wayland-protocols/-/releases/1.49/downloads/wayland-protocols-1.49.tar.xz>
