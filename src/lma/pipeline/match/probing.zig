const std = @import("std");
const lma = @import("../../lma.zig");
const Candidate = lma.pipeline.match.Candidate;
const Signal = lma.data.Signal;

const log = std.log.scoped(lma.log.hierarchy.probe_file);

pub const View = struct {
    list: *const List,
    epoch: u64,

    pub fn toSignalId(self: View, station: u8, index: u32) SignalId {
        return .{ .time = .fromEpoch(self.epoch), .station = station, .index = index, .offset = 0 };
    }

    pub fn isSameTime(self: View, info: Entry) bool {
        if (info.epoch != self.epoch) return false;
        const signal_ids = info.emissions.getConst(SignalId, self.list.signal_ids.items);
        for (signal_ids) |signal_id| {
            if (!signal_id.time.eql(.fromEpoch(self.epoch))) return false;
        }
        return true;
    }

    pub fn buildCandidates(self: View, info: Entry, signals: []const []const Signal, buffer: []Candidate) ?usize {
        const signal_ids = info.emissions.getConst(SignalId, self.list.signal_ids.items);
        for (signal_ids, buffer[0..signal_ids.len]) |signal_id, *out| {
            if (signals[signal_id.station].len <= signal_id.index) {
                std.debug.panic("{any}", .{signal_id});
            }
            const signal = signals[signal_id.station][signal_id.index];
            if (!signal_id.time.eql(.fromEpoch(self.epoch))) return null;
            out.* = .{
                .nanosecond = signal.nanosecond,
                .index = signal_id.index,
                .dBm = signal.dBm,
                .station = signal_id.station,
                .mask = .unset,
            };
        }
        return signal_ids.len;
    }
};

