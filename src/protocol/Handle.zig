//! Exact process-local object occurrence, independent of the wire ID.
const ObjectId = @import("wire.zig").ObjectId;
id: ObjectId,
stamp: u64,
