const std = @import("std");
const io = @import("io.zig");
const zvmti = @import("jvmti.zig");

const c = @cImport({
    @cInclude("jvmti.h");
});

var stream: ?std.net.Stream = null;
var allocator: std.mem.Allocator = std.heap.c_allocator;
var lock: std.Thread.RwLock = .{};
var class_map: std.StringHashMap(c.jclass) = undefined;
var breakpoint_times: std.AutoArrayHashMap(io.BreakpointTimes, u32) = undefined;

export fn Agent_OnLoad(vm: *c.JavaVM, options: [*:0]u8, reserved: *anyopaque) c.jint {
    _ = reserved;
    _ = options;

    class_map = std.StringHashMap(c.jclass).init(allocator);
    breakpoint_times = std.AutoArrayHashMap(io.BreakpointTimes, u32).init(allocator);

    var jvmtiopt: ?*c.jvmtiEnv = null;
    const getenv = vm.*.*.GetEnv.?(vm, @ptrCast(&jvmtiopt), c.JVMTI_VERSION_1_0);
    if (getenv != c.JNI_OK) {
        return c.JNI_ERR;
    }
    const jvmti: *c.jvmtiEnv = jvmtiopt.?;

    var capabilities: zvmti.jvmtiCapabilities = zvmti.jvmtiCapabilities{};
    capabilities.can_generate_breakpoint_events = true;
    capabilities.can_get_bytecodes = true;
    capabilities.can_get_line_numbers = true;
    capabilities.can_access_local_variables = true;

    const addcapabiltiies = jvmti.*.*.AddCapabilities.?(jvmti, @ptrCast(&capabilities));
    if (addcapabiltiies != c.JVMTI_ERROR_NONE) {
        return c.JNI_ERR;
    }

    var callbacks: c.jvmtiEventCallbacks = std.mem.zeroes(c.jvmtiEventCallbacks);
    callbacks.VMInit = VMInit;
    callbacks.Breakpoint = Breakpoint;
    callbacks.ClassPrepare = ClassPrepare;

    const seteventcallbacks = jvmti.*.*.SetEventCallbacks.?(jvmti, @ptrCast(&callbacks), @sizeOf(c.jvmtiEventCallbacks));
    if (seteventcallbacks != c.JVMTI_ERROR_NONE) {
        return c.JNI_ERR;
    }

    _ = jvmti.*.*.SetEventNotificationMode.?(jvmti, c.JVMTI_ENABLE, c.JVMTI_EVENT_VM_INIT, null);
    _ = jvmti.*.*.SetEventNotificationMode.?(jvmti, c.JVMTI_ENABLE, c.JVMTI_EVENT_BREAKPOINT, null);
    _ = jvmti.*.*.SetEventNotificationMode.?(jvmti, c.JVMTI_ENABLE, c.JVMTI_EVENT_CLASS_PREPARE, null);

    var phase: c.jvmtiPhase = undefined;
    _ = jvmti.*.*.GetPhase.?(jvmti, &phase);
    std.debug.print("phase {any}\n", .{phase});
    return c.JNI_OK;
}

export fn Agent_OnUnload(vm: *c.JavaVM) void {
    _ = vm;
}

fn VMInit(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, thread: c.jthread) callconv(.C) void {
    const pipes = std.posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }) catch {
        std.debug.print("cannot create pipes\n", .{});
        return;
    };
    const read_pipe_fd: usize = @intCast(pipes[0]);

    stream = std.net.Stream{ .handle = pipes[1] };

    const thread_class = env.?.*.*.FindClass.?(env, "java/lang/Thread");
    const thread_constructor = env.?.*.*.GetMethodID.?(env, thread_class, "<init>", "()V");
    const new_thread: c.jthread = @ptrCast(env.?.*.*.NewObject.?(env, thread_class, thread_constructor));

    const io_args = allocator.create(io.IOStart) catch return;
    io_args.read_pipe_fd = read_pipe_fd;
    io_args.lock = &lock;
    io_args.class_map = &class_map;
    io_args.breakpoint_times = &breakpoint_times;

    _ = jvmti.?.*.*.RunAgentThread.?(jvmti, new_thread, io.start, io_args, 5);

    _ = thread;
}

