const ZlockServer = @This();

const std = @import("std");
const builtin = @import("builtin");
const build_zig_zon = @import("build_zig_zon");
const Lock = @import("Lock.zig");
const net = std.Io.net;
const log = std.log;

// here the command-line argument parser is used in the server to parse
// incoming commands via tcp stream from clients like if they were using a CLI application.
const clap = @import("clap");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Cancelable = Io.Cancelable;
const Writer = Io.Writer;
const SplitIterator = std.mem.SplitIterator(u8, .sequence);
const IpAddress = net.IpAddress;
const Stream = net.Stream;
const Mutex = std.Io.Mutex;
const Timestamp = Io.Timestamp;

allocator: Allocator,
address: IpAddress,
locks: std.StringHashMap(Lock),
mutex: Mutex,

pub fn init(allocator: Allocator, address: IpAddress) ZlockServer {
    return .{
        .allocator = allocator,
        .address = address,
        .locks = std.StringHashMap(Lock).init(allocator),
        .mutex = .init,
    };
}

pub fn deinit(self: *ZlockServer, io: Io) void {
    self.cancelExpirationFutures(io);

    var iter = self.locks.iterator();
    while (iter.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
    }
    self.locks.deinit();
}

const command = enum {
    create,
    lock,
    trylock,
    unlock,
    version,
    help,
};

const clap_main_parsers = .{
    .command = clap.parsers.enumeration(command),
};
const clap_main_params = clap.parseParamsComptime(
    \\-h, --help   Display this help and exit.
    \\<command>
    \\
);

const response = enum {
    unknown_command,
    missing_lock_name,
    missing_expiration_milliseconds,
    created,
    granted,
    denied,
    unlocked,
    not_found,
    already_exists,
};

pub fn format(self: *const ZlockServer, writer: *Writer) Writer.Error!void {
    try writer.print("zlock server at {f} ({d} locks)", .{ self.address, self.locks.count() });
    try writer.flush();
}

pub fn logLocks(self: *const ZlockServer, io: Io) !void {
    const now = Timestamp.now(io, .real);
    log.info("-------------------- LOCKS --------------------", .{});
    var iter = self.locks.iterator();

    while (iter.next()) |lock| {
        log.info("- {f} name={s} (expires in {d} seconds)", .{
            lock.value_ptr,
            lock.key_ptr.*,
            now.durationTo(lock.value_ptr.expiration).toSeconds(),
        });
    }

    log.info("-----------------------------------------------", .{});
}

fn lockExpirationHandler(
    self: *ZlockServer,
    allocator: Allocator,
    io: Io,
    lock_name: []const u8,
    generation: u64,
    expiration: Timestamp,
) void {
    defer allocator.free(lock_name);

    while (true) {
        const now = Timestamp.now(io, .real);
        const remaining = now.durationTo(expiration);
        if (remaining.nanoseconds <= 0) break;
        io.sleep(remaining, .real) catch |err| switch (err) {
            error.Canceled => return,
        };
    }

    self.mutex.lock(io) catch |err| switch (err) {
        error.Canceled => return,
    };
    defer self.mutex.unlock(io);

    const lock = self.locks.getPtr(lock_name) orelse return;
    // A stale timer must not release a later lease of the same lock.
    if (lock.state == .locked and
        lock.expiration_generation == generation and
        lock.isExpired(Timestamp.now(io, .real)))
    {
        log.info("Lock {s} expired", .{lock_name});
        lock.unlock();
    }
}

pub fn start(self: *ZlockServer, io: Io) !void {
    var group = Io.Group.init;
    defer group.cancel(io);

    var server = try self.address.listen(io, .{});
    log.info("Initialized server with address {f}.", .{self.address});
    defer server.deinit(io);

    while (true) {
        const connection = try server.accept(io);
        try group.concurrent(io, handleConnection, .{ self, self.allocator, io, connection });
    }
}

