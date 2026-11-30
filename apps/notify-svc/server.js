"use strict";

const http = require("node:http");
const pino = require("pino");

function createServer(log) {
  return http.createServer((req, res) => {
    const { pathname } = new URL(req.url, "http://localhost");
    log.info({ method: req.method, path: pathname }, "request received");

    if (req.method === "GET" && pathname === "/health") {
      return send(res, 200, { status: "ok" });
    }
    if (req.method === "GET" && pathname === "/notify") {
      return send(res, 200, { message: "notify-svc is up" });
    }
    return send(res, 404, { error: "not found" });
  });
}

function send(res, status, body) {
  const payload = JSON.stringify(body);
  res.writeHead(status, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(payload) });
  res.end(payload);
}

if (require.main === module) {
  const log = pino({ level: process.env.LOG_LEVEL || "info" });
  const port = Number(process.env.PORT || 3000);
  const server = createServer(log);

  server.listen(port, "0.0.0.0", () => log.info({ port }, "listening"));

  const shutdown = (signal) => {
    log.info({ signal }, "shutting down");
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(1), 10000).unref();
  };
  process.on("SIGTERM", () => shutdown("SIGTERM"));
  process.on("SIGINT", () => shutdown("SIGINT"));
}

module.exports = { createServer };
