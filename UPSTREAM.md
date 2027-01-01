# Shared zig-wayland-native fork

Original package snapshot: `https://tangled.org/jcollie.dev/zig-wayland-native` at commit
`3348c3af77a09ea1352dc4d71647148a7c2ae5aa`.
Zig package hash: `wayland-0.2.0-cZMvVGnTBADxBjZ0pQy87Y0G28tXppXkOJTlLz75qxH7`.

Originally imported from the verified package snapshot used by Snowman. Preserve
upstream MIT notices, package inputs and source. The initial Wayspot import changed
six raw Linux syscall error checks in `src/client/Connection.zig`,
`src/present/BufferPool.zig` and `src/present/Feedback.zig`: use `linux.errno`
instead of `std.posix.errno`. Zig 0.17 selects libc's errno convention for
`std.posix` in a libc-linked executable. The raw syscall error representation
is not the libc convention, so this is required for Wayspot's linked process.

The fork’s comparison base, upstream `f94b84e52651949417f1c3cc150a03dd6efc7471`, independently fixes raw Linux errno handling and adds a libc-linked test. This fork starts from that upstream revision, incorporating the complete reviewed Wattle transport changes from Wattle d59b58915840ff17e19f38f7b770071d2c6b5a4d. Preserve upstream history, notices, and tests. The Wattle additions retain their existing MIT copyright notices in LICENSES/MIT.txt. Keep consumer dependency pins immutable; do not modify Zig's package cache or depend on sibling checkouts.

The fork also carries changes for domain, connection and
descriptor ownership, bounded readiness and cancellation, callback identity
and protocol admission. Use the checked-in tree and its Git history to review
the complete local changes against the upstream revision above. Before an
update, run `zig build test` here. It exercises both server binding sets and
the client with and without libc. See the [test graph](build.zig) and
[contribution checks](CONTRIBUTING.md#before-sending-a-change).

Wattle distribution integration marks the three external scanner inputs lazy
without changing their URLs, hashes or versions. Zig 0.17 traverses nested
path dependencies even when the parent selection is lazy; deferring these
actual remote inputs avoids acquiring Wayland sources for render/image-only
consumers. The build requests them only when its build is configured.
No runtime or generated protocol metadata change.


R6 Platform integration adds explicit native late-child retirement:
a caller may retire a client-created parent with one admitted
single-new-id event and argument-free child destructor policy.
The session owns that exact policy until ordered parent delete_id,
with lazy bounded storage rather than extra per-object metadata.
A late introduced independent child receives its real destructor
without retaining application callback context. Refusal poisons the
session. Ordinary zombie semantics are unchanged for unselected
objects. The motivating core case is wl_data_device.release followed
by an in-flight wl_data_device.data_offer; the offer is independent
of the device. See Session tests and the distribution Zoo wire proof.

Clipboard selection uses an explicit one-frame pull on its dedicated
connection. Internal display and discarded object frames still count against
the caller's budget. Listener dispatch retains its existing drain behavior.