// raw text protocol sketch for testing (TODO: make a proper http server...)
// can be easily tested with netcat like so:
// >> "create ExampleLockName" | ncat localhost 1998
// >> "trylock ExampleLockName 10000" | ncat localhost 1998
pub fn handleConnection(self: *ZlockServer, allocator: Allocator, io: Io, connection: Stream) Cancelable!void {
    defer connection.close(io);

    var r_buff: [1024]u8 = undefined;
    var reader = connection.reader(io, &r_buff);

    var w_buff: [1024]u8 = undefined;
    var writer = connection.writer(io, &w_buff);

    const msg = reader.interface.takeDelimiterExclusive('\n') catch |err| {
        return switch (err) {
            error.EndOfStream => log.err("EndOfStream: {f}", .{connection.socket.address}),
            error.StreamTooLong => log.err("StreamTooLong: {f}", .{connection.socket.address}),
            error.ReadFailed => log.err("ReadFailed: {f}", .{connection.socket.address}),
            //error.ConnectionResetByPeer => log.err("ConnectionResetByPeer: {f}", .{connection.socket.address}),
        };
    };
    const trimmed_msg = std.mem.trim(u8, msg, "\r\n");

    log.info("Received \"{s}\" from {f}", .{ trimmed_msg, connection.socket.address });

    // here parse received message with clap like for a CLI application
    var iter = std.mem.splitSequence(u8, trimmed_msg, " ");

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &clap_main_params, clap_main_parsers, &iter, .{
        .diagnostic = &diag,
        .allocator = allocator,
        .terminating_positional = 0,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch return Cancelable.Canceled;
        log.err("unknown command from {f}", .{connection.socket.address});
        writer.interface.print("{s}\n", .{@tagName(response.unknown_command)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    defer res.deinit();

    if (res.positionals.len == 0) {
        try commandHelp(io, connection);
    }

    const cmd = res.positionals[0] orelse return commandHelp(io, connection);

    try self.mutex.lock(io);
    var mutex_locked = true;
    defer {
        if (mutex_locked) self.mutex.unlock(io);
    }

    switch (cmd) {
        .create => try self.commandCreate(allocator, io, &iter, connection),
        .trylock => try self.commandTrylock(allocator, io, &mutex_locked, &iter, connection),
        .lock => try self.commandLock(allocator, io, &mutex_locked, &iter, connection),
        .unlock => try self.commandUnlock(allocator, io, &mutex_locked, &iter, connection),
        .version => try commandVersion(io, connection),
        .help => try commandHelp(io, connection),
    }

    //log.info("Closed the connection to {f}. Current server state: {f}", .{ connection.socket.address, self });
    try self.logLocks(io);
}

fn startLockExpiration(
    self: *ZlockServer,
    io: Io,
    lock_name: []const u8,
    lock: *Lock,
    duration: Io.Duration,
) Cancelable!void {
    const expiration = Timestamp.now(io, .real).addDuration(duration);
    const generation = lock.lock(expiration);
    const owned_name = self.allocator.dupe(u8, lock_name) catch {
        lock.unlock();
        log.err("Failed to allocate expiration timer name for lock {s}", .{lock_name});
        return Cancelable.Canceled;
    };

    lock.expiration_future = io.concurrent(lockExpirationHandler, .{
        self,
        self.allocator,
        io,
        owned_name,
        generation,
        expiration,
    }) catch |err| {
        self.allocator.free(owned_name);
        lock.unlock();
        log.err("Failed to schedule expiration timer for lock {s}: {}", .{ lock_name, err });
        return Cancelable.Canceled;
    };
}

fn cancelExpirationFuture(self: *ZlockServer, io: Io, mutex_locked: *bool, future: *Io.Future(void)) Cancelable!void {
    // Future.cancel waits for completion; release the mutex so the timer can finish.
    self.mutex.unlock(io);
    mutex_locked.* = false;
    future.cancel(io);
    try self.mutex.lock(io);
    mutex_locked.* = true;
}

fn cancelExpirationFutures(self: *ZlockServer, io: Io) void {
    const previous_cancel_protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous_cancel_protection);

    while (true) {
        self.mutex.lock(io) catch unreachable;

        var future: ?Io.Future(void) = null;
        var iter = self.locks.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.expiration_future) |pending| {
                future = pending;
                entry.value_ptr.expiration_future = null;
                break;
            }
        }

        self.mutex.unlock(io);
        if (future) |*pending| {
            pending.cancel(io);
        } else {
            return;
        }
    }
}

