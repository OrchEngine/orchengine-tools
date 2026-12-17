//! Extract the selected GitHub issue/pull-request schema subset from the
//! full github/rest-api-description JSON document.
//!
//! The selection manifest below is the explicit list of fields consumed by
//! the OrchEngine GitHub SDK. Only documented transforms are applied:
//! nullable-wrapper unwrapping after equality checks, inline-object hoisting,
//! and selecting the object variant of issue.labels oneOf items. Everything
//! else is copied after dropping schema annotations. Unsupported shapes fail
//! with a schema path.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const json = std.json;
const Value = json.Value;
const ObjectMap = json.ObjectMap;

pub const Error = error{ OutOfMemory, InvalidJson, UnsupportedSchema };

const SelectionEntry = struct {
    name: []const u8,
    properties: []const []const u8,
};

const selection = [_]SelectionEntry{
    .{ .name = "issue", .properties = &.{
        "id", "number", "title", "body", "state", "user", "labels", "html_url", "created_at", "updated_at", "closed_at", "comments", "pull_request",
    } },
    .{ .name = "issue-pull-request", .properties = &.{
        "merged_at", "diff_url", "html_url", "patch_url", "url",
    } },
    .{ .name = "issue-labels-item", .properties = &.{ "id", "name", "color" } },
    .{ .name = "pull-request", .properties = &.{
        "id", "number", "title", "body", "state", "draft", "merged", "merged_at", "merge_commit_sha", "user", "labels", "head", "base", "html_url", "created_at", "updated_at", "closed_at",
    } },
    .{ .name = "pull-request-labels-item", .properties = &.{ "id", "name", "color" } },
    .{ .name = "pull-request-head", .properties = &.{ "ref", "sha" } },
    .{ .name = "pull-request-base", .properties = &.{ "ref", "sha" } },
    .{ .name = "simple-user", .properties = &.{ "login", "id" } },
};

const roots = [_][]const u8{ "issue", "pull-request" };
const ref_prefix = "#/components/schemas/";
const structural_keys = [_][]const u8{ "$ref", "type", "format", "nullable", "enum", "items", "properties", "required" };

const QueueItem = struct {
    name: []const u8,
    schema: Value,
};

const Context = struct {
    arena: Allocator,
    caller: Allocator,
    path_out: *[]const u8,
    upstream: ObjectMap,
    out: ObjectMap = .empty,
    queue: std.ArrayList(QueueItem) = .empty,

    fn fail(self: *Context, path: []const u8) Error {
        self.path_out.* = self.caller.dupe(u8, path) catch return error.OutOfMemory;
        return error.UnsupportedSchema;
    }

    fn failJoin(self: *Context, base: []const u8, segment: []const u8) Error {
        return self.fail(try arenaJoin(self.arena, base, segment));
    }
};

fn arenaJoin(arena: Allocator, base: []const u8, segment: []const u8) Allocator.Error![]u8 {
    return arena.print("{s}/{s}", .{ base, segment });
}

fn stringLess(_: void, lhs: []const u8, rhs: []const u8) bool {
    return mem.order(u8, lhs, rhs) == .lt;
}

fn sortedKeys(arena: Allocator, object: ObjectMap) Allocator.Error![][]const u8 {
    var names = std.ArrayList([]const u8).empty;
    var it = object.iterator();
    while (it.next()) |entry| try names.append(arena, entry.key_ptr.*);
    const items = try names.toOwnedSlice(arena);
    mem.sort([]const u8, items, {}, stringLess);
    return items;
}

