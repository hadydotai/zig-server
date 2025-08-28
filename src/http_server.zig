const std = @import("std");
const Thread = std.Thread;
const log = std.log.scoped(.http_server);
const process = std.process;
const mem = std.mem;

pub const LogLevel = enum {
    none,
    err,
    warn,
    info,
    debug,

    pub fn shouldLog(self: LogLevel, level: LogLevel) bool {
        return switch (self) {
            .debug => true, // Debug prints everything
            .info => level == .info, // Info prints only info
            .warn => level == .warn or level == .info, // Warn prints warn or info
            .err => level == .err or level == .warn or level == .info, // Err prints err or warn or info
            .none => false, // None prints nothing
        };
    }
};

pub const ServerStats = struct {
    active_connections: std.atomic.Value(usize),
    total_requests: std.atomic.Value(u64),
    failed_requests: std.atomic.Value(u64),
    bytes_sent: std.atomic.Value(u64),
    bytes_received: std.atomic.Value(u64),
    total_request_memory: std.atomic.Value(usize),
    peak_request_memory: std.atomic.Value(usize),
    base_memory: std.atomic.Value(usize),
};

pub const PathParam = union(enum) {
    string: []const u8,
    uint: u64,
    int: i64,
    float: f64,
};

pub const RouteMatch = struct {
    handler: *const fn (*std.http.Server.Request, *RequestContext) anyerror!void,
    params: std.StringHashMap(PathParam),
};

pub const Route = struct {
    pattern: []const u8,
    method: std.http.Method,
    handler: *const fn (*std.http.Server.Request, *RequestContext) anyerror!void,
};

pub const Router = struct {
    routes: []const Route,
    not_found_handler: ?*const fn (*std.http.Server.Request, *RequestContext) anyerror!void,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, routes: []const Route, not_found_handler: ?*const fn (*std.http.Server.Request, *RequestContext) anyerror!void) Router {
        return .{
            .routes = routes,
            .not_found_handler = not_found_handler,
            .allocator = allocator,
        };
    }

    pub fn match(self: *const Router, path: []const u8, method: std.http.Method) !?RouteMatch {
        var params = std.StringHashMap(PathParam).init(self.allocator);
        errdefer {
            // Free any allocated parameter values and their storage
            var param_iter = params.iterator();
            while (param_iter.next()) |entry| {
                switch (entry.value_ptr.*) {
                    .string => |str| self.allocator.free(str),
                    else => {},
                }
            }
            params.deinit();
        }

        for (self.routes) |route| {
            if (route.method != method) continue;

            // Clear any previous parameters before trying this route
            var param_iter = params.iterator();
            while (param_iter.next()) |entry| {
                switch (entry.value_ptr.*) {
                    .string => |str| self.allocator.free(str),
                    else => {},
                }
            }
            params.clearAndFree();

            if (try matchPattern(self.allocator, route.pattern, path, &params)) {
                return RouteMatch{
                    .handler = route.handler,
                    .params = params,
                };
            }
        }

        // Clean up params if no match found
        params.deinit();
        return if (self.not_found_handler) |handler|
            RouteMatch{
                .handler = handler,
                .params = std.StringHashMap(PathParam).init(self.allocator),
            }
        else
            null;
    }

    fn matchPattern(allocator: std.mem.Allocator, pattern: []const u8, path: []const u8, params: *std.StringHashMap(PathParam)) !bool {
        var pattern_parts = std.mem.splitScalar(u8, std.mem.trim(u8, pattern, "/"), '/');
        var path_parts = std.mem.splitScalar(u8, std.mem.trim(u8, path, "/"), '/');

        // Handle empty pattern case
        if (pattern_parts.next() == null) {
            return path_parts.next() == null; // Match only if path is also empty
        }

        // Reset iterators
        pattern_parts = std.mem.splitScalar(u8, std.mem.trim(u8, pattern, "/"), '/');
        path_parts = std.mem.splitScalar(u8, std.mem.trim(u8, path, "/"), '/');

        while (pattern_parts.next()) |pattern_part| {
            const path_part = path_parts.next() orelse return false;

            if (pattern_part.len > 0 and pattern_part[0] == ':') {
                // This is a named parameter
                const param_name = pattern_part[1..];
                const duped_path = try allocator.dupe(u8, path_part);
                errdefer allocator.free(duped_path);

                // If we fail to put the parameter, free the allocated memory
                params.put(param_name, .{ .string = duped_path }) catch |err| {
                    allocator.free(duped_path);
                    return err;
                };
            } else if (pattern_part.len > 0 and pattern_part[0] == '*') {
                // This is a wildcard parameter
                const param_name = if (pattern_part.len > 1) pattern_part[1..] else "wildcard";

                // Get the rest of the path
                const rest = path_parts.rest();
                var full_path: []u8 = undefined;

                if (rest.len > 0) {
                    // Only join if there's more path to include
                    full_path = try std.mem.join(allocator, "/", &.{ path_part, rest });
                } else {
                    // Just duplicate the current path part if it's the end
                    full_path = try allocator.dupe(u8, path_part);
                }
                errdefer allocator.free(full_path);

                // If we fail to put the parameter, free the allocated memory
                params.put(param_name, .{ .string = full_path }) catch |err| {
                    allocator.free(full_path);
                    return err;
                };
                return true;
            } else if (!std.mem.eql(u8, pattern_part, path_part)) {
                return false;
            }
        }

        return path_parts.next() == null; // Ensure we've consumed the entire path
    }
};

