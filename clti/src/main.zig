const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("readline/readline.h");
});
const std = @import("std");
const NonBlockingBufferWriter = @import("common").NonBlockingBufferWriter;

const Packet = enum(u32) {
    breakpoint = 0,
};

var running = true;

var writer: std.io.AnyWriter = undefined;

pub fn main() !void {
    var general_purpose_allocator = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = general_purpose_allocator.deinit();
    const allocator = general_purpose_allocator.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        std.process.exit(1);
    }

    const port = std.fmt.parseUnsigned(u16, args[2], 10) catch {
        std.debug.print("port is not a number\n", .{});
        std.process.exit(1);
    };

    const address = std.net.Address.resolveIp(args[1], port) catch {
        std.debug.print("ip address not valid\n", .{});
        std.process.exit(1);
    };

    const sock_flags = std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
    const sockfd = try std.posix.socket(address.any.family, sock_flags, std.posix.IPPROTO.TCP);
    errdefer std.posix.close(sockfd);

    std.posix.connect(sockfd, &address.any, address.getOsSockLen()) catch |err| switch (err) {
        error.WouldBlock => {}, // this error is expected
        else => |e| return e,
    };

    const stream = std.net.Stream{ .handle = sockfd };
    defer stream.close();
    const debugReader = stream.reader();

    // 1 MB write buffer for non-blocking I/O
    var writeBufferStream = try NonBlockingBufferWriter.init(allocator, 1024 * 1024, stream.handle);
    defer writeBufferStream.deinit(allocator);
    writer = writeBufferStream.writer().any();

    const epfd = try std.posix.epoll_create1(std.posix.SOCK.CLOEXEC);
    var stdin_event: std.os.linux.epoll_event = .{ .events = std.os.linux.EPOLL.IN, .data = .{ .fd = std.posix.STDIN_FILENO } };
    try std.posix.epoll_ctl(epfd, std.os.linux.EPOLL.CTL_ADD, std.posix.STDIN_FILENO, &stdin_event);

    var debug_event: std.os.linux.epoll_event = .{ .events = std.os.linux.EPOLL.OUT | std.os.linux.EPOLL.IN | std.os.linux.EPOLL.ET, .data = .{ .fd = stream.handle } };
    try std.posix.epoll_ctl(epfd, std.os.linux.EPOLL.CTL_ADD, stream.handle, &debug_event);

    c.rl_callback_handler_install("> ", cb_linehandler);

    var events: [10]std.os.linux.epoll_event = undefined;
    while (running) {
        const event_count = std.posix.epoll_wait(epfd, &events, -1);
        var i: usize = 0;
        while (i < event_count) : (i += 1) {
            if (events[i].data.fd == std.posix.STDIN_FILENO) {
                c.rl_callback_read_char();
            } else if (events[i].data.fd == stream.handle) {
                if (events[i].events & std.os.linux.EPOLL.ERR != 0) {
                    teardown();
                    std.log.err("Socket error", .{});
                    return;
                }
                if (events[i].events & std.os.linux.EPOLL.OUT != 0) {
                    try writeBufferStream.set_writable();
                }
                if (events[i].events & std.os.linux.EPOLL.IN != 0) {
                    while (true) {
                        var buf: [1]u8 = undefined;
                        const bs = debugReader.read(&buf);
                        if (bs) |a| {
                            if (a == 1) {
                                std.debug.print("{c}", .{buf[0]});
                            } else {
                                break;
                            }
                        } else |err| switch (err) {
                            error.WouldBlock => break,
                            else => |e| return e,
                        }
                    }
                    _ = c.rl_reset_line_state();
                }
            }
        }
    }
}

fn teardown() void {
    c.rl_callback_handler_remove();
    running = false;
}

fn cb_linehandler(lineNullTerm: ?[*:0]u8) callconv(.C) void {
    if (lineNullTerm == null or c.strcmp(lineNullTerm, "exit") == 0) {
        teardown();
        return;
    }
    cb_linehandler0(std.mem.span(lineNullTerm.?)) catch |err| {
        teardown();
        // NoSpaceLeft = write buffer filled up, best response is to crash for now
        std.log.err("{s}", .{@errorName(err)});
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpStackTrace(trace.*);
        }
    };
}
fn cb_linehandler0(line: []u8) !void {
    const space = std.mem.indexOfScalar(u8, line, ' ');
    if (space == null or std.math.cast(u32, line.len) == null) {
        std.debug.print("? no space\n", .{});
        return;
    }
    const command = line[0..space.?];
    if (std.mem.eql(u8, command, "b") or std.mem.eql(u8, command, "breakpoint")) {
        const command_args = line[space.? + 1 ..];
        const colon = std.mem.indexOfScalar(u8, command_args, ':');
        if (colon == null) {
            std.debug.print("? no colon\n", .{});
            return;
        }

        const class = command_args[0..colon.?];
        var class_line: []u8 = undefined;
        const timesSpace = std.mem.indexOfScalar(u8, command_args, ' ');
        if (timesSpace != null) {
            class_line = command_args[colon.? + 1 .. timesSpace.?];
        } else {
            class_line = command_args[colon.? + 1 ..];
        }
        const line_num = std.fmt.parseUnsigned(u32, class_line, 10) catch {
            std.debug.print("? no line num\n", .{});
            return;
        };

        var times: u32 = 1;
        if (timesSpace != null) {
            times = std.fmt.parseUnsigned(u32, command_args[timesSpace.? + 1 ..], 10) catch {
                std.debug.print("? parse error\n", .{});
                return;
            };
            if (times < 1) {
                std.debug.print("? times must be at least 1\n", .{});
                return;
            }
        }

        try writer.writeInt(u32, @intFromEnum(Packet.breakpoint), .big);
        try writer.writeInt(u32, 4 + @as(u32, @intCast(class.len)) + 4 + 4, .big);
        try writer.writeInt(u32, @as(u32, @intCast(class.len)), .big);
        try writer.writeAll(class);
        try writer.writeInt(u32, line_num, .big);
        try writer.writeInt(u32, times, .big);
    }
}
