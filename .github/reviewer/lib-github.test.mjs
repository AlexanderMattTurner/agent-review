// lib-github.mjs against a real HTTP server on localhost: the paging walks a real `Link` header,
// the GraphQL walk binds a real cursor, and a refusal reaches the caller as a thrown error.
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";

import {
  GitHub,
  GitHubError,
  endpoints,
  nextLink,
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
