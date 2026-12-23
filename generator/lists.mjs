// A list of words in the document becomes a Swift enum that keeps a word added since in `.other`. Two kinds do not
// take every word:
// 1. A refusal's `error.code`, which the contract calls a closed set, stays closed.
// 2. A list that tells the members of a oneOf or anyOf apart, which the generated union reads by trying each member,
//    refuses its siblings' words. One that holds a single word stays closed.
const closedMark = "marfa-closed";
const refusedMark = "marfa-refused:";
const schemaPrefix = "#/components/schemas/";

function reader(document) {
  const target = (schema) => {
    while (typeof schema?.$ref === "string")
      schema = document.components?.schemas?.[schema.$ref.slice(schemaPrefix.length)];
    return schema;
  };
  const isNull = (schema) =>
    schema?.type === "null" || (schema?.enum?.length === 1 && schema.enum[0] === null);
  const value = (schema) => {
    const found = target(schema);
    const members = (found?.anyOf ?? found?.oneOf)?.filter((member) => !isNull(target(member)));
    return members?.length === 1 ? value(members[0]) : found;
  };
  const words = (schema) => {
    const list = schema?.enum ?? (schema && "const" in schema ? [schema.const] : []);
    return list.filter((word) => typeof word === "string");
  };
  const properties = (schema) => {
    const found = value(schema);
    return [
      ...Object.entries(found?.properties ?? {}).map(([name, entry]) => [name, value(entry)]),
      ...(found?.allOf ?? []).flatMap(properties),
    ];
  };
  return { value, words, properties };
}

function* schemasIn(value) {
  if (!value || typeof value !== "object") return;
  yield value;
  for (const [key, child] of Object.entries(value))
    if (!["example", "examples", "default", "enum", "const"].includes(key) && !key.startsWith("x-"))
      yield* schemasIn(child);
}

// Written into the lists themselves, because the pointer above a generated type is not a path into the document.
export function markLists(document) {
  const result = structuredClone(document);
  const { value, words, properties } = reader(result);
  const marks = new Map();
  const mark = (list, words) => marks.set(list, new Set([...(marks.get(list) ?? []), ...words]));
  for (const schema of schemasIn(result)) {
    const code = value(value(schema.properties?.error)?.properties?.code);
    if (words(code).length > 0) mark(code, [closedMark]);
    for (const union of [schema.oneOf, schema.anyOf]) {
      if (!Array.isArray(union)) continue;
      const lists = union.flatMap((member, index) =>
        properties(member)
          .filter(([, list]) => words(list).length > 0)
          .map(([name, list]) => ({ index, name, list })),
      );
      for (const { index, name, list } of lists)
        for (const other of lists) {
          if (other.index === index || other.name !== name) continue;
          if (words(other.list).some((word) => words(list).includes(word))) continue;
          mark(list, words(list).length === 1 ? [closedMark] : words(other.list).map((word) => refusedMark + word));
        }
    }
  }
  for (const [list, added] of marks) {
    list.enum = [...(list.enum ?? [list.const]), ...[...added].sort()];
    delete list.const;
  }
  return result;
}

const header = /^( *)@frozen public enum (\S+): String, Codable, Hashable, Sendable, CaseIterable \{$/;
const listLike = /\benum \S+:.*(\bCaseIterable\b|\bString\b(?!, CodingKey \{$))/;
const numbers = /^ *@frozen public enum \S+: Int, Codable, Hashable, Sendable, CaseIterable \{$/;

export function openLists(text, file) {
  const lines = text.split("\n");
  const written = [];
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index];
    const [, indent, name] = line.match(header) ?? [];
    if (name === undefined) {
      if (listLike.test(line) && !numbers.test(line))
        throw new Error(`${file}:${index + 1}: a list of a shape this generator does not know: ${line.trim()}`);
      written.push(line);
      continue;
    }
    const source = lines[index - 1]?.match(/Generated from `([^`]+)`/)?.[1] ?? name;
    const cases = [];
    for (index += 1; lines[index] !== `${indent}}`; index += 1) {
      const [, label, word] = lines[index]?.match(/^ +case (\S+) = "(.*)"$/) ?? [];
      if (label === undefined)
        throw new Error(`${file}:${index + 1}: ${source} holds a line this generator does not know: ${lines[index]?.trim()}`);
      cases.push({ label, word });
    }
    const refused = cases.filter(({ word }) => word.startsWith(refusedMark));
    const known = cases.filter(({ word }) => word !== closedMark && !word.startsWith(refusedMark));
    if (known.length === 0) throw new Error(`${file}: ${source} lists no word`);
    if (cases.some(({ word }) => word === closedMark)) {
      written.push(line, ...known.map(({ label, word }) => `${indent}    case ${label} = "${word}"`), `${indent}}`);
      continue;
    }
    if (known.some(({ label }) => /^`?other`?$/.test(label)))
      throw new Error(`${file}: ${source} lists a word whose case would be \`other\`, the case for a word this build does not know`);
    written.push(
      ...[
        `@frozen public enum ${name}: RawRepresentable, Codable, Hashable, Sendable, CaseIterable {`,
        ...known.map(({ label }) => `    case ${label}`),
        "    /// A value this build does not know, as the server names it.",
        "    case other(Swift.String)",
        `    public static var allCases: [Self] { [${known.map(({ label }) => `.${label}`).join(", ")}] }`,
        `    public init${refused.length > 0 ? "?" : ""}(rawValue: Swift.String) {`,
        "        switch rawValue {",
        ...known.map(({ label, word }) => `        case "${word}": self = .${label}`),
        ...(refused.length > 0
          ? [`        case ${refused.map(({ word }) => `"${word.slice(refusedMark.length)}"`).join(", ")}: return nil`]
          : []),
        "        default: self = .other(rawValue)",
        "        }",
        "    }",
        "    public var rawValue: Swift.String {",
        "        switch self {",
        ...known.map(({ label, word }) => `        case .${label}: "${word}"`),
        "        case .other(let word): word",
        "        }",
        "    }",
        "}",
      ].map((entry) => indent + entry),
    );
  }
  const result = written.join("\n");
  if (result.includes(closedMark) || result.includes(refusedMark))
    throw new Error(`${file}: a mark on a list was not read`);
  return result;
}
