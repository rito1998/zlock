const Lock = @This();

const std = @import("std");
const testing = std.testing;

const Io = std.Io;
const Writer = Io.Writer;
const Timestamp = Io.Timestamp;

pub const State = enum {
    unlocked,
    locked,
};

id: u32,
state: State,
expiration: Timestamp,
expiration_generation: u64,
expiration_future: ?Io.Future(void),

pub fn init(id: u32, expiration: Timestamp) Lock {
    return .{
        .id = id,
        .state = .unlocked,
        .expiration = expiration,
        .expiration_generation = 0,
        .expiration_future = null,
    };
}

test init {
    var lk = Lock.init(std.hash.Adler32.hash("test-lock"), Timestamp.now(testing.io, .real).addDuration(.fromMilliseconds(1000)));
    try testing.expectEqual(lk.id, std.hash.Adler32.hash("test-lock"));
    _ = lk.lock(.zero);
    try testing.expectEqual(lk.state, .locked);
    lk.unlock();
    try testing.expectEqual(lk.state, .unlocked);
}

test "each lease has a new expiration generation" {
    var lk = Lock.init(std.hash.Adler32.hash("test-lock"), .zero);
    const first_generation = lk.lock(.zero);
    lk.unlock();
    const second_generation = lk.lock(.zero);

    try testing.expect(first_generation != second_generation);
}

pub fn format(self: *const Lock, writer: *Writer) Writer.Error!void {
    try writer.print("lock: id={d} state={s} expiration={d}", .{ self.id, switch (self.state) {
        .unlocked => "unlocked",
        .locked => "locked",
    }, self.expiration.toSeconds() });
    try writer.flush();
}

pub fn lock(self: *Lock, expiration: Timestamp) u64 {
    self.expiration_generation +%= 1;
    self.state = .locked;
    self.expiration = expiration;
    return self.expiration_generation;
}

pub fn unlock(self: *Lock) void {
    self.state = .unlocked;
}

pub fn isExpired(self: *const Lock, now: Timestamp) bool {
    return now.durationTo(self.expiration).nanoseconds < 0;
}