fn Breakpoint(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, thread: c.jthread, method: c.jmethodID, location: c.jlocation) callconv(.C) void {
    Breakpoint0(jvmti, env, thread, method, location) catch |err| {
        std.debug.print("ERROR: {any}\n", .{err});
    };
}
fn Breakpoint0(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, thread: c.jthread, method: c.jmethodID, location: c.jlocation) !void {
    {
        lock.lock();
        defer lock.unlock();
        const loc = io.BreakpointTimes{ .method = method, .location = location };
        const times = breakpoint_times.get(loc);

        if (times == null) {
            std.log.warn("Received unexpected breakpoint", .{});
            _ = jvmti.?.*.*.ClearBreakpoint.?(jvmti, method, location);
            return;
        } else if (times.? <= 1) {
            const err = jvmti.?.*.*.ClearBreakpoint.?(jvmti, method, location);
            if (err != 0) {
                std.log.err("ClearBreakpoint {d}", .{err});
            }
            _ = breakpoint_times.swapRemove(loc);
        } else {
            try breakpoint_times.put(loc, times.? - 1);
        }
    }

    const max_local_frames = 20;

    var frames: [64]c.jvmtiFrameInfo = undefined;
    var count: c.jint = undefined;
    {
        const err = jvmti.?.*.*.GetStackTrace.?(jvmti, thread, 0, 64, &frames, &count);
        if (err != 0) {
            std.log.err("GetStackTrace {d}", .{err});
            return;
        }
    }

    var writer = stream.?.writer();

    var index: usize = 0;
    while (index < count) : (index += 1) {
        // GetMethodDeclaringClass
        _ = env.?.*.*.PushLocalFrame.?(env, 1);
        defer _ = env.?.*.*.PopLocalFrame.?(env, null);

        var methodName: ?[*:0]u8 = undefined;
        var signature: ?[*:0]u8 = undefined;
        var lineNumber: c.jint = -1;
        {
            const err = jvmti.?.*.*.GetMethodName.?(jvmti, frames[index].method, @ptrCast(&methodName), null, null);
            if (err != 0) {
                std.log.err("GetLogName {d}", .{err});
                return;
            }
        }
        defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(methodName));
        {
            var class: c.jclass = undefined;
            const getmethoddeclaringclass = jvmti.?.*.*.GetMethodDeclaringClass.?(jvmti, frames[index].method, &class);
            if (getmethoddeclaringclass != 0) {
                std.log.err("GetMethodDeclaringClass {d}", .{getmethoddeclaringclass});
                return;
            }
            const getclasssignature = jvmti.?.*.*.GetClassSignature.?(jvmti, class, @ptrCast(&signature), null);
            if (getclasssignature != 0) {
                std.log.err("GetClassSignature {d}", .{getclasssignature});
                return;
            }
        }
        defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(signature));
        blk: {
            var table: ?[*]c.jvmtiLineNumberEntry = undefined;
            var entry_count: c.jint = undefined;
            const getlinenumbertable = jvmti.?.*.*.GetLineNumberTable.?(jvmti, frames[index].method, &entry_count, &table);
            if (getlinenumbertable == c.JVMTI_ERROR_ABSENT_INFORMATION or getlinenumbertable == c.JVMTI_ERROR_NATIVE_METHOD) {
                break :blk;
            }
            if (getlinenumbertable != 0) {
                std.log.err("GetLineNumberTable {d}", .{getlinenumbertable});
                return;
            }
            defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(table));
            var entry: usize = 0;
            while (entry < entry_count) : (entry += 1) {
                if (entry == entry_count - 1 or table.?[entry + 1].start_location > frames[index].location) {
                    lineNumber = table.?[entry].line_number;
                    break;
                }
            }
        }
        try writer.print("{d}: {s}:{d}, {s}\n", .{ index, methodName.?, lineNumber, signature.? });
        blk: {
            if (index >= max_local_frames) {
                break :blk;
            }
            if (std.mem.startsWith(u8, std.mem.span(signature.?), "Ljdk/")) {
                break :blk;
            }

            var table: ?[*]c.jvmtiLocalVariableEntry = undefined;
            var entry_count: c.jint = undefined;
            const getlocalvariabletable = jvmti.?.*.*.GetLocalVariableTable.?(jvmti, frames[index].method, &entry_count, &table);
            if (getlocalvariabletable != 0) {
                std.log.err("GetLocalVariableTable {d}", .{getlocalvariabletable});
                break :blk;
            }
            defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(table));

            var local: usize = 0;
            while (local < entry_count) : (local += 1) {
                defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(table.?[local].name));
                defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(table.?[local].signature));
                defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(table.?[local].generic_signature));

                if (frames[index].location >= table.?[local].start_location and frames[index].location <= table.?[local].start_location + table.?[local].length) {
                    _ = env.?.*.*.PushLocalFrame.?(env, 3);
                    defer _ = env.?.*.*.PopLocalFrame.?(env, null);

                    var obj: c.jobject = undefined;
                    // TODO handle primitives

                    var j_string: c.jstring = null;
                    var j_string_chars: [*c]const u8 = undefined;

                    var buf: [32]u8 = undefined;

                    const sigZ = table.?[local].signature;
                    const sent = std.mem.indexOfSentinel(u8, 0, sigZ);
                    const sig = sigZ[0..sent];
                    const string_slice = ss: {
                        if (std.mem.eql(u8, sig, "Z") or std.mem.eql(u8, sig, "I") or std.mem.eql(u8, sig, "S") or std.mem.eql(u8, sig, "C") or std.mem.eql(u8, sig, "B")) {
                            var int: c.jint = undefined;
                            const getlocalobjectint = jvmti.?.*.*.GetLocalInt.?(jvmti, thread, @intCast(index), @intCast(table.?[local].slot), &int);
                            if (getlocalobjectint != 0) {
                                try writer.print("  {s} {s} = [unknown int - {d}]\n", .{ table.?[local].name, sig, getlocalobjectint });
                                continue;
                            }
                            break :ss try std.fmt.bufPrint(&buf, "{d}", .{int});
                        }

                        const getlocalobject = jvmti.?.*.*.GetLocalObject.?(jvmti, thread, @intCast(index), @intCast(table.?[local].slot), &obj);
                        if (getlocalobject != 0) {
                            try writer.print("  {s} {s} = [unknown - {d}]\n", .{ table.?[local].name, sig, getlocalobject });
                            continue;
                        }
                        if (obj == null) {
                            try writer.print("  {s} {s} = null\n", .{ table.?[local].name, sig });
                            continue;
                        }

                        var str: c.jstring = undefined;
                        _ = jvmti.?.*.*.SetEventNotificationMode.?(jvmti, c.JVMTI_DISABLE, c.JVMTI_EVENT_BREAKPOINT, null);

                        if (sig.len > 0 and sig[0] == '[') {
                            const arrays = env.?.*.*.FindClass.?(env, "java/util/Arrays");
                            const arrays_to_string = env.?.*.*.GetStaticMethodID.?(env, arrays, "deepToString", "([Ljava/lang/Object;)Ljava/lang/String;");
                            if (arrays_to_string == null) {
                                env.?.*.*.ExceptionClear.?(env);
                                try writer.print("  {s} {s} = [unknown - Arrays.deepToString not found]\n", .{ table.?[local].name, sig });
                                continue;
                            }

                            str = @ptrCast(env.?.*.*.CallStaticObjectMethod.?(env, arrays, arrays_to_string, obj));
                        } else {
                            const class = env.?.*.*.GetObjectClass.?(env, obj);
                            const to_string_method = env.?.*.*.GetMethodID.?(env, class, "toString", "()Ljava/lang/String;");
                            if (to_string_method == null) {
                                env.?.*.*.ExceptionClear.?(env);
                                try writer.print("  {s} {s} = [unknown - no to string]\n", .{ table.?[local].name, sig });
                                continue;
                            }

                            str = @ptrCast(env.?.*.*.CallObjectMethod.?(env, obj, to_string_method));
                        }
                        j_string = str;
                        if (env.?.*.*.ExceptionCheck.?(env) == c.JNI_TRUE) {
                            env.?.*.*.ExceptionClear.?(env);
                        }
                        _ = jvmti.?.*.*.SetEventNotificationMode.?(jvmti, c.JVMTI_ENABLE, c.JVMTI_EVENT_BREAKPOINT, null);
                        if (str == null) {
                            try writer.print("  {s} {s} = toString null\n", .{ table.?[local].name, sig });
                            continue;
                        }
                        const len = env.?.*.*.GetStringUTFLength.?(env, str);
                        j_string_chars = env.?.*.*.GetStringUTFChars.?(env, str, null);
                        std.debug.print("string {any}", .{j_string_chars[0..@intCast(len)]});
                        break :ss j_string_chars[0..@intCast(len)];
                    };

                    defer {
                        if (j_string != null) {
                            env.?.*.*.ReleaseStringUTFChars.?(env, j_string, j_string_chars);
                        }
                    }

                    if (j_string == null) {
                        try writer.print("  {s} {s} = {s}\n", .{ table.?[local].name, sig, string_slice });
                    } else {
                        try writer.print("  {s} {s} = \"{s}\"\n", .{ table.?[local].name, sig, string_slice });
                    }
                } else {
                    //std.debug.print("  [disabled] {s}\n", .{table.?[local].name});
                }
            }
        }
    }
}

