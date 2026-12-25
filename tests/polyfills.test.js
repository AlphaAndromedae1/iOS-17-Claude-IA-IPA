const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const vm = require("node:vm");

const swift = fs.readFileSync(__dirname + "/../ClaudeWeb/PageScripts.swift", "utf8");
const source = swift.match(/static let polyfills = #"""\n([\s\S]*?)"""#/)[1];

test("fills the missing functions", async () => {
  const context = vm.createContext({ URL: class extends URL {}, AbortController, AbortSignal: {} });
  context.window = context;
  // Start as an engine without them.
  vm.runInContext("delete Promise.withResolvers; delete Promise.try; delete Object.groupBy; delete Map.groupBy", context);
  context.URL.parse = undefined;
  vm.runInContext(source, context);
  const run = (code) => vm.runInContext(code, context);
  assert.equal(await run("var r = Promise.withResolvers(); r.resolve(1); r.promise"), 1);
  assert.equal(await run("Promise.try((a) => a + 1, 1)"), 2);
  await assert.rejects(run("Promise.try(() => { throw new Error('x') })"));
  assert.equal(run("JSON.stringify(Object.groupBy([1,2,3], (n) => n % 2))"), '{"0":[2],"1":[1,3]}');
  assert.equal(run("Map.groupBy([1,2,3], (n) => n % 2).get(1).length"), 2);
  assert.equal(run("URL.parse('nope')"), null);
  const a = new AbortController(), b = new AbortController();
  const any = context.AbortSignal.any([a.signal, b.signal]);
  b.abort("why");
  assert.equal(any.reason, "why");
  assert.equal(context.AbortSignal.any([b.signal]).aborted, true);
});