const gpaConfig: std.heap.GeneralPurposeAllocatorConfig = .{
    .enable_memory_limit = true,
    .thread_safe = true,
};

pub const HttpServer = struct {
    const Self = @This();

    // Configuration
    address: std.net.Address,
    max_connections: u16,
    queue_size: u16,
    socket: std.net.Server,
    config: Config,
    start_time: i64 = 0,
    router: Router,

    // Internal state
    queue: ConnectionQueue,
    threads: []Thread,
    stats: ServerStats,
    log_level: LogLevel,
    shutdown_requested: std.atomic.Value(bool),
    metrics_thread: ?Thread,
    accept_thread: ?Thread = null,

    allocator: std.mem.Allocator,
    gpa: *std.heap.GeneralPurposeAllocator(gpaConfig),

    socket_closed: std.atomic.Value(bool),
    is_shutting_down: std.atomic.Value(bool),
    thread_joined: std.atomic.Value(bool),
    joined_threads: []bool, // Track which threads have been joined

    pub const Config = struct {
        address: std.net.Address,
        max_connections: u16 = 32,
        queue_size: u16 = 64,
        routes: []const Route,
        not_found_handler: ?*const fn (*std.http.Server.Request, *RequestContext) anyerror!void,
        read_buffer_size: usize = 1024 * 16,
        keep_alive_timeout_ms: u64 = 5_000,
        log_level: LogLevel = .info,
        debug_metrics: bool = false,
    };

    const ThreadContext = struct {
        queue: *ConnectionQueue,
        config: *const Config,
    };

    const ConnectionQueue = struct {
        connections: []?std.net.Server.Connection,
        mutex: Thread.Mutex,
        not_empty: Thread.Condition,
        not_full: Thread.Condition,
        used: usize,
        total_dropped: std.atomic.Value(usize),

        fn init(allocator: std.mem.Allocator, size: u16) !ConnectionQueue {
            const connections = try allocator.alloc(?std.net.Server.Connection, size);
            @memset(connections, null);
            return .{
                .connections = connections,
                .mutex = .{},
                .not_empty = .{},
                .not_full = .{},
                .used = 0,
                .total_dropped = std.atomic.Value(usize).init(0),
            };
        }

        fn deinit(self: *ConnectionQueue, allocator: std.mem.Allocator) void {
            self.mutex.lock();
            defer self.mutex.unlock();

            // First close any remaining connections
            for (self.connections) |conn| {
                if (conn) |c| {
                    c.stream.close();
                }
            }
            allocator.free(self.connections);
            self.used = 0;
        }

        fn push(self: *ConnectionQueue, conn: std.net.Server.Connection) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            // Wait until there's space in the queue or shutdown is requested
            while (self.used >= self.connections.len) {
                _ = self.total_dropped.fetchAdd(1, .monotonic);
                return error.QueueFull;
            }

            for (self.connections) |*slot| {
                if (slot.* == null) {
                    slot.* = conn;
                    self.used += 1;
                    // Signal that the queue is not empty
                    self.not_empty.signal();
                    return;
                }
            }
        }

        fn pop(self: *ConnectionQueue) ?std.net.Server.Connection {
            self.mutex.lock();
            defer self.mutex.unlock();

            // Wait until there's a connection in the queue
            while (true) {
                for (self.connections) |*slot| {
                    if (slot.*) |conn| {
                        slot.* = null;
                        self.used -= 1;
                        // Signal that the queue is not full
                        self.not_full.signal();
                        return conn;
                    }
                }
                // If no connection was found, wait for one
                self.not_empty.wait(&self.mutex);
            }
        }

        fn closeAll(self: *ConnectionQueue) void {
            self.mutex.lock();
            defer self.mutex.unlock();

            for (self.connections) |*slot| {
                if (slot.*) |conn| {
                    conn.stream.close();
                    slot.* = null;
                }
            }
            self.used = 0;
            // Wake up any waiting threads
            self.not_empty.broadcast();
            self.not_full.broadcast();
        }
    };

    pub fn init(config: Config) !HttpServer {
        // Allocate GPA on the heap
        const gpa_ptr = try std.heap.page_allocator.create(std.heap.GeneralPurposeAllocator(gpaConfig));
        gpa_ptr.* = std.heap.GeneralPurposeAllocator(gpaConfig){};
        errdefer {
            _ = gpa_ptr.deinit();
            std.heap.page_allocator.destroy(gpa_ptr);
        }

        const allocator = gpa_ptr.allocator();
        var socket = try config.address.listen(.{ .reuse_address = true });
        errdefer socket.deinit();

        var queue = try ConnectionQueue.init(allocator, config.queue_size);
        errdefer queue.deinit(allocator);

        const threads = try allocator.alloc(Thread, config.max_connections);
        errdefer allocator.free(threads);

        const joined = try allocator.alloc(bool, config.max_connections);
        @memset(joined, false);
        errdefer allocator.free(joined);

        // Record base memory after all initial allocations
        const base_memory = gpa_ptr.total_requested_bytes;
        std.debug.print("Base memory: {d} bytes\n", .{base_memory});

        return HttpServer{
            .address = config.address,
            .max_connections = config.max_connections,
            .queue_size = config.queue_size,
            .socket = socket,
            .config = config,
            .queue = queue,
            .threads = threads,
            .stats = .{
                .active_connections = std.atomic.Value(usize).init(0),
                .total_requests = std.atomic.Value(u64).init(0),
                .failed_requests = std.atomic.Value(u64).init(0),
                .bytes_sent = std.atomic.Value(u64).init(0),
                .bytes_received = std.atomic.Value(u64).init(0),
                .total_request_memory = std.atomic.Value(usize).init(0),
                .peak_request_memory = std.atomic.Value(usize).init(0),
                .base_memory = std.atomic.Value(usize).init(base_memory),
            },
            .log_level = config.log_level,
            .shutdown_requested = std.atomic.Value(bool).init(false),
            .metrics_thread = null,
            .allocator = allocator,
            .router = Router.init(allocator, config.routes, config.not_found_handler),
            .gpa = gpa_ptr,
            .socket_closed = std.atomic.Value(bool).init(false),
            .is_shutting_down = std.atomic.Value(bool).init(false),
            .start_time = 0,
            .thread_joined = std.atomic.Value(bool).init(false),
            .joined_threads = joined,
        };
    }

    pub fn deinit(self: *Self) void {
        // Call shutdown first to ensure clean termination
        if (!self.shutdown_requested.load(.acquire)) {
            self.shutdown();
        }

        // Always clean up the connection queue
        self.queue.deinit(self.allocator);

        // Clean up thread tracking array
        self.allocator.free(self.joined_threads);

        // Clean up thread array
        self.allocator.free(self.threads);

        // Clean up GPA last
        const leaked = self.gpa.deinit();
        switch (leaked) {
            .leak => std.debug.print("WARNING: Memory leaks detected during shutdown\n", .{}),
            .ok => std.debug.print("No memory leaks detected\n", .{}),
        }
        std.heap.page_allocator.destroy(self.gpa);
        std.debug.print("Server shutdown complete\n", .{});
    }

    pub fn start(self: *Self) !void {
        self.logFmt(.info, "HTTP server listening on {d}", .{self.address.getPort()});
        self.start_time = std.time.milliTimestamp();

        // Start metrics thread if in debug mode
        if (self.config.debug_metrics) {
            self.metrics_thread = try Thread.spawn(.{}, printMetrics, .{self});
        }

        // Initialize worker threads
        const context = ThreadContext{
            .queue = &self.queue,
            .config = &self.config,
        };

        // Start worker threads
        for (self.threads) |*thread| {
            thread.* = try Thread.spawn(.{}, worker, .{ self, context });
        }

        // Spawn accept thread and wait for shutdown
        self.accept_thread = try Thread.spawn(.{}, acceptConnections, .{self});

        // Wait for shutdown signal
        while (!self.shutdown_requested.load(.acquire)) {
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }
    }

    fn acceptConnections(self: *HttpServer) !void {
        var backoff_time: u64 = 0;
        const max_backoff = 50 * std.time.ns_per_ms;
        const base_backoff = 1 * std.time.ns_per_ms;

        accept_loop: while (!self.shutdown_requested.load(.acquire)) {
            // Check shutdown and socket status
            if (self.shutdown_requested.load(.acquire) or self.socket_closed.load(.acquire)) {
                break :accept_loop;
            }

            // Check queue capacity and apply backoff if needed
            self.queue.mutex.lock();
            const queue_usage = @as(f64, @floatFromInt(self.queue.used)) / @as(f64, @floatFromInt(self.queue.connections.len));

            if (queue_usage > 0.8) { // Start backing off at 80% capacity
                self.queue.mutex.unlock();
                backoff_time = @min(backoff_time + base_backoff, max_backoff);

                // Wait for the not_full condition with timeout
                self.queue.mutex.lock();
                self.queue.not_full.timedWait(&self.queue.mutex, backoff_time) catch {
                    // Timeout occurred
                    self.queue.mutex.unlock();
                    continue :accept_loop;
                };
                self.queue.mutex.unlock();
            } else {
                self.queue.mutex.unlock();
                backoff_time = 0;
            }

            // Use non-blocking accept
            const conn = self.socket.accept() catch |err| {
                switch (err) {
                    error.WouldBlock => {
                        // Wait for a short time before trying again
                        self.queue.mutex.lock();
                        self.queue.not_full.timedWait(&self.queue.mutex, 1 * std.time.ns_per_ms) catch {
                            self.queue.mutex.unlock();
                            continue :accept_loop;
                        };
                        self.queue.mutex.unlock();
                        continue :accept_loop;
                    },
                    error.ConnectionAborted,
                    error.FileDescriptorNotASocket,
                    error.ProcessFdQuotaExceeded,
                    error.SystemFdQuotaExceeded,
                    error.SystemResources,
                    error.SocketNotListening,
                    error.BlockedByFirewall,
                    error.ConnectionResetByPeer,
                    error.ProtocolFailure,
                    => {
                        if (self.shutdown_requested.load(.acquire) or
                            self.socket_closed.load(.acquire))
                        {
                            break :accept_loop;
                        }
                        self.logFmt(.err, "Accept error: {s}", .{@errorName(err)});
                        // Wait a bit longer on errors
                        self.queue.mutex.lock();
                        self.queue.not_full.timedWait(&self.queue.mutex, 10 * std.time.ns_per_ms) catch {
                            self.queue.mutex.unlock();
                            continue :accept_loop;
                        };
                        self.queue.mutex.unlock();
                        continue :accept_loop;
                    },
                    else => {
                        if (self.shutdown_requested.load(.acquire) or
                            self.socket_closed.load(.acquire))
                        {
                            break :accept_loop;
                        }
                        return err;
                    },
                }
            };

            // Check shutdown before processing connection
            if (self.shutdown_requested.load(.acquire)) {
                conn.stream.close();
                break :accept_loop;
            }

            _ = self.stats.active_connections.fetchAdd(1, .monotonic);
            self.queue.push(conn) catch {
                self.logFmt(.warn, "Queue full ({d}/{d}), dropping connection (backoff: {d}ms)", .{
                    self.queue.used,
                    self.queue.connections.len,
                    backoff_time / std.time.ns_per_ms,
                });
                conn.stream.close();
                _ = self.stats.active_connections.fetchSub(1, .monotonic);
                continue :accept_loop;
            };

            // Check shutdown after processing connection
            if (self.shutdown_requested.load(.acquire)) {
                break :accept_loop;
            }
        }

        self.logFmt(.debug, "Accept thread exiting\n", .{});
    }

    pub fn logFmt(self: *Self, level: LogLevel, comptime format: []const u8, args: anytype) void {
        if (self.log_level.shouldLog(level)) {
            switch (level) {
                .debug => log.debug(format, args),
                .info => log.info(format, args),
                .warn => log.warn(format, args),
                .err => log.err(format, args),
                .none => {},
            }
        }
    }

    pub fn shutdown(self: *Self) void {
        // Prevent multiple shutdowns
        if (self.is_shutting_down.swap(true, .acquire)) {
            self.logFmt(.debug, "Shutdown already in progress...", .{});
            return;
        }

        // Signal shutdown first
        self.shutdown_requested.store(true, .release);
        self.logFmt(.debug, "Shutdown requested...", .{});

        // Small delay to let threads notice shutdown request
        std.Thread.sleep(10 * std.time.ns_per_ms);

        // Close socket to interrupt accept - do this in a safe way
        if (!self.socket_closed.load(.acquire)) {
            self.logFmt(.debug, "Closing socket...", .{});

            // Create a temporary connection to unblock accept
            var localhost: std.net.Address = undefined;
            localhost = std.net.Address.initIp4([4]u8{ 127, 0, 0, 1 }, self.address.getPort());

            // Try to connect but don't fail if it doesn't work
            if (std.net.tcpConnectToAddress(localhost)) |temp_socket| {
                defer temp_socket.close();
                // Now close the server socket
                self.socket.deinit();
                self.socket_closed.store(true, .release);
            } else |_| {
                // If connection fails, just close the socket directly
                self.socket.deinit();
                self.socket_closed.store(true, .release);
            }
        }

        // Another small delay to let accept thread finish
        std.Thread.sleep(10 * std.time.ns_per_ms);

        // Close all connections in the queue
        self.logFmt(.debug, "Closing queued connections...", .{});
        self.queue.closeAll();

        // Small delay to let connections close
        std.Thread.sleep(10 * std.time.ns_per_ms);

        // Only join threads once
        if (!self.thread_joined.swap(true, .acquire)) {
            // Force close any remaining connections
            self.logFmt(.debug, "Force closing remaining connections...", .{});
            self.stats.active_connections.store(0, .release);

            // Small delay to let connections finish cleanup
            std.Thread.sleep(10 * std.time.ns_per_ms);

            // Join metrics thread first since it's independent
            if (self.metrics_thread) |thread| {
                self.logFmt(.debug, "Joining metrics thread...", .{});
                thread.join();
            }

            // Wait for worker threads
            self.logFmt(.warn, "Waiting for worker threads to finish...", .{});
            for (self.threads, 0..) |thread, i| {
                if (!self.joined_threads[i]) {
                    self.logFmt(.debug, "Joining worker thread {d}...", .{i});
                    thread.join();
                    self.joined_threads[i] = true;
                }
            }

            // Wait for accept thread last
            if (self.accept_thread) |thread| {
                self.logFmt(.debug, "Joining accept thread...", .{});
                thread.join();
                self.logFmt(.debug, "Accept thread joined", .{});
            }

            self.logFmt(.debug, "All threads joined", .{});
        }

        // Final cleanup
        self.logFmt(.debug, "Cleanup complete", .{});
    }

    fn worker(self: *Self, context: HttpServer.ThreadContext) !void {
        var read_buffer: [1024 * 4]u8 = undefined;

        while (!self.shutdown_requested.load(.acquire)) {
            // Try to get a connection from the queue
            const conn = blk: {
                context.queue.mutex.lock();
                defer context.queue.mutex.unlock();

                // Check for connections with a timeout
                const timeout_ns = std.time.ns_per_ms * 1000; // 1000ms timeout
                const conn_start_time = std.time.nanoTimestamp();

                while (true) {
                    // Check shutdown before waiting
                    if (self.shutdown_requested.load(.acquire)) {
                        break :blk null;
                    }

                    // Try to get a connection
                    for (context.queue.connections) |*slot| {
                        if (slot.*) |conn| {
                            slot.* = null;
                            context.queue.used -= 1;
                            context.queue.not_full.signal();
                            break :blk conn;
                        }
                    }

                    // Calculate remaining timeout
                    const elapsed = std.time.nanoTimestamp() - conn_start_time;
                    if (elapsed >= timeout_ns) {
                        break;
                    }
                    const remaining = timeout_ns - @as(u64, @intCast(elapsed));

                    // Wait with timeout
                    context.queue.not_empty.timedWait(&context.queue.mutex, remaining) catch {
                        // Timeout occurred
                        break;
                    };
                }
                break :blk null;
            };

            // If we got a connection, handle it
            if (conn) |connection| {
                // Check shutdown before processing
                if (self.shutdown_requested.load(.acquire)) {
                    connection.stream.close();
                    break;
                }

                // Handle the connection
                self.handleConnection(connection, &read_buffer, context.config) catch |err| {
                    _ = self.stats.failed_requests.fetchAdd(1, .monotonic);
                    self.logFmt(.err, "Error handling connection: {s}", .{@errorName(err)});
                    continue;
                };

                // Check shutdown after processing
                if (self.shutdown_requested.load(.acquire)) {
                    break;
                }
            }
        }

        self.logFmt(.debug, "Worker thread exiting", .{});
    }

    fn handleConnection(
        self: *Self,
        conn: std.net.Server.Connection,
        read_buffer: []u8,
        config: *const HttpServer.Config,
    ) !void {
        defer {
            conn.stream.close();
            _ = self.stats.active_connections.fetchSub(1, .monotonic);
        }

        var http_srv = std.http.Server.init(conn, read_buffer);
        var last_activity = std.time.milliTimestamp();

        while (true) {
            // Check keep-alive timeout
            const now = std.time.milliTimestamp();
            if (now - last_activity > config.keep_alive_timeout_ms) {
                break;
            }

            var request = http_srv.receiveHead() catch |err| {
                switch (err) {
                    error.HttpConnectionClosing, error.HttpHeadersInvalid, error.HttpHeadersUnreadable, error.HttpRequestTruncated => break,
                    else => {
                        self.logFmt(.err, "Connection error: {s}", .{@errorName(err)});
                        return err;
                    },
                }
            };

            _ = self.stats.total_requests.fetchAdd(1, .monotonic);
            last_activity = std.time.milliTimestamp();

            // Create arena allocator for this request
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            // Ensure arena is freed after all per-request structures
            defer arena.deinit();

            var headers = std.StringHashMap([]const u8).init(arena.allocator());
            var header_iter = request.iterateHeaders();
            while (header_iter.next()) |header| {
                try headers.put(header.name, header.value);
            }
            const host = headers.get("host") orelse "localhost:3005";
            const full_url = try std.fmt.allocPrint(arena.allocator(), "http://{s}{s}", .{ host, request.head.target });
            const uri = try std.Uri.parse(full_url);
            var map = std.StringHashMap([]const u8).init(arena.allocator());
            // Deinit the map (which uses arena allocator) before freeing the arena
            defer map.deinit();

            if (uri.query) |q| {
                var it = std.mem.splitScalar(u8, q.percent_encoded, '&');
                while (it.next()) |pair| {
                    var kv = std.mem.splitScalar(u8, pair, '=');
                    const key = kv.next() orelse continue;
                    const value = kv.next() orelse continue;
                    try map.put(key, value);
                }
            }

            var req_ctx = RequestContext{
                .arena = &arena,
                .params = null,
                .query_params = if (map.count() > 0) map else null,
                .headers = headers,
                .server = self,
            };

            const route_match = try self.router.match(request.head.target, request.head.method);

            var memory_before: usize = 0;
            var memory_after: usize = 0;
            if (route_match) |route| {
                self.logFmt(.debug, "Route matched for: {any} {s}", .{ request.head.method, request.head.target });
                req_ctx.params = route.params;

                // Record memory before request processing
                memory_before = self.gpa.total_requested_bytes;
                try route.handler(&request, &req_ctx);
                memory_after = self.gpa.total_requested_bytes;
            } else {
                self.logFmt(.debug, "Route not matched", .{});
            }

            // arena.deinit() happens via defer after map.deinit()

            const request_memory = if (memory_after > memory_before)
                memory_after - memory_before
            else
                0;

            // Update peak request memory if this request used more
            var current_peak = self.stats.peak_request_memory.load(.monotonic);
            while (request_memory > current_peak) {
                if (self.stats.peak_request_memory.cmpxchgStrong(
                    current_peak,
                    request_memory,
                    .monotonic,
                    .monotonic,
                )) |new_peak| {
                    current_peak = new_peak;
                } else break;
            }

            // Add to total request memory
            _ = self.stats.total_request_memory.fetchAdd(request_memory, .monotonic);

            self.logFmt(.debug, "Request memory: {d} bytes (peak: {d} bytes)", .{ request_memory, self.stats.peak_request_memory.load(.monotonic) });

            // Clean up request context
            if (req_ctx.params) |*p| {
                var param_iter = p.iterator();
                while (param_iter.next()) |entry| {
                    switch (entry.value_ptr.*) {
                        .string => |str| self.router.allocator.free(str),
                        else => {},
                    }
                }
                p.deinit();
            }
            if (!request.head.keep_alive) break;
        }
    }

    fn printMetrics(server: *HttpServer) !void {
        const clear_screen = "\x1B[2J\x1B[H";
        const reset_color = "\x1B[0m";
        const bold = "\x1B[1m";
        const green = "\x1B[32m";
        const yellow = "\x1B[33m";
        const blue = "\x1B[34m";
        const red = "\x1B[31m";

        while (!server.shutdown_requested.load(.acquire)) {
            const metrics = getMetrics(server);
            const total_bytes = server.gpa.total_requested_bytes;
            std.debug.print("Total bytes in metrics thread: {d} bytes\n", .{total_bytes});

            const base_memory = server.stats.base_memory.load(.monotonic);
            std.debug.print("Base memory in metrics thread: {d} bytes\n", .{base_memory});
            const total_requests = metrics.total_requests;
            const total_request_memory = metrics.total_request_memory;
            const peak_request_memory = metrics.peak_request_memory;
            const avg_request_memory = if (total_requests > 0)
                @as(f64, @floatFromInt(total_request_memory)) / @as(f64, @floatFromInt(total_requests))
            else
                0;

            // Lock the queue to get accurate metrics
            server.queue.mutex.lock();
            const queue_used = server.queue.used;
            const queue_size = server.queue.connections.len;
            const total_dropped = server.queue.total_dropped.load(.monotonic);
            server.queue.mutex.unlock();

            // Zig 0.15: File.writer requires a user buffer
            var out_buf: [4096]u8 = undefined;
            var stdout_writer = std.fs.File.stdout().writer(&out_buf);
            const out = &stdout_writer.interface;
            try out.print(
                clear_screen ++
                    bold ++ "Server Metrics:" ++ reset_color ++ "\n" ++
                    "├─ " ++ green ++ "Uptime: {d}s" ++ reset_color ++ "\n" ++
                    "├─ " ++ blue ++ "Connections: {d} active" ++ reset_color ++ "\n" ++
                    "├─ " ++ yellow ++ "Requests: {d} total ({d:.1}% success)" ++ reset_color ++ "\n" ++
                    "├─ " ++ "Queue: {d}/{d} used ({d:.1}% full)" ++ "\n" ++
                    "├─ " ++ red ++ "Dropped: {d} connections" ++ reset_color ++ "\n" ++
                    "└─ " ++ "Memory:\n" ++
                    "    ├─ Base Allocated: {d:.2}KB\n" ++
                    "    ├─ Peak Request: {d:.2}KB\n" ++
                    "    └─ Avg Request: {d:.2}KB\n",
                .{
                    metrics.uptime_seconds,
                    metrics.active_connections,
                    total_requests,
                    metrics.success_rate,
                    queue_used,
                    queue_size,
                    @as(f64, @floatFromInt(queue_used)) / @as(f64, @floatFromInt(queue_size)) * 100.0,
                    total_dropped,
                    @as(f64, @floatFromInt(base_memory)) / 1024.0 / 1024.0,
                    @as(f64, @floatFromInt(peak_request_memory)) / 1024.0,
                    avg_request_memory / 1024.0,
                },
            );
            try out.flush();

            // Check shutdown flag more frequently
            var i: usize = 0;
            while (i < 10 and !server.shutdown_requested.load(.acquire)) : (i += 1) {
                std.Thread.sleep(100 * std.time.ns_per_ms);
            }
        }
        std.debug.print("Metrics thread exiting\n", .{});
    }
};

