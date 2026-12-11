import net from "node:net";
import { describe, it } from "node:test";

import { assert } from "chai";

import { CONFIG } from "../src/config.js";
import { buildRequestHeaders, retrieve } from "../src/retriever/retriever.js";
import { Session } from "../src/retriever/session.js";
import { detectTlsSupport } from "../src/retriever/url.js";
import { Site } from "../src/site.js";
import { Resources } from "../src/types.js";

describe("buildRequestHeaders", () => {
  const customHeaders = ["Authorization: Bearer secret", "X-Custom: value"];

  it("always includes custom headers in HTTPS headers", () => {
    const { https } = buildRequestHeaders({
      customHeaders,
      sendHeadersOverHttp: false,
    });
    assert.include(https, "Authorization: Bearer secret");
    assert.include(https, "X-Custom: value");
  });

  it("excludes custom headers from HTTP headers by default (sendHeadersOverHttp=false)", () => {
    const { http } = buildRequestHeaders({
      customHeaders,
      sendHeadersOverHttp: false,
    });
    assert.notInclude(http, "Authorization: Bearer secret");
    assert.notInclude(http, "X-Custom: value");
  });

  it("excludes custom headers from HTTP headers when sendHeadersOverHttp is undefined", () => {
    const { http } = buildRequestHeaders({ customHeaders });
    assert.notInclude(http, "Authorization: Bearer secret");
    assert.notInclude(http, "X-Custom: value");
  });

  it("includes custom headers in HTTP headers when sendHeadersOverHttp=true", () => {
    const { http } = buildRequestHeaders({
      customHeaders,
      sendHeadersOverHttp: true,
    });
    assert.include(http, "Authorization: Bearer secret");
    assert.include(http, "X-Custom: value");
  });

  it("still includes standard headers for both HTTP and HTTPS regardless of custom headers", () => {
    const { http, https } = buildRequestHeaders({});
    assert.isNotEmpty(http);
    assert.isNotEmpty(https);
  });

  it("does not bleed custom headers between calls (no mutation)", () => {
    const headers = ["X-Secret: token"];
    buildRequestHeaders({ customHeaders: headers, sendHeadersOverHttp: true });
    const { http } = buildRequestHeaders({ customHeaders: headers });
    assert.notInclude(http, "X-Secret: token");
  });
});

describe("TestRetriever", () => {
  if (CONFIG.tests.hostForPortAndPathChecks !== "") {
    it("detects tls on a custom port", { timeout: 10_000 }, async () => {
      let site = Site.fromSiteString(
        `${CONFIG.tests.hostForPortAndPathChecks}:8443`
      );
      let res = await detectTlsSupport(site);
      assert.isTrue(res);
      site = Site.fromSiteString(
        `${CONFIG.tests.hostForPortAndPathChecks}:8080`
      );
      res = await detectTlsSupport(site);
      assert.isFalse(res);
      site = Site.fromSiteString(
        `${CONFIG.tests.hostForPortAndPathChecks}:8684`
      );
      try {
        await detectTlsSupport(site);
        throw new Error("scan should throw");
      } catch (error) {
        if (error instanceof Error) {
          assert.equal(error.name, "site-down");
        } else {
          throw new Error("Unexpected error type", { cause: error });
        }
      }
    });
  }

  it(
    "correctly uses port and path on retrieving",
    { timeout: 10_000 },
    async () => {
      let site = Site.fromSiteString("generalmagic.space:8443/test");
      const requests = await retrieve(site);
      assert(requests.responses.auto);
      assert(requests.responses.auto.verified);
      assert.equal(requests.responses.httpRedirects.length, 3);
    }
  );

  it("test retrieve mdn", { timeout: 10_000 }, async () => {
    const site = Site.fromSiteString("developer.mozilla.org/en-US");
    const requests = await retrieve(site);
    // console.log("REQUESTS", requests);
    assert.isNotNull(requests.resources.path);
    assert.isNotNull(requests.responses.auto);
    assert.isNotNull(requests.responses.http);
    assert.isNotNull(requests.responses.https);
    assert.isNumber(requests.responses.http.status);
    assert.isNumber(requests.responses.https.status);
    assert.instanceOf(requests.session, Session);
    assert.equal(requests.site.hostname, "developer.mozilla.org");
    assert.equal(requests.responses.httpRedirects.length, 3);
    // The HTTPS redirect chain must come from the HTTPS session, so it starts
    // on https: (a regression here would start on http:, as the HTTP chain does).
    assert.isNotEmpty(requests.responses.httpsRedirects);
    assert.equal("https:", requests.responses.httpsRedirects[0]?.url.protocol);
    assert.equal(
      "text/html",
      requests.responses.auto.headers["content-type"].slice(0, 9)
    );
    assert.equal(200, requests.responses.auto.status);
    assert.equal(
      "https://developer.mozilla.org/en-US/",
      requests.responses.httpRedirects.at(-1)?.url.href
    );
  });

  it(
    "test retrieve non-existent domain",
    { timeout: 10_000 },
    async function () {
      const domain =
        Array.from({ length: 223 })
          .fill(0)
          .map(() => String.fromCodePoint(Math.floor(Math.random() * 26) + 97))
          .join("") + ".net";
      const site = Site.fromSiteString(domain);
      const requests = await retrieve(site);
      assert.isNull(requests.responses.auto);
      assert.isNull(requests.responses.cors);
      assert.isNull(requests.responses.http);
      assert.isNull(requests.responses.https);
      assert.isNotNull(requests.session);
      assert.isNull(requests.session.response);
      assert.equal(domain, requests.site.hostname);
      assert.deepEqual(new Resources(), requests.resources);
    }
  );

  // expired.badssl.com has outages from time to time. A connect that hangs
  // made this test hit its 10 s timeout in the full suite and block every
  // push through the pre-push hook. Preflight: skip when the host does not
  // accept a TCP connection within 3 s; keep the assertion when it does.
  it("test_retrieve_invalid_cert", { timeout: 30_000 }, async function (t) {
    const host = "expired.badssl.com";
    if (!(await tcpReachable(host, 443, 3000))) {
      t.skip(`${host} does not answer a TCP connect within 3 s (site outage?)`);
      return;
    }
    const site = Site.fromSiteString(host);
    const reqs = await retrieve(site);
    assert.isNotNull(reqs.responses.auto);
    assert.isFalse(reqs.responses.auto.verified);
  });
});

