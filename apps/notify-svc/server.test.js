"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { Writable } = require("node:stream");
const pino = require("pino");
const { createServer } = require("./server");

async function start() {
  const lines = [];
  const sink = new Writable({
    write(chunk, _enc, cb) {
      lines.push(JSON.parse(chunk.toString()));
      cb();
    },
  });
  const server = createServer(pino(sink));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { server, lines, base: `http://127.0.0.1:${server.address().port}` };
}

test("GET /health returns 200 ok", async (t) => {
  const { server, base } = await start();
  t.after(() => server.close());
  const res = await fetch(`${base}/health`);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { status: "ok" });
});

test("GET /notify returns 200", async (t) => {
  const { server, base } = await start();
  t.after(() => server.close());
  assert.equal((await fetch(`${base}/notify`)).status, 200);
});

test("unknown path returns 404", async (t) => {
  const { server, base } = await start();
  t.after(() => server.close());
  assert.equal((await fetch(`${base}/nope`)).status, 404);
});

test("every request writes one log line", async (t) => {
  const { server, base, lines } = await start();
  t.after(() => server.close());
  await fetch(`${base}/health`);
  await fetch(`${base}/notify`);
  const requestLines = lines.filter((l) => l.msg === "request received");
  assert.equal(requestLines.length, 2);
  assert.deepEqual(
    requestLines.map((l) => [l.method, l.path]),
    [["GET", "/health"], ["GET", "/notify"]],
  );
});
