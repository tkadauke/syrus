import http from "node:http";
import net from "node:net";

// The browser's only way to the network (DOC-49 4.1): a forward proxy inside
// the runner process that connects to hosts on the target's allow-list and to
// nothing else. The route guard on the page sees each request the page makes;
// this proxy also sees the hops a redirect adds, which the page never routes,
// and every WebSocket and tunnel. A refused host is reported to `onRefused`
// as its allow-list key, and the connection is closed without a response so
// the browser reports a failed request for it.
const DEFAULT_PORTS = { "http:": "80", "https:": "443" };
const HOP_HEADERS = new Set(["proxy-connection", "proxy-authorization", "connection", "keep-alive", "te", "trailer", "upgrade", "transfer-encoding"]);

// `host` or `host:port`, the form an allow-list holds: the port is left off
// when it is the scheme's default.
export function allowListKey(hostname, port, protocol) {
  const name = hostname.toLowerCase().replace(/^\[|\]$/g, "");
  return port && port !== DEFAULT_PORTS[protocol] ? `${name}:${port}` : name;
}

export async function startAllowListProxy({ allowed, onRefused }) {
  const server = http.createServer((request, response) => {
    let url;
    try { url = new URL(request.url); } catch { return request.socket.destroy(); }
    if (url.protocol !== "http:" || !allowed.has(allowListKey(url.hostname, url.port, url.protocol))) {
      onRefused(allowListKey(url.hostname, url.port, url.protocol));
      return request.socket.destroy();
    }
    const headers = Object.fromEntries(Object.entries(request.headers).filter(([name]) => !HOP_HEADERS.has(name)));
    const upstream = http.request({ host: url.hostname, port: url.port || 80, method: request.method, path: `${url.pathname}${url.search}`, headers }, (reply) => {
      response.writeHead(reply.statusCode, reply.headers);
      reply.pipe(response);
    });
    upstream.on("error", () => request.socket.destroy());
    request.pipe(upstream);
  });

  server.on("connect", (request, socket, head) => {
    const separator = request.url.lastIndexOf(":");
    const hostname = request.url.slice(0, separator);
    const port = request.url.slice(separator + 1);
    // A tunnel carries https (and WebSocket) traffic: the default port is 443.
    const key = allowListKey(hostname, port, port === "443" ? "https:" : "tunnel:");
    if (!allowed.has(key)) {
      onRefused(key);
      return socket.destroy();
    }
    const upstream = net.connect(Number(port), hostname.replace(/^\[|\]$/g, ""), () => {
      socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
      upstream.write(head);
      upstream.pipe(socket);
      socket.pipe(upstream);
    });
    const close = () => { socket.destroy(); upstream.destroy(); };
    upstream.on("error", close);
    socket.on("error", close);
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    close: () => new Promise((resolve) => { server.closeAllConnections?.(); server.close(() => resolve()); }),
  };
}
