// The GitHub API client for the reviewer's Node scripts: REST and GraphQL, with paging and retry.
//
// It reads the same environment the `gh` CLI reads, so a script that moved from `gh api` to this
// module runs unchanged in every job that ran it before:
//   GH_TOKEN, then GITHUB_TOKEN   the token. gh reads them in this order.
//   GH_HOST                       absent or github.com: api.github.com. Any other host is a
//                                 GitHub Enterprise server, at https://HOST/api/v3 and
//                                 https://HOST/api/graphql, as gh resolves it.
//
// It uses the runtime's own `fetch`, with no package. The reviewer runs in a CONSUMER'S
// workflow with that repository's write token, and most of its jobs check out a sparse list of
// files and install nothing. An HTTP client package would add an npm install to each of those
// jobs, which is one more registry fetch, unlocked, in a job that holds the token.
//
// A proxy is read the way gh reads it: HTTPS_PROXY (or HTTP_PROXY) and NO_PROXY. Node's
// `fetch` ignores those variables unless the process starts with NODE_USE_ENV_PROXY=1, which
// Node 22.21 and 24.5 added. Every workflow that runs these scripts sets it. A client built with a
// proxy set and that support absent refuses, rather than going around the proxy.
//
// retry() keeps the contract of lib-ci-retry.sh: RETRY_MAX attempts (default 5), a first delay
// of RETRY_BASE_DELAY seconds (default 2) that doubles each time, and the same stderr lines.
// `gh` exits non-zero on every HTTP error, so the shell scripts retried every refusal, a 404
// included. This module does the same, so a ported script keeps the verdict its shell had.

import { appendFileSync } from "node:fs";

const DEFAULT_HOST = "github.com";

/**
 * The REST root and the GraphQL endpoint for GH_HOST.
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {{ rest: string, graphql: string }}
 */
export function endpoints(env = process.env) {
  const host = env.GH_HOST || DEFAULT_HOST;
  if (host === DEFAULT_HOST) {
    return {
      rest: "https://api.github.com",
      graphql: "https://api.github.com/graphql",
    };
  }
  return {
    rest: `https://${host}/api/v3`,
    graphql: `https://${host}/api/graphql`,
  };
}

const PROXY_VARS = ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"];

/**
 * True when this Node routes `fetch` through the proxy variables once NODE_USE_ENV_PROXY=1.
 * @param {string} [version]  a `process.versions.node` string
 * @returns {boolean}
 */
export function envProxySupported(version = process.versions.node) {
  const [major, minor] = version.split(".").map(Number);
  return (
    major > 24 || (major === 24 && minor >= 5) || (major === 22 && minor >= 21)
  );
}

/**
 * Refuse to build a client that would bypass a configured proxy.
 * @param {NodeJS.ProcessEnv} env
 * @param {string} [version]
 */
export function requireProxySupport(env, version = process.versions.node) {
  const name = PROXY_VARS.find((v) => env[v]);
  if (!name) return;
  if (env.NODE_USE_ENV_PROXY === "1" && envProxySupported(version)) return;
  throw new Error(
    `${name} is set, but Node ${version} sends fetch past it unless NODE_USE_ENV_PROXY=1 is set ` +
      "on Node 22.21+ or 24.5+; refusing to call GitHub around the proxy",
  );
}

/** A refusal from GitHub: a non-2xx status, or a GraphQL reply that carries `errors`. */
export class GitHubError extends Error {
  /**
   * @param {string} message
   * @param {number} status
   */
  constructor(message, status) {
    super(message);
    this.name = "GitHubError";
    this.status = status;
  }
}

/**
 * The URL that a `Link` header names as rel="next", or null when there is no next page.
 * @param {string | null} header
 * @returns {string | null}
 */
export function nextLink(header) {
  if (!header) return null;
  for (const part of header.split(",")) {
    const match = /^\s*<(?<url>[^>]*)>\s*;\s*rel="next"\s*$/.exec(part);
    if (match?.groups) return match.groups.url;
  }
  return null;
}

/**
 * Add per_page=100 to a REST path that does not name a page size, as `gh api --paginate` does.
 * @param {string} path
 * @returns {string}
 */
export function withPerPage(path) {
  if (/[?&]per_page=/.test(path)) return path;
  return `${path}${path.includes("?") ? "&" : "?"}per_page=100`;
}

/**
 * Sleep for a number of seconds.
 * @param {number} seconds
 * @returns {Promise<void>}
 */
function sleep(seconds) {
  return new Promise((resolve) => setTimeout(resolve, seconds * 1000));
}

/**
 * Run `fn`, and run it again after each failure with exponential backoff. The contract and the
 * stderr lines are those of lib-ci-retry.sh. After the last attempt the last error propagates.
 * @template T
 * @param {string} label  what the stderr lines name, as lib-ci-retry.sh names the command
 * @param {() => Promise<T>} fn
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {Promise<T>}
 */
export async function retry(label, fn, env = process.env) {
  // A value that is not a number reads as 0, as bash's `local -i` reads it: one attempt, no
  // delay. NaN would never compare >= and would retry forever.
  const max = Number.parseInt(env.RETRY_MAX || "5", 10) || 0;
  let delay = Number.parseInt(env.RETRY_BASE_DELAY || "2", 10) || 0;
  for (let attempt = 1; ; attempt++) {
    try {
      return await fn();
    } catch (err) {
      if (attempt >= max) {
        process.stderr.write(
          `ci-retry: '${label}' still failing after ${max} attempts — giving up\n`,
        );
        throw err;
      }
      process.stderr.write(
        `ci-retry: '${label}' failed (attempt ${attempt}/${max}): ${/** @type {Error} */ (err).message}; retrying in ${delay}s\n`,
      );
      await sleep(delay);
      delay *= 2;
    }
  }
}

