const std = @import("std");

const root = @import("main.zig");
const cli = @import("cli.zig");

const lma = @import("lma");
const math = lma.math(ToaSolver.Float);
const match = lma.pipeline.match;
const network = lma.constants.network;

const ToaSolver = lma.pipeline.ToaSolver;
const Signal = lma.data.Signal;
const Point = lma.data.Point;
const Float = match.Float;

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    stations: lma.data.Station.List,
    signals: []const Signal.List,
    config: cli.Options.Config,
    span: lma.index.SubSlice,
) RunError!RunReturn {
    var station_points_buffer: [network.max_network]math.Vec = undefined;
    const station_points: []math.Vec = station_points_buffer[0..stations.stations.items.len];
    for (stations.stations.items, station_points) |station, *station_point| {
        station_point.* = lma.pipeline.transform.gpsToXYZ(ToaSolver.Float, station.point()).build();
    }

    // Verbose timing start total and per process
    const timer_start: std.Io.Timestamp = .now(io, .real);
    const resource_start: std.Io.Timestamp = .now(io, .cpu_process);

    const workers: u32 = @max(1, @divFloor(span.size + config.chunk.seconds / 2, config.chunk.seconds));
    const work: u32 = @divCeil(span.size, workers);

    const futures = try gpa.alloc(std.Io.Future(RunError!RunReturn), workers);
    defer gpa.free(futures);
    const outputs = try gpa.alloc(Point.List, workers);
    defer gpa.free(outputs);
    var statistics: ToaSolver.Statistics = .{};
    for (0..workers) |worker| {
        const work_start: u32 = span.start + lma.cast.as(u32, worker) * work;
        futures[worker] = io.async(runChunk, .{
            io,
            gpa,
            station_points,
            signals,
            config,
            .initRange(work_start, @min(work_start + work, span.end())),
            null,
            .{},
        });
    }
    defer for (futures) |*future| {
        var result = future.cancel(io) catch continue;
        result.points.deinit();
    };
    var output: Point.List = join: {
        for (futures, outputs) |*in, *out| {
            const results = try in.await(io);
            out.* = results.points;
            statistics.add(&results.stats);
        }
        break :join Point.List.concatenate(outputs, gpa) catch |e| switch (e) {
            error.OutOfMemory => |err| return err,
            error.OverlappingHeader => unreachable,
        };
    };
    errdefer output.deinit();

    output.epochApplyShift({}, sortSegment) catch unreachable;
    try output.epochApplyShift({}, shiftBack);
    output.epochApplyShift({}, sortSegment) catch unreachable;

    if (config.verbose) bad_out: {
        var rw_buffer: [1024]u8 = undefined;
        var stdout: std.Io.File.Writer = .initStreaming(.stdout(), io, &rw_buffer);
        defer stdout.flush() catch {};
        stdout.interface.print("{f}", .{statistics.formatWithStations(&stations)}) catch break :bad_out;
        const timer_end: std.Io.Timestamp = .now(io, .real);
        const resource_end: std.Io.Timestamp = .now(io, .cpu_process);
        stdout.interface.print(
            "Wall time: {d}s\n",
            .{lma.cast.to(f64, std.Io.Timestamp.durationTo(timer_start, timer_end).toNanoseconds()) / std.time.ns_per_s},
        ) catch break :bad_out;
        stdout.interface.print(
            "Process time: {d}s\n",
            .{lma.cast.to(f64, std.Io.Timestamp.durationTo(resource_start, resource_end).toNanoseconds()) / std.time.ns_per_s},
        ) catch break :bad_out;
    }

    return .{ .points = output, .stats = statistics };
}

