// lib-github.mjs against a real HTTP server on localhost: the paging walks a real `Link` header,
// the GraphQL walk binds a real cursor, and a refusal reaches the caller as a thrown error.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createServer as createTcpServer } from "node:net";
import { spawn } from "node:child_process";

import {
  GitHub,
  GitHubError,
  endpoints,
  envProxySupported,
  nextLink,
  requireProxySupport,
  retry,
  withPerPage,
} from "./lib-github.mjs";

/** @type {Array<{method: string, url: string, body: any, auth?: string}>} */
const seen = [];
/** @type {(req: {method: string, url: string, body: any}) => [number, any, Record<string,string>?]} */
let answer = () => [404, { message: "unset" }];

const server = createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => (raw += chunk));
  req.on("end", () => {
    const request = {
      method: req.method ?? "",
      url: req.url ?? "",
      body: raw ? JSON.parse(raw) : null,
      auth: req.headers.authorization,
    };
    seen.push(request);
    const [status, body, headers = {}] = answer(request);
    res.writeHead(status, { "Content-Type": "application/json", ...headers });
    res.end(JSON.stringify(body));
  });
});
await new Promise((resolve) =>
  server.listen(0, "127.0.0.1", () => resolve(null)),
);
const address = server.address();
const base = `http://127.0.0.1:${typeof address === "object" && address ? address.port : 0}`;
after(() => server.close());

function client() {
  const gh = new GitHub({ GH_TOKEN: "t0ken" });
  gh.endpoints = { rest: base, graphql: `${base}/graphql` };
  return gh;
}

test("endpoints follow GH_HOST the way gh resolves it", () => {
  assert.deepEqual(endpoints({}), {
    rest: "https://api.github.com",
    graphql: "https://api.github.com/graphql",
  });
  assert.deepEqual(endpoints({ GH_HOST: "github.com" }), endpoints({}));
  assert.deepEqual(endpoints({ GH_HOST: "ghe.example:8443" }), {
    rest: "https://ghe.example:8443/api/v3",
    graphql: "https://ghe.example:8443/api/graphql",
  });
});

test("nextLink reads rel=next and nothing else", () => {
  assert.equal(
    nextLink(
      '<https://a/x?page=2>; rel="next", <https://a/x?page=9>; rel="last"',
    ),
    "https://a/x?page=2",
  );
  assert.equal(nextLink('<https://a/x?page=1>; rel="prev"'), null);
  assert.equal(nextLink(null), null);
});

test("withPerPage adds per_page=100 once, as gh --paginate does", () => {
  assert.equal(withPerPage("repos/o/r/pulls"), "repos/o/r/pulls?per_page=100");
  assert.equal(
    withPerPage("repos/o/r/pulls?state=open"),
    "repos/o/r/pulls?state=open&per_page=100",
  );
  assert.equal(
    withPerPage("repos/o/r/pulls?per_page=5"),
    "repos/o/r/pulls?per_page=5",
  );
});

test("pages walks every Link and sends the token", async () => {
  seen.length = 0;
  answer = ({ url }) =>
    url.includes("page=2")
      ? [200, [3]]
      : [
          200,
          [1, 2],
          { Link: `<${base}/items?per_page=100&page=2>; rel="next"` },
        ];
  const pages = await client().pages("items");
  assert.deepEqual(pages, [[1, 2], [3]]);
  assert.deepEqual(
    seen.map((r) => r.url),
    ["/items?per_page=100", "/items?per_page=100&page=2"],
  );
  assert.deepEqual(
    seen.map((r) => r.auth),
    ["token t0ken", "token t0ken"],
  );
});

test("a non-2xx reply throws a GitHubError carrying the status", async () => {
  answer = () => [422, { message: "Unprocessable Entity" }];
  await assert.rejects(client().rest("POST", "x", { a: 1 }), (err) => {
    assert.ok(err instanceof GitHubError);
    assert.equal(err.status, 422);
    assert.match(err.message, /Unprocessable Entity/);
    return true;
  });
});

test("a GraphQL reply with errors throws", async () => {
  answer = () => [200, { errors: [{ message: "bad field" }] }];
  await assert.rejects(client().graphql("query { x }"), /GraphQL: bad field/);
});

test("retry re-runs a failure, then gives up with the last error after RETRY_MAX", async () => {
  let calls = 0;
  const env = { RETRY_MAX: "3", RETRY_BASE_DELAY: "0" };
  const value = await retry(
    "flaky",
    async () => {
      calls++;
      if (calls < 2) throw new Error("blip");
      return "ok";
    },
    env,
  );
  assert.equal(value, "ok");
  assert.equal(calls, 2);

  calls = 0;
  await assert.rejects(
    retry(
      "down",
      async () => {
        calls++;
        throw new Error("still down");
      },
      env,
    ),
    /still down/,
  );
  assert.equal(calls, 3);
});