/**
 * True when `host:port` accepts a TCP connection within `timeoutMs`.
 * Never rejects: refused, unresolvable and silent hosts give false.
 *
 * @param {string} host
 * @param {number} port
 * @param {number} timeoutMs
 * @returns {Promise<boolean>}
 */
function tcpReachable(host, port, timeoutMs) {
  return new Promise((resolve) => {
    const socket = net.connect({ host, port });
    const timer = setTimeout(() => finish(false), timeoutMs);
    /** @param {boolean} ok */
    const finish = (ok) => {
      clearTimeout(timer);
      socket.destroy();
      resolve(ok);
    };
    socket.once("connect", () => finish(true));
    socket.once("error", () => finish(false));
  });
}

describe("Session with bare LF line endings", () => {
  // Some servers end the status line and the header lines with "\n" instead
  // of "\r\n". Browsers accept that; Node's strict parser fails with
  // HPE_CR_EXPECTED and the site would read as down.
  it("reads a response whose lines end in a bare LF", async () => {
    const server = net.createServer((socket) => {
      socket.once("data", () => {
        socket.end(
          "HTTP/1.0 403 Forbidden\nX-Frame-Options: DENY\n" +
            "Content-Type: text/html\nConnection: close\n\n<p>403</p>"
        );
      });
    });
    await new Promise((resolve) =>
      server.listen(0, "127.0.0.1", () => resolve())
    );
    const address = server.address();
    assert(address && typeof address === "object");
    try {
      const session = await Session.fromUrl(
        new URL(`http://127.0.0.1:${address.port}/`)
      );
      assert.isNull(session.errorCode ?? null);
      assert(session.response);
      assert.equal(session.response.status, 403);
      assert.equal(session.response.headers["x-frame-options"], "DENY");
    } finally {
      server.close();
    }
  });
});

describe("tcpReachable (preflight of test_retrieve_invalid_cert)", () => {
  it("is true for a listening local port", async () => {
    const server = net.createServer().listen(0, "127.0.0.1");
    await new Promise((resolve) => server.once("listening", resolve));
    const { port } = /** @type {net.AddressInfo} */ (server.address());
    try {
      assert.isTrue(await tcpReachable("127.0.0.1", port, 3000));
    } finally {
      server.close();
    }
  });

  it("is false for a closed local port", async () => {
    const server = net.createServer().listen(0, "127.0.0.1");
    await new Promise((resolve) => server.once("listening", resolve));
    const { port } = /** @type {net.AddressInfo} */ (server.address());
    await new Promise((resolve) => server.close(resolve));
    assert.isFalse(await tcpReachable("127.0.0.1", port, 3000));
  });

  it("is false, not an error, when the connect does not finish in time", async () => {
    // 192.0.2.1 (TEST-NET-1) is not routed; the connect hangs until the timer.
    const start = Date.now();
    assert.isFalse(await tcpReachable("192.0.2.1", 443, 300));
    assert.isBelow(Date.now() - start, 3000);
  });
});
