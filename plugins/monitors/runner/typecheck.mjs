#!/usr/bin/env node
// Type-checks monitor scripts when a version is saved (DOC-49 4.3). Reads one
// JSON object on stdin, { files: { name: source }, modules: { name: source } },
// and writes { diagnostics: [{ file, line, column, code, message }] } on
// stdout. A file named in `files` may import `monitor:<name>` for any module
// in `modules`; the checker host gives it nothing else, so an import of a
// file system, process or network module cannot resolve. When TypeScript is
// not installed it answers { unavailable: true } and the caller refuses.
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const DECLARATIONS = path.join(here, "lib/script/context.d.ts");
const MODULE_PREFIX = "monitor:";

let ts;
try {
  ts = createRequire(import.meta.url)("typescript");
} catch {
  process.stdout.write(JSON.stringify({ unavailable: true }));
  process.exit(0);
}

const input = JSON.parse(readFileSync(0, "utf8"));
const sources = new Map();
sources.set("context.d.ts", readFileSync(DECLARATIONS, "utf8"));
for (const [name, source] of Object.entries(input.files ?? {})) sources.set(name, source);
for (const [name, source] of Object.entries(input.modules ?? {})) sources.set(`${MODULE_PREFIX}${name}`, source);

const OPTIONS = {
  target: ts.ScriptTarget.ES2022,
  module: ts.ModuleKind.ES2022,
  strict: true,
  noEmit: true,
  lib: ["lib.es2022.d.ts"],
  types: [],
  skipLibCheck: true,
  // Types are erased, never rewritten: no enums or namespaces, and a type-only
  // import has to say so.
  erasableSyntaxOnly: true,
  verbatimModuleSyntax: true,
  noImplicitAny: true,
};

const fileName = (name) => (name.startsWith(MODULE_PREFIX) ? `${name}.ts` : name);
const sourceKey = (resolved) => (resolved.endsWith(".ts") && resolved.startsWith(MODULE_PREFIX) ? resolved.slice(0, -3) : resolved);

const defaults = ts.createCompilerHost(OPTIONS);
const host = {
  ...defaults,
  fileExists: (file) => sources.has(sourceKey(file)) || defaults.fileExists(file),
  readFile: (file) => sources.get(sourceKey(file)) ?? defaults.readFile(file),
  getSourceFile(file, languageVersion) {
    const source = sources.get(sourceKey(file));
    if (source !== undefined) return ts.createSourceFile(file, source, languageVersion, true);
    return defaults.getSourceFile(file, languageVersion);
  },
  // User code imports `monitor:<name>`; only the checks the plugin generates
  // (files named c*.ts) may use a relative import, to reach the script.
  resolveModuleNameLiterals(literals, containing) {
    return literals.map((literal) => {
      const specifier = literal.text;
      const resolved = (resolvedFileName) => ({ resolvedModule: { resolvedFileName, extension: ts.Extension.Ts } });
      if (specifier.startsWith(MODULE_PREFIX) && sources.has(specifier)) return resolved(fileName(specifier));
      if (specifier.startsWith("./") && /^c\d+\.ts$/.test(path.basename(containing))) {
        const target = `${specifier.slice(2)}.ts`;
        if (sources.has(target)) return resolved(target);
      }
      return { resolvedModule: undefined };
    });
  },
};

const roots = [...sources.keys()].map(fileName);
const program = ts.createProgram(roots, OPTIONS, host);
const diagnostics = ts.getPreEmitDiagnostics(program)
  .filter((diagnostic) => diagnostic.file && diagnostic.file.fileName !== "context.d.ts")
  .map((diagnostic) => {
    const { line, character } = diagnostic.file.getLineAndCharacterOfPosition(diagnostic.start ?? 0);
    return {
      file: diagnostic.file.fileName.replace(/\.ts$/, ""),
      line: line + 1,
      column: character + 1,
      code: diagnostic.code,
      message: ts.flattenDiagnosticMessageText(diagnostic.messageText, "\n"),
    };
  });
process.stdout.write(JSON.stringify({ diagnostics }));
