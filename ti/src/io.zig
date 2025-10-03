const std = @import("std");

const c = @cImport({
    @cInclude("jvmti.h");
});

const Packet = enum(u32) {
    breakpoint = 0,
};

const DebugStateTag = enum {
    loading,
    allocating,
};

const DebugState = struct {
    stream: std.net.Stream,
    contents: DebugContents,
    lock: *std.Thread.RwLock,
};

const LoadingContents = struct {
    header_buf: [8]u8 = undefined,
    header_pos: u8 = 0,
};

const AllocatingContents = struct {
    id: u32,
    index: u32,
    array: []u8,
};

pub const IOStart = struct {
    read_pipe_fd: usize,
    lock: *std.Thread.RwLock,
    class_map: *std.StringHashMap(c.jclass),
    breakpoint_times: *std.AutoArrayHashMap(BreakpointTimes, u32),
};

pub const BreakpointTimes = struct {
    method: c.jmethodID,
    location: c.jlocation,
};

const DebugContents = union(DebugStateTag) {
    loading: LoadingContents,
    allocating: AllocatingContents,
};

pub fn start(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, arg: ?*anyopaque) callconv(.C) void {
    while (true) {
        start0(jvmti, env, arg) catch |err| {
            std.debug.print("io.start ERROR: {s}\n", .{@errorName(err)});
            if (@errorReturnTrace()) |trace| {
                std.debug.dumpStackTrace(trace.*);
            }
        };
    }
}
fn start0(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, arg: ?*anyopaque) !void {
    const allocator = std.heap.c_allocator;

    const io_args: *IOStart = @ptrCast(@alignCast(arg.?));
    defer allocator.destroy(io_args);

    const read_pipe_fd: usize = io_args.read_pipe_fd;
    var pipe = std.net.Stream{ .handle = @intCast(read_pipe_fd) };

    const addr = std.net.Address.initIp4(.{ 0, 0, 0, 0 }, 5004);
    const sock_flags = std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK;
    const sockfd = try std.posix.socket(addr.any.family, sock_flags, std.posix.IPPROTO.TCP);
    defer std.posix.close(sockfd);

    var flags = try std.posix.fcntl(sockfd, std.posix.F.GETFL, 0);
    flags |= @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    _ = try std.posix.fcntl(sockfd, std.posix.F.SETFL, flags);

    try std.posix.setsockopt(
        sockfd,
        std.posix.SOL.SOCKET,
        std.posix.SO.REUSEADDR,
        &std.mem.toBytes(@as(c_int, 1)),
    );

    const socklen = addr.getOsSockLen();
    try std.posix.bind(sockfd, &addr.any, socklen);
    try std.posix.listen(sockfd, 128);

    const epfd = try std.posix.epoll_create1(std.posix.SOCK.CLOEXEC);
    var debugger_in: std.os.linux.epoll_event = .{ .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.ET, .data = .{ .fd = sockfd } };
    try std.posix.epoll_ctl(epfd, std.os.linux.EPOLL.CTL_ADD, sockfd, &debugger_in);

    var pipe_in: std.os.linux.epoll_event = .{ .events = std.os.linux.EPOLL.IN, .data = .{ .fd = pipe.handle } };
    try std.posix.epoll_ctl(epfd, std.os.linux.EPOLL.CTL_ADD, pipe.handle, &pipe_in);

    var debug_state: ?DebugState = null;

    var events: [10]std.os.linux.epoll_event = undefined;
    while (true) {
        const event_count = std.posix.epoll_wait(epfd, &events, -1);
        var i: usize = 0;
        events: while (i < event_count) : (i += 1) {
            if (events[i].data.fd == sockfd) {
                var accepted_addr: std.net.Address = undefined;
                var adr_len: std.posix.socklen_t = @sizeOf(std.net.Address);
                const debugger_in_fd = std.posix.accept(sockfd, &accepted_addr.any, &adr_len, std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK) catch |err| switch (err) {
                    error.WouldBlock => continue :events,
                    else => |e| return e,
                };
                debug_state = DebugState{ .stream = std.net.Stream{ .handle = debugger_in_fd }, .contents = .{ .loading = LoadingContents{} }, .lock = io_args.lock };
                var event: std.os.linux.epoll_event = .{ .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.ET | std.os.linux.EPOLL.RDHUP, .data = .{ .fd = debugger_in_fd } };
                try std.posix.epoll_ctl(epfd, std.os.linux.EPOLL.CTL_ADD, debugger_in_fd, &event);
            } else if (debug_state != null and events[i].data.fd == debug_state.?.stream.handle) {
                // TODO close JUST the connection on error instead of the entire socket
                try process_packets(jvmti, env, &(debug_state.?), io_args);
                if (events[i].events & std.os.linux.EPOLL.RDHUP != 0) {
                    if (debug_state.?.contents == DebugStateTag.allocating) {
                        _ = jvmti.?.*.*.Deallocate.?(jvmti, debug_state.?.contents.allocating.array.ptr);
                    }
                    std.debug.print("debugger closed connection\n", .{});
                    debug_state = null;
                }
            } else if (events[i].data.fd == pipe.handle) {
                var buf: [1]u8 = undefined;
                if (try pipe.read(&buf) > 0) {
                    if (debug_state != null) {
                        _ = try debug_state.?.stream.write(&buf);
                    }
                }
            }
        }
    }
}

