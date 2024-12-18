const std = @import("std");
const http_server = @import("http_server.zig");
const HttpServer = @import("http_server.zig").HttpServer;
const Route = @import("http_server.zig").Route;
const Router = @import("http_server.zig").Router;
const PathParam = @import("http_server.zig").PathParam;
const RequestContext = @import("http_server.zig").RequestContext;
const Handler = @import("http_server.zig").Handler;
const jwt = @import("jwt.zig");

const pubkey = @embedFile("public.pem");

// const UserParams = struct {
//     userId: u64,
// };

// const PipelineParams = struct {
//     // pipelineId: u64,
//     pipelineId: f32,
//     stageId: []const u8,
// };

// fn handleUser(request: *std.http.Server.Request, ctx: *RequestContext, params: UserParams) !void {
//     std.debug.print("User ID: {s}\n", .{ctx.params.?.get("userId").?.string});
//     const response = try std.fmt.allocPrint(
//         ctx.arena.allocator(),
//         "User ID: {d}\n",
//         .{params.userId},
//     );
//     try request.respond(response, .{
//         .status = .ok,
//         .keep_alive = request.head.keep_alive,
//     });
// }

// fn handlePipelineStage(request: *std.http.Server.Request, ctx: *RequestContext, params: PipelineParams) !void {
//     const response = try std.fmt.allocPrint(
//         ctx.arena.allocator(),
//         "Pipeline {d}, Stage {s}\n",
//         .{ params.pipelineId, params.stageId },
//     );
//     try request.respond(response, .{
//         .status = .ok,
//         .keep_alive = request.head.keep_alive,
//     });
// }

fn handleNotFound(request: *std.http.Server.Request, ctx: *RequestContext) !void {
    _ = ctx;
    try request.respond("404 - Not Found\n", .{
        .status = .not_found,
        .keep_alive = request.head.keep_alive,
    });
}

fn handleRoot(request: *std.http.Server.Request, ctx: *RequestContext) !void {
    // const msg = ctx.params.?.get("wildcard").?.string;
    // const full_msg = std.fmt.allocPrint(ctx.arena.allocator(), "The message you wrote {s}\n", .{msg}) catch "Hello World!";
    // try request.respond(full_msg, .{
    //     .status = .ok,
    //     .keep_alive = request.head.keep_alive,
    // });
    _ = ctx;
    try request.respond("Hello World!\n", .{
        .status = .ok,
        .keep_alive = request.head.keep_alive,
    });
}

// fn handleUserPost(request: *std.http.Server.Request, ctx: *RequestContext) !void {
//     const bodyReader = try request.reader();
//     const body = try bodyReader.readAllAlloc(ctx.arena.allocator(), 1024);

//     const UserData = struct {
//         name: []const u8,
//         email: []const u8,
//         age: u32,
//     };

//     const parsed = try std.json.parseFromSlice(UserData, ctx.arena.allocator(), body, .{});
//     defer parsed.deinit();

//     const response = try std.fmt.allocPrint(ctx.arena.allocator(), "Created user: {s} ({s}), age {d}\n", .{
//         parsed.value.name,
//         parsed.value.email,
//         parsed.value.age,
//     });

//     try request.respond(response, .{
//         .status = .created,
//         .keep_alive = request.head.keep_alive,
//     });
// }

// fn handleMetrics(request: *std.http.Server.Request, ctx: *RequestContext) !void {
//     const metrics = http_server.getMetrics(ctx.server);
//     const response = try std.fmt.allocPrint(ctx.arena.allocator(), "Metrics: {}\n", .{metrics});
//     try request.respond(response, .{
//         .status = .ok,
//         .keep_alive = request.head.keep_alive,
//     });
// }

fn handleJwtVerify(request: *std.http.Server.Request, ctx: *RequestContext) !void {
    const redirect_url = ctx.query_params.?.get("redirect_url").?;
    try request.respond(redirect_url, .{
        .status = .found,
        .keep_alive = request.head.keep_alive,
        .extra_headers = &[_]std.http.Header{
            .{
                .name = "Location",
                .value = redirect_url,
            },
        },
    });
}