pub fn runProbe(
    io: std.Io,
    gpa: std.mem.Allocator,
    stations: lma.data.Station.List,
    signals: []const Signal.List,
    probes: match.probing.List,
    config: cli.Options.Config,
) RunError!void {
    var station_points_buffer: [network.max_network]math.Vec = undefined;
    const station_points: []math.Vec = station_points_buffer[0..stations.stations.items.len];
    for (stations.stations.items, station_points) |station, *station_point| {
        station_point.* = lma.pipeline.transform.gpsToXYZ(ToaSolver.Float, station.point()).build();
    }

    var info: Dispatch.probe.Info = .{
        .allocator = probes.allocator,
        .data = &probes,
        .old = try .initCapacity(probes.allocator, probes.entries.items.len),
        .new = .empty,
    };
    defer no_log: {
        const dir = std.Io.Dir.createDirPathOpen(.cwd(), io, ".probe", .{}) catch break :no_log;
        defer dir.close(io);

        var name_buffer = "probe-??:??:??+??:??.csv".*;
        const start = probes.range.?.start;
        const size = probes.range.?.end - probes.range.?.start;
        const out_name = std.fmt.bufPrint(
            &name_buffer,
            "probe-{d:0>2}:{d:0>2}:{d:0>2}+{d:0>2}:{d:0>2}.csv",
            .{
                @mod(start / 3600, 24),
                @mod(start / 60, 60),
                @mod(start, 60),
                @mod(size / 60, 60),
                @mod(size, 60),
            },
        ) catch @panic("Name buffer out of sync.");

        const file = dir.createFile(io, out_name, .{}) catch break :no_log;
        defer file.close(io);

        var out_buffer: [1024]u8 = undefined;
        var out = file.writer(io, &out_buffer);
        out.interface.writeAll(
            "time,lat,lon,alt,solver,state\n",
        ) catch break :no_log;

        var found: usize, var missed: usize, var new: usize = .{ 0, 0, 0 };
        for (info.old.items) |p| {
            out.interface.print(
                "{d},{d},{d},{d},{s},{s}\n",
                .{ p.time, p.lat, p.lon, p.alt, @tagName(p.solver), @tagName(p.matching) },
            ) catch break :no_log;
            switch (p.matching) {
                .found => {
                    found += 1;
                },
                .missed => {
                    missed += 1;
                },
                else => unreachable,
            }
        }
        for (info.new.items) |p| {
            switch (p.matching) {
                .new => {
                    new += 1;
                    out.interface.print(
                        "{d},{d},{d},{d},{s},{s}\n",
                        .{ p.time, p.lat, p.lon, p.alt, @tagName(p.solver), @tagName(p.matching) },
                    ) catch break :no_log;
                },
                else => {},
            }
        }
        out.flush() catch break :no_log;

        std.debug.print("F:{d} M:{d} N:{d}\n", .{ found, missed, new });
        std.debug.print("O: +{d} -{d} ({d}) N: +{d} -{d} ({d})\n", .{
            found,
            missed,
            info.old.items.len,
            info.new.items.len - new,
            new,
            info.new.items.len,
        });

        info.old.deinit(info.allocator);
        info.new.deinit(info.allocator);
    }

    for (probes.entries.items) |entry| {
        const probe_solver: Dispatch.probe.Solver = for (entry.emissions.get(probes.signal_ids.items)) |signal_id| {
            if (!signal_id.time.eql(.fromEpoch(entry.epoch))) break .none;
        } else .unknown;

        info.old.appendAssumeCapacity(.{
            .time = @as(f64, @floatFromInt(entry.epoch)) + lma.nano.fromNano(f64, entry.nanosecond),
            .lat = entry.latitude,
            .lon = entry.longitude,
            .alt = entry.altitude,
            .solver = probe_solver,
            .matching = .missed,
        });
    }

    var out = try runChunk(io, gpa, station_points, signals, config, .init(
        @intCast(probes.range.?.start % (24 * 60 * 60)),
        @intCast(probes.range.?.end - probes.range.?.start),
    ), &info, .{});

    out.points.deinit();
}

const RunError = error{ Canceled, OutOfMemory };
const RunReturn = struct {
    points: Point.List,
    stats: ToaSolver.Statistics,
};

comptime {
    // Footer can get zeroed/corrupted while awaiting if the result alignment is greater than the context alignment.
    // Reason: IO Threaded doesn't account for max_result_misalignment when allocating the Future, allowing for out of bounds.
    // ISSUE: https://codeberg.org/ziglang/zig/issues/37586
    const FnArgs = std.meta.ArgsTuple(@TypeOf(runChunk));
    const Result = RunError!RunReturn;
    const fn_alignment = @alignOf(FnArgs);
    const fn_size = @sizeOf(FnArgs);
    const result_alignment = @alignOf(Result);
    // Check for any alignment of context, result won't require extra alignment
    std.debug.assert(std.mem.isAligned(0 + fn_size, result_alignment));
    std.debug.assert(std.mem.isAligned(fn_alignment + fn_size, result_alignment));
}

// Alter the size and alignment of runChunk to circumvent
// ISSUE: https://codeberg.org/ziglang/zig/issues/37586
const Align = struct {
    _: u8 align(@alignOf(RunError!RunReturn)) = 0,
};