pub const dat = struct {
    pub fn read(list: *List, r: *std.Io.Reader) lma.data.ParseError!void {
        std.debug.assert(list.map.size == 0);
        std.debug.assert(list.entries.items.len == 0);
        std.debug.assert(list.signal_ids.items.len == 0);

        innerRead(list, r) catch |e| return switch (e) {
            else => |err| err,
            error.StreamTooLong => error.BadFile,
        };
    }

    fn innerRead(list: *List, r: *std.Io.Reader) error{ OutOfMemory, ReadFailed, StreamTooLong, InvalidValue, BadFile }!void {
        var epoch_start: u64 = std.math.maxInt(u64);
        var epoch_end: u64 = std.math.minInt(u64);

        const max_retries = 10;
        var retries: u8 = max_retries;
        next_line: while (try r.takeDelimiter('\n')) |line| {
            var entries = std.mem.splitScalar(u8, line, ',');

            var missing_entry, var bad_value = .{ false, false };
            const epoch = unwrapOrFlag(std.fmt.parseInt(u64, getEntryOrFlag(&entries, &missing_entry), 10), &bad_value);
            const nanosecond = if (std.fmt.parseFloat(f64, getEntryOrFlag(&entries, &missing_entry))) |nano|
                lma.nano.toNano(nano / std.time.ns_per_s)
            else |_| blk: {
                bad_value = true;
                break :blk undefined;
            };
            const latitude = unwrapOrFlag(std.fmt.parseFloat(f32, getEntryOrFlag(&entries, &missing_entry)), &bad_value);
            const longitude = unwrapOrFlag(std.fmt.parseFloat(f32, getEntryOrFlag(&entries, &missing_entry)), &bad_value);
            const altitude = unwrapOrFlag(std.fmt.parseFloat(f32, getEntryOrFlag(&entries, &missing_entry)), &bad_value);
            const signal_ids = getEntryOrFlag(&entries, &missing_entry);

            if (missing_entry) {
                log.warn("Too few arguments found while parsing line {q}", .{line});

                retries -= 1;
                if (retries == 0) return error.BadFile;
                continue :next_line;
            }
            if (bad_value) {
                log.warn("Invalid value found while parsing line {q}", .{line});

                retries -= 1;
                if (retries == 0) return error.InvalidValue;
                continue :next_line;
            }

            epoch_start = @min(epoch_start, epoch);
            epoch_end = @max(epoch_end, epoch +| 1);

            const start: u32 = @intCast(list.signal_ids.items.len);
            const signal_count: u32 = @intCast(std.mem.countScalar(u8, signal_ids, ' ') + 1);
            var iter = std.mem.splitScalar(u8, signal_ids, ' ');

            try list.map.ensureUnusedCapacity(list.allocator, signal_count);
            try list.entries.ensureUnusedCapacity(list.allocator, 1);
            try list.signal_ids.ensureUnusedCapacity(list.allocator, signal_count);

            var current_signal: u8 = 0;
            const entry_index: u32 = @intCast(list.entries.items.len);
            var reported_dupe = false;
            while (iter.next()) |entry_str| {
                var values = std.mem.splitScalar(u8, entry_str, ':');

                const station = unwrapOrFlag(std.fmt.parseInt(u8, getEntryOrFlag(&values, &missing_entry), 10), &bad_value);
                const value_epoch = unwrapOrFlag(std.fmt.parseInt(u64, getEntryOrFlag(&values, &missing_entry), 10), &bad_value);
                const index = unwrapOrFlag(std.fmt.parseInt(u32, getEntryOrFlag(&values, &missing_entry), 10), &bad_value);

                if (missing_entry or bad_value) {
                    @branchHint(.cold);
                    const err = if (missing_entry) err: {
                        log.warn("Too few arguments found while parsing entry {q} in line {q}.", .{ entry_str, line });
                        break :err error.BadFile;
                    } else if (bad_value) err: {
                        log.warn("Invalid value found while parsing entry {q} in line {q}.", .{ entry_str, line });
                        break :err error.InvalidValue;
                    } else unreachable;

                    retries -= 1;
                    if (retries == 0) return err;

                    // REMOVE APPENDED BAD ENTRIES
                    for (list.signal_ids.items[start..][0..current_signal]) |signal_id| {
                        var key = signal_id.toKey();
                        while (list.map.get(key)) |value| {
                            if (value == entry_index) {
                                _ = list.map.remove(key);
                                break;
                            } else {
                                key.offset += 1;
                            }
                        } else unreachable;
                    }
                    list.signal_ids.items.len -= current_signal;
                    continue :next_line;
                }

                const signal_id: SignalId = .{ .index = index, .time = .fromEpoch(value_epoch), .station = station, .offset = current_signal };

                var get_or_put = list.map.getOrPutAssumeCapacity(signal_id.toKey());
                while (get_or_put.found_existing) {
                    @branchHint(.unlikely);
                    if (get_or_put.value_ptr.* == entry_index) {
                        @branchHint(.cold);
                        log.warn("Entry {q} repeated for the same solution in line {q}.", .{ entry_str, line });
                        return error.InvalidValue;
                    }
                    if (!reported_dupe) log.debug("Line has duplicate entries {q}.", .{signal_ids});
                    reported_dupe = true;
                    var next_key = get_or_put.key_ptr.*;
                    next_key.offset, const overflow = @addWithOverflow(next_key.offset, 1);
                    if (overflow == 1) {
                        @branchHint(.cold);
                        log.warn("Entry {q} duplicated too many times.", .{entry_str});
                        return error.InvalidValue;
                    }
                    get_or_put = list.map.getOrPutAssumeCapacity(next_key);
                } else {
                    current_signal += 1;
                    get_or_put.value_ptr.* = entry_index;
                }
                list.signal_ids.appendAssumeCapacity(signal_id);
            }
            list.entries.appendAssumeCapacity(.{
                .epoch = epoch,
                .emissions = .init(start, signal_count),
                .nanosecond = nanosecond,
                .latitude = latitude,
                .longitude = longitude,
                .altitude = altitude,
            });

            retries = max_retries;
        }
        if (epoch_start <= epoch_end) {
            list.range = .{ .start = epoch_start, .end = epoch_end };
        }
    }

    inline fn getEntryOrFlag(iter: *std.mem.SplitIterator(u8, .scalar), flag: *bool) []const u8 {
        return iter.next() orelse {
            flag.* = true;
            return "";
        };
    }

    inline fn unwrapOrFlag(value: anytype, flag: *bool) @typeInfo(@TypeOf(value)).error_union.payload {
        return value catch {
            flag.* = true;
            return undefined;
        };
    }

    pub fn write(list: *List, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (list.entries.items) |entry| {
            try w.print("{d},{d:.1},{d},{d},{d}", .{
                entry.epoch,
                lma.nano.fromNano(f64, entry.nanosecond) * std.time.ns_per_s,
                entry.latitude,
                entry.longitude,
                entry.altitude,
            });
            for (entry.emissions.getConst(SignalId, list.signal_ids.items)) |signal_id| {
                const sep: u8 = if (signal_id.offset == 0) ',' else ' ';
                try w.print("{c}{d}:{d}:{d}", .{ sep, signal_id.station, signal_id.time.toEpoch(), signal_id.index });
            }
            try w.writeByte('\n');
        }
        try w.flush();
    }
};

