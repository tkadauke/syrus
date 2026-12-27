import { test } from "../../../runner/lib/compare.mjs";

const values = {
  null: null,
  zero: 0,
  one: 1,
  x: "x",
  xy: "xy",
  empty_array: [],
  x_array: ["x"],
  empty_object: {},
  x_object: { x: 1 },
  zero_one: [0, 1],
};

let input = "";
for await (const chunk of process.stdin) input += chunk;

const cases = JSON.parse(input);
const observations = [
  { found: false, value: null },
  ...["null", "zero", "one", "x", "xy", "empty_array", "x_array", "empty_object", "x_object"]
    .map((name) => ({ found: true, value: values[name] })),
];
process.stdout.write(JSON.stringify(cases.map((item) => ({
  old_accepts: observations.map((observation) => test(item.old_operator, observation, values[item.old_expected])),
  new_accepts: observations.map((observation) => test(item.new_operator, observation, values[item.new_expected])),
}))));
