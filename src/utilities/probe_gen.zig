const std = @import("std");
const builtin = @import("builtin");
const lma = @import("lma");
const nargs = @import("nargs");
const opt = nargs.options;

const max_network = lma.constants.network.max_network;
const probing = lma.pipeline.match.probing;

pub fn main(init: std.process.Init) !void {
    var args = try Cli.init(init.gpa, init.io, init.minimal.args) orelse return;
    defer args.deinit(init.gpa);

    const date: [15]u8 = date: {
        const stem, _ = std.mem.cutScalar(u8, args.input, '.') orelse break :date null;
        var iter = std.mem.splitBackwardsScalar(u8, stem, '_');
        _ = iter.next() orelse break :date null;
        const time = iter.next() orelse break :date null;
        if (time.len != 6) break :date null;
        const date = iter.next() orelse break :date null;
        if (date.len != 6) break :date null;
        break :date "20".* ++ date[0..6].* ++ ".".* ++ time[0..6].*;
    } orelse {
        std.log.err("Bad input file name {q}, expected {q}.", .{ args.input, "{NAME}_{DATE}_{TIME}_{ANALYZED}.dat(.gz)" });
        return error.BadName;
    };

    const reference_epoch: u64 = epoch: {
        const h = std.fmt.parseInt(u64, date[9..11], 10) catch break :epoch null;
        const m = std.fmt.parseInt(u64, date[11..13], 10) catch break :epoch null;
        const s = std.fmt.parseInt(u64, date[13..15], 10) catch break :epoch null;
        break :epoch s + 60 * (m + 60 * h);
    } orelse {
        std.log.err("Bad time ({q}) in input file name {q}.", .{ date[9..15], args.input });
        return error.BadName;
    };

    var rw_buffer: [1024]u8 = undefined;

    var points: lma.data.Point.List = .init(init.gpa);
    defer points.deinit();
    {
        const file = try std.Io.Dir.cwd().openFile(init.io, args.input, .{});
        defer file.close(init.io);

        var file_reader = file.reader(init.io, &rw_buffer);
        if (std.ascii.endsWithIgnoreCase(args.input, ".gz") or
            std.ascii.endsWithIgnoreCase(args.input, ".gzip"))
        {
            var gzip_buffer: [std.compress.flate.max_window_len]u8 = undefined;
            var flate: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, &gzip_buffer);

            lma.data.Point.dat.read(&points, &flate.reader) catch |e| switch (e) {
                error.ReadFailed => {
                    switch (flate.err.?) {
                        error.ReadFailed => return file_reader.err.?,
                        else => |err| return err,
                    }
                },
                else => |err| return err,
            };
        } else {
            try lma.data.Point.dat.read(&points, &file_reader.interface);
        }
    }

    var network: lma.data.Station.List = .init(init.gpa);
    defer network.deinit();
    for (args.stations) |file_name| {
        const file = try std.Io.Dir.cwd().openFile(init.io, file_name, .{});
        defer file.close(init.io);

        var file_reader = file.reader(init.io, &rw_buffer);
        try lma.data.Station.gps.read(&network, &file_reader.interface, &date);
    }
    const network_size = network.stations.items.len;

    var locations: [max_network]lma.math(f32).Vec = undefined;
    for (network.stations.items, 0..) |station, idx| {
        locations[idx] = lma.pipeline.transform.gpsToXYZ(f64, station.gpsLocation()).cast(f32).build();
    }

    var signals: [max_network]lma.data.Signal.List = @splat(.init(init.gpa));
    defer for (&signals) |*signal| signal.deinit();
    for (args.signals) |pattern| {
        var iter = try pattern.iterator(init.io, null);
        defer iter.deinit();

        while (try iter.next()) |entry| {
            const idx = for (network.stations.items, 0..) |station, idx| {
                if (std.mem.find(u8, entry.basename, station.name)) |_| break idx;
            } else {
                std.log.err("Bad signal file name {q} (at {q}).", .{ entry.basename, entry.path });
                return error.BadName;
            };

            const file = try entry.dir.openFile(init.io, entry.basename, .{});
            defer file.close(init.io);

            var file_reader = file.reader(init.io, &rw_buffer);
            try lma.data.Signal.dat.read(&signals[idx], &file_reader.interface, .{});
        }
    }

    var times: [max_network][]const f64 = @splat(&.{});
    defer for (&times) |time| init.gpa.free(time);
    for (0..network_size) |idx| {
        const items = signals[idx].array.items;
        const time = try init.gpa.alloc(f64, items.len);
        times[idx] = time;
        const delay = lma.nano.fromNano(f64, network.stations.items[idx].delay);
        for (signals[idx].headers.items, 0..) |header, header_idx| {
            const second: f64 = @floatFromInt(signals[idx].start_epoch - reference_epoch + header_idx);
            for (header.start..header.end()) |i| {
                time[i] = second + lma.nano.fromNano(f64, items[i].nanosecond) + delay;
            }
        }
    }

    var signal_count: u32 = 0;
    for (points.array.items) |elem| {
        signal_count += @popCount(elem.station_mask);
    }

    var probe: probing.List = .init(init.gpa);
    defer probe.deinit();

    probe.range = .{ .start = points.start_epoch, .end = points.start_epoch + points.headers.items.len };
    try probe.entries.ensureTotalCapacity(probe.allocator, points.array.items.len);
    try probe.map.ensureTotalCapacity(probe.allocator, signal_count);
    try probe.signal_ids.ensureTotalCapacity(probe.allocator, signal_count);

    const min_lz = lma.data.Point.mask_size - network_size;
    var last: [max_network]?usize = @splat(null);
    for (points.headers.items, 0..) |header, header_idx| {
        const second: f64 = @floatFromInt(points.start_epoch - reference_epoch + header_idx);
        for (header.start..header.end()) |i| {
            const elem: *const lma.data.Point = &points.array.items[i];
            const t = second + lma.nano.fromNano(f64, elem.nanosecond);
            const mask = elem.station_mask;

            probe.entries.appendAssumeCapacity(.{
                .epoch = points.start_epoch + header_idx,
                .latitude = elem.latitude,
                .longitude = elem.longitude,
                .altitude = elem.altitude,
                .nanosecond = elem.nanosecond,
                .emissions = .init(@intCast(probe.signal_ids.items.len), @popCount(mask)),
            });

            var count: u8 = 0;
            std.debug.assert(min_lz <= @clz(mask));
            for (0..network_size) |idx| {
                if (mask & (@as(u32, 1) << @intCast(idx)) == 0) continue;
                const xyz = lma.pipeline.transform.gpsToXYZ(f32, elem.gps());
                const dist = lma.math(f32).vector.norm2(locations[idx] - xyz.build());
                last[idx] = search(t + dist / args.c_speed, times[idx], last[idx]);
                const h_index: HeaderIndex = .find(last[idx].?, signals[idx].headers.items);
                const signal_id: probing.SignalId = .{
                    .index = h_index.index,
                    .offset = count,
                    .station = @intCast(idx),
                    .time = .fromEpoch(signals[idx].start_epoch + h_index.header),
                };
                probe.signal_ids.appendAssumeCapacity(signal_id);
                var get_or_put = probe.map.getOrPutAssumeCapacity(signal_id.toKey());
                while (get_or_put.found_existing) {
                    @branchHint(.unlikely);
                    var next_key = get_or_put.key_ptr.*;
                    next_key.offset, const overflow = @addWithOverflow(next_key.offset, 1);
                    if (overflow == 1) {
                        @branchHint(.cold);
                        std.log.warn("Entry {any} duplicated too many times.", .{signal_id.toKey()});
                        break;
                    }
                    get_or_put = probe.map.getOrPutAssumeCapacity(next_key);
                } else {
                    get_or_put.value_ptr.* = @intCast(i);
                }
                count += 1;
            }
        }
    }

    switch (args.mode) {
        .save => |mode| {
            const file = try std.Io.Dir.cwd().createFile(init.io, mode.save, .{});
            defer file.close(init.io);
            var file_writer = file.writer(init.io, &rw_buffer);

            try probing.dat.write(&probe, &file_writer.interface);
        },
        .compare => |mode| {
            _ = mode;
            @panic("TODO");
        },
    }
}

