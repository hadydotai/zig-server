const std = @import("std");
const Thread = std.Thread;
const log = std.log.scoped(.http_server);

pub const LogLevel = enum {
    debug,
    info,
    warn,
    err,
};

pub const ServerStats = struct {
    active_connections: std.atomic.Value(usize),
    total_requests: std.atomic.Value(u64),
    failed_requests: std.atomic.Value(u64),
    bytes_sent: std.atomic.Value(u64),
    bytes_received: std.atomic.Value(u64),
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
        errdefer params.deinit();

        for (self.routes) |route| {
            if (route.method != method) continue;

            if (try matchPattern(self.allocator, route.pattern, path, &params)) {
                return RouteMatch{
                    .handler = route.handler,
                    .params = params,
                };
            }
            params.clearRetainingCapacity();
        }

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
                try params.put(param_name, .{ .string = try allocator.dupe(u8, path_part) });
            } else if (pattern_part.len > 0 and pattern_part[0] == '*') {
                // This is a wildcard parameter
                const param_name = if (pattern_part.len > 1) pattern_part[1..] else "wildcard";
                const remaining_path = try std.mem.join(allocator, "/", &.{ path_part, path_parts.rest() });
                try params.put(param_name, .{ .string = remaining_path });
                return true;
            } else if (!std.mem.eql(u8, pattern_part, path_part)) {
                return false;
            }
        }

        return path_parts.next() == null; // Ensure we've consumed the entire path
    }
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

    // Internal state
    queue: ConnectionQueue,
    threads: []Thread,
    stats: ServerStats,
    log_level: LogLevel,
    shutdown_requested: std.atomic.Value(bool),

    pub const Config = struct {
        address: std.net.Address,
        max_connections: u16 = 32,
        queue_size: u16 = 64,
        router: Router,
        read_buffer_size: usize = 1024 * 16,
        keep_alive_timeout_ms: u64 = 5_000,
        log_level: LogLevel = .info,
    };

    const ThreadContext = struct {
        queue: *ConnectionQueue,
        config: *const Config,
    };

    const ConnectionQueue = struct {
        connections: []?std.net.Server.Connection,
        mutex: Thread.Mutex,
        used: usize,

        fn init(allocator: std.mem.Allocator, size: u16) !ConnectionQueue {
            const connections = try allocator.alloc(?std.net.Server.Connection, size);
            @memset(connections, null);
            return .{
                .connections = connections,
                .mutex = .{},
                .used = 0,
            };
        }

        fn deinit(self: *ConnectionQueue, allocator: std.mem.Allocator) void {
            allocator.free(self.connections);
        }

        fn push(self: *ConnectionQueue, conn: std.net.Server.Connection) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            if (self.used >= self.connections.len) {
                return error.QueueFull;
            }

            for (self.connections) |*slot| {
                if (slot.* == null) {
                    slot.* = conn;
                    self.used += 1;
                    return;
                }
            }
        }

        fn pop(self: *ConnectionQueue) ?std.net.Server.Connection {
            self.mutex.lock();
            defer self.mutex.unlock();

            for (self.connections) |*slot| {
                if (slot.*) |conn| {
                    slot.* = null;
                    self.used -= 1;
                    return conn;
                }
            }
            return null;
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) !Self {
        var socket = try config.address.listen(.{ .reuse_address = true });
        errdefer socket.deinit();

        var queue = try ConnectionQueue.init(allocator, config.queue_size);
        errdefer queue.deinit(allocator);

        const threads = try allocator.alloc(Thread, config.max_connections);
        errdefer allocator.free(threads);

        return Self{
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
            },
            .log_level = config.log_level,
            .shutdown_requested = std.atomic.Value(bool).init(false),
        };
    }

    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        // Signal threads to stop
        self.shutdown_requested.store(true, .release);

        // Wait for all threads to finish
        for (self.threads) |thread| {
            thread.join();
        }

        self.socket.deinit();
        self.queue.deinit(allocator);
        allocator.free(self.threads);
    }

    pub fn start(self: *Self) !void {
        self.logFmt(.info, "HTTP server listening on {}", .{self.address});

        // Initialize threads

        const context = ThreadContext{
            .queue = &self.queue,
            .config = &self.config,
        };

        // Start worker threads
        for (self.threads) |*thread| {
            thread.* = try Thread.spawn(.{}, worker, .{ self, context });
        }

        self.start_time = std.time.milliTimestamp();

        // Accept connections and add to queue
        while (!self.shutdown_requested.load(.acquire)) {
            const conn = self.socket.accept() catch |err| {
                if (err == error.ConnectionAborted) break;
                self.logFmt(.err, "Accept error: {s}", .{@errorName(err)});
                continue;
            };

            _ = self.stats.active_connections.fetchAdd(1, .monotonic);
            self.queue.push(conn) catch |err| {
                self.logFmt(.warn, "Queue full, dropping connection: {s}", .{@errorName(err)});
                conn.stream.close();
                _ = self.stats.active_connections.fetchSub(1, .monotonic);
                continue;
            };
        }
    }

    pub fn logFmt(self: *Self, level: LogLevel, comptime format: []const u8, args: anytype) void {
        if (@intFromEnum(level) >= @intFromEnum(self.log_level)) {
            switch (level) {
                .debug => log.debug(format, args),
                .info => log.info(format, args),
                .warn => log.warn(format, args),
                .err => log.err(format, args),
            }
        }
    }

    pub fn shutdown(self: *Self) void {
        self.shutdown_requested.store(true, .release);

        // Wait for active connections to finish
        while (self.stats.active_connections.load(.acquire) > 0) {
            std.time.sleep(10 * std.time.ns_per_ms);
        }

        // Close listening socket to prevent new connections
        self.socket.deinit();

        // Wait for all threads to finish
        for (self.threads) |thread| {
            thread.join();
        }
    }

    fn worker(self: *Self, context: HttpServer.ThreadContext) !void {
        var read_buffer: [1024 * 4]u8 = undefined;

        while (!self.shutdown_requested.load(.acquire)) {
            // Try to get a connection from the queue
            while (!self.shutdown_requested.load(.acquire)) {
                if (context.queue.pop()) |conn| {
                    self.handleConnection(conn, &read_buffer, context.config) catch |err| {
                        std.debug.print("Error handling connection: {}\n", .{err});
                    };
                    break;
                }
                std.time.sleep(1 * std.time.ns_per_ms);
            }
        }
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
                        std.log.err("Connection error: {s}", .{@errorName(err)});
                        return err;
                    },
                }
            };

            _ = self.stats.total_requests.fetchAdd(1, .monotonic);
            last_activity = std.time.milliTimestamp();

            // Create arena allocator for this request
            var arena = std.heap.ArenaAllocator.init(config.router.allocator);
            defer arena.deinit();

            var req_ctx = RequestContext{
                .arena = arena,
                .params = null,
                .server = self,
            };
            defer req_ctx.deinit();

            // Find matching route handler
            const route_match = (try config.router.match(request.head.target, request.head.method)) orelse {
                // No route found, send 404
                if (config.router.not_found_handler) |handler| {
                    try handler(&request, &req_ctx);
                } else {
                    try request.respond("Not Found\n", .{ .status = .not_found });
                }
                if (!request.head.keep_alive) break;
                continue;
            };

            // Set the matched params
            req_ctx.params = route_match.params;

            // Execute the route handler
            try route_match.handler(&request, &req_ctx);

            if (!request.head.keep_alive) break;
        }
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
} {
    const total = self.stats.total_requests.load(.monotonic);
    const failed = self.stats.failed_requests.load(.monotonic);
    const success_rate = if (total > 0)
        @as(f64, @floatFromInt(total - failed)) / @as(f64, @floatFromInt(total)) * 100.0
    else
        0.0;

    return .{
        .uptime_seconds = @divFloor(std.time.milliTimestamp() - self.start_time, 1000),
        .active_connections = self.stats.active_connections.load(.monotonic),
        .total_requests = total,
        .failed_requests = failed,
        .success_rate = success_rate,
        .bytes_sent = self.stats.bytes_sent.load(.monotonic),
        .bytes_received = self.stats.bytes_received.load(.monotonic),
    };
}

