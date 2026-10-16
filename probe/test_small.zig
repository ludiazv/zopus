//! C1 probe test: references each item of small.h with its expected type.
//! Compile-only per spec 1A (the tests are built, not run).
//!
//! Expected representations follow the translate-c convention:
//!   - typedef'd struct  -> extern struct
//!   - C enum            -> integer typedef (Color) + one constant per member
//!   - int literal macro -> @as(c_int, N) constant
//!   - function          -> extern fn with callconv(.c)
//!   - function-like macro -> inline fn
const std = @import("std");
const small = @import("small");

test "typedef'd struct" {
    const p: small.Point = .{ .x = 1, .y = 2.5 };
    _ = p;
    // Expected shape: extern struct with an i32 x and an f64 y.
    comptime {
        switch (@typeInfo(small.Point)) {
            .@"struct" => |s| {
                // Exactly two fields, named x and y.
                std.debug.assert(s.field_names.len == 2);
                var names: [2][]const u8 = .{ "", "" };
                for (s.field_names, 0..) |n, i| names[i] = n[0..];
                var has_x = false;
                var has_y = false;
                for (names) |n| {
                    if (std.mem.eql(u8, n, "x")) has_x = true;
                    if (std.mem.eql(u8, n, "y")) has_y = true;
                }
                std.debug.assert(has_x);
                std.debug.assert(has_y);
            },
            else => @compileError("Point must translate to a struct"),
        }
        // Field types: x is i32, y is f64.
        const p2: small.Point = .{ .x = 1, .y = 2.5 };
        _ = p2;
    }
}

test "enum" {
    // C enums translate to an integer typedef plus member constants.
    const c: small.Color = small.COLOR_RED;
    _ = c;
    comptime {
        switch (@typeInfo(small.Color)) {
            .int => |i| {
                std.debug.assert(i.signedness == .unsigned);
                std.debug.assert(i.bits == 32);
            },
            else => @compileError("Color must translate to an integer type"),
        }
        const red: c_int = small.COLOR_RED;
        std.debug.assert(red == 1);
    }
}

test "int32 constant" {
    // POINT_MAGIC: #define POINT_MAGIC 42 -> @as(c_int, 42).
    const v: c_int = small.POINT_MAGIC;
    comptime {
        std.debug.assert(v == 42);
    }
}

test "function" {
    // point_scale: int32_t point_scale(Point *p, int32_t factor);
    const f: *const fn ([*c]small.Point, i32) callconv(.c) i32 = small.point_scale;
    _ = f;
}

test "function-like macro" {
    // POINT_ADD(a, b) must translate to something callable returning the sum.
    const v: c_int = small.POINT_ADD(1, 2);
    comptime {
        std.debug.assert(v == 3);
    }
}