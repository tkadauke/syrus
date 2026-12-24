// The comparison operators of DOC-49 4.2. There is deliberately no
// regular-expression operator. `test` answers whether an observation, given as
// { found, value }, satisfies `operator` with `expected`.
export function deepEqual(left, right) {
  if (left === right) return true;
  if (typeof left !== typeof right || left === null || right === null || typeof left !== "object") return false;
  if (Array.isArray(left) !== Array.isArray(right)) return false;
  const leftKeys = Object.keys(left);
  if (leftKeys.length !== Object.keys(right).length) return false;
  return leftKeys.every((key) => Object.hasOwn(right, key) && deepEqual(left[key], right[key]));
}

function lengthOf(value) {
  if (typeof value === "string" || Array.isArray(value)) return value.length;
  if (value && typeof value === "object") return Object.keys(value).length;
  return null;
}

const number = (check) => (value, expected) => typeof value === "number" && check(value, expected);
const length = (check) => (value, expected) => {
  const size = lengthOf(value);
  return size !== null && check(size, expected);
};

const VALUE_OPERATORS = {
  equals: (value, expected) => deepEqual(value, expected),
  not_equals: (value, expected) => !deepEqual(value, expected),
  contains: (value, expected) => {
    if (typeof value === "string") return typeof expected === "string" && value.includes(expected);
    return Array.isArray(value) && value.some((item) => deepEqual(item, expected));
  },
  in_range: number((value, [low, high]) => value >= low && value <= high),
  number_equals: number((value, expected) => value === expected),
  number_at_least: number((value, expected) => value >= expected),
  number_greater_than: number((value, expected) => value > expected),
  number_at_most: number((value, expected) => value <= expected),
  number_less_than: number((value, expected) => value < expected),
  length_equals: length((size, expected) => size === expected),
  length_at_least: length((size, expected) => size >= expected),
  length_greater_than: length((size, expected) => size > expected),
  length_at_most: length((size, expected) => size <= expected),
  length_less_than: length((size, expected) => size < expected),
};

export const OPERATORS = [...Object.keys(VALUE_OPERATORS), "exists", "missing"];

export function test(operator, observation, expected) {
  if (operator === "exists") return observation.found;
  if (operator === "missing") return !observation.found;
  const check = VALUE_OPERATORS[operator];
  if (!check) return null;
  if (!observation.found) return operator === "not_equals";
  return check(observation.value, expected);
}
