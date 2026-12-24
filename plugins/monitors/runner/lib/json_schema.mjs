import { deepEqual } from "./compare.mjs";

// A validator for the JSON Schema subset monitors accept. It returns the first
// violation as { path, keyword } or null. A keyword outside the subset is
// reported through `unsupported`, so a schema is never silently half-checked.
const IGNORED = new Set(["$schema", "$id", "title", "description", "examples", "default"]);
const KEYWORDS = new Set([
  "type", "enum", "const", "properties", "required", "additionalProperties", "items",
  "minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum",
  "exclusiveMinimum", "exclusiveMaximum", "allOf", "anyOf", "oneOf", "not",
]);

export function unsupportedKeyword(schema) {
  if (schema === true || schema === false || schema === null || typeof schema !== "object") return null;
  for (const [keyword, value] of Object.entries(schema)) {
    if (IGNORED.has(keyword)) continue;
    if (!KEYWORDS.has(keyword)) return keyword;
    const children = {
      properties: Object.values(value ?? {}),
      allOf: value, anyOf: value, oneOf: value,
      items: [value], not: [value], additionalProperties: [value],
    }[keyword];
    for (const child of Array.isArray(children) ? children : []) {
      const nested = unsupportedKeyword(child);
      if (nested) return nested;
    }
  }
  return null;
}

function typeMatches(type, value) {
  switch (type) {
    case "null": return value === null;
    case "array": return Array.isArray(value);
    case "object": return value !== null && typeof value === "object" && !Array.isArray(value);
    case "integer": return Number.isInteger(value);
    case "number": return typeof value === "number";
    case "string": return typeof value === "string";
    case "boolean": return typeof value === "boolean";
    default: return false;
  }
}

const fail = (path, keyword) => ({ path, keyword });

export function validate(schema, value, path = "$") {
  if (schema === true) return null;
  if (schema === false) return fail(path, "false");
  const types = schema.type === undefined ? null : [].concat(schema.type);
  if (types && !types.some((type) => typeMatches(type, value))) return fail(path, "type");
  if (schema.enum && !schema.enum.some((item) => deepEqual(item, value))) return fail(path, "enum");
  if ("const" in schema && !deepEqual(schema.const, value)) return fail(path, "const");

  if (typeof value === "number") {
    if (schema.minimum !== undefined && value < schema.minimum) return fail(path, "minimum");
    if (schema.maximum !== undefined && value > schema.maximum) return fail(path, "maximum");
    if (typeof schema.exclusiveMinimum === "number" && value <= schema.exclusiveMinimum) return fail(path, "exclusiveMinimum");
    if (typeof schema.exclusiveMaximum === "number" && value >= schema.exclusiveMaximum) return fail(path, "exclusiveMaximum");
  }
  if (typeof value === "string") {
    if (schema.minLength !== undefined && [...value].length < schema.minLength) return fail(path, "minLength");
    if (schema.maxLength !== undefined && [...value].length > schema.maxLength) return fail(path, "maxLength");
  }
  if (Array.isArray(value)) {
    if (schema.minItems !== undefined && value.length < schema.minItems) return fail(path, "minItems");
    if (schema.maxItems !== undefined && value.length > schema.maxItems) return fail(path, "maxItems");
    if (schema.items !== undefined) {
      for (let index = 0; index < value.length; index++) {
        const violation = validate(schema.items, value[index], `${path}[${index}]`);
        if (violation) return violation;
      }
    }
  }
  if (value !== null && typeof value === "object" && !Array.isArray(value)) {
    for (const name of schema.required ?? []) {
      if (!Object.hasOwn(value, name)) return fail(`${path}.${name}`, "required");
    }
    const properties = schema.properties ?? {};
    for (const [name, child] of Object.entries(value)) {
      if (Object.hasOwn(properties, name)) {
        const violation = validate(properties[name], child, `${path}.${name}`);
        if (violation) return violation;
      } else if (schema.additionalProperties === false) {
        return fail(`${path}.${name}`, "additionalProperties");
      } else if (schema.additionalProperties && typeof schema.additionalProperties === "object") {
        const violation = validate(schema.additionalProperties, child, `${path}.${name}`);
        if (violation) return violation;
      }
    }
  }
  for (const child of schema.allOf ?? []) {
    const violation = validate(child, value, path);
    if (violation) return violation;
  }
  if (schema.anyOf && !schema.anyOf.some((child) => validate(child, value, path) === null)) return fail(path, "anyOf");
  if (schema.oneOf && schema.oneOf.filter((child) => validate(child, value, path) === null).length !== 1) return fail(path, "oneOf");
  if (schema.not && validate(schema.not, value, path) === null) return fail(path, "not");
  return null;
}