fn process_packets(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, state: *DebugState, io_args: *IOStart) !void {
    event: while (true) {
        switch (state.*.contents) {
            DebugStateTag.loading => |*ls| {
                const bytes_read = state.*.stream.read(ls.header_buf[ls.header_pos..]) catch |err| switch (err) {
                    error.WouldBlock => break :event,
                    else => |e| return e,
                };
                std.debug.print("bytes read {d}\n", .{bytes_read});
                std.debug.print("buf {any}\n", .{ls.header_buf[ls.header_pos .. ls.header_pos + @as(usize, @intCast(bytes_read))]});
                if (ls.header_pos >= 8) @panic("dwq");
                ls.header_pos += @intCast(bytes_read);

                if (ls.header_pos < 8) {
                    break :event;
                }
                var ptr: ?[*]u8 = undefined;
                const size = std.mem.readInt(u32, ls.header_buf[4..8], .big);
                if (size >= 16 * 1024 * 1024) {
                    return error.PacketTooBig;
                }

                if (jvmti.?.*.*.Allocate.?(jvmti, size, &ptr) != 0) {
                    return error.CannotAllocate;
                }
                const id = std.mem.readInt(u32, ls.header_buf[0..4], .big);
                state.*.contents = .{ .allocating = AllocatingContents{ .id = id, .index = 0, .array = ptr.?[0..size] } };
            },
            DebugStateTag.allocating => |*as| {
                const bytes_read = state.*.stream.read(as.array[as.index..]) catch |err| switch (err) {
                    error.WouldBlock => break :event,
                    else => |e| return e,
                };
                as.index += @intCast(bytes_read);
                if (as.index < as.array.len) {
                    break :event;
                }

                handle_packet(jvmti.?, env.?, as.id, as.array, io_args) catch |err| {
                    std.debug.print("Ignoring invalid packet id={d}, size={d}, error: {any}\n", .{ as.id, as.array.len, err });
                };
                _ = jvmti.?.*.*.Deallocate.?(jvmti, as.array.ptr);
                state.*.contents = .{ .loading = LoadingContents{} };
            },
        }
    }
}

fn handle_packet(jvmti: *c.jvmtiEnv, env: *c.JNIEnv, id: u32, pkt: []u8, io_args: *IOStart) !void {
    switch (@as(Packet, @enumFromInt(id))) {
        Packet.breakpoint => try handle_breakpoint(jvmti, env, pkt, io_args),
    }
}

fn handle_breakpoint(jvmti: *c.jvmtiEnv, env: *c.JNIEnv, data: []u8, io_args: *IOStart) !void {
    _ = env;
    var buf = std.io.fixedBufferStream(data);
    const reader = buf.reader();

    const class_len = try reader.readInt(u32, .big);

    const class_name = data[buf.pos .. class_len + buf.pos];
    buf.pos += class_len;

    const line = try reader.readInt(u32, .big);

    const times = try reader.readInt(u32, .big);

    io_args.lock.lock();
    defer io_args.lock.unlock();

    const class: c.jclass = blk: {
        break :blk io_args.class_map.get(class_name) orelse return;
    };

    var method_count: c.jint = undefined;
    var methods: ?[*]c.jmethodID = undefined;
    const gcmerror = jvmti.*.*.GetClassMethods.?(jvmti, class, &method_count, &methods);
    if (gcmerror != 0) {
        std.debug.print("GetClassMethods {d}\n", .{gcmerror});
        return;
    }

    var method_index: usize = 0;
    blk: while (method_index < method_count) : (method_index += 1) {
        var entry_count: c.jint = undefined;
        var table: ?[*]c.jvmtiLineNumberEntry = undefined;
        const glnterr = jvmti.*.*.GetLineNumberTable.?(jvmti, methods.?[method_index], &entry_count, &table);
        if (glnterr != 0) {
            continue;
        }
        defer _ = jvmti.*.*.Deallocate.?(jvmti, @ptrCast(table));

        var index: usize = 0;
        while (index < entry_count) : (index += 1) {
            if (table.?[index].line_number == line) {
                const method = methods.?[method_index];
                const location = table.?[index].start_location;
                try io_args.breakpoint_times.put(.{ .method = method, .location = location }, times);
                std.debug.print("{d}: {d}={d}\n", .{ index, table.?[index].start_location, table.?[index].line_number });
                _ = jvmti.*.*.SetBreakpoint.?(jvmti, method, location);
                break :blk;
            }
        }
    }

    std.debug.print("class {s} {d}\n", .{ class_name, method_count });
}