fn commandCreate(self: *ZlockServer, allocator: Allocator, io: Io, args: *SplitIterator, connection: Stream) Cancelable!void {
    var w_buff: [1024]u8 = undefined;
    var writer = connection.writer(io, &w_buff);

    const clap_params = comptime clap.parseParamsComptime(
        \\<str>               Lock name.
    );

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &clap_params, clap.parsers.default, args, .{
        .diagnostic = &diag,
        .allocator = allocator,
        .terminating_positional = 0,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    defer res.deinit();

    const lock_name = res.positionals[0] orelse {
        log.info("missing lock name from {f}", .{connection.socket.address});
        writer.interface.print("{s}\n", .{@tagName(response.missing_lock_name)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };

    if (self.locks.contains(lock_name)) {
        log.info("lock {s} already exists, denying create from {f}", .{ lock_name, connection.socket.address });
        writer.interface.print("{s}\n", .{@tagName(response.already_exists)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
    } else {
        const new_lock: Lock = .init(std.hash.Adler32.hash(lock_name), .zero);
        const owned_lock_name = self.allocator.dupe(u8, lock_name) catch return Cancelable.Canceled;
        self.locks.put(owned_lock_name, new_lock) catch {
            self.allocator.free(owned_lock_name);
            return Cancelable.Canceled;
        };
        writer.interface.print("{s}\n", .{@tagName(response.created)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
    }
}

fn commandTrylock(self: *ZlockServer, allocator: Allocator, io: Io, mutex_locked: *bool, args: *SplitIterator, connection: Stream) Cancelable!void {
    var w_buff: [1024]u8 = undefined;
    var writer = connection.writer(io, &w_buff);

    const clap_params = comptime clap.parseParamsComptime(
        \\<str> Lock name.
        \\<str> Expiration milliseconds.
    );

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &clap_params, clap.parsers.default, args, .{
        .diagnostic = &diag,
        .allocator = allocator,
        .terminating_positional = 1,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    defer res.deinit();

    const lock_name = res.positionals[0] orelse {
        log.info("missing lock name from {f}", .{connection.socket.address});
        writer.interface.print("{s}\n", .{@tagName(response.missing_lock_name)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };

    const expiration_arg = res.positionals[1] orelse {
        log.info("missing expiration milliseconds from {f}", .{connection.socket.address});
        writer.interface.print("{s}\n", .{@tagName(response.missing_expiration_milliseconds)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    const expiration_ms = std.fmt.parseInt(i64, expiration_arg, 10) catch {
        log.info("invalid expiration '{s}' from {f}", .{ expiration_arg, connection.socket.address });
        return Cancelable.Canceled;
    };

    var lock = self.locks.getPtr(lock_name) orelse {
        writer.interface.print("{s}\n", .{@tagName(response.not_found)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };

    if (lock.state == .unlocked) {
        if (lock.expiration_future) |previous| {
            var future = previous;
            lock.expiration_future = null;
            try self.cancelExpirationFuture(io, mutex_locked, &future);
            lock = self.locks.getPtr(lock_name) orelse {
                writer.interface.print("{s}\n", .{@tagName(response.not_found)}) catch return Cancelable.Canceled;
                writer.interface.flush() catch return Cancelable.Canceled;
                return Cancelable.Canceled;
            };
        }

        if (lock.state == .unlocked) {
            try self.startLockExpiration(io, lock_name, lock, .fromMilliseconds(expiration_ms));
            writer.interface.print("{s}\n", .{@tagName(response.granted)}) catch return Cancelable.Canceled;
            writer.interface.flush() catch return Cancelable.Canceled;
        } else {
            writer.interface.print("{s}\n", .{@tagName(response.denied)}) catch return Cancelable.Canceled;
            writer.interface.flush() catch return Cancelable.Canceled;
        }
    } else {
        log.info("lock {s} is already held, denying lock from {f}", .{ lock_name, connection.socket.address });

        writer.interface.print("{s}\n", .{@tagName(response.denied)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
    }
}

fn commandLock(self: *ZlockServer, allocator: Allocator, io: Io, mutex_locked: *bool, args: *SplitIterator, connection: Stream) Cancelable!void {
    var w_buff: [1024]u8 = undefined;
    var writer = connection.writer(io, &w_buff);

    const clap_params = comptime clap.parseParamsComptime(
        \\<str> Lock name.
        \\<str> Expiration milliseconds.
    );

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &clap_params, clap.parsers.default, args, .{
        .diagnostic = &diag,
        .allocator = allocator,
        .terminating_positional = 1,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    defer res.deinit();

    const lock_name = res.positionals[0] orelse {
        log.info("missing lock name from {f}", .{connection.socket.address});
        writer.interface.print("{s}\n", .{@tagName(response.missing_lock_name)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };

    const expiration_arg = res.positionals[1] orelse {
        log.info("missing expiration milliseconds from {f}", .{connection.socket.address});
        writer.interface.print("{s}\n", .{@tagName(response.missing_expiration_milliseconds)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    const expiration_ms = std.fmt.parseInt(i64, expiration_arg, 10) catch {
        log.info("invalid expiration '{s}' from {f}", .{ expiration_arg, connection.socket.address });
        return Cancelable.Canceled;
    };

    var lock = self.locks.getPtr(lock_name) orelse {
        writer.interface.print("{s} -> {s}\n", .{ lock_name, @tagName(response.not_found) }) catch return Io.Cancelable.Canceled;
        writer.interface.flush() catch return Io.Cancelable.Canceled;
        return Io.Cancelable.Canceled;
    };

    while (true) {
        if (lock.state == .locked) {
            self.mutex.unlock(io);
            mutex_locked.* = false;
            try io.sleep(.fromMilliseconds(100), .real);
            try self.mutex.lock(io);
            mutex_locked.* = true;
        } else if (lock.expiration_future) |previous| {
            var future = previous;
            lock.expiration_future = null;
            try self.cancelExpirationFuture(io, mutex_locked, &future);
        } else {
            break;
        }

        // Re-resolve after releasing the mutex because the map may have resized.
        lock = self.locks.getPtr(lock_name) orelse {
            writer.interface.print("{s}\n", .{@tagName(response.not_found)}) catch return Io.Cancelable.Canceled;
            writer.interface.flush() catch return Io.Cancelable.Canceled;
            return Io.Cancelable.Canceled;
        };
    }

    try self.startLockExpiration(io, lock_name, lock, .fromMilliseconds(expiration_ms));
    writer.interface.print("{s}\n", .{@tagName(response.granted)}) catch return Io.Cancelable.Canceled;
    writer.interface.flush() catch return Io.Cancelable.Canceled;
}

fn commandUnlock(self: *ZlockServer, allocator: Allocator, io: Io, mutex_locked: *bool, args: *SplitIterator, connection: Stream) Cancelable!void {
    var w_buff: [1024]u8 = undefined;
    var writer = connection.writer(io, &w_buff);

    const clap_params = comptime clap.parseParamsComptime(
        \\<str> Lock name.
    );

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &clap_params, clap.parsers.default, args, .{
        .diagnostic = &diag,
        .allocator = allocator,
        .terminating_positional = 0,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    defer res.deinit();

    const lock_name = res.positionals[0] orelse {
        log.info("missing lock name from {f}", .{connection.socket.address});
        writer.interface.print("{s}\n", .{@tagName(response.missing_lock_name)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };
    log.debug("lock_name={s} len={d}", .{ lock_name, lock_name.len });

    const lock = self.locks.getPtr(lock_name) orelse {
        writer.interface.print("{s}\n", .{@tagName(response.not_found)}) catch return Cancelable.Canceled;
        writer.interface.flush() catch return Cancelable.Canceled;
        return Cancelable.Canceled;
    };

    lock.unlock();
    if (lock.expiration_future) |previous| {
        var future = previous;
        lock.expiration_future = null;
        try self.cancelExpirationFuture(io, mutex_locked, &future);
    }

    writer.interface.print("{s}\n", .{@tagName(response.unlocked)}) catch return Cancelable.Canceled;
    writer.interface.flush() catch return Cancelable.Canceled;
}

fn commandVersion(io: Io, connection: Stream) Cancelable!void {
    var w_buff: [1024]u8 = undefined;
    var writer = connection.writer(io, &w_buff);

    writer.interface.print("{s}\n", .{build_zig_zon.version}) catch return Cancelable.Canceled;
    writer.interface.flush() catch return Cancelable.Canceled;
}

fn commandHelp(io: Io, connection: Stream) Cancelable!void {
    var w_buff: [1024]u8 = undefined;
    var writer = connection.writer(io, &w_buff);

    const help_message =
        \\ Available commands:
        \\ - create <name>: creates a new lock, name is hashed to create a lock ID
        \\ - lock <name> <expiration_ms>: blocking
        \\ - trylock <name> <expiration_ms>: non-blocking
        \\ - unlock <name>
        \\ - version
        \\ - help
    ;

    writer.interface.print("{s}\n", .{help_message}) catch return Cancelable.Canceled;
    writer.interface.flush() catch return Cancelable.Canceled;
}

test "test StringHashMap in zig" {
    var map = std.StringHashMap(u32).init(std.testing.allocator);
    defer map.deinit();

    try map.put("abc", 1998);
    log.warn("map.count()={d}", .{map.count()});

    const value = map.get("abc") orelse return log.debug("not found", .{});
    log.warn("found abc = {d}", .{value});
}

test "unlock cancels its expiration task" {
    const io = std.testing.io;
    const address = try IpAddress.parseLiteral("[::1]:1998");
    var server = ZlockServer.init(std.testing.allocator, address);
    defer server.deinit(io);

    const lock_name = try server.allocator.dupe(u8, "cancel-test");
    try server.locks.put(lock_name, Lock.init(1, .zero));

    try server.mutex.lock(io);
    var mutex_locked = true;
    defer {
        if (mutex_locked) server.mutex.unlock(io);
    }

    const lock = server.locks.getPtr(lock_name).?;
    try server.startLockExpiration(io, lock_name, lock, .fromMilliseconds(60_000));
    lock.unlock();

    var future = lock.expiration_future.?;
    lock.expiration_future = null;
    try server.cancelExpirationFuture(io, &mutex_locked, &future);

    try std.testing.expectEqual(Lock.State.unlocked, lock.state);
    try std.testing.expect(lock.expiration_future == null);
}