test("graphqlNodes walks the connection by its cursor until hasNextPage is false", async () => {
  seen.length = 0;
  answer = ({ body }) => {
    const page =
      body.variables.endCursor === null ? 0 : Number(body.variables.endCursor);
    const last = page === 1;
    return [
      200,
      {
        data: {
          repo: {
            things: {
              pageInfo: {
                hasNextPage: !last,
                endCursor: last ? null : String(page + 1),
              },
              nodes: [`n${page}`],
            },
          },
        },
      },
    ];
  };
  const nodes = await client().graphqlNodes("query Q { x }", { a: 1 }, [
    "repo",
    "things",
  ]);
  assert.deepEqual(nodes, ["n0", "n1"]);
  assert.deepEqual(
    seen.map((r) => r.body.variables),
    [
      { a: 1, endCursor: null },
      { a: 1, endCursor: "1" },
    ],
  );
  answer = () => [200, { data: { repo: null } }];
  await assert.rejects(
    client().graphqlNodes("query Q { x }", {}, ["repo", "things"]),
    /no repo.things/,
  );
});

test("Node routes fetch through the proxy only from 22.21 and 24.5 on", () => {
  for (const [version, expected] of [
    ["20.19.0", false],
    ["22.20.9", false],
    ["22.21.0", true],
    ["23.11.0", false],
    ["24.4.1", false],
    ["24.5.0", true],
    ["25.0.0", true],
  ]) {
    assert.equal(envProxySupported(version), expected, version);
  }
});

test("a client with a proxy set and no env-proxy support refuses to bypass it", () => {
  assert.throws(
    () => requireProxySupport({ HTTPS_PROXY: "http://proxy:3128" }, "22.23.0"),
    /HTTPS_PROXY is set, but Node 22.23.0 sends fetch past it/,
  );
  assert.throws(
    () =>
      requireProxySupport(
        { https_proxy: "http://p", NODE_USE_ENV_PROXY: "1" },
        "20.19.0",
      ),
    /https_proxy is set/,
  );
  requireProxySupport(
    { HTTPS_PROXY: "http://p", NODE_USE_ENV_PROXY: "1" },
    "22.21.0",
  );
  requireProxySupport({}, "20.19.0");
  assert.throws(
    () => new GitHub({ HTTPS_PROXY: "http://p" }),
    /refusing to call GitHub/,
  );
});

test("with NODE_USE_ENV_PROXY=1 a request to GitHub goes through HTTPS_PROXY", async (t) => {
  if (!envProxySupported()) {
    t.skip(`Node ${process.versions.node} has no env-proxy support`);
    return;
  }
  // A proxy that records each CONNECT and refuses it, so nothing leaves this host.
  /** @type {string[]} */
  const connects = [];
  const proxy = createTcpServer((socket) => {
    socket.once("data", (chunk) => {
      connects.push(chunk.toString("latin1").split("\r\n")[0]);
      socket.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
    });
  });
  await new Promise((resolve) =>
    proxy.listen(0, "127.0.0.1", () => resolve(null)),
  );
  const port = /** @type {import("node:net").AddressInfo} */ (proxy.address())
    .port;
  const script = `import { GitHub } from ${JSON.stringify(new URL("./lib-github.mjs", import.meta.url).href)};
await new GitHub().rest("GET", "zen");`;
  /** @type {NodeJS.ProcessEnv} */
  const env = {
    PATH: process.env.PATH,
    GH_TOKEN: "t",
    HTTPS_PROXY: `http://127.0.0.1:${port}`,
  };
  const run = (/** @type {NodeJS.ProcessEnv} */ extra) =>
    new Promise((resolve) => {
      // spawnSync would block this event loop, and with it the proxy that must answer.
      const child = spawn(
        process.execPath,
        ["--input-type=module", "-e", script],
        {
          env: { ...env, ...extra },
        },
      );
      let stderr = "";
      child.stderr.on("data", (d) => (stderr += d));
      child.on("close", (code) => resolve({ code, stderr }));
    });
  const routed = /** @type {{code: number, stderr: string}} */ (
    await run({ NODE_USE_ENV_PROXY: "1" })
  );
  assert.notEqual(
    routed.code,
    0,
    "the proxy refused the tunnel, so the request must fail",
  );
  assert.deepEqual(connects, ["CONNECT api.github.com:443 HTTP/1.1"]);

  const refused = /** @type {{code: number, stderr: string}} */ (await run({}));
  assert.notEqual(refused.code, 0);
  assert.match(refused.stderr, /refusing to call GitHub around the proxy/);
  assert.equal(
    connects.length,
    1,
    "the refusal must happen before any request",
  );
  proxy.close();
});
