//! Emit private GitHub wire types from the extracted OpenAPI subset.
//! All-or-nothing: unsupported shapes fail with their schema path and
//! no partial output is written. Absent-from-required or nullable fields
//! become ?T; string enums gain an unknown payload; other unions, inline
//! objects, nested arrays, and unlisted keywords are rejected.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const upstream_repository = "github/rest-api-description";
pub const upstream_path = "descriptions/api.github.com/api.github.com.json";

pub const Provenance = struct {
    commit: []const u8,
    description_sha256: []const u8,
};

pub const Error = error{ OutOfMemory, InvalidJson, UnsupportedSchema };

/// Generates from the extracted subset. On UnsupportedSchema,
/// unsupported_path is caller-owned (free it); success leaves it untouched.
pub fn generate(
    allocator: Allocator,
    source: []const u8,
    provenance: Provenance,
    unsupported_path: *[]const u8,
) Error![]u8 {
    return generateSchema(allocator, source, provenance, unsupported_path);
}

const EnumDecl = struct {
    name: []const u8,
    path: []const u8,
    values: [][]const u8,
};

const FieldPlan = struct {
    zig_name: []const u8,
    zig_type: []const u8,
};

const StructPlan = struct {
    path: []const u8,
    zig_name: []const u8,
    fields: []FieldPlan,
};

const FieldReq = struct {
    enum_name: []const u8,
    nullable: bool,
};

const SchemaInfo = struct {
    path: []const u8,
    zig_name: []const u8,
};

/// Per-generation scratch. Arena-owned except the reported path
/// (caller allocator), so failures free by construction.
const Context = struct {
    arena: Allocator,
    caller: Allocator,
    path_out: *[]const u8,
    schemas: std.json.ObjectMap,
    enums: std.ArrayList(EnumDecl) = .empty,
    type_names: std.ArrayList([]const u8) = .empty,

    fn fail(self: *Context, path: []const u8) Error {
        self.path_out.* = self.caller.dupe(u8, path) catch return error.OutOfMemory;
        return error.UnsupportedSchema;
    }

    fn claimType(self: *Context, name: []const u8, path: []const u8) Error!void {
        for (self.type_names.items) |taken| {
            if (mem.eql(u8, taken, name)) return self.fail(path);
        }
        try self.type_names.append(self.arena, name);
    }
};

fn generateSchema(
    allocator: Allocator,
    source: []const u8,
    provenance: Provenance,
    unsupported_path: *[]const u8,
) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = std.json.parseFromSlice(std.json.Value, a, source, .{}) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
    };
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidJson,
    };
    const schemas = try schemasOf(root);
    var ctx = Context{ .arena = a, .caller = allocator, .path_out = unsupported_path, .schemas = schemas };
    const plans = try planStructs(&ctx);
    const text = try emit(&ctx, plans, provenance);
    return allocator.dupe(u8, text);
}

fn schemasOf(root: std.json.ObjectMap) Error!std.json.ObjectMap {
    const components = root.get("components") orelse return error.InvalidJson;
    const components_obj = switch (components) {
        .object => |object| object,
        else => return error.InvalidJson,
    };
    const schemas = components_obj.get("schemas") orelse return error.InvalidJson;
    return switch (schemas) {
        .object => |object| object,
        else => error.InvalidJson,
    };
}

fn sortedKeys(arena: Allocator, object: std.json.ObjectMap) Error![][]const u8 {
    var names = std.ArrayList([]const u8).empty;
    var it = object.iterator();
    while (it.next()) |entry| try names.append(arena, entry.key_ptr.*);
    const items = try names.toOwnedSlice(arena);
    mem.sort([]const u8, items, {}, stringLess);
    return items;
}

fn stringLess(_: void, lhs: []const u8, rhs: []const u8) bool {
    return mem.order(u8, lhs, rhs) == .lt;
}

fn planStructs(ctx: *Context) Error![]StructPlan {
    const names = try sortedKeys(ctx.arena, ctx.schemas);
    for ([_][]const u8{ "issue", "pull-request" }) |root_name| {
        if (!ctx.schemas.contains(root_name)) {
            return ctx.fail(try ctx.arena.print("#/components/schemas/{s}", .{root_name}));
        }
    }
    var plans = std.ArrayList(StructPlan).empty;
    for (names) |name| try plans.append(ctx.arena, try planStruct(ctx, name));
    return plans.toOwnedSlice(ctx.arena);
}