pub const HealthCheck = struct {
    fn check(server: *HttpServer) bool {
        // Check system resources
        const load = server.stats.active_connections.load(.monotonic);
        if (load >= server.max_connections) return false;

        // Check queue capacity
        if (server.queue.used >= server.queue_size * 0.9) return false;

        return true;
    }
};

pub fn getMetrics(self: *HttpServer) struct {
    uptime_seconds: i64,
    active_connections: usize,
    total_requests: u64,
    failed_requests: u64,
    success_rate: f64,
    bytes_sent: u64,
    bytes_received: u64,
    total_request_memory: usize,
    peak_request_memory: usize,
} {
    const now = std.time.milliTimestamp();
    const uptime = now - self.start_time;
    const total = self.stats.total_requests.load(.monotonic);
    const failed = self.stats.failed_requests.load(.monotonic);
    const success_rate = if (total > 0)
        @as(f64, @floatFromInt(total - failed)) / @as(f64, @floatFromInt(total)) * 100.0
    else
        0.0;

    return .{
        .uptime_seconds = @divFloor(uptime, 1000),
        .active_connections = self.stats.active_connections.load(.monotonic),
        .total_requests = total,
        .failed_requests = failed,
        .success_rate = success_rate,
        .bytes_sent = self.stats.bytes_sent.load(.monotonic),
        .bytes_received = self.stats.bytes_received.load(.monotonic),
        .total_request_memory = self.stats.total_request_memory.load(.monotonic),
        .peak_request_memory = self.stats.peak_request_memory.load(.monotonic),
    };
}