fn handleJwt(request: *std.http.Server.Request, ctx: *RequestContext) !void {
    const token = ctx.query_params.?.get("jwt") orelse
        ctx.query_params.?.get("code") orelse
        ctx.query_params.?.get("id_token") orelse
        ctx.query_params.?.get("access_token") orelse {
        try request.respond("No token provided\n", .{
            .status = .bad_request,
            .keep_alive = request.head.keep_alive,
        });
        return;
    };

    const redirect_url = ctx.query_params.?.get("redirect_url") orelse {
        try request.respond("No redirect URL provided\n", .{
            .status = .bad_request,
            .keep_alive = request.head.keep_alive,
        });
        return;
    };

    const JwtData = struct {
        email: []const u8,
    };
    const jwt_data = try jwt.validate(JwtData, ctx.arena.allocator(), .HS256, token, .{
        .key = pubkey,
    });
    defer jwt_data.deinit();

    // const cookie = std.http.Cookie{
    //     .name = "jwt",
    //     .value = token,
    //     .expires = std.time.unixEpoch + std.time.Duration{ .seconds = 60 * 60 * 24 * 30 },
    // };
    const cookie_body = std.fmt.allocPrint(ctx.arena.allocator(), "jwt={s}; Max-Age=3600; Path=/", .{token}) catch "jwt=; Max-Age=3600; Path=/";

    const cookie = std.http.Header{
        .name = "Set-Cookie",
        .value = cookie_body,
    };

    try request.respond(redirect_url, .{
        .status = .found,
        .keep_alive = request.head.keep_alive,
        .extra_headers = &[_]std.http.Header{
            cookie,
            .{
                .name = "Location",
                .value = redirect_url,
            },
        },
    });
}

pub fn main() !void {
    if (@import("builtin").os.tag == .linux) {
        // Setup signal handlers for clean shutdown
        const sigint = std.os.linux.Sigaction{
            .handler = .{ .handler = signalHandler },
            .mask = std.os.linux.empty_sigset,
            .flags = 0,
        };
        const result = std.os.linux.sigaction(std.os.linux.SIG.INT, &sigint, null);
        if (result != 0) {
            std.debug.print("Failed to set up SIGINT handler: {}\n", .{result});
            return error.SignalSetupFailed;
        }
    }

    const address = try std.net.Address.parseIp("127.0.0.1", 3005);

    // Define routes
    const routes = [_]Route{
        .{
            .pattern = "/_hcms/mem/jwt/verify",
            .method = .GET,
            .handler = handleJwtVerify,
        },
        .{
            .pattern = "/_hcms/mem/jwt",
            .method = .POST,
            .handler = handleJwt,
        },
        .{
            .pattern = "/",
            .method = .GET,
            .handler = handleRoot,
        },
        // Handler(UserParams, "/api/users/:userId").init(.GET, handleUser),
        // Handler(PipelineParams, "/api/pipelines/:pipelineId/stages/:stageId").init(.GET, handlePipelineStage),
        // .{
        //     .pattern = "/api/users/:userId",
        //     .method = .POST,
        //     .handler = handleUserPost,
        // },
        // .{
        //     .pattern = "/metrics",
        //     .method = .GET,
        //     .handler = handleMetrics,
        // },
        // .{
        //     .pattern = "/",
        //     .method = .GET,
        //     .handler = handleRoot,
        // },
    };

    var server = try HttpServer.init(.{
        .address = address,
        .routes = &routes,
        .not_found_handler = handleNotFound,
        .log_level = .info,
        .debug_metrics = true,
        .max_connections = 128,
        .queue_size = 256,
    });
    defer {
        std.debug.print("\nInitiating server shutdown...\n", .{});
        server.deinit();
    }

    server_ref = &server;

    try server.start();
}

var server_ref: ?*HttpServer = null;

fn signalHandler(sig: c_int) callconv(.C) void {
    std.debug.print("\nReceived signal {d}, shutting down...\n", .{sig});
    if (server_ref) |server| {
        server.shutdown();
    }
}
