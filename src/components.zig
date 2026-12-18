//! Resolve signed requirements in postorder, once per selected archive.
const std = @import("std");
const mem = std.mem;
const a = @import("abi.zig");
const Name = []const u8;
fn eq(x: Name, y: Name) bool {
    return mem.eql(u8, x, y);
}

pub fn validName(name: Name) bool {
    if (name.len == 0 or name.len >= 32 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.' and ch != '_') return false;
    return true;
}

pub fn add(r: *a.Release, rule: Name) bool {
    if (r.count != 0 or r.rule_count == r.rules.len or rule.len >= r.rules[0].len) return false;
    var words = mem.splitScalar(u8, rule, ' ');
    const name = words.next() orelse return false;
    if (!validName(name) or words.peek() == null) return false;
    for (r.rules[0..r.rule_count]) |*previous| if (eq(mem.sliceTo(previous, ' '), name)) return false;
    while (words.next()) |dep| if (!validName(dep)) return false;
    @memcpy(r.rules[r.rule_count][0..rule.len], rule);
    r.rule_count += 1;
    return true;
}

pub fn concrete(r: *const a.Release, name: Name) bool {
    for (r.assets[0..r.count]) |*row| if (eq(mem.sliceTo(&row.component, 0), name)) return true;
    return false;
}

pub const Closure = struct {
    names: [a.MAX_COMPONENTS]Name = undefined,
    count: usize = 0,
    state: [a.MAX_COMPONENTS]enum { unseen, active, done } = @splat(.unseen),

    pub fn include(self: *Closure, r: *const a.Release, name: Name) bool {
        for (self.names[0..self.count]) |prior| if (eq(prior, name)) return true;
        for (r.rules[0..r.rule_count], 0..) |*rule, i| {
            var words = mem.splitScalar(u8, mem.sliceTo(rule, 0), ' ');
            if (!eq(words.next().?, name)) continue;
            switch (self.state[i]) {
                .active => return false,
                .done => return true,
                .unseen => self.state[i] = .active,
            }
            while (words.next()) |dep| if (!self.include(r, dep)) return false;
            self.state[i] = .done;
            if (!concrete(r, name)) return true; // A group has no archive.
            break;
        }
        if (self.count == self.names.len or !concrete(r, name)) return false;
        self.names[self.count] = name;
        self.count += 1;
        return true;
    }
};

pub fn validate(r: *const a.Release) bool {
    const rows = r.assets[0..r.count];
    for (r.rules[0..r.rule_count]) |*rule| {
        var closure = Closure{};
        const name = mem.sliceTo(rule, ' ');
        if (!closure.include(r, name)) return false;
        for (rows) |*row| {
            if (!eq(mem.sliceTo(&row.component, 0), name)) continue;
            for (closure.names[0..closure.count]) |dep| {
                for (rows) |*other| {
                    if (eq(mem.sliceTo(&other.component, 0), dep) and eq(&row.os, &other.os) and
                        eq(&row.arch, &other.arch) and eq(&row.flavor, &other.flavor) and eq(&row.requirement, &other.requirement) and
                        (eq(&row.cpu, &other.cpu) or eq(mem.sliceTo(&other.cpu, 0), "base"))) break;
                } else return false;
            }
        }
    }
    return true;
}