pub const RequestContext = struct {
    arena: *std.heap.ArenaAllocator,
    params: ?std.StringHashMap(PathParam),
    query_params: ?std.StringHashMap([]const u8),
    headers: std.StringHashMap([]const u8),
    server: *HttpServer,

    pub fn deinit(self: *RequestContext) void {
        if (self.params) |*p| {
            // Free any allocated parameter values
            var param_iter = p.iterator();
            while (param_iter.next()) |entry| {
                switch (entry.value_ptr.*) {
                    .string => |str| self.server.router.allocator.free(str),
                    else => {},
                }
            }
            p.deinit();
        }
        if (self.query_params) |*q| {
            q.deinit();
        }
        self.headers.deinit();
        // self.arena.deinit();
    }
};

fn HandlerFn(comptime Params: type) type {
    return *const fn (*std.http.Server.Request, *RequestContext, Params) anyerror!void;
}

const ParamError = error{
    InvalidType,
    InvalidValue,
};

pub const ParamErrorInfo = struct {
    expected: []const u8,
    received: []const u8,
};

// Thread-local storage for the last error info
threadlocal var last_param_error: ?ParamErrorInfo = null;

fn parseParam(comptime T: type, value: []const u8) ParamError!T {
    switch (@typeInfo(T)) {
        .int => return std.fmt.parseInt(T, value, 10) catch {
            last_param_error = ParamErrorInfo{
                .expected = @typeName(T),
                .received = @typeName(@TypeOf(value)),
            };
            return error.InvalidType;
        },
        .float => return std.fmt.parseFloat(T, value) catch {
            last_param_error = ParamErrorInfo{
                .expected = @typeName(T),
                .received = @typeName(@TypeOf(value)),
            };
            return error.InvalidType;
        },
        .pointer => |ptr| {
            if (ptr.size == .Slice and ptr.child == u8) {
                return value;
            }
            last_param_error = ParamErrorInfo{
                .expected = "a list of bytes",
                .received = @typeName(@TypeOf(value)),
            };
            return error.InvalidType;
        },
        else => {
            last_param_error = ParamErrorInfo{
                .expected = @typeName(T),
                .received = @typeName(@TypeOf(value)),
            };
            return error.InvalidType;
        },
    }
}

