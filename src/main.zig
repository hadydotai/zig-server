const std = @import("std");
const http_server = @import("http_server.zig");
const HttpServer = @import("http_server.zig").HttpServer;
const Route = @import("http_server.zig").Route;
const Router = @import("http_server.zig").Router;
const PathParam = @import("http_server.zig").PathParam;
const RequestContext = @import("http_server.zig").RequestContext;
const Handler = @import("http_server.zig").Handler;

const UserParams = struct {
    userId: u64,
};

const PipelineParams = struct {
    pipelineId: u64,
    stageId: []const u8,
};

fn handleUser(request: *std.http.Server.Request, ctx: *RequestContext, params: UserParams) !void {
    const response = try std.fmt.allocPrint(
        ctx.arena.allocator(),
        "User ID: {d}\n",
        .{params.userId},
    );
    try request.respond(response, .{
        .status = .ok,
        .keep_alive = request.head.keep_alive,
    });
}

fn handlePipelineStage(request: *std.http.Server.Request, ctx: *RequestContext, params: PipelineParams) !void {
    const response = try std.fmt.allocPrint(
        ctx.arena.allocator(),
        "Pipeline {d}, Stage {s}\n",
        .{ params.pipelineId, params.stageId },
    );
    try request.respond(response, .{
        .status = .ok,
        .keep_alive = request.head.keep_alive,
    });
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
        blk: {
            var route = Handler(UserParams, "/api/users/:userId");
            route.method = .GET;
            route.handler = struct {
                fn wrapped(request: *std.http.Server.Request, ctx: *RequestContext) anyerror!void {
                    const params = try http_server.buildParams(UserParams, "/api/users/:userId", request.head.target);
                    try handleUser(request, ctx, params);
                }
            }.wrapped;
            break :blk route;
        },
        blk: {
            var route = Handler(PipelineParams, "/api/pipelines/:pipelineId/stages/:stageId");
            route.method = .GET;
            route.handler = struct {
                fn wrapped(request: *std.http.Server.Request, ctx: *RequestContext) anyerror!void {
                    const params = try http_server.buildParams(PipelineParams, "/api/pipelines/:pipelineId/stages/:stageId", request.head.target);
                    try handlePipelineStage(request, ctx, params);
                }
            }.wrapped;
            break :blk route;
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