fn greaterThan(needle: f64, value: f64) bool {
    return needle > value;
}

fn search(needle: f64, haystack: []const f64, maybe_hint: ?usize) usize {
    std.debug.assert(haystack.len > 0);
    const gt = greaterThan;
    const partition = if (maybe_hint) |hint| blk: {
        if (gt(needle, haystack[hint])) {
            var low: usize = hint;
            var skip: usize = 1;
            while (low +| skip < haystack.len) {
                if (gt(needle, haystack[low + skip])) {
                    low += skip;
                    skip <<|= 1;
                } else break;
            } else {
                skip = haystack.len - low;
            }
            break :blk low + std.sort.partitionPoint(f64, haystack[low..][0..skip], needle, gt);
        } else {
            loop: switch (hint -| 1) {
                else => |idx| if (gt(needle, haystack[idx])) break :blk idx + 1 else continue :loop idx - 1,
                0 => if (gt(needle, haystack[0])) break :blk 1 else break :blk 0,
            }
        }
    } else std.sort.partitionPoint(f64, haystack, needle, gt);
    if (partition >= haystack.len) return partition - 1;
    if (@abs(needle - haystack[partition]) <= @abs(needle - haystack[partition -| 1])) {
        return partition;
    } else {
        return partition -| 1;
    }
}

