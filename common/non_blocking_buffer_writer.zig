/// Used as a writer for non-blocking I/O.
/// When written to, it will write to the underlying stream if it would not block,
/// otherwise it will buffer the write until writing would not block.
/// You should the set_writable() function when writing would not block.
/// For example, this can be done with epoll_ctl(EPOLLOUT | EPOLLET)
const std = @import("std");

writable: bool = false,
handle: std.posix.socket_t,
buffer: std.RingBuffer,

pub const WriteError = std.posix.WriteError || error{WriteBufferFilled};

pub const Writer = std.io.Writer(*NonBlockingBufferWriter, WriteError, write);

const NonBlockingBufferWriter = @This();

pub fn init(allocator: std.mem.Allocator, capacity: usize, handle: std.posix.socket_t) std.mem.Allocator.Error!NonBlockingBufferWriter {
    return NonBlockingBufferWriter{ .buffer = try std.RingBuffer.init(allocator, capacity), .handle = handle };
}

pub fn deinit(self: *NonBlockingBufferWriter, allocator: std.mem.Allocator) void {
    self.buffer.deinit(allocator);
    self.* = undefined;
}

pub fn writer(self: *NonBlockingBufferWriter) Writer {
    return .{ .context = self };
}

pub fn write(self: *NonBlockingBufferWriter, bytes: []const u8) WriteError!usize {
    var bytesBuf: []const u8 = undefined;
    if (self.writable) {
        const written = std.posix.write(self.handle, bytes);
        if (written) |count| {
            bytesBuf = bytes[count..];
        } else |err| switch (err) {
            error.WouldBlock => {
                self.writable = false;
                bytesBuf = bytes;
            },
            else => |e| return e,
        }
    }

    if (bytesBuf.len > 0) {
        self.buffer.writeSlice(bytesBuf) catch return error.WriteBufferFilled;
    }
    return bytes.len;
}

pub fn set_writable(self: *NonBlockingBufferWriter) std.posix.WriteError!void {
    const len = self.buffer.len();
    if (len > 0) {
        const slice = self.buffer.sliceAt(self.buffer.read_index, len);
        var written = std.posix.write(self.handle, slice.first) catch |err| switch (err) {
            error.WouldBlock => {
                self.writable = false;
                return;
            },
            else => |e| return e,
        };
        if (written == slice.first.len and slice.first.len < len) {
            written += std.posix.write(self.handle, slice.second) catch |err| switch (err) {
                error.WouldBlock => {
                    self.writable = false;
                    return;
                },
                else => |e| return e,
            };
        }
        self.buffer.read_index = self.buffer.mask2(self.buffer.read_index + written);
    }
    self.writable = true;
}

test "full" {
    var nbw = try NonBlockingBufferWriter.init(std.testing.allocator, 1, 0);
    defer nbw.deinit(std.testing.allocator);
    var nbww = nbw.writer();
    const result = nbww.writeIntBig(u16, 256);
    try std.testing.expectError(error.WriteBufferFilled, result);
}

test "not full" {
    var nbw = try NonBlockingBufferWriter.init(std.testing.allocator, 2, 0);
    defer nbw.deinit(std.testing.allocator);
    var nbww = nbw.writer();
    try nbww.writeIntBig(u16, 256);
}