// fn WrappedHandler(comptime Params: type, comptime pattern: []const u8, comptime handler: HandlerFn(Params)) type {
//     return struct {
//         pub fn wrapped(request: *std.http.Server.Request, req_ctx: *RequestContext) anyerror!void {
//             const params = buildParams(Params, pattern, request.head.target) catch |err| {
//                 switch (err) {
//                     error.InvalidType, error.InvalidValue => {
//                         if (last_param_error) |info| {
//                             const msg = std.fmt.allocPrint(
//                                 req_ctx.arena.allocator(),
//                                 "Invalid parameter - expected: {s}, received: {s}\n",
//                                 .{ info.expected, info.received },
//                             ) catch "couldn't parse parameter";

//                             try request.respond(msg, .{
//                                 .status = .bad_request,
//                                 .keep_alive = request.head.keep_alive,
//                             });
//                             return;
//                         }
//                     },
//                     else => return err,
//                 }
//                 return err;
//             };
//             try handler(request, req_ctx, params);
//         }
//     };
// }

pub fn Handler(comptime Params: type, pattern: []const u8) type {
    return struct {
        pub fn init(method: std.http.Method, comptime handler: HandlerFn(Params)) Route {
            comptime {
                var pattern_parts = std.mem.splitScalar(u8, pattern, '/');
                while (pattern_parts.next()) |part| {
                    if (part.len > 0 and part[0] == ':') {
                        const param_name = part[1..];
                        if (!@hasField(Params, param_name)) {
                            @compileError(std.fmt.comptimePrint("Route pattern parameter '{s}' not found in Params type", .{param_name}));
                        }
                    }
                }
            }

            const wrapped = struct {
                pub fn wrapped(request: *std.http.Server.Request, req_ctx: *RequestContext) anyerror!void {
                    const params = buildParams(Params, pattern, request.head.target) catch |err| {
                        switch (err) {
                            error.InvalidType, error.InvalidValue => {
                                if (last_param_error) |info| {
                                    const msg = std.fmt.allocPrint(
                                        req_ctx.arena.allocator(),
                                        "Invalid parameter - expected: {s}, received: {s}\n",
                                        .{ info.expected, info.received },
                                    ) catch "couldn't parse parameter";

                                    try request.respond(msg, .{
                                        .status = .bad_request,
                                        .keep_alive = request.head.keep_alive,
                                    });
                                    return;
                                }
                            },
                            else => return err,
                        }
                        return err;
                    };

                    try handler(request, req_ctx, params);
                }
            };
            // _ = wrapped;

            return Route{
                .pattern = pattern,
                .method = method,
                // .handler = WrappedHandler(Params, pattern, handler).wrapped,
                .handler = wrapped.wrapped,
            };
        }
    };
}

pub fn buildParams(comptime Params: type, pattern: []const u8, path: []const u8) !Params {
    var params: Params = undefined;
    const fields = std.meta.fields(Params);

    var pattern_parts = std.mem.splitScalar(u8, pattern, '/');
    var path_parts = std.mem.splitScalar(u8, path, '/');

    while (pattern_parts.next()) |pattern_part| {
        const path_part = path_parts.next() orelse return error.PathTooShort;

        if (pattern_part.len > 0 and pattern_part[0] == ':') {
            const param_name = pattern_part[1..];
            inline for (fields) |field| {
                if (std.mem.eql(u8, field.name, param_name)) {
                    @field(params, field.name) = try parseParam(field.type, path_part);
                }
            }
        }
    }

    return params;
}
