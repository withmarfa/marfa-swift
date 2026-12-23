import assert from "node:assert/strict";
import {
  mkdtempSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { clientOperations, generate, prepare } from "./generate.mjs";
import { markLists, openLists } from "./lists.mjs";

const nullable = {
  anyOf: [
    { $ref: "#/components/schemas/HousekeepingReport" },
    { type: "null" },
  ],
};
const document = (schema) => ({
  openapi: "3.1.0",
  info: { title: "Fixture", version: "1" },
  paths: {},
  components: {
    schemas: { Fixture: schema, HousekeepingReport: { type: "object" } },
  },
});

test("normalizes null schemas without changing examples or the source", () => {
  const example = { schema: { type: "null" }, type: "null" };
  const input = document({
    type: "object",
    properties: { result: nullable },
    example,
  });
  const before = JSON.stringify(input);
  const { document: output } = prepare(input);
  assert.deepEqual(output.components.schemas.Fixture.properties.result, {
    $ref: "#/components/schemas/MarfaNullableHousekeepingReport",
  });
  assert.deepEqual(output.components.schemas.MarfaNull, { enum: [null] });
  assert.deepEqual(output.components.schemas.Fixture.example, example);
  assert.equal(JSON.stringify(input), before);
});

test("visits inline request and response schemas and preserves constraints", () => {
  const input = document({ type: "string" });
  input.paths["/rows"] = {
    post: {
      requestBody: {
        content: {
          "application/json": {
            schema: {
              type: "object",
              properties: {
                value: { ...nullable, description: "clear" },
              },
            },
          },
        },
      },
      responses: {
        200: {
          description: "ok",
          content: {
            "application/json": {
              schema: { type: "array", items: nullable },
            },
          },
        },
      },
    },
  };
  const { document: output } = prepare(input);
  assert.deepEqual(
    output.paths["/rows"].post.requestBody.content["application/json"].schema
      .properties.value,
    {
      $ref: "#/components/schemas/MarfaNullableHousekeepingReport",
      description: "clear",
    },
  );
  assert.deepEqual(
    output.paths["/rows"].post.responses[200].content["application/json"].schema
      .items,
    { $ref: "#/components/schemas/MarfaNullableHousekeepingReport" },
  );
});

test("refuses a reserved schema collision", () => {
  const input = document(nullable);
  input.components.schemas.MarfaNull = { type: "string" };
  assert.throws(() => prepare(input), /already defines/);
});

test(
  "a real skipped-schema diagnostic fails without replacing good output",
  {
    skip:
      !process.env.MARFA_GENERATOR_BIN &&
      "the core generation step supplies the generator binary",
  },
  () => {
    const scratch = mkdtempSync(join(tmpdir(), "marfa-generator-test-"));
    try {
      const source = join(scratch, "input.json");
      const output = join(scratch, "output");
      mkdirSync(output);
      const retained = join(output, "last-good.swift");
      writeFileSync(retained, "last good");
      writeFileSync(
        source,
        JSON.stringify(
          document({
            type: "object",
            properties: { omitted: { not: { type: "string" } } },
          }),
        ),
      );
      assert.throws(
        () => generate(process.env.MARFA_GENERATOR_BIN, source, output),
        /reported diagnostics:[\s\S]*skipping/,
      );
      assert.equal(readFileSync(retained, "utf8"), "last good");
      writeFileSync(source, JSON.stringify(document(nullable)));
      generate(process.env.MARFA_GENERATOR_BIN, source, output);
      assert.match(
        readFileSync(join(output, "Types+Components+Schemas.swift"), "utf8"),
        /MarfaNull/,
      );
      writeFileSync(source, JSON.stringify(document({
        type: "object",
        properties: {
          next_cursor: { type: "null" },
          optional: { type: "null" },
        },
        required: ["next_cursor"],
      })));
      generate(process.env.MARFA_GENERATOR_BIN, source, output);
      const nullFields = readFileSync(join(output, "Types+Components+Schemas.swift"), "utf8");
      assert.match(nullFields, /nextCursor: Components\.Schemas\.MarfaNull[^?]/);
      assert.match(nullFields, /optional: Components\.Schemas\.MarfaNull\?/);
      writeFileSync(source, JSON.stringify(document({
        type: "object",
        properties: {
          actor: {
            anyOf: [
              { type: "object", properties: { id: { type: "string" } }, required: ["id"] },
              { type: "object", properties: { kind: { type: "string", enum: ["server"] } }, required: ["kind"] },
              { type: "null" },
            ],
          },
          label: { oneOf: [{ type: "string" }, { type: "null" }] },
        },
        required: ["actor", "label"],
      })));
      generate(process.env.MARFA_GENERATOR_BIN, source, output);
      const unions = readFileSync(join(output, "Types+Components+Schemas.swift"), "utf8");
      assert.match(unions, /actor: Components\.Schemas\.MarfaNullableMarfaInline[0-9a-f]{16}[^?]/);
      assert.match(unions, /label: Components\.Schemas\.MarfaNullableMarfaInline[0-9a-f]{16}[^?]/);
      const body = {
        type: "object",
        properties: {
          host: { type: ["string", "null"] },
          note: { type: ["string", "null"] },
        },
        required: ["host"],
      };
      const input = document({ type: "string" });
      input.components.schemas.HostRequest = body;
      input.components.schemas.HostAnswer = structuredClone(body);
      input.paths["/hosts"] = {
        put: {
          operationId: "replaceHost",
          requestBody: {
            required: true,
            content: {
              "application/json": { schema: { $ref: "#/components/schemas/HostRequest" } },
            },
          },
          responses: {
            200: {
              description: "ok",
              content: {
                "application/json": { schema: { $ref: "#/components/schemas/HostAnswer" } },
              },
            },
          },
        },
      };
      writeFileSync(source, JSON.stringify(input));
      generate(process.env.MARFA_GENERATOR_BIN, source, output);
      const members = readFileSync(join(output, "Types+Components+Schemas.swift"), "utf8");
      const block = (name) => {
        const start = members.indexOf(`struct ${name}:`);
        return members.slice(start, members.indexOf("public struct ", start + 1));
      };
      const request = block("HostRequest");
      const answer = block("HostAnswer");
      assert.match(request, /public var host: Components\.Schemas\.MarfaNullableMarfaInline[0-9a-f]{16}\n/);
      assert.match(request, /public var note: Components\.Schemas\.MarfaNullableMarfaInline[0-9a-f]{16}\?\n/);
      assert.match(answer, /public var host: Swift\.String\?\n/);
      assert.match(answer, /public var note: Components\.Schemas\.MarfaNullableMarfaInline[0-9a-f]{16}\?\n/);
    } finally {
      rmSync(scratch, { recursive: true, force: true });
    }
  },
);

test("leaves a union of only null for the diagnostic guard", () => {
  const input = document({ anyOf: [{ type: "null" }] });
  assert.deepEqual(prepare(input).document, input);
});

test("reads an anyOf or oneOf of one inline schema and null as that schema or null", () => {
  for (const key of ["anyOf", "oneOf"]) {
    const input = document({
      type: "object",
      properties: {
        label: { [key]: [{ type: "string", maxLength: 8 }, { type: "null" }], description: "kept" },
      },
    });
    const before = JSON.stringify(input);
    const { document: output, nullable } = prepare(input);
    const field = output.components.schemas.Fixture.properties.label;
    assert.equal(field.description, "kept");
    assert.ok(!(key in field));
    const name = field.$ref.split("/").at(-1);
    assert.deepEqual(output.components.schemas[name], {
      anyOf: [{ $ref: `#/components/schemas/${nullable.get(name).target}` }, { $ref: "#/components/schemas/MarfaNull" }],
    });
    assert.deepEqual(output.components.schemas[nullable.get(name).target], { type: "string", maxLength: 8 });
    assert.equal(JSON.stringify(input), before);
  }
});

test("reads a union of several schemas and null as that union or null", () => {
  for (const key of ["anyOf", "oneOf"]) {
    const members = [
      { type: "object", properties: { kind: { type: "string" } }, required: ["kind"] },
      { type: "number" },
    ];
    const input = document({
      type: "object",
      properties: { actor: { [key]: [...members, { type: "null" }] } },
      required: ["actor"],
    });
    const { document: output, nullable } = prepare(input);
    const name = output.components.schemas.Fixture.properties.actor.$ref.split("/").at(-1);
    assert.deepEqual(output.components.schemas[nullable.get(name).target], { [key]: members });
    assert.deepEqual(prepare(input).document, output);
  }
});

test("reads null inside a nested union member's own properties", () => {
  const input = document({
    type: "object",
    properties: {
      actor: {
        anyOf: [
          { type: "object", properties: { id: { anyOf: [{ type: "string" }, { type: "null" }] } } },
          { type: "number" },
          { type: "null" },
        ],
      },
    },
  });
  const { document: output, nullable } = prepare(input);
  const name = output.components.schemas.Fixture.properties.actor.$ref.split("/").at(-1);
  const union = output.components.schemas[nullable.get(name).target].anyOf;
  assert.match(union[0].properties.id.$ref, /MarfaNullableMarfaInline/);
});

test("leaves a union under additionalProperties as it was, because the generator reads no type from it", () => {
  const input = document({
    type: "object",
    additionalProperties: { anyOf: [{ type: "number" }, { type: "string" }, { type: "null" }] },
  });
  assert.deepEqual(prepare(input).document.components.schemas.Fixture, input.components.schemas.Fixture);
});

test("treats a oneOf of a reference and null as nullable", () => {
  const input = document({
    type: "object",
    properties: {
      result: {
        oneOf: [
          { $ref: "#/components/schemas/HousekeepingReport" },
          { type: "null" },
        ],
        description: "kept",
      },
    },
  });
  const { document: output } = prepare(input);
  assert.deepEqual(output.components.schemas.Fixture.properties.result, {
    $ref: "#/components/schemas/MarfaNullableHousekeepingReport",
    description: "kept",
  });
});

test("reads a reference with only a description beside it as the reference", () => {
  const input = document({
    type: "object",
    properties: {
      report: {
        allOf: [
          { $ref: "#/components/schemas/HousekeepingReport" },
          { description: "what the run reports" },
        ],
      },
    },
  });
  const { document: output } = prepare(input);
  assert.deepEqual(output.components.schemas.Fixture.properties.report, {
    $ref: "#/components/schemas/HousekeepingReport",
    description: "what the run reports",
  });
});

test("leaves an allOf that adds more than a description to a reference", () => {
  const joined = {
    allOf: [
      { $ref: "#/components/schemas/HousekeepingReport" },
      { type: "object", properties: { extra: { type: "string" } } },
    ],
  };
  assert.deepEqual(prepare(document(joined)).document, document(joined));
});

test("drops a requirement one member makes of a name another defines, and keeps one nobody defines", () => {
  const input = document({
    allOf: [
      { $ref: "#/components/schemas/Frame" },
      {
        type: "object",
        properties: { id: { type: "string" } },
        required: ["id", "metadata", "typo"],
      },
    ],
  });
  input.components.schemas.Frame = {
    type: "object",
    properties: { metadata: { type: "string" } },
  };
  const { document: output } = prepare(input);
  assert.deepEqual(output.components.schemas.Fixture.allOf[1].required, [
    "id",
    "typo",
  ]);
});


test("normalizes null-only properties, array items, and references without changing required fields", () => {
  const input = document({
    type: "object",
    properties: {
      next_cursor: { type: "null", description: "Always null" },
      optional: { type: "null" },
      values: { type: "array", items: { type: "null" } },
      named: { $ref: "#/components/schemas/OnlyNull" },
    },
    required: ["next_cursor"],
  });
  input.components.schemas.OnlyNull = { type: "null" };
  const before = JSON.stringify(input);
  const { document: output, usesNull } = prepare(input);
  assert.equal(usesNull, true);
  assert.deepEqual(output.components.schemas.Fixture.properties, {
    next_cursor: { $ref: "#/components/schemas/MarfaNull", description: "Always null" },
    optional: { $ref: "#/components/schemas/MarfaNull" },
    values: { type: "array", items: { $ref: "#/components/schemas/MarfaNull" } },
    named: { $ref: "#/components/schemas/OnlyNull" },
  });
  assert.deepEqual(output.components.schemas.OnlyNull, { $ref: "#/components/schemas/MarfaNull" });
  assert.deepEqual(output.components.schemas.MarfaNull, { enum: [null] });
  assert.deepEqual(output.components.schemas.Fixture.required, ["next_cursor"]);
  assert.equal(JSON.stringify(input), before);
});

test("a required nullable primitive encodes null in a request and stays optional in a response", () => {
  const member = { type: ["string", "null"], description: "kept" };
  const shape = {
    type: "object",
    properties: { host: member, note: member },
    required: ["host"],
  };
  const input = document({ type: "string" });
  input.components.schemas.HostRequest = structuredClone(shape);
  input.components.schemas.Shared = structuredClone(shape);
  input.components.schemas.Plain = {
    type: "object",
    properties: { id: { type: "string" } },
    required: ["id"],
  };
  input.paths["/hosts"] = {
    put: {
      operationId: "replaceHost",
      requestBody: {
        required: true,
        content: {
          "application/json": {
            schema: {
              type: "object",
              properties: {
                inline: structuredClone(shape),
                named: { $ref: "#/components/schemas/HostRequest" },
                shared: { $ref: "#/components/schemas/Shared" },
                plain: { $ref: "#/components/schemas/Plain" },
              },
              required: ["inline", "named", "shared", "plain"],
            },
          },
        },
      },
      responses: {
        200: {
          description: "ok",
          content: {
            "application/json": {
              schema: {
                type: "object",
                properties: {
                  inline: structuredClone(shape),
                  shared: { $ref: "#/components/schemas/Shared" },
                  plain: { $ref: "#/components/schemas/Plain" },
                },
                required: ["inline", "shared", "plain"],
              },
            },
          },
        },
      },
    },
  };
  const before = JSON.stringify(input);
  const { document: output, nullable } = prepare(input);
  const wrapped = (property) => {
    assert.equal(property.description, "kept");
    const name = property.$ref.split("/").at(-1);
    const target = nullable.get(name).target;
    assert.deepEqual(output.components.schemas[name], {
      anyOf: [
        { $ref: `#/components/schemas/${target}` },
        { $ref: "#/components/schemas/MarfaNull" },
      ],
    });
    assert.deepEqual(output.components.schemas[target], { type: "string" });
    return name;
  };
  const request = output.paths["/hosts"].put.requestBody.content["application/json"].schema;
  const response = output.paths["/hosts"].put.responses[200].content["application/json"].schema;
  const requestFields = request.properties.inline.properties;
  assert.deepEqual(request.properties.inline.required, ["host"]);
  const host = wrapped(requestFields.host);
  assert.equal(wrapped(requestFields.note), host);
  const responseFields = response.properties.inline.properties;
  assert.deepEqual(responseFields.host, member);
  assert.equal(wrapped(responseFields.note), host);
  const named = output.components.schemas.HostRequest;
  assert.deepEqual(named.required, ["host"]);
  assert.equal(wrapped(named.properties.host), host);
  assert.equal(request.properties.named.$ref, "#/components/schemas/HostRequest");
  const shared = output.components.schemas.Shared;
  assert.deepEqual(shared.properties.host, member);
  assert.equal(wrapped(shared.properties.note), host);
  assert.equal(response.properties.shared.$ref, "#/components/schemas/Shared");
  assert.equal(request.properties.shared.$ref, "#/components/schemas/MarfaRequestShared");
  const copy = output.components.schemas.MarfaRequestShared;
  assert.deepEqual(copy.required, ["host"]);
  assert.equal(wrapped(copy.properties.host), host);
  assert.equal(request.properties.plain.$ref, "#/components/schemas/Plain");
  assert.equal(response.properties.plain.$ref, "#/components/schemas/Plain");
  assert.equal(output.components.schemas.MarfaRequestPlain, undefined);
  assert.equal(JSON.stringify(input), before);
  const collision = structuredClone(input);
  collision.components.schemas.MarfaRequestShared = { type: "string" };
  assert.throws(() => prepare(collision), /already defines/);
});

test("a request copy's allOf keeps a requirement its copied reference defines", () => {
  const input = document({ type: "string" });
  input.components.schemas.Base = {
    type: "object",
    properties: { id: { type: "string" }, host: { type: ["string", "null"] } },
    required: ["host"],
  };
  input.components.schemas.Shared = {
    allOf: [
      { $ref: "#/components/schemas/Base" },
      { type: "object", properties: { note: { type: "string" } }, required: ["id", "note"] },
    ],
  };
  const body = { content: { "application/json": { schema: { $ref: "#/components/schemas/Shared" } } } };
  input.paths["/shared"] = {
    put: {
      operationId: "replaceShared",
      requestBody: { required: true, ...body },
      responses: { 200: { description: "ok", ...body } },
    },
  };
  const { document: output } = prepare(input);
  assert.deepEqual(output.components.schemas.Shared.allOf[1].required, ["note"]);
  const copy = output.components.schemas.MarfaRequestShared;
  assert.equal(copy.allOf[0].$ref, "#/components/schemas/MarfaRequestBase");
  assert.deepEqual(copy.allOf[1].required, ["note"]);
});

test("optional nullable type arrays keep presence, constraints, and annotations", () => {
  const field = {
    type: ["string", "null"],
    format: "uri",
    maxLength: 2048,
    description: "null clears the value",
    example: { type: ["string", "null"] },
    "x-fixture": { type: ["string", "null"] },
  };
  const input = document({
    type: "object",
    properties: {
      optional: field,
      required: field,
      choice: { type: ["null", "string"], enum: [null, "a", "b"] },
    },
    required: ["required"],
  });
  const before = JSON.stringify(input);
  const result = prepare(input);
  const fields = result.document.components.schemas.Fixture.properties;
  assert.ok(fields.optional.$ref);
  // A required member is wrapped only in a request schema. This component is neither.
  assert.deepEqual(fields.required, field);
  assert.deepEqual(result.document.components.schemas.Fixture.required, ["required"]);
  assert.equal(result.nullable.size, 2);
  const name = fields.optional.$ref.split("/").at(-1);
  const target = result.nullable.get(name).target;
  assert.deepEqual(result.document.components.schemas[target], {
    type: "string", format: "uri", maxLength: 2048,
  });
  assert.equal(fields.optional.description, field.description);
  assert.deepEqual(fields.optional.example, field.example);
  assert.deepEqual(fields.optional["x-fixture"], field["x-fixture"]);
  const choiceName = fields.choice.$ref.split("/").at(-1);
  const choice = result.document.components.schemas[result.nullable.get(choiceName).target];
  assert.deepEqual(choice, { type: "string", enum: ["a", "b"] });
  assert.deepEqual(prepare(input).document, result.document);
  assert.equal(JSON.stringify(input), before);
  const reordered = structuredClone(input);
  reordered.components.schemas.Fixture.properties.optional = Object.fromEntries(Object.entries(field).reverse());
  assert.equal(prepare(reordered).document.components.schemas.Fixture.properties.optional.$ref, fields.optional.$ref);
  for (const reserved of [name, target]) {
    const collision = structuredClone(input);
    collision.components.schemas[reserved] = { type: "string" };
    assert.throws(() => prepare(collision), /already defines/);
  }
});

const words = (...list) => ({ type: "string", enum: list });
const member = (properties) => ({ type: "object", properties, required: Object.keys(properties) });
const listed = (...cases) =>
  [
    "        @frozen public enum KindPayload: String, Codable, Hashable, Sendable, CaseIterable {",
    ...cases.map(([label, word]) => `            case ${label} = "${word}"`),
    "        }",
  ].join("\n");
const swift = (schema) =>
  openLists(listed(...schema.enum.map((word) => [word.replace(/\W/g, "_"), word])), "Fixture.swift");

test("a list of words keeps a word it does not know", () => {
  const { Fixture } = markLists(document(member({ kind: words("health", "job") }))).components.schemas;
  assert.equal(
    swift(Fixture.properties.kind),
    `        @frozen public enum KindPayload: RawRepresentable, Codable, Hashable, Sendable, CaseIterable {
            case health
            case job
            /// A value this build does not know, as the server names it.
            case other(Swift.String)
            public static var allCases: [Self] { [.health, .job] }
            public init(rawValue: Swift.String) {
                switch rawValue {
                case "health": self = .health
                case "job": self = .job
                default: self = .other(rawValue)
                }
            }
            public var rawValue: Swift.String {
                switch self {
                case .health: "health"
                case .job: "job"
                case .other(let word): word
                }
            }
        }`,
  );
});

test("the codes of a refusal stay closed, and a word beside one does not", () => {
  const input = document(
    member({ error: { $ref: "#/components/schemas/Refusal" }, code: words("a", "b"), error_kind: words("c") }),
  );
  input.components.schemas.Refusal = member({ code: words("gone", "invalid"), reason: words("late") });
  const { Fixture, Refusal } = markLists(input).components.schemas;
  assert.equal(swift(Refusal.properties.code), listed(["gone", "gone"], ["invalid", "invalid"]));
  for (const open of [Refusal.properties.reason, Fixture.properties.code, Fixture.properties.error_kind])
    assert.match(swift(open), /case other\(Swift\.String\)/);
});

test("a list that tells the members of a union apart refuses their words, and one word stays closed", () => {
  for (const key of ["oneOf", "anyOf"]) {
    const input = document({
      [key]: [
        { allOf: [{ $ref: "#/components/schemas/ItemFrame" }, member({ sent: { type: "string" } })] },
        { $ref: "#/components/schemas/RowsFrame" },
        member({ event: { type: "string", const: "session.ended" }, reason: words("late") }),
        { type: "null" },
      ],
    });
    input.components.schemas.ItemFrame = member({ event: words("item.created", "item.updated"), reason: words("late", "early") });
    input.components.schemas.RowsFrame = member({ event: words("rows.changed") });
    const before = JSON.stringify(input);
    const { Fixture, ItemFrame, RowsFrame } = markLists(input).components.schemas;
    const items = swift(ItemFrame.properties.event);
    assert.match(items, /case other\(Swift\.String\)/);
    assert.match(items, /public init\?\(rawValue: Swift\.String\)/);
    assert.match(items, /case "rows\.changed", "session\.ended": return nil\n +default: self = \.other\(rawValue\)/);
    assert.equal(swift(RowsFrame.properties.event), listed(["rows_changed", "rows.changed"]));
    assert.equal(swift(Fixture[key][2].properties.event), listed(["session_ended", "session.ended"]));
    // The members share a reason, so it does not tell them apart.
    assert.match(swift(ItemFrame.properties.reason), /public init\(rawValue: Swift\.String\)/);
    assert.equal(JSON.stringify(input), before);
  }
});

test("a list the rewrite cannot read fails", () => {
  const header = "    @frozen public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {";
  for (const [text, message] of [
    ["    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {\n    }", /a shape this generator does not know/],
    ["    @frozen public enum Kind: Swift.String, Codable, Sendable {\n    }", /a shape this generator does not know/],
    [`${header}\n        case health\n    }`, /holds a line this generator does not know: case health/],
    [`${header}\n        case health = "health"`, /holds a line this generator does not know: undefined/],
    [`${header}\n    }`, /lists no word/],
    [listed(["health", "health"], ["other", "other"]), /whose case would be `other`/],
    ['    let word = "marfa-closed"', /a mark on a list was not read/],
  ])
    assert.throws(() => openLists(text, "Fixture.swift"), message, text);
  const apart = [
    "    @frozen public enum Limit: Int, Codable, Hashable, Sendable, CaseIterable {",
    "        case _1 = 1",
    "    }",
    "    public enum CodingKeys: String, CodingKey {",
    "        case kind",
    "    }",
  ].join("\n");
  assert.equal(openLists(apart, "Fixture.swift"), apart);
});

const root = join(dirname(fileURLToPath(import.meta.url)), "..");

test("the client keeps what an app's credential calls on the server and a working copy does not do", () => {
  const operation = (operationId, tags, security = [{ bearerAuth: [] }], extra = {}) => ({
    operationId, tags, security, responses: {}, ...extra,
  });
  const owners = { "x-marfa-local-command": true };
  const input = {
    openapi: "3.1.0",
    info: { title: "Fixture", version: "1" },
    paths: {
      "/types": { post: operation("registerType", ["Types"]) },
      "/items": { post: operation("createItem", ["Items"]) },
      "/items/{id}/versions": { get: operation("listItemVersions", ["Items"]) },
      "/items/new": { get: operation("aNewItemsOperation", ["Items"]) },
      "/items/trash": { post: operation("trashItems", ["Items"]) },
      "/items/trash-preview": { post: operation("previewItemTrash", ["Items"]) },
      "/items/bulk-actions": { post: operation("applyBulkAction", ["Bulk actions"]) },
      "/items/bulk-actions/jobs/{id}": { get: operation("getBulkActionJob", ["Bulk actions"]) },
      "/items/bulk-actions/jobs/{id}/cancel": { post: operation("cancelBulkActionJob", ["Bulk actions"]) },
      "/connectors": {
        get: operation("listConnectors", ["Connectors"], undefined, owners),
        post: operation("registerConnector", ["Connectors"]),
      },
      "/connectors/{id}": {
        get: operation("getConnector", ["Connectors"], undefined, owners),
        delete: operation("deleteConnector", ["Connectors"], undefined, owners),
      },
      "/connectors/{id}/heartbeat": { post: operation("sendConnectorHeartbeat", ["Connectors"]) },
      "/connectors/{id}/state": {
        get: operation("getConnectorState", ["Connector state"]),
        delete: operation("deleteConnectorState", ["Connector state"], undefined, owners),
      },
      "/connectors/{id}/endpoints": {
        get: operation("listInboundEndpoints", ["Inbound webhooks"], undefined, owners),
        post: operation("createInboundEndpoint", ["Inbound webhooks"], undefined, owners),
      },
      "/connectors/{id}/deliveries": { get: operation("listInboundDeliveries", ["Inbound webhooks"]) },
      "/owner": { get: operation("getOwner", ["Owner"], [{ ownerSession: [] }]) },
      "/": { get: operation("getInstance", ["Instance"], []) },
      "/config": {
        get: operation("getConfig", ["Instance"]),
        put: operation("replaceConfig", ["Instance"]),
        patch: operation("updateConfig", ["Instance"]),
      },
      "/types/{id}/icon": {
        put: operation("setTypeIcon", ["Types"]),
        delete: operation("clearTypeIcon", ["Types"]),
      },
      "/blobs": { post: operation("uploadBlob", ["Blobs"]) },
      "/blobs/stores": { get: operation("listBlobStores", ["Blobs"]) },
      "/new": { get: operation("aNewServerOperation", ["Something new"]) },
    },
  };
  assert.deepEqual(clientOperations(input), [
    "aNewServerOperation", "applyBulkAction", "cancelBulkActionJob", "createInboundEndpoint", "deleteConnector", "deleteConnectorState",
    "getBulkActionJob", "getConfig", "getConnector", "listBlobStores", "listConnectors", "listInboundEndpoints",
    "registerType", "replaceConfig", "updateConfig",
  ]);
});

test("the committed client makes what the rule keeps from the pinned document", () => {
  const generated = (file) => [
    ...readFileSync(join(root, file), "utf8").matchAll(/- Remark: Generated from `#\/paths\/[^`]*\((\w+)\)`/g),
  ].map((match) => match[1]);
  const client = new Set(generated("Sources/MarfaAPI/Generated/Client.swift"));
  const wire = new Set(generated("Sources/MarfaTypes/Types.swift"));
  const owner = [
    "getUpdate", "startUpdate", "replaceOwnerPassword", "confirmClock", "checkAddressChange", "listSettings", "getConfig",
    "updateConfig", "replaceConfig", "listBackups", "runBackup", "adoptBackupFolder", "restoreBackup", "restoreArchive",
    "listOwnerPasskeys", "renameOwnerPasskey", "deleteOwnerPasskey", "getPasskeyAddUrl", "listSignIns", "renameSignIn",
    "endSignIn", "listAppGrants", "narrowAppGrant", "revokeAppGrant", "getProfile", "updateProfile", "getProfileAvatar",
    "replaceProfileAvatar", "listTrash", "emptyTrash", "listAttention", "listConnectors", "getConnector",
    "deleteConnector", "listConnectorRuns", "deleteConnectorState", "listInboundEndpoints", "createInboundEndpoint",
    "retireInboundEndpoint", "getFolderDirectories",
  ];
  for (const kept of ["registerType", "moveType", "applyBulkAction", "getBulkActionJob", "cancelBulkActionJob", "getCurrentKey", ...owner])
    assert.ok(client.has(kept), kept);
  for (const left of [
    "createItem", "trashItems", "previewItemTrash", "registerConnector", "sendConnectorHeartbeat", "reportConnectorRun",
    "takeConnectorHold", "replaceConnectorState", "listInboundDeliveries", "createOwner", "getInstance", "listItemVersions",
    "setTypeIcon", "clearTypeIcon", "listSources", "getSource", "updateSource", "getItemStats",
    "countItemLinks", "findItemsByBlob",
  ]) {
    assert.ok(wire.has(left), left);
    assert.ok(!client.has(left), left);
  }
  const openapi = join(root, ".build/marfa/openapi.json");
  try {
    assert.deepEqual([...client].sort(), clientOperations(JSON.parse(readFileSync(openapi, "utf8"))));
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
});