export class GitHub {
  /** @param {NodeJS.ProcessEnv} [env] */
  constructor(env = process.env) {
    requireProxySupport(env);
    this.endpoints = endpoints(env);
    this.token = env.GH_TOKEN || env.GITHUB_TOKEN || "";
  }

  /** @returns {Record<string, string>} */
  headers() {
    /** @type {Record<string, string>} */
    const headers = {
      Accept: "application/vnd.github+json",
      "User-Agent": "agent-review-reviewer",
      "X-GitHub-Api-Version": "2022-11-28",
    };
    if (this.token) headers.Authorization = `token ${this.token}`;
    return headers;
  }

  /**
   * One request. `target` is a path under the REST root, or an absolute URL (a `Link` target).
   * @param {string} method
   * @param {string} target
   * @param {unknown} [body]
   * @returns {Promise<{ data: any, link: string | null }>}
   */
  async send(method, target, body) {
    const url = /^https?:\/\//.test(target)
      ? target
      : `${this.endpoints.rest}/${target.replace(/^\/+/, "")}`;
    /** @type {RequestInit} */
    const init = { method, headers: this.headers() };
    if (body !== undefined) {
      init.body = JSON.stringify(body);
      /** @type {Record<string, string>} */ (init.headers)["Content-Type"] =
        "application/json";
    }
    const response = await fetch(url, init);
    const text = await response.text();
    if (!response.ok) {
      let message = text;
      try {
        message = JSON.parse(text).message ?? text;
      } catch {
        // A non-JSON error body is reported as the raw text.
      }
      throw new GitHubError(
        `${method} ${url}: HTTP ${response.status}: ${message}`,
        response.status,
      );
    }
    return {
      data: text === "" ? null : JSON.parse(text),
      link: response.headers.get("link"),
    };
  }

  /**
   * One REST request, its JSON reply returned.
   * @param {string} method
   * @param {string} path
   * @param {unknown} [body]
   * @returns {Promise<any>}
   */
  async rest(method, path, body) {
    return (await this.send(method, path, body)).data;
  }

  /**
   * Every page of a REST GET, in order, as `gh api --paginate` walks it: per_page=100, then
   * each `Link: rel="next"` until there is none. Returns the pages, not their items, because a
   * page can be an object (the compare endpoint's `.commits`) as well as an array.
   * @param {string} path
   * @returns {Promise<any[]>}
   */
  async pages(path) {
    const pages = [];
    /** @type {string | null} */
    let target = withPerPage(path);
    while (target) {
      const { data, link } = await this.send("GET", target);
      pages.push(data);
      target = nextLink(link);
    }
    return pages;
  }

  /**
   * One GraphQL request. A reply that carries `errors` is a refusal, as gh treats it.
   * @param {string} query
   * @param {Record<string, unknown>} [variables]
   * @returns {Promise<any>}
   */
  async graphql(query, variables = {}) {
    const { data: reply } = await this.send("POST", this.endpoints.graphql, {
      query,
      variables,
    });
    if (Array.isArray(reply?.errors) && reply.errors.length > 0) {
      throw new GitHubError(
        `GraphQL: ${reply.errors.map((/** @type {{message: string}} */ e) => e.message).join("; ")}`,
        200,
      );
    }
    return reply.data;
  }

  /**
   * Every node of one GraphQL connection, walked by its cursor. The query must declare
   * `$endCursor: String`, bind it as the connection's `after:`, and select
   * `pageInfo { hasNextPage endCursor }`, as `gh api graphql --paginate` requires. `path` names
   * the connection under `data`. A null on that path is a refusal, as gh's `--jq` failed on it.
   * @param {string} query
   * @param {Record<string, unknown>} variables
   * @param {string[]} path
   * @returns {Promise<any[]>}
   */
  async graphqlNodes(query, variables, path) {
    const nodes = [];
    /** @type {string | null} */
    let endCursor = null;
    for (;;) {
      const data = await this.graphql(query, { ...variables, endCursor });
      const connection = path.reduce((at, key) => at?.[key], data);
      if (!connection) {
        throw new GitHubError(
          `GraphQL: no ${path.join(".")} in the reply`,
          200,
        );
      }
      nodes.push(...connection.nodes);
      if (!connection.pageInfo?.hasNextPage) return nodes;
      endCursor = connection.pageInfo.endCursor;
    }
  }
}

/**
 * The value of a required environment variable. When it is unset or empty, write
 * `NAME: <message>` to stderr and exit 1, as bash's `${NAME:?message}` does.
 * @param {string} name
 * @param {string} [message]
 * @returns {string}
 */
export function requireEnv(name, message = `${name} required`) {
  const value = process.env[name];
  if (value) return value;
  process.stderr.write(`${name}: ${message}\n`);
  process.exit(1);
}

/**
 * Append `name=value` lines to the file GITHUB_OUTPUT names.
 * @param {Record<string, string>} values
 */
export function setOutputs(values) {
  const file = requireEnv("GITHUB_OUTPUT");
  for (const [name, value] of Object.entries(values)) {
    if (/[\r\n]/.test(value)) {
      throw new Error(
        `output ${name} holds a newline, which GITHUB_OUTPUT would split`,
      );
    }
    appendFileSync(file, `${name}=${value}\n`);
  }
}
