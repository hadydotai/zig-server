const std = @import("std");
const HttpServer = @import("http_server.zig").HttpServer;
const Route = @import("http_server.zig").Route;
const Router = @import("http_server.zig").Router;
const PathParam = @import("http_server.zig").PathParam;
const RequestContext = @import("http_server.zig").RequestContext;

fn handleUserProfile(request: *std.http.Server.Request, ctx: *RequestContext) !void {
    if (ctx.params) |p| {
        if (p.get("userId")) |param| {
            switch (param) {
                .string => |userId| {
                    const response = try std.fmt.allocPrint(
                        ctx.arena.allocator(),
                        "User Profile for: {s}\n",
                        .{userId},
                    );
                    try request.respond(response, .{
                        .status = .ok,
                        .keep_alive = request.head.keep_alive,
                    });
                },
                else => unreachable,
            }
        }
    }
}

fn handleNotFound(request: *std.http.Server.Request, ctx: *RequestContext) !void {
    _ = ctx;
    try request.respond("404 - Not Found\n", .{
        .status = .not_found,
        .keep_alive = request.head.keep_alive,
    });
}

fn handleRoot(request: *std.http.Server.Request, ctx: *RequestContext) !void {
    _ = ctx;
    try request.respond("Hello World!\n", .{
        .status = .ok,
        .keep_alive = request.head.keep_alive,
    });
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const address = try std.net.Address.parseIp("127.0.0.1", 3005);

    // Define routes
    const routes = [_]Route{
        .{
            .pattern = "/api/users/:userId",
            .method = .GET,
            .handler = handleUserProfile,
        },
        .{
            .pattern = "/*",
            .method = .GET,
            .handler = handleRoot,
        },
    };

    var server = try HttpServer.init(allocator, .{
        .address = address,
        .router = Router.init(allocator, &routes, handleNotFound),
        .log_level = .debug,
    });
    defer server.deinit(allocator);

    try server.start();
}
