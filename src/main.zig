const jwt = @import("jwt.zig");

const std = @import("std");
const http = std.http;
const json = std.json;
const Thread = std.Thread;

const public_key = @embedFile("public.key");

// Increase max connections and add queue size
const max_connections = 32;
const connection_queue_size = 64;

// Add a thread-safe connection queue
const ConnectionQueue = struct {
    connections: [connection_queue_size]?std.net.Server.Connection,
    mutex: std.Thread.Mutex,
    used: usize,

    fn init() ConnectionQueue {
        return .{
            .connections = .{null} ** connection_queue_size,
            .mutex = .{},
            .used = 0,
        };
    }

    fn push(self: *ConnectionQueue, conn: std.net.Server.Connection) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.used >= connection_queue_size) {
            return error.QueueFull;
        }

        for (&self.connections) |*slot| {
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

        for (&self.connections) |*slot| {
            if (slot.*) |conn| {
                slot.* = null;
                self.used -= 1;
                return conn;
            }
        }
        return null;
    }
};

pub fn main() !void {
    const address: std.net.Address = try std.net.Address.parseIp("127.0.0.1", 3005);
    var socket_srv = try address.listen(.{
        .reuse_address = true,
    });
    defer socket_srv.deinit();
    std.debug.print("HubSpot Mock server listening on {}\n", .{address});

    // Create connection queue
    var queue = ConnectionQueue.init();

    // Create thread pool
    var threads: [max_connections]Thread = undefined;

    // Initialize threads
    for (&threads) |*thread| {
        thread.* = try Thread.spawn(.{}, handleConnection, .{&queue});
    }

    // Accept connections and add to queue
    while (true) {
        const conn = socket_srv.accept() catch |err| {
            std.debug.print("Error accepting connection: {}\n", .{err});
            continue;
        };

        queue.push(conn) catch |err| {
            std.debug.print("Queue full, dropping connection: {}\n", .{err});
            conn.stream.close();
            continue;
        };
    }
}

fn handleConnection(queue: *ConnectionQueue) !void {
    var read_buffer: [1024 * 4]u8 = undefined;

    while (true) {
        // Try to get a connection from the queue
        while (true) {
            if (queue.pop()) |conn| {
                handleSingleConnection(conn, &read_buffer) catch |err| {
                    std.debug.print("Error handling connection: {}\n", .{err});
                };
                break;
            }
            std.time.sleep(1 * std.time.ns_per_ms);
        }
    }
}

fn handleSingleConnection(conn: std.net.Server.Connection, read_buffer: []u8) !void {
    defer conn.stream.close();

    var http_srv = http.Server.init(conn, read_buffer);

    while (true) {
        var request = http_srv.receiveHead() catch |err| {
            switch (err) {
                error.HttpConnectionClosing, error.HttpHeadersInvalid, error.HttpHeadersUnreadable, error.HttpRequestTruncated => break, // Clean exit for expected connection ends
                else => {
                    std.debug.print("Unexpected error in connection: {}\n", .{err});
                    return err;
                },
            }
        };

        handle_request(&request) catch |err| {
            std.debug.print("Error handling request: {}\n", .{err});
            break;
        };

        if (!request.head.keep_alive) break;
    }
}

fn handle_request(request: *http.Server.Request) !void {
    // Add artificial delay to simulate work
    std.time.sleep(1 * std.time.ns_per_s);

    const response_text = "Hello World!\n";
    try request.respond(response_text, .{
        .status = .ok,
        .keep_alive = request.head.keep_alive, // Respect the client's keep-alive preference
    });
}