fn findSelection(name: []const u8) ?SelectionEntry {
    for (selection) |entry| {
        if (mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn isAnnotation(key: []const u8) bool {
    return mem.eql(u8, key, "description") or mem.eql(u8, key, "example") or mem.eql(u8, key, "title") or mem.startsWith(u8, key, "x-");
}

fn isCombinator(key: []const u8) bool {
    return mem.eql(u8, key, "anyOf") or mem.eql(u8, key, "oneOf") or mem.eql(u8, key, "allOf");
}

fn stripAnnotations(ctx: *Context, value: Value, path: []const u8) Error!Value {
    const object = switch (value) {
        .object => |inner| inner,
        else => return ctx.fail(path),
    };
    const keys = try sortedKeys(ctx.arena, object);
    var out = ObjectMap.empty;
    for (keys) |key| {
        if (isAnnotation(key)) continue;
        const child = object.get(key).?;
        if (mem.eql(u8, key, "properties")) {
            const props_obj = switch (child) {
                .object => |inner| inner,
                else => return ctx.failJoin(path, key),
            };
            const prop_names = try sortedKeys(ctx.arena, props_obj);
            var props = ObjectMap.empty;
            for (prop_names) |prop_name| {
                const prop_path = try ctx.arena.print("{s}/properties/{s}", .{ path, prop_name });
                try props.put(ctx.arena, prop_name, try stripAnnotations(ctx, props_obj.get(prop_name).?, prop_path));
            }
            try out.put(ctx.arena, key, .{ .object = props });
        } else if (mem.eql(u8, key, "items")) {
            try out.put(ctx.arena, key, try stripAnnotations(ctx, child, try ctx.arena.print("{s}/items", .{path})));
        } else if (isCombinator(key)) {
            const variants = switch (child) {
                .array => |inner| inner,
                else => return ctx.failJoin(path, key),
            };
            var stripped = json.Array.init(ctx.arena);
            for (variants.items, 0..) |variant, index| {
                try stripped.append(try stripAnnotations(ctx, variant, try ctx.arena.print("{s}/{s}/{d}", .{ path, key, index })));
            }
            try out.put(ctx.arena, key, .{ .array = stripped });
        } else {
            try out.put(ctx.arena, key, child);
        }
    }
    return .{ .object = out };
}

fn sortedRequired(arena: Allocator, object: ObjectMap, path: []const u8, ctx: *Context) Error![]const []const u8 {
    const value = object.get("required") orelse return &.{};
    const array = switch (value) {
        .array => |inner| inner,
        else => return ctx.failJoin(path, "required"),
    };
    var required = std.ArrayList([]const u8).empty;
    for (array.items) |item| {
        const text = switch (item) {
            .string => |inner| inner,
            else => return ctx.failJoin(path, "required"),
        };
        try required.append(arena, text);
    }
    const items = try required.toOwnedSlice(arena);
    mem.sort([]const u8, items, {}, stringLess);
    return items;
}

fn slicesEqual(lhs: []const []const u8, rhs: []const []const u8) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |a, b| {
        if (!mem.eql(u8, a, b)) return false;
    }
    return true;
}

fn valuesEqual(lhs: Value, rhs: Value) bool {
    return switch (lhs) {
        .null => rhs == .null,
        .bool => |a| rhs == .bool and a == rhs.bool,
        .integer => |a| rhs == .integer and a == rhs.integer,
        .float => |a| rhs == .float and a == rhs.float,
        .number_string => |a| rhs == .number_string and mem.eql(u8, a, rhs.number_string),
        .string => |a| rhs == .string and mem.eql(u8, a, rhs.string),
        .array => |a| blk: {
            if (rhs != .array or a.items.len != rhs.array.items.len) break :blk false;
            for (a.items, rhs.array.items) |av, bv| {
                if (!valuesEqual(av, bv)) break :blk false;
            }
            break :blk true;
        },
        .object => |a| blk: {
            if (rhs != .object or a.count() != rhs.object.count()) break :blk false;
            var it = a.iterator();
            while (it.next()) |entry| {
                const other = rhs.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!valuesEqual(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn expectedNullable(arena: Allocator, plain: ObjectMap) Allocator.Error!ObjectMap {
    var expected = ObjectMap.empty;
    var it = plain.iterator();
    while (it.next()) |entry| {
        if (mem.eql(u8, entry.key_ptr.*, "required")) continue;
        try expected.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    try expected.put(arena, "nullable", .{ .bool = true });
    return expected;
}

fn withoutRequired(arena: Allocator, object: ObjectMap) Allocator.Error!ObjectMap {
    var copy = ObjectMap.empty;
    var it = object.iterator();
    while (it.next()) |entry| {
        if (mem.eql(u8, entry.key_ptr.*, "required")) continue;
        try copy.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    return copy;
}

fn resolveRef(ctx: *Context, schema: ObjectMap, path: []const u8) Error!Value {
    const ref_value = schema.get("$ref") orelse return ctx.failJoin(path, "$ref");
    const ref = switch (ref_value) {
        .string => |inner| inner,
        else => return ctx.failJoin(path, "$ref"),
    };
    if (!mem.startsWith(u8, ref, ref_prefix) or ref.len == ref_prefix.len or mem.findScalar(u8, ref[ref_prefix.len..], '/') != null) {
        return ctx.failJoin(path, "$ref");
    }
    var extra_error: ?[]const u8 = null;
    var keys = schema.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!mem.eql(u8, key, "$ref") and !mem.eql(u8, key, "nullable")) {
            extra_error = try arenaJoin(ctx.arena, path, key);
            break;
        }
    }
    if (extra_error) |extra| return ctx.fail(extra);
    var nullable = false;
    if (schema.get("nullable")) |nullable_value| {
        nullable = switch (nullable_value) {
            .bool => |flag| flag,
            else => return ctx.failJoin(path, "nullable"),
        };
    }
    var target = ref[ref_prefix.len..];
    if (mem.startsWith(u8, target, "nullable-")) {
        const base = target["nullable-".len..];
        if (!ctx.upstream.contains(base) or !ctx.upstream.contains(target)) return ctx.failJoin(path, "$ref");
        const wrapped_value = try stripAnnotations(ctx, ctx.upstream.get(target).?, try ctx.arena.print("{s}/$ref", .{path}));
        const plain_value = try stripAnnotations(ctx, ctx.upstream.get(base).?, try ctx.arena.print("{s}/$ref", .{path}));
        const wrapped = switch (wrapped_value) {
            .object => |inner| inner,
            else => return ctx.failJoin(path, "$ref"),
        };
        const plain = switch (plain_value) {
            .object => |inner| inner,
            else => return ctx.failJoin(path, "$ref"),
        };
        const wrapped_required = try sortedRequired(ctx.arena, wrapped, path, ctx);
        const plain_required = try sortedRequired(ctx.arena, plain, path, ctx);
        const wrapped_rest = try withoutRequired(ctx.arena, wrapped);
        const plain_rest = try expectedNullable(ctx.arena, plain);
        if (!slicesEqual(wrapped_required, plain_required) or !valuesEqual(.{ .object = wrapped_rest }, .{ .object = plain_rest })) {
            return ctx.failJoin(path, "$ref");
        }
        nullable = true;
        target = base;
    }
    if (findSelection(target) == null or !ctx.upstream.contains(target)) return ctx.failJoin(path, "$ref");
    try ctx.queue.append(ctx.arena, .{ .name = target, .schema = ctx.upstream.get(target).? });
    var result = ObjectMap.empty;
    try result.put(ctx.arena, "$ref", .{ .string = try ctx.arena.print("{s}{s}", .{ ref_prefix, target }) });
    if (nullable) try result.put(ctx.arena, "nullable", .{ .bool = true });
    return .{ .object = result };
}

fn transform(ctx: *Context, schema: Value, path: []const u8) Error!Value {
    const stripped = try stripAnnotations(ctx, schema, path);
    const object = switch (stripped) {
        .object => |inner| inner,
        else => return ctx.fail(path),
    };
    if (object.get("$ref") != null) return resolveRef(ctx, object, path);
    if (object.get("anyOf") != null) return ctx.failJoin(path, "anyOf");
    if (object.get("oneOf") != null) return ctx.failJoin(path, "oneOf");
    if (object.get("allOf") != null) return ctx.failJoin(path, "allOf");
    if (object.get("type")) |type_value| {
        const type_text = switch (type_value) {
            .string => |inner| inner,
            else => return ctx.failJoin(path, "type"),
        };
        if (mem.eql(u8, type_text, "array")) return ctx.failJoin(path, "type");
        if (mem.eql(u8, type_text, "object") and object.contains("properties")) return ctx.failJoin(path, "properties");
    }
    var it = object.iterator();
    while (it.next()) |entry| {
        var known = false;
        for (structural_keys) |key| {
            if (mem.eql(u8, key, entry.key_ptr.*)) known = true;
        }
        if (!known) return ctx.failJoin(path, entry.key_ptr.*);
    }
    return stripped;
}

fn transformProperty(ctx: *Context, parent: []const u8, prop: []const u8, schema: Value) Error!Value {
    const path = try ctx.arena.print("#/components/schemas/{s}/properties/{s}", .{ parent, prop });
    const stripped = try stripAnnotations(ctx, schema, path);
    const object = switch (stripped) {
        .object => |inner| inner,
        else => return ctx.fail(path),
    };
    if (object.get("$ref") != null) return resolveRef(ctx, object, path);
    if (object.get("type")) |type_value| {
        const type_text = switch (type_value) {
            .string => |inner| inner,
            else => return ctx.failJoin(path, "type"),
        };
        if (mem.eql(u8, type_text, "array")) {
            const items = object.get("items") orelse return ctx.failJoin(path, "items");
            const items_path = try ctx.arena.print("{s}/items", .{path});
            switch (items) {
                .object => {},
                else => return ctx.fail(items_path),
            }
            const item_schema = try stripAnnotations(ctx, items, items_path);
            const item_object = switch (item_schema) {
                .object => |inner| inner,
                else => return ctx.fail(items_path),
            };
            if (item_object.get("oneOf")) |variants_value| {
                const variants = switch (variants_value) {
                    .array => |inner| inner,
                    else => return ctx.failJoin(items_path, "oneOf"),
                };
                var string_count: usize = 0;
                var object_variant: ?Value = null;
                for (variants.items) |variant| {
                    var is_string = false;
                    var is_object = false;
                    switch (variant) {
                        .object => |variant_obj| {
                            if (variant_obj.get("type")) |variant_type| {
                                switch (variant_type) {
                                    .string => |text| {
                                        if (variant_obj.count() == 1 and mem.eql(u8, text, "string")) is_string = true;
                                        if (mem.eql(u8, text, "object")) is_object = true;
                                    },
                                    else => {},
                                }
                            }
                        },
                        else => {},
                    }
                    if (is_string) string_count += 1;
                    if (is_object) object_variant = variant;
                }
                if (variants.items.len != 2 or string_count != 1 or object_variant == null) {
                    return ctx.failJoin(path, "items");
                }
                const hoisted_name = try ctx.arena.print("{s}-{s}-item", .{ parent, prop });
                const hoisted = try hoist(ctx, hoisted_name, object_variant.?, items_path);
                return arrayValue(ctx, hoisted, object);
            }
            if (item_object.get("type")) |item_type_value| {
                const item_type = switch (item_type_value) {
                    .string => |inner| inner,
                    else => return ctx.failJoin(items_path, "type"),
                };
                if (mem.eql(u8, item_type, "object") and item_object.contains("properties")) {
                    const hoisted_name = try ctx.arena.print("{s}-{s}-item", .{ parent, prop });
                    const hoisted = try hoist(ctx, hoisted_name, items, items_path);
                    return arrayValue(ctx, hoisted, object);
                }
            }
            const transformed = try transform(ctx, items, items_path);
            return arrayValue(ctx, transformed, object);
        }
        if (mem.eql(u8, type_text, "object") and object.contains("properties")) {
            const hoisted_name = try ctx.arena.print("{s}-{s}", .{ parent, try replaceUnderscore(ctx.arena, prop) });
            var hoisted = try hoist(ctx, hoisted_name, schema, path);
            if (object.get("nullable")) |nullable_value| {
                const nullable = switch (nullable_value) {
                    .bool => |flag| flag,
                    else => return ctx.failJoin(path, "nullable"),
                };
                if (nullable) try hoisted.object.put(ctx.arena, "nullable", .{ .bool = true });
            }
            return hoisted;
        }
    }
    return transform(ctx, schema, path);
}

fn replaceUnderscore(arena: Allocator, text: []const u8) Allocator.Error![]u8 {
    const out = try arena.dupe(u8, text);
    for (out) |*byte| {
        if (byte.* == '_') byte.* = '-';
    }
    return out;
}

fn arrayValue(ctx: *Context, items: Value, array_schema: ObjectMap) Allocator.Error!Value {
    var result = ObjectMap.empty;
    if (array_schema.get("nullable")) |nullable| try result.put(ctx.arena, "nullable", nullable);
    try result.put(ctx.arena, "type", .{ .string = "array" });
    try result.put(ctx.arena, "items", items);
    return .{ .object = result };
}

fn hoist(ctx: *Context, name: []const u8, schema: Value, path: []const u8) Error!Value {
    if (findSelection(name) == null) return ctx.fail(path);
    try ctx.queue.append(ctx.arena, .{ .name = name, .schema = schema });
    var result = ObjectMap.empty;
    try result.put(ctx.arena, "$ref", .{ .string = try ctx.arena.print("{s}{s}", .{ ref_prefix, name }) });
    return .{ .object = result };
}

fn emit(ctx: *Context, name: []const u8, schema: Value) Error!void {
    if (ctx.out.contains(name)) return;
    const entry = findSelection(name) orelse return ctx.fail(try ctx.arena.print("{s}{s}", .{ ref_prefix, name }));
    const path = try ctx.arena.print("{s}{s}", .{ ref_prefix, name });
    const stripped = try stripAnnotations(ctx, schema, path);
    const object = switch (stripped) {
        .object => |inner| inner,
        else => return ctx.fail(path),
    };
    const type_value = object.get("type") orelse return ctx.fail(path);
    const type_text = switch (type_value) {
        .string => |inner| inner,
        else => return ctx.failJoin(path, "type"),
    };
    if (!mem.eql(u8, type_text, "object")) return ctx.failJoin(path, "type");
    const properties_value = object.get("properties") orelse return ctx.fail(path);
    const upstream_properties = switch (properties_value) {
        .object => |inner| inner,
        else => return ctx.failJoin(path, "properties"),
    };
    var properties = ObjectMap.empty;
    for (entry.properties) |prop| {
        const prop_schema = upstream_properties.get(prop) orelse return ctx.fail(try ctx.arena.print("{s}/properties/{s}", .{ path, prop }));
        try properties.put(ctx.arena, prop, try transformProperty(ctx, name, prop, prop_schema));
    }
    var selected = ObjectMap.empty;
    try selected.put(ctx.arena, "properties", .{ .object = properties });
    const required = try sortedRequired(ctx.arena, object, path, ctx);
    var kept_required = std.ArrayList([]const u8).empty;
    for (required) |field| {
        if (properties.contains(field)) try kept_required.append(ctx.arena, field);
    }
    if (kept_required.items.len > 0) {
        var required_array = json.Array.init(ctx.arena);
        for (kept_required.items) |field| try required_array.append(.{ .string = field });
        try selected.put(ctx.arena, "required", .{ .array = required_array });
    }
    try selected.put(ctx.arena, "type", .{ .string = "object" });
    try ctx.out.put(ctx.arena, name, .{ .object = selected });
}

pub fn extract(allocator: Allocator, upstream_bytes: []const u8, unsupported_path: *[]const u8) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = json.parseFromSlice(Value, a, upstream_bytes, .{}) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
    };
    const root = switch (parsed.value) {
        .object => |inner| inner,
        else => return error.InvalidJson,
    };
    const components_value = root.get("components") orelse return error.InvalidJson;
    const components = switch (components_value) {
        .object => |inner| inner,
        else => return error.InvalidJson,
    };
    const schemas_value = components.get("schemas") orelse return error.InvalidJson;
    const schemas = switch (schemas_value) {
        .object => |inner| inner,
        else => return error.InvalidJson,
    };
    var ctx = Context{ .arena = a, .caller = allocator, .path_out = unsupported_path, .upstream = schemas };
    for (roots) |root_name| {
        if (findSelection(root_name) == null or !schemas.contains(root_name)) {
            return ctx.fail(try ctx.arena.print("{s}{s}", .{ ref_prefix, root_name }));
        }
        try ctx.queue.append(a, .{ .name = root_name, .schema = schemas.get(root_name).? });
    }
    var index: usize = 0;
    while (index < ctx.queue.items.len) : (index += 1) {
        const item = ctx.queue.items[index];
        try emit(&ctx, item.name, item.schema);
    }
    var root_object = ObjectMap.empty;
    var schema_object = ObjectMap.empty;
    const names = try sortedKeys(a, ctx.out);
    for (names) |name| {
        try schema_object.put(a, name, ctx.out.get(name).?);
    }
    var components_object = ObjectMap.empty;
    try components_object.put(a, "schemas", .{ .object = schema_object });
    try root_object.put(a, "components", .{ .object = components_object });
    return json.Stringify.valueAlloc(allocator, Value{ .object = root_object }, .{});
}

test "extract selects and transforms a minimal upstream document" {
    const allocator = std.testing.allocator;
    const upstream =
        \\{"components":{"schemas":{
        \\  "issue":{"type":"object","description":"drop me","required":["id","user","labels","pull_request","extra"],"properties":{
        \\    "id":{"type":"integer","format":"int64"},
        \\    "number":{"type":"integer"},
        \\    "title":{"type":"string"},
        \\    "body":{"type":"string","nullable":true},
        \\    "state":{"type":"string"},
        \\    "user":{"$ref":"#/components/schemas/nullable-simple-user"},
        \\    "labels":{"type":"array","items":{"oneOf":[{"type":"string"},{"type":"object","properties":{"id":{"type":"integer"},"name":{"type":"string"},"color":{"type":"string"}}}]}},
        \\    "html_url":{"type":"string","format":"uri"},
        \\    "created_at":{"type":"string","format":"date-time"},
        \\    "updated_at":{"type":"string","format":"date-time"},
        \\    "closed_at":{"type":"string","format":"date-time","nullable":true},
        \\    "comments":{"type":"integer"},
        \\    "pull_request":{"$ref":"#/components/schemas/nullable-issue-pull-request"}
        \\  }},
        \\  "issue-pull-request":{"type":"object","properties":{
        \\    "merged_at":{"type":"string","format":"date-time","nullable":true},
        \\    "diff_url":{"type":"string","format":"uri","nullable":true},
        \\    "html_url":{"type":"string","format":"uri","nullable":true},
        \\    "patch_url":{"type":"string","format":"uri","nullable":true},
        \\    "url":{"type":"string","format":"uri","nullable":true}
        \\  }},
        \\  "nullable-issue-pull-request":{"nullable":true,"type":"object","properties":{
        \\    "merged_at":{"type":"string","format":"date-time","nullable":true},
        \\    "diff_url":{"type":"string","format":"uri","nullable":true},
        \\    "html_url":{"type":"string","format":"uri","nullable":true},
        \\    "patch_url":{"type":"string","format":"uri","nullable":true},
        \\    "url":{"type":"string","format":"uri","nullable":true}
        \\  }},
        \\  "pull-request":{"type":"object","required":["id","user","labels","head","base"],"properties":{
        \\    "id":{"type":"integer","format":"int64"},
        \\    "number":{"type":"integer"},
        \\    "title":{"type":"string"},
        \\    "body":{"type":"string","nullable":true},
        \\    "state":{"type":"string","enum":["open","closed"]},
        \\    "draft":{"type":"boolean"},
        \\    "merged":{"type":"boolean"},
        \\    "merged_at":{"type":"string","format":"date-time","nullable":true},
        \\    "merge_commit_sha":{"type":"string","nullable":true},
        \\    "user":{"$ref":"#/components/schemas/simple-user"},
        \\    "labels":{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"},"name":{"type":"string"},"color":{"type":"string"}},"required":["id","name","color"]}},
        \\    "head":{"$ref":"#/components/schemas/pull-request-head"},
        \\    "base":{"$ref":"#/components/schemas/pull-request-base"},
        \\    "html_url":{"type":"string","format":"uri"},
        \\    "created_at":{"type":"string","format":"date-time"},
        \\    "updated_at":{"type":"string","format":"date-time"},
        \\    "closed_at":{"type":"string","format":"date-time","nullable":true}
        \\  }},
        \\  "simple-user":{"type":"object","required":["login","id"],"properties":{"login":{"type":"string"},"id":{"type":"integer","format":"int64"}}},
        \\  "nullable-simple-user":{"nullable":true,"type":"object","required":["login","id"],"properties":{"login":{"type":"string"},"id":{"type":"integer","format":"int64"}}},
        \\  "pull-request-head":{"type":"object","required":["ref","sha"],"properties":{"ref":{"type":"string"},"sha":{"type":"string"}}},
        \\  "pull-request-base":{"type":"object","required":["ref","sha"],"properties":{"ref":{"type":"string"},"sha":{"type":"string"}}}
        \\}}}
    ;
    var path: []const u8 = "";
    const first = try extract(allocator, upstream, &path);
    defer allocator.free(first);
    const second = try extract(allocator, upstream, &path);
    defer allocator.free(second);
    try std.testing.expectEqualSlices(u8, first, second);
    try std.testing.expect(mem.find(u8, first, "\"issue-labels-item\"") != null);
    try std.testing.expect(mem.find(u8, first, "\"pull-request-labels-item\"") != null);
    try std.testing.expect(mem.find(u8, first, "\"$ref\":\"#/components/schemas/simple-user\"") != null);
    try std.testing.expect(mem.find(u8, first, "description") == null);
}

test "unsupported upstream shapes fail with schema paths" {
    const allocator = std.testing.allocator;
    const base =
        \\{"components":{"schemas":{
        \\  "issue":{"type":"object","properties":{
        \\    "id":{"type":"integer"},
        \\    "number":{"type":"integer"},
        \\    "title":{"type":"string"},
        \\    "body":{"type":"string"},
        \\    "state":__STATE__,
        \\    "user":{"$ref":"#/components/schemas/nullable-simple-user"},
        \\    "labels":{"type":"array","items":{"oneOf":[{"type":"string"},{"type":"object","properties":{"id":{"type":"integer"},"name":{"type":"string"},"color":{"type":"string"}}}]}},
        \\    "html_url":{"type":"string"},
        \\    "created_at":{"type":"string"},
        \\    "updated_at":{"type":"string"},
        \\    "closed_at":{"type":"string"},
        \\    "comments":{"type":"integer"},
        \\    "pull_request":{"$ref":"#/components/schemas/nullable-issue-pull-request"}
        \\  }},
        \\  "issue-pull-request":{"type":"object","properties":{"merged_at":{"type":"string"},"diff_url":{"type":"string"},"html_url":{"type":"string"},"patch_url":{"type":"string"},"url":{"type":"string"}}},
        \\  "nullable-issue-pull-request":{"nullable":true,"type":"object","properties":{"merged_at":{"type":"string"},"diff_url":{"type":"string"},"html_url":{"type":"string"},"patch_url":{"type":"string"},"url":{"type":"string"}}},
        \\  "pull-request":{"type":"object","properties":{"id":{"type":"integer"},"number":{"type":"integer"},"title":{"type":"string"},"body":{"type":"string"},"state":{"type":"string"},"draft":{"type":"boolean"},"merged":{"type":"boolean"},"merged_at":{"type":"string"},"merge_commit_sha":{"type":"string"},"user":{"$ref":"#/components/schemas/simple-user"},"labels":{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"},"name":{"type":"string"},"color":{"type":"string"}}}},"head":{"$ref":"#/components/schemas/pull-request-head"},"base":{"$ref":"#/components/schemas/pull-request-base"},"html_url":{"type":"string"},"created_at":{"type":"string"},"updated_at":{"type":"string"},"closed_at":{"type":"string"}}},
        \\  "simple-user":{"type":"object","properties":{"login":{"type":"string"},"id":{"type":"integer"}}},
        \\  "nullable-simple-user":{"nullable":true,"type":"object","properties":{"login":{"type":"string"},"id":{"type":"integer"}}},
        \\  "pull-request-head":{"type":"object","properties":{"ref":{"type":"string"},"sha":{"type":"string"}}},
        \\  "pull-request-base":{"type":"object","properties":{"ref":{"type":"string"},"sha":{"type":"string"}}}
        \\}}}
    ;
    const cases = [_]struct { property: []const u8, path: []const u8 }{
        .{ .property = "{\"anyOf\":[{\"type\":\"string\"}]}", .path = "#/components/schemas/issue/properties/state/anyOf" },
        .{ .property = "{\"type\":\"object\",\"properties\":{}}", .path = "#/components/schemas/issue/properties/state" },
        .{ .property = "{\"$ref\":\"#/components/schemas/unselected\"}", .path = "#/components/schemas/issue/properties/state/$ref" },
        .{ .property = "{\"type\":\"string\",\"unexpected\":true}", .path = "#/components/schemas/issue/properties/state/unexpected" },
    };
    for (cases) |case| {
        const source = try mem.replaceOwned(u8, allocator, base, "__STATE__", case.property);
        defer allocator.free(source);
        var path: []const u8 = "";
        try std.testing.expectError(error.UnsupportedSchema, extract(allocator, source, &path));
        defer allocator.free(path);
        try std.testing.expectEqualStrings(case.path, path);
    }
}
