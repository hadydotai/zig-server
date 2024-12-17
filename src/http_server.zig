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

pub const HttpServer = struct {
    const Self = @This();

    // Configuration
    address: std.net.Address,
    max_connections: u16,
    queue_size: u16,
    socket: std.net.Server,
    handler: *const fn (*std.http.Server.Request) anyerror!void,
    config: Config,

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
        handler: *const fn (*std.http.Server.Request) anyerror!void,
        read_buffer_size: usize = 1024 * 16,
        // connection_timeout_ms: u64 = 30_000,
        keep_alive_timeout_ms: u64 = 5_000,
        // max_header_size: usize = 1024 * 8,
        // max_body_size: usize = 1024 * 1024,
        log_level: LogLevel = .info,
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
            .handler = config.handler,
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
        self.socket.deinit();
        self.queue.deinit(allocator);
        allocator.free(self.threads);
    }

    pub fn start(self: *Self) !void {
        self.logFmt(.info, "HTTP server listening on {}", .{self.address});

        // Initialize threads
        const Context = struct {
            queue: *ConnectionQueue,
            handler: *const fn (*std.http.Server.Request) anyerror!void,
            config: *const Config,
        };

        const context = Context{
            .queue = &self.queue,
            .handler = self.handler,
            .config = &self.config,
        };

        // Start worker threads
        for (self.threads) |*thread| {
            thread.* = try Thread.spawn(.{}, worker, .{context});
        }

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
        // Close listening socket
        self.socket.deinit();
    }
};

fn worker(context: anytype) !void {
    var read_buffer: [1024 * 4]u8 = undefined;

    while (true) {
        // Try to get a connection from the queue
        while (true) {
            if (context.queue.pop()) |conn| {
                handleConnection(conn, &read_buffer, context.handler, context.config) catch |err| {
                    std.debug.print("Error handling connection: {}\n", .{err});
                };
                break;
            }
            std.time.sleep(1 * std.time.ns_per_ms);
        }
    }
}

fn handleConnection(
    conn: std.net.Server.Connection,
    read_buffer: []u8,
    handler: *const fn (*std.http.Server.Request) anyerror!void,
    config: *const HttpServer.Config,
) !void {
    defer conn.stream.close();

    // Set socket timeout
    // try conn.stream.setReadTimeout(config.connection_timeout_ms * std.time.ns_per_ms);
    // try conn.stream.setWriteTimeout(config.connection_timeout_ms * std.time.ns_per_ms);

    var http_srv = std.http.Server.init(conn, read_buffer);
    // http_srv.max_request_headers_size = config.max_header_size;
    // http_srv.max_request_body_size = config.max_body_size;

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

        last_activity = std.time.milliTimestamp();

        handler(&request) catch |err| {
            std.log.err("Handler error: {s}", .{@errorName(err)});
            try request.respond("Internal Server Error", .{ .status = .internal_server_error });
            break;
        };

        if (!request.head.keep_alive) break;
    }
}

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
    uptime_seconds: u64,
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