pub fn runChunk(
    io: std.Io,
    gpa: std.mem.Allocator,
    stations: []math.Vec,
    full_signals: []const Signal.List,
    config: cli.Options.Config,
    span: lma.index.SubSlice,
    probe_info: ?*Dispatch.probe.Info,
    _: Align,
) RunError!RunReturn {
    const count: u32 = @intCast(stations.len);
    const shape: lma.grid.Shape = .init(count, count);

    // Calculate distance and time matrix
    const matrix_size: u16 = @as(u16, network.max_network) * @as(u16, network.max_network);
    var distance_matrix_buffer: [matrix_size]Float = undefined;
    const distance_matrix: []Float = distance_matrix_buffer[0..shape.size];
    var time_matrix_buffer: [matrix_size]u32 = undefined;
    const time_matrix: []u32 = time_matrix_buffer[0..shape.size];
    for (stations, 0..) |station1, row| {
        for (stations, 0..) |station2, col| {
            distance_matrix[shape.ravel(row, col)] = @floatCast(math.vector.norm2(station1 - station2));
            time_matrix[shape.ravel(row, col)] = lma.nano.toNano(distance_matrix[shape.ravel(row, col)] / lma.constants.c);
        }
    }

    // Prepare output signal
    var output: Point.List = .init(gpa);
    output.start_epoch = span.start;
    errdefer output.deinit();

    // Stack allocate buffer for all signals data
    var signal_buffer: [network.max_network][]const Signal = @splat(&.{});
    const signals: [][]const Signal = signal_buffer[0..count];

    var weight_arrays: [network.max_network]std.ArrayList(Float) = @splat(.empty);
    defer for (&weight_arrays) |*weight_array| weight_array.deinit(gpa);
    var weight_buffer: [network.max_network][]Float = @splat(&.{});
    const weights: [][]Float = weight_buffer[0..count];

    // Stack and heap allocate cross-correlation buffer
    const step: match.correlation.Step = comptime .fromStep(0.000_004_000);
    var correlation_buffer_size: usize = 0;
    for (0..count) |row| {
        if (full_signals[row].empty()) continue;
        for (0..row) |col| {
            if (row == col) continue;
            if (full_signals[col].empty()) continue;
            const dist = distance_matrix[shape.ravel(row, col)];
            correlation_buffer_size += 2 * root.correlation_size(dist, step);
        }
    }

    var aux_correlation_buffer: [root.correlation_size(root.max_distance, step)]Float = undefined;
    var pair_slices_buffer: [matrix_size]lma.index.SubSlice = @splat(.init(0, 0));
    const pair_slices: []lma.index.SubSlice = pair_slices_buffer[0..shape.size];
    const dual_correlation_buffer = try gpa.alloc(Float, correlation_buffer_size);
    defer gpa.free(dual_correlation_buffer);
    const loglikelihood_buffer = try gpa.alloc(Float, correlation_buffer_size);
    defer gpa.free(loglikelihood_buffer);

    var pair_start: u32 = 0;
    for (0..count) |row| {
        if (full_signals[row].empty()) continue;
        for (0..row) |col| {
            if (row == col) continue;
            if (full_signals[col].empty()) continue;
            const dist = distance_matrix[shape.ravel(row, col)];
            const size = root.correlation_size(dist, step);
            pair_slices_buffer[shape.ravel(row, col)] = .init(pair_start, size);
            pair_start += size;
            pair_slices_buffer[shape.ravel(col, row)] = .init(pair_start, size);
            pair_start += size;
        }
    }

    var sources: std.ArrayList(Point) = .empty;
    defer sources.deinit(gpa);

    const search_scratch_buffer = try gpa.alloc(
        Float,
        @max(
            (network.max_network * root.max_matches + network.max_consensus) * config.search.beam_width * 2,
            network.max_network * root.max_matches * network.max_consensus,
        ),
    );
    defer gpa.free(search_scratch_buffer);

    const memory_buffer = try gpa.alloc(
        ToaSolver.Source,
        config.search.memory,
    );
    defer gpa.free(memory_buffer);

    var dispatch: Dispatch = .{
        .solver = .init(stations, memory_buffer, .{}),
        .probes_old = if (probe_info) |info| info.old else .empty,

        .search_buffer = search_scratch_buffer,
        .beam_search = if (config.search.beam_width == 0) null else .{
            .loglikelihood = @log(config.search.probability),
            .width = config.search.beam_width,
            .consensus = config.search.consensus,
        },
        .depth_first_search = if (config.search.dfs_attempts == 0) null else .{
            .loglikelihood = @log(config.search.probability),
            .attempts = config.search.dfs_attempts,
            .consensus = config.search.consensus,
        },

        .sources = .empty,
    };
    defer dispatch.sources.deinit(gpa);

    var match_buffers: match.correlation.Buffers = try .init(gpa, @intCast(count), root.max_matches);
    defer match_buffers.deinit(gpa);
    var refresh_rates: [2]lma.nano.Nano = undefined;
    const corr_layers = config.correlation.window.len;
    for (config.correlation.window, 0..) |window, i| {
        refresh_rates[i] = lma.nano.toNano(window);
    }
    var match_info: match.correlation.Info = .{
        .step = step,
        .shape = shape,
        .time_matrix = time_matrix,
        .pair_slice = pair_slices,
        .loglikelihood = loglikelihood_buffer,
        .extra_correlations = if (corr_layers > 1) (&dual_correlation_buffer)[0..1] else &.{},
        .aux_buffer = &aux_correlation_buffer,
        .window_margin = refresh_rates[0],
        .refresh_rate = refresh_rates[0..corr_layers],
    };

    for (span.start..span.end()) |time| {
        try io.checkCancel();
        var size: usize = 0;
        for (full_signals, signals, weight_arrays[0..count], weights) |full_signal, *signal, *weight_array, *weight| {
            signal.* = full_signal.valuesAtEpoch(time);
            weight_array.clearRetainingCapacity();
            weight.* = try weight_array.addManyAsSlice(gpa, signal.len);
            config.correlation.weights.calculate(signal.*, weight.*);
            size += signal.len;
        }

        for (dispatch.solver.memory) |*mem| mem.time -= 1;
        if (probe_info) |info| {
            dispatch.probe_view = .{ .epoch = time, .list = info.data };
            dispatch.signals = signals;
            dispatch.checkProbes();

            var sources_buffer: [1]Point = undefined;
            dispatch.sources = .initBuffer(&sources_buffer);
            defer dispatch.sources = .empty;

            try dispatch.probes_new.ensureUnusedCapacity(gpa, size);

            match.correlation.process(&match_info, &match_buffers, signals, weights, &dispatch, Dispatch.probeDispatch);
        } else {
            dispatch.sources.clearRetainingCapacity();
            try dispatch.sources.ensureTotalCapacity(gpa, size);

            match.correlation.process(&match_info, &match_buffers, signals, weights, &dispatch, Dispatch.dispatch);

            try output.headers.append(gpa, .init(@intCast(output.array.items.len), @intCast(dispatch.sources.items.len)));
            try output.array.appendSlice(gpa, dispatch.sources.items);
        }
    }

    if (probe_info) |info| {
        info.old = dispatch.probes_old;
        info.new = dispatch.probes_new;
    }

    try io.checkCancel();
    return .{ .points = output, .stats = dispatch.solver.statistics };
}

