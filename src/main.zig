const std = @import("std");
const HttpServer = @import("http_server.zig").HttpServer;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const address = try std.net.Address.parseIp("127.0.0.1", 3005);

    var server = try HttpServer.init(allocator, .{
        .address = address,
        .handler = handleRequest,
        .log_level = .debug,
    });
    defer server.deinit(allocator);

    try server.start();
}

fn handleRequest(request: *std.http.Server.Request) !void {
    // Add artificial delay to simulate work
    std.time.sleep(1 * std.time.ns_per_s);

    const response_text = "Hello World!\n";
    try request.respond(response_text, .{
        .status = .ok,
        .keep_alive = request.head.keep_alive,
    });
}