pub const List = struct {
    allocator: std.mem.Allocator,
    map: std.hash_map.AutoHashMapUnmanaged(SignalId, u32),
    entries: std.ArrayList(Entry),
    signal_ids: std.ArrayList(SignalId),
    range: ?struct { start: u64, end: u64 },

    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .allocator = gpa, .map = .empty, .entries = .empty, .signal_ids = .empty, .range = null };
    }

    pub fn deinit(self: *List) void {
        self.map.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.signal_ids.deinit(self.allocator);
    }

    pub fn entrySignals(self: List, entry: u32) []const SignalId {
        return self.entries.items[entry].emissions.getConst(SignalId, self.signal_ids.items);
    }

    pub fn getIterator(self: *const List, signal_id: SignalId) EntryIterator {
        return .{
            .map = &self.map,
            .signal_id = signal_id,
        };
    }

    const EntryIterator = struct {
        map: *const std.hash_map.AutoHashMapUnmanaged(SignalId, u32),
        signal_id: SignalId,

        pub fn next(iterator: *EntryIterator) ?u32 {
            const value = iterator.map.get(iterator.signal_id);
            iterator.signal_id.offset +|= 1;
            return value;
        }
    };
};

pub const Entry = struct {
    epoch: u64,
    emissions: lma.index.SubSlice,
    nanosecond: lma.nano.Nano,
    latitude: f32,
    longitude: f32,
    altitude: f32,

    pub fn time(self: Entry) f64 {
        return @as(f64, @floatFromInt(self.epoch)) + lma.nano.fromNano(f64, self.nanosecond);
    }
};

pub const SignalId = extern struct {
    index: u32,
    time: SubEpoch,
    station: u8,
    offset: u8,

    pub fn toKey(signal_id: SignalId) SignalId {
        var key = signal_id;
        key.offset = 0;
        return key;
    }

    pub fn eql(a: SignalId, b: SignalId) bool {
        return a.station == b.station and a.time.eql(b.time) and a.index == b.index;
    }

    pub const SubEpoch = extern struct {
        minute: u8,
        second: u8,

        pub fn fromEpoch(epoch: u64) SubEpoch {
            return .{
                .minute = @intCast(@mod(epoch / 60, 60)),
                .second = @intCast(@mod(epoch, 60)),
            };
        }

        pub fn toEpoch(self: SubEpoch) u64 {
            return 60 * @as(u64, self.minute) + self.second;
        }

        pub fn eql(a: SubEpoch, b: SubEpoch) bool {
            return a.minute == b.minute and a.second == b.second;
        }
    };
};