fn planStruct(ctx: *Context, name: []const u8) Error!StructPlan {
    const path = try ctx.arena.print("#/components/schemas/{s}", .{name});
    const value = ctx.schemas.get(name) orelse return ctx.fail(path);
    const object = switch (value) {
        .object => |object| object,
        else => return ctx.fail(path),
    };
    try validateKeys(ctx, path, object, &.{ "type", "required", "properties", "description", "title" });
    const type_value = object.get("type") orelse return ctx.fail(path);
    const type_text = switch (type_value) {
        .string => |text| text,
        else => return ctx.fail(try joinPath(ctx.arena, path, "type")),
    };
    if (!mem.eql(u8, type_text, "object")) return ctx.fail(try joinPath(ctx.arena, path, "type"));
    const zig_name = try pascalName(ctx, name, path);
    try ctx.claimType(zig_name, path);
    const required = try requiredList(ctx, path, object);
    const properties = try propertiesOf(ctx, path, object);
    const fields = try planFields(ctx, path, zig_name, properties, required);
    return .{ .path = path, .zig_name = zig_name, .fields = fields };
}

fn propertiesOf(ctx: *Context, path: []const u8, object: std.json.ObjectMap) Error!std.json.ObjectMap {
    const value = object.get("properties") orelse return ctx.fail(path);
    return switch (value) {
        .object => |inner| inner,
        else => ctx.fail(try joinPath(ctx.arena, path, "properties")),
    };
}

fn requiredList(ctx: *Context, path: []const u8, object: std.json.ObjectMap) Error![][]const u8 {
    const value = object.get("required") orelse return &.{};
    const array = switch (value) {
        .array => |array| array,
        else => return ctx.fail(try joinPath(ctx.arena, path, "required")),
    };
    var names = std.ArrayList([]const u8).empty;
    for (array.items) |item| {
        const text = switch (item) {
            .string => |text| text,
            else => return ctx.fail(try joinPath(ctx.arena, path, "required")),
        };
        try names.append(ctx.arena, text);
    }
    return names.toOwnedSlice(ctx.arena);
}

fn isRequired(required: []const []const u8, name: []const u8) bool {
    for (required) |entry| {
        if (mem.eql(u8, entry, name)) return true;
    }
    return false;
}

fn planFields(
    ctx: *Context,
    schema_path: []const u8,
    zig_schema: []const u8,
    properties: std.json.ObjectMap,
    required: []const []const u8,
) Error![]FieldPlan {
    const names = try sortedKeys(ctx.arena, properties);
    var fields = std.ArrayList(FieldPlan).empty;
    for (names) |name| {
        const field = try planField(ctx, .{ .path = schema_path, .zig_name = zig_schema }, name, properties.get(name).?, isRequired(required, name));
        for (fields.items) |taken| {
            if (mem.eql(u8, taken.zig_name, field.zig_name)) {
                const properties_path = try joinPath(ctx.arena, schema_path, "properties");
                return ctx.fail(try joinPath(ctx.arena, properties_path, name));
            }
        }
        try fields.append(ctx.arena, field);
    }
    return fields.toOwnedSlice(ctx.arena);
}

fn planField(
    ctx: *Context,
    schema: SchemaInfo,
    json_name: []const u8,
    value: std.json.Value,
    required: bool,
) Error!FieldPlan {
    const properties_path = try joinPath(ctx.arena, schema.path, "properties");
    const path = try joinPath(ctx.arena, properties_path, json_name);
    const object = switch (value) {
        .object => |object| object,
        else => return ctx.fail(path),
    };
    try validateKeys(ctx, path, object, &.{ "$ref", "type", "format", "nullable", "enum", "items", "description", "title" });
    const enum_name = try ctx.arena.print("{s}{s}", .{ schema.zig_name, try pascalName(ctx, json_name, path) });
    const request = FieldReq{ .enum_name = enum_name, .nullable = try nullableOf(ctx, path, object) };
    const base = try resolveType(ctx, path, object, request.enum_name);
    const zig_type = if (!required or request.nullable)
        try ctx.arena.print("?{s}", .{base})
    else
        base;
    return .{ .zig_name = try camelName(ctx, json_name, path), .zig_type = zig_type };
}

fn nullableOf(ctx: *Context, path: []const u8, object: std.json.ObjectMap) Error!bool {
    const value = object.get("nullable") orelse return false;
    return switch (value) {
        .bool => |flag| flag,
        else => ctx.fail(try joinPath(ctx.arena, path, "nullable")),
    };
}

