// The types a monitor script is written against (DOC-49 4.3). They are global
// in every script, so a script can annotate `(ctx: ScriptContext)` without
// importing anything. A script is checked against them when a version is
// saved, and a type error refuses the save.

type ScriptValue = string | number | boolean;

interface ScriptHttpRequest {
  method?: string;
  /** An absolute URL on a host the target allows. */
  url?: string;
  /** A path on the target's base URL. Give `url` or `path`. */
  path?: string;
  headers?: Record<string, string>;
  body?: string | object;
  /** The name of one of the target's credentials; it is attached for you. */
  credential?: string;
  timeout_ms?: number;
}

interface ScriptHttpResponse {
  status: number;
  /** True for a status from 200 to 299. */
  ok: boolean;
  headers: Record<string, string>;
  body: string;
  json(): unknown;
}

/**
 * What `ctx.expect(actual, label)` offers. A failed expectation records the
 * expected and actual values and fails the step with `assertion_failed`.
 * There is deliberately no regular-expression operator.
 */
interface ScriptExpectation {
  equals(expected: unknown): void;
  not_equals(expected: unknown): void;
  contains(expected: unknown): void;
  in_range(range: [number, number]): void;
  number_equals(expected: number): void;
  number_at_least(expected: number): void;
  number_greater_than(expected: number): void;
  number_at_most(expected: number): void;
  number_less_than(expected: number): void;
  length_equals(expected: number): void;
  length_at_least(expected: number): void;
  length_greater_than(expected: number): void;
  length_at_most(expected: number): void;
  length_less_than(expected: number): void;
  exists(): void;
  missing(): void;
}

/** The browser page of a monitor that uses a browser. Available with browser steps. */
interface ScriptPage {}

interface ScriptContext {
  /** Requests to hosts on the target's allow-list. Credentials attach by name. */
  http: { request(options: ScriptHttpRequest): Promise<ScriptHttpResponse> };
  /** Variables of the run. Writes stay for later steps and teardown. */
  vars: Record<string, ScriptValue>;
  expect(actual: unknown, label?: string): ScriptExpectation;
  /** A line shown in the run inspector. */
  log(...values: unknown[]): void;
  sleep(ms: number): Promise<void>;
  run: { id: number; trigger: string; targetRevision: string | null };
  target: { name: string; base_url: string };
  /** Null until the monitor uses a browser step. */
  page: ScriptPage | null;
}

/** What a script assertion receives: no network and no page. */
type ScriptAssertionContext = Omit<ScriptContext, "http" | "page">;

/** The result of the step an assertion looks at. */
type ScriptStepResult = Record<string, unknown>;

type ScriptStepFunction = (ctx: ScriptContext) => Promise<void> | void;
type ScriptAssertionFunction = (ctx: ScriptAssertionContext, result: ScriptStepResult) => Promise<void> | void;