pub const RequestContext = struct {
    arena: std.heap.ArenaAllocator,
    params: ?std.StringHashMap(PathParam),
    server: *HttpServer,
    pub fn deinit(self: *RequestContext) void {
        if (self.params) |*p| {
            p.deinit();
        }
        self.arena.deinit();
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

fn makeWrappedHandler(comptime Params: type, comptime pattern: []const u8, comptime handler: HandlerFn(Params)) type {
    return struct {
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
}

pub fn Handler(comptime Params: type, comptime pattern: []const u8) type {
    return struct {
        pub fn init(comptime method: std.http.Method, comptime handler: HandlerFn(Params)) Route {
            comptime {
                const fields = std.meta.fields(Params);
                var pattern_parts = std.mem.splitScalar(u8, pattern, '/');
                var param_count: usize = 0;

                while (pattern_parts.next()) |part| {
                    if (part.len > 0 and part[0] == ':') {
                        const param_name = part[1..];
                        for (fields) |field| {
                            if (std.mem.eql(u8, field.name, param_name)) {
                                param_count += 1;
                                break;
                            } else {
                                if (!@hasField(Params, param_name)) {
                                    @compileError(std.fmt.comptimePrint("Route pattern parameter '{s}' not found in Params type", .{param_name}));
                                }
                            }
                        }
                    }
                }
                if (param_count != fields.len) {
                    @compileError("Route pattern parameters don't match Params type");
                }
            }

            return Route{
                .pattern = pattern,
                .method = method,
                .handler = makeWrappedHandler(Params, pattern, handler).wrapped,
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