fn joinPath(arena: Allocator, base: []const u8, segment: []const u8) ![]u8 {
    return arena.print("{s}/{s}", .{ base, segment });
}

fn validateKeys(ctx: *Context, path: []const u8, object: std.json.ObjectMap, allowed: []const []const u8) Error!void {
    var it = object.iterator();
    while (it.next()) |entry| {
        var known = false;
        for (allowed) |key| {
            if (mem.eql(u8, entry.key_ptr.*, key)) known = true;
        }
        if (!known) return ctx.fail(try joinPath(ctx.arena, path, entry.key_ptr.*));
    }
}

fn resolveRefTarget(ctx: *Context, path: []const u8, object: std.json.ObjectMap) Error![]const u8 {
    const ref_value = object.get("$ref").?;
    if (object.get("enum") != null) return ctx.fail(try joinPath(ctx.arena, path, "enum"));
    if (object.get("type") != null) return ctx.fail(try joinPath(ctx.arena, path, "type"));
    if (object.get("items") != null) return ctx.fail(try joinPath(ctx.arena, path, "items"));
    const ref_text = switch (ref_value) {
        .string => |text| text,
        else => return ctx.fail(try joinPath(ctx.arena, path, "$ref")),
    };
    const prefix = "#/components/schemas/";
    if (!mem.startsWith(u8, ref_text, prefix) or ref_text.len == prefix.len or mem.findScalar(u8, ref_text[prefix.len..], '/') != null) {
        return ctx.fail(try joinPath(ctx.arena, path, "$ref"));
    }
    const target = ref_text[prefix.len..];
    if (!ctx.schemas.contains(target)) return ctx.fail(try joinPath(ctx.arena, path, "$ref"));
    return pascalName(ctx, target, path);
}

fn resolveType(ctx: *Context, path: []const u8, object: std.json.ObjectMap, enum_name: []const u8) Error![]const u8 {
    if (object.get("$ref") != null) return resolveRefTarget(ctx, path, object);
    if (object.get("enum")) |enum_value| return registerEnum(ctx, path, object, enum_value, enum_name);
    const type_value = object.get("type") orelse return ctx.fail(path);
    const type_text = switch (type_value) {
        .string => |text| text,
        else => return ctx.fail(try joinPath(ctx.arena, path, "type")),
    };
    if (!mem.eql(u8, type_text, "array")) return scalarType(ctx, path, object, type_text);
    if (try formatOf(ctx, path, object)) |_| return ctx.fail(try joinPath(ctx.arena, path, "format"));
    const items = object.get("items") orelse return ctx.fail(try joinPath(ctx.arena, path, "items"));
    const items_path = try joinPath(ctx.arena, path, "items");
    const items_obj = switch (items) {
        .object => |inner| inner,
        else => return ctx.fail(items_path),
    };
    try validateKeys(ctx, items_path, items_obj, &.{ "$ref", "type", "format", "nullable", "enum", "description", "title" });
    if (try nullableOf(ctx, items_path, items_obj)) return ctx.fail(try joinPath(ctx.arena, items_path, "nullable"));
    const item_name = try ctx.arena.print("{s}Item", .{enum_name});
    const element = try resolveNonArrayType(ctx, items_path, items_obj, item_name);
    return ctx.arena.print("[]const {s}", .{element});
}

/// Array-item types only ($ref/enum/scalar); nested arrays unsupported.
fn resolveNonArrayType(ctx: *Context, path: []const u8, object: std.json.ObjectMap, enum_name: []const u8) Error![]const u8 {
    if (object.get("$ref") != null) return resolveRefTarget(ctx, path, object);
    if (object.get("enum")) |enum_value| return registerEnum(ctx, path, object, enum_value, enum_name);
    const type_value = object.get("type") orelse return ctx.fail(path);
    const type_text = switch (type_value) {
        .string => |text| text,
        else => return ctx.fail(try joinPath(ctx.arena, path, "type")),
    };
    if (mem.eql(u8, type_text, "array")) return ctx.fail(try joinPath(ctx.arena, path, "type"));
    return scalarType(ctx, path, object, type_text);
}

fn formatOf(ctx: *Context, path: []const u8, object: std.json.ObjectMap) Error!?[]const u8 {
    const value = object.get("format") orelse return null;
    return switch (value) {
        .string => |text| text,
        else => ctx.fail(try joinPath(ctx.arena, path, "format")),
    };
}