fn ClassPrepare(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, thread: c.jthread, class: c.jclass) callconv(.C) void {
    ClassPrepare0(jvmti, env, thread, class) catch |err| {
        std.debug.print("ERROR: {any}\n", .{err});
    };
}
fn ClassPrepare0(jvmti: ?*c.jvmtiEnv, env: ?*c.JNIEnv, thread: c.jthread, class: c.jclass) !void {
    _ = thread;
    var signature: ?[*:0]u8 = undefined;
    const getclasssignature = jvmti.?.*.*.GetClassSignature.?(jvmti, class, @ptrCast(&signature), null);
    if (getclasssignature != 0) {
        std.debug.print("GetClassSignature {d}\n", .{getclasssignature});
        return;
    }
    defer _ = jvmti.?.*.*.Deallocate.?(jvmti, @ptrCast(signature));

    const signature_len = std.mem.indexOfSentinel(u8, 0, signature.?);

    if (signature.?[0] != 'L' or signature.?[signature_len - 1] != ';') {
        return;
    }

    const class_name = try allocator.dupe(u8, signature.?[1 .. signature_len - 1]);
    lock.lock();
    defer lock.unlock();
    const classG = env.?.*.*.NewGlobalRef.?(env.?, class);
    try class_map.put(class_name, classG);
}
