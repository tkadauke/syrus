import { SetupError } from "./errors.mjs";

const TEMPLATE = /\{\{\s*([a-z][a-z0-9_]*)\s*\}\}/g;

export function scalarText(value) {
  return typeof value === "string" ? value : JSON.stringify(value);
}

// Replaces every {{name}} in the strings of `value` (deeply) with the run
// variable of that name. A variable without a value is a setup failure.
export function substitute(value, vars) {
  if (typeof value === "string") {
    return value.replace(TEMPLATE, (_match, name) => {
      if (!Object.hasOwn(vars, name)) throw new SetupError(`variable:${name}`);
      return scalarText(vars[name]);
    });
  }
  if (Array.isArray(value)) return value.map((item) => substitute(item, vars));
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, substitute(item, vars)]));
  }
  return value;
}