fn scalarType(ctx: *Context, path: []const u8, object: std.json.ObjectMap, type_text: []const u8) Error![]const u8 {
    const format = try formatOf(ctx, path, object);
    if (mem.eql(u8, type_text, "string")) {
        if (format == null or mem.eql(u8, format.?, "date-time") or mem.eql(u8, format.?, "uri")) return "[]const u8";
        return ctx.fail(try joinPath(ctx.arena, path, "format"));
    }
    if (mem.eql(u8, type_text, "integer")) {
        if (format == null or mem.eql(u8, format.?, "int32") or mem.eql(u8, format.?, "int64")) return "i64";
        return ctx.fail(try joinPath(ctx.arena, path, "format"));
    }
    if (mem.eql(u8, type_text, "number")) {
        if (format == null or mem.eql(u8, format.?, "float") or mem.eql(u8, format.?, "double")) return "f64";
        return ctx.fail(try joinPath(ctx.arena, path, "format"));
    }
    if (mem.eql(u8, type_text, "boolean")) {
        if (format != null) return ctx.fail(try joinPath(ctx.arena, path, "format"));
        return "bool";
    }
    // Inline objects and every other type must be a named $ref schema.
    return ctx.fail(try joinPath(ctx.arena, path, "type"));
}

fn registerEnum(ctx: *Context, path: []const u8, object: std.json.ObjectMap, enum_value: std.json.Value, enum_name: []const u8) Error![]const u8 {
    const type_path = try joinPath(ctx.arena, path, "type");
    if (object.get("type")) |type_value| {
        const type_text = switch (type_value) {
            .string => |text| text,
            else => return ctx.fail(type_path),
        };
        if (!mem.eql(u8, type_text, "string")) return ctx.fail(type_path);
    }
    const enum_path = try joinPath(ctx.arena, path, "enum");
    const array = switch (enum_value) {
        .array => |array| array,
        else => return ctx.fail(enum_path),
    };
    if (array.items.len == 0) return ctx.fail(enum_path);
    try ctx.claimType(enum_name, enum_path);
    var values = std.ArrayList([]const u8).empty;
    for (array.items) |item| {
        const text = switch (item) {
            .string => |text| text,
            else => return ctx.fail(enum_path),
        };
        if (!isEnumIdent(text)) return ctx.fail(enum_path);
        try values.append(ctx.arena, text);
    }
    const sorted = try values.toOwnedSlice(ctx.arena);
    mem.sort([]const u8, sorted, {}, stringLess);
    for (sorted[1..], sorted[0 .. sorted.len - 1]) |a, b| {
        if (mem.eql(u8, a, b)) return ctx.fail(enum_path);
    }
    try ctx.enums.append(ctx.arena, .{ .name = enum_name, .path = path, .values = sorted });
    return enum_name;
}

fn isLowerStart(text: []const u8) bool {
    return text.len > 0 and text[0] >= 'a' and text[0] <= 'z';
}