const HeaderIndex = struct {
    header: u64,
    index: u32,

    const Slice = lma.index.SubSlice;

    fn endsBefore(idx: usize, sub_slice: Slice) bool {
        return sub_slice.end() < idx;
    }

    fn find(base_index: usize, headers: []const Slice) HeaderIndex {
        const header = std.sort.partitionPoint(Slice, headers, base_index, endsBefore);
        return .{
            .header = header,
            .index = @as(u32, @intCast(base_index)) - headers[header].start,
        };
    }
};

const Cli = struct {
    input: []const u8,
    stations: []const []const u8,
    signals: []nargs.params.io.Glob.Pattern,
    excluded_signals: []const []const u8,
    c_speed: f64,
    mode: Mode,

    const Mode = union(enum) {
        save: Save,
        compare: Compare,

        const Save = struct {
            save: []const u8,
        };

        const Compare = struct {
            input: []const u8,
        };
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, args: std.process.Args) error{ParseFailure}!?Cli {
        var buffer: [128]u8 = undefined;
        var tokenizer = nargs.Tokenizer.initFromArgs(gpa, args, true) catch @panic("OOM");
        defer tokenizer.deinit();
        var diag: nargs.Diagnostic = .init(gpa, .{
            .continue_on_error = true,
            .log_errors = true,
            .special_flags = .init(.{
                .help = nargs.Diagnostic.Config.token_list.help,
                .version = &.{},
            }),
        });
        defer diag.deinit();

        var mem = command.initMemory().*;
        while (tokenizer.peek()) |token| {
            if (command.parse(&mem, &tokenizer, &diag) == .no_match) {
                tokenizer.discardAssumeToken();
                diag.log(.unused_token, "", token);
            }
        }

        if (diag.special_flags.get(.help)) {
            var stdout: std.Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
            command.info.formatTree(.fancy).format(&stdout.interface) catch {};
            stdout.flush() catch {};
            return null;
        } else if (diag.special_flags.get(.version)) unreachable;

        var out: Cli = undefined;
        command.init(&mem, &diag, gpa, &out) catch {};
        if (diag.error_list.items.len > 0) {
            for (diag.error_list.items) |info| {
                std.log.err("{f}", .{info});
            }
            std.log.info("Use \"probegen --help\" to see available options.", .{});
            return error.ParseFailure;
        } else return out;
    }

    pub fn deinit(self: *Cli, gpa: std.mem.Allocator) void {
        command.deinit(gpa, self);
    }

    const command: nargs.Node(Cli) = .build(opt.Groups, .any(.{ .name = "probegen" }, .{
        .input = .build(opt.Named, .single(.string, .{
            .name = "input",
            .description = "Points to extract probes.",
            .display = "FILE",
            .short = .auto,
        })),
        .stations = .build(opt.Named, .slice(.string, .{ .min = 1 }, .{
            .name = "stations",
            .description = "File with station data.",
            .display = "FILE",
            .short = .auto,
        })),
        .signals = .build(opt.Named, .slice(.wrap(nargs.params.io.Glob), .{ .min = 1 }, .{
            .name = "signals",
            .description = "Glob pattern for all signal input files.",
            .display = "GLOB",
            .short = .set('S'),
        })),
        .excluded_signals = .build(opt.Named, .slice(.string, .{}, .{
            .name = "excluded-signals",
            .description = "Stations to exclude by name. Only the station name is necessary.",
            .display = "NAME",
            .default = .init(&.{}, "none"),
        })),
        .c_speed = .build(opt.Named, .single(.floating(.{ .min = .open(2e8), .max = .open(3e8) }), .{
            .name = "light-speed",
            .description = "Light speed constant.",
            .alternatives = &.{
                .shortcut("lma-light-speed", lma.pipeline.ToaSolver.c, "Light speed from this lma implementation."),
                .shortcut("nm-light-speed", 299_745_308.063, "Light speed from New Mexico implementation."),
            },
        })),
        .mode = .build(opt.Groups, .exclusive(.{ .name = "Mode" }, .save, .{
            .save = .build(opt.Groups, .any(.{ .name = "Save", .show = .hidden }, .{
                .save = .build(opt.Named, .single(.string, .{
                    .name = "save",
                    .description = "Generated probe file.",
                    .display = "FILE",
                    .short = .auto,
                })),
            })),
            .compare = .build(opt.Groups, .any(.{ .name = "Compare", .show = .hidden }, .{
                .input = .build(opt.Named, .single(.string, .{
                    .name = "compare",
                    .description = "Additional points to compare extracted probes.",
                    .display = "FILE",
                })),
            })),
        })),
    }));
};
