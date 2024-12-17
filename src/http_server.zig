const std = @import("std");
const Thread = std.Thread;

pub const HttpServer = struct {
    const Self = @This();

    // Configuration
    address: std.net.Address,
    max_connections: u16,
    queue_size: u16,
    socket: std.net.Server,
    handler: *const fn (*std.http.Server.Request) anyerror!void,

    // Internal state
    queue: ConnectionQueue,
    threads: []Thread,

    pub const Config = struct {
        address: std.net.Address,
        max_connections: u16 = 32,
        queue_size: u16 = 64,
        handler: *const fn (*std.http.Server.Request) anyerror!void,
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
        const socket = try config.address.listen(.{ .reuse_address = true });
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
            .queue = queue,
            .threads = threads,
        };
    }

    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.socket.deinit();
        self.queue.deinit(allocator);
        allocator.free(self.threads);
    }

    pub fn start(self: *Self) !void {
        std.debug.print("HTTP server listening on {}\n", .{self.address});

        // Initialize threads
        const Context = struct {
            queue: *ConnectionQueue,
            handler: *const fn (*std.http.Server.Request) anyerror!void,
        };

        const context = Context{ .queue = &self.queue, .handler = self.handler };

        for (self.threads) |*thread| {
            thread.* = try Thread.spawn(.{}, worker, .{context});
        }

        // Accept connections and add to queue
        while (true) {
            const conn = self.socket.accept() catch |err| {
                std.debug.print("Error accepting connection: {}\n", .{err});
                continue;
            };

            self.queue.push(conn) catch |err| {
                std.debug.print("Queue full, dropping connection: {}\n", .{err});
                conn.stream.close();
                continue;
            };
        }
    }
};

fn worker(context: anytype) !void {
    var read_buffer: [1024 * 4]u8 = undefined;

    while (true) {
        // Try to get a connection from the queue
        while (true) {
            if (context.queue.pop()) |conn| {
                handleConnection(conn, &read_buffer, context.handler) catch |err| {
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
) !void {
    defer conn.stream.close();

    var http_srv = std.http.Server.init(conn, read_buffer);

    while (true) {
        var request = http_srv.receiveHead() catch |err| {
            switch (err) {
                error.HttpConnectionClosing, error.HttpHeadersInvalid, error.HttpHeadersUnreadable, error.HttpRequestTruncated => break,
                else => {
                    std.debug.print("Unexpected error in connection: {}\n", .{err});
                    return err;
                },
            }
        };

        handler(&request) catch |err| {
            std.debug.print("Error in request handler: {}\n", .{err});
            break;
        };

        if (!request.head.keep_alive) break;
    }
}