fn isEnumIdent(text: []const u8) bool {
    if (mem.eql(u8, text, "unknown") or mem.eql(u8, text, "wire") or mem.eql(u8, text, "deinit")) return false;
    if (!isLowerStart(text) or isZigKeyword(text)) return false;
    for (text) |byte| {
        if (!((byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte == '_')) return false;
    }
    return true;
}

fn isZigKeyword(text: []const u8) bool {
    const keywords = [_][]const u8{
        "addrspace", "align",       "allowzero", "and",    "anytype",  "asm",       "async",  "await",       "break",          "callconv", "catch",  "comptime", "const",
        "continue",  "defer",       "else",      "enum",   "errdefer", "error",     "export", "extern",      "false",          "fn",       "for",    "if",       "inline",
        "noinline",  "nosuspend",   "null",      "opaque", "or",       "orelse",    "packed", "pub",         "resume",         "return",   "struct", "suspend",  "switch",
        "test",      "threadlocal", "true",      "try",    "type",     "undefined", "union",  "unreachable", "usingnamespace", "var",      "void",   "volatile", "while",
        "anyframe",  "linksection", "noalias",
    };
    for (keywords) |keyword| {
        if (mem.eql(u8, text, keyword)) return true;
    }
    return false;
}

fn pascalName(ctx: *Context, name: []const u8, path: []const u8) Error![]u8 {
    var out = std.ArrayList(u8).empty;
    var upper_next = true;
    var segment_empty = true;
    for (name) |byte| {
        if (byte == '-' or byte == '_') {
            if (segment_empty) return ctx.fail(path);
            upper_next = true;
            segment_empty = true;
            continue;
        }
        if (!((byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9'))) return ctx.fail(path);
        if (segment_empty and byte >= '0' and byte <= '9') return ctx.fail(path);
        try out.append(ctx.arena, if (upper_next) std.ascii.toUpper(byte) else byte);
        upper_next = false;
        segment_empty = false;
    }
    if (out.items.len == 0 or segment_empty) return ctx.fail(path);
    return out.toOwnedSlice(ctx.arena);
}

fn camelName(ctx: *Context, name: []const u8, path: []const u8) Error![]u8 {
    var out = std.ArrayList(u8).empty;
    var segments = mem.splitScalar(u8, name, '_');
    var first = true;
    while (segments.next()) |segment| {
        if (!isLowerStart(segment)) return ctx.fail(path);
        for (segment) |byte| {
            if (!((byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9'))) return ctx.fail(path);
        }
        if (first) {
            try out.appendSlice(ctx.arena, segment);
        } else {
            try out.append(ctx.arena, std.ascii.toUpper(segment[0]));
            try out.appendSlice(ctx.arena, segment[1..]);
        }
        first = false;
    }
    if (out.items.len == 0 or isZigKeyword(out.items)) return ctx.fail(path);
    return out.toOwnedSlice(ctx.arena);
}

fn emit(ctx: *Context, plans: []const StructPlan, provenance: Provenance) Error![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(ctx.arena,
        \\//! Code generated by orchengine-tools github-wire from the GitHub REST OpenAPI description. DO NOT EDIT.
        \\
    );
    try out.appendSlice(ctx.arena, try ctx.arena.print("//! Source: https://raw.githubusercontent.com/{s}/{s}/{s}\n//! Upstream: {s} @ {s} (description SHA-256 {s})\n//! Update with orchengine-tools github-wire. Private shapes only:\n//! no decoder generated; string/slice fields borrow the caller's buffer.\n\n", .{ upstream_repository, provenance.commit, upstream_path, upstream_repository, provenance.commit, provenance.description_sha256 }));
    for (ctx.enums.items) |decl| try emitEnum(ctx, &out, decl);
    for (plans) |plan| try emitStruct(ctx, &out, plan);
    while (out.items.len > 1 and out.items[out.items.len - 1] == '\n' and out.items[out.items.len - 2] == '\n') _ = out.pop();
    return out.items;
}

fn emitEnum(ctx: *Context, out: *std.ArrayList(u8), decl: EnumDecl) Error!void {
    const a = ctx.arena;
    try out.appendSlice(a, try a.print("/// Enum at `{s}`.\npub const {s} = union(enum) {{\n", .{ decl.path, decl.name }));
    for (decl.values) |value| try out.appendSlice(a, try a.print("    {s},\n", .{value}));
    try out.appendSlice(a, "    unknown: []const u8,\n\n");
    try out.appendSlice(a, try a.print("    pub fn wire(self: {s}) []const u8 {{\n        return switch (self) {{\n", .{decl.name}));
    for (decl.values) |value| try out.appendSlice(a, try a.print("            .{s} => \"{s}\",\n", .{ value, value }));
    try out.appendSlice(a, "            .unknown => |raw| raw,\n        };\n    }\n};\n\n");
}

fn emitStruct(ctx: *Context, out: *std.ArrayList(u8), plan: StructPlan) Error!void {
    try out.appendSlice(ctx.arena, try ctx.arena.print("/// Generated from `{s}`.\npub const {s} = struct {{\n", .{ plan.path, plan.zig_name }));
    for (plan.fields) |field| {
        try out.appendSlice(ctx.arena, try ctx.arena.print("    {s}: {s},\n", .{ field.zig_name, field.zig_type }));
    }
    try out.appendSlice(ctx.arena, "};\n\n");
}

const test_provenance = Provenance{
    .commit = "b773c8cab42a20659b8aa3a5f26704a23e7bebb2",
    .description_sha256 = "a55b57fcffc39630cf31a4f16f9b61dac3a2377af7e8a4ae57a721b4cd279d6d",
};

test "generation is deterministic and carries the source provenance" {
    const allocator = std.testing.allocator;
    const source = "{\"components\":{\"schemas\":{\"issue\":{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"integer\"},\"title\":{\"type\":\"string\"}}},\"pull-request\":{\"type\":\"object\",\"properties\":{}}}}}";
    var path: []const u8 = "";
    const first = try generate(allocator, source, test_provenance, &path);
    defer allocator.free(first);
    const second = try generate(allocator, source, test_provenance, &path);
    defer allocator.free(second);
    try std.testing.expectEqualSlices(u8, first, second);
    try std.testing.expectEqualStrings("", path);
    try std.testing.expect(mem.find(u8, first, test_provenance.commit) != null);
    try std.testing.expect(mem.find(u8, first, test_provenance.description_sha256) != null);
    try std.testing.expect(mem.find(u8, first, "pub const Issue = struct {") != null);
    try std.testing.expect(mem.find(u8, first, "Code generated") != null);
}

test "unsupported unions fail with the schema path and no output" {
    const synthetic = struct {
        fn schema(allocator: Allocator, property: []const u8) ![]u8 {
            var out = std.ArrayList(u8).empty;
            defer out.deinit(allocator);
            try out.appendSlice(allocator, "{\"components\":{\"schemas\":{\"issue\":{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"integer\"},\"state\":");
            try out.appendSlice(allocator, property);
            try out.appendSlice(allocator, "}},\"pull-request\":{\"type\":\"object\",\"properties\":{}}}}}");
            return out.toOwnedSlice(allocator);
        }
    };

    const allocator = std.testing.allocator;
    const cases = [_]struct { property: []const u8, path: []const u8 }{
        .{ .property = "{\"anyOf\":[{\"type\":\"string\"}]}", .path = "#/components/schemas/issue/properties/state/anyOf" },
        .{ .property = "{\"type\":[\"string\",\"null\"]}", .path = "#/components/schemas/issue/properties/state/type" },
        .{ .property = "{\"$ref\":\"#/components/schemas/missing\"}", .path = "#/components/schemas/issue/properties/state/$ref" },
        .{ .property = "{\"type\":\"object\",\"properties\":{}}", .path = "#/components/schemas/issue/properties/state/properties" },
        .{ .property = "{\"type\":\"string\",\"enum\":[\"unknown\"]}", .path = "#/components/schemas/issue/properties/state/enum" },
        .{ .property = "{\"type\":\"string\",\"enum\":[\"linksection\"]}", .path = "#/components/schemas/issue/properties/state/enum" },
    };
    for (cases) |case| {
        const source = try synthetic.schema(allocator, case.property);
        defer allocator.free(source);
        var path: []const u8 = "";
        try std.testing.expectError(error.UnsupportedSchema, generateSchema(allocator, source, test_provenance, &path));
        defer allocator.free(path);
        try std.testing.expectEqualStrings(case.path, path);
    }
}

test "keyword field names fail with the schema path" {
    const allocator = std.testing.allocator;
    const source = "{\"components\":{\"schemas\":{\"issue\":{\"type\":\"object\",\"properties\":{\"linksection\":{\"type\":\"string\"}}},\"pull-request\":{\"type\":\"object\",\"properties\":{}}}}}";
    var path: []const u8 = "";
    try std.testing.expectError(error.UnsupportedSchema, generateSchema(allocator, source, test_provenance, &path));
    defer allocator.free(path);
    try std.testing.expectEqualStrings("#/components/schemas/issue/properties/linksection", path);
}

test "property order in the subset does not affect the output" {
    const allocator = std.testing.allocator;
    const a = "{\"components\":{\"schemas\":{\"issue\":{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"integer\"},\"title\":{\"type\":\"string\"}}},\"pull-request\":{\"type\":\"object\",\"properties\":{}}}}}";
    const b = "{\"components\":{\"schemas\":{\"pull-request\":{\"properties\":{},\"type\":\"object\"},\"issue\":{\"properties\":{\"title\":{\"type\":\"string\"},\"id\":{\"type\":\"integer\"}},\"required\":[\"id\"],\"type\":\"object\"}}}}";
    var path: []const u8 = "";
    const out_a = try generateSchema(allocator, a, test_provenance, &path);
    defer allocator.free(out_a);
    const out_b = try generateSchema(allocator, b, test_provenance, &path);
    defer allocator.free(out_b);
    try std.testing.expectEqualSlices(u8, out_a, out_b);
    try std.testing.expect(mem.find(u8, out_a, "id: i64,") != null);
    try std.testing.expect(mem.find(u8, out_a, "title: ?[]const u8,") != null);
}