const Dispatch = struct {
    solver: ToaSolver,
    probe_view: match.probing.View = .{ .epoch = 0, .list = &.init(.failing) },
    probes_old: std.ArrayList(probe.Result) = .empty,
    probes_new: std.ArrayList(probe.Result) = .empty,

    search_buffer: []match.Float,
    depth_first_search: ?match.search.DepthFirstSearch.Options,
    beam_search: ?match.search.BeamSearch.Options,

    signals: []const []const Signal = &.{},
    sources: std.ArrayList(Point),

    const probe = struct {
        const Info = struct {
            allocator: std.mem.Allocator,
            data: *const match.probing.List,
            old: std.ArrayList(Result),
            new: std.ArrayList(Result),
        };

        const Result = struct {
            time: f64,
            lat: f32,
            lon: f32,
            alt: f32,
            solver: Solver,
            matching: Matching,
        };

        const Solver = enum { unknown, linear, quadratic, none };
        const Matching = enum { unknown, found, missed, new };
    };

    fn probeDispatch(
        context: *Dispatch,
        reference: match.Candidate,
        candidates: []const match.Candidate,
        mask: []match.Candidate.Mask,
        info: *const match.correlation.Info,
    ) void {
        context.dispatch(reference, candidates, mask, info);
        if (context.sources.last()) |point| {
            context.sources.clearRetainingCapacity();

            var is_new = true;
            context.probes_new.appendAssumeCapacity(.{
                .time = lma.cast.to(f64, context.probe_view.epoch) + lma.nano.fromNano(f64, point.nanosecond),
                .lat = point.latitude,
                .lon = point.longitude,
                .alt = point.altitude,
                .solver = .linear,
                .matching = .new,
            });

            // Check all entries for associated probes
            const buffer = &context.solver.buffer;
            const list = context.probe_view.list;
            for (buffer.entries[0..buffer.len]) |entry| {
                var id_iter = list.getIterator(
                    context.probe_view.toSignalId(entry.station, entry.index),
                );
                while (id_iter.next()) |id| {
                    if (context.probes_old.items[id].matching == .found and !is_new) {
                        continue;
                    }

                    var count: u8 = 0;
                    const signals = list.entrySignals(id);
                    for (signals) |signal_id| {
                        count += for (buffer.entries[0..buffer.len]) |candidate| {
                            if (context.probe_view.toSignalId(candidate.station, candidate.index).eql(signal_id)) break 1;
                        } else 0;
                    }

                    if (count > 3) {
                        context.probes_old.items[id].matching = .found;
                        is_new = false;
                    }
                }
            }

            // Mark if the probes matched any
            if (!is_new) {
                context.probes_new.lastPtr().?.matching = .found;
            }
        }
    }

    fn dispatch(
        context: *Dispatch,
        reference: match.Candidate,
        candidates: []const match.Candidate,
        mask: []match.Candidate.Mask,
        info: *const match.correlation.Info,
    ) void {
        const solver: *ToaSolver = &context.solver;

        solver.buffer = .at(
            solver.stations[reference.station],
            ToaSolver.c * lma.nano.fromNano(ToaSolver.Float, reference.nanosecond),
        );

        for (solver.memory) |prev_source| {
            if (context.solve(solver.solveFromPoint(reference, &prev_source, candidates), mask)) return;
        }

        if (context.depth_first_search) |*config| {
            var iter: match.search.DepthFirstSearch = .init(reference, candidates, context.search_buffer, info, config);

            while (iter.next()) |set| {
                if (context.solve(solver.solveSet(set, candidates), mask)) return;
            }
        }

        if (context.beam_search) |*config| {
            var iter: match.search.BeamSearch = .init(reference, candidates, context.search_buffer, info, config);

            while (iter.next()) |set| {
                if (context.solve(solver.solveSet(set, candidates), mask)) return;
            }
        }
    }

    fn solve(context: *Dispatch, maybe_source: ?ToaSolver.Source, masking: []match.Candidate.Mask) bool {
        if (maybe_source) |source| {
            if (context.solver.sourceToPoint(&source)) |point| {
                context.sources.appendAssumeCapacity(point);
                for (context.solver.buffer.entries[0..context.solver.buffer.len]) |entry| {
                    masking[entry.station] |= entry.mask.getMask();
                }
                return true;
            }
        }
        return false;
    }

    fn checkProbes(context: *Dispatch) void {
        const view = context.probe_view;
        const solver = &context.solver;
        for (view.list.entries.items, 0..) |entry, idx| {
            if (!view.isSameTime(entry)) continue;
            var candidates_buffer: [network.max_network]match.Candidate = undefined;
            const candidate_count = view.buildCandidates(entry, context.signals, &candidates_buffer).?;
            const candidates = candidates_buffer[0..candidate_count];

            solver.buffer = .at(solver.stations[candidates[0].station], ToaSolver.c * lma.nano.fromNano(f64, candidates[0].nanosecond));
            if (context.solver.solveSet(candidates, candidates)) |_| {
                context.probes_old.items[idx].solver = .linear;
            } else {
                const point = lma.pipeline.transform.gpsToXYZ(Float, .{ .elems = .{ entry.latitude, entry.longitude, entry.altitude, 0 } });
                if (context.solver.solveFromPoint(candidates[0], &.{ .point = point.build(), .time = 0 }, candidates)) |_| {
                    context.probes_old.items[idx].solver = .quadratic;
                } else {
                    context.probes_old.items[idx].solver = .none;
                }
            }
        }
    }
};

fn cutoffTime(time: u32, point: Point) bool {
    return time > point.nanosecond;
}

fn sortSegment(_: void, _: u64, slice: []Point) lma.data.segmented.Shift {
    // Both seem to show roughly the same performance
    // std.sort.block(Point, slice, {}, Point.earlier);
    std.sort.insertion(Point, slice, {}, Point.earlier);
    return .{};
}

fn shiftBack(_: void, _: u64, slice: []Point) lma.data.segmented.Shift {
    const split: u32 = @intCast(std.sort.partitionPoint(Point, slice, root.global_shift, cutoffTime));
    var idx: u32 = 0;
    while (idx < split) : (idx += 1) {
        slice[idx].nanosecond += lma.nano.ratio - root.global_shift;
    }
    while (idx < slice.len) : (idx += 1) {
        slice[idx].nanosecond -= root.global_shift;
    }
    return .{ .backward = split };
}
