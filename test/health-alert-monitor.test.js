import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import { assert } from "chai";

// monitor/health-alert.sh and monitor/Dockerfile are copies of
// gossling-monorepo/monitor/, made by `make sync-monitor`, which also records
// their SHA-256 in monitor/health-alert.sha256. A hand edit of a copy breaks
// the hash; the fix is to edit the source in gossling-monorepo and run the sync
// again (bead gossling-monorepo-bkl.3: copy, not a shared image).
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const monitor = path.join(repo, "monitor");
const source =
  process.env.MONITOR_SRC ||
  path.join(repo, "..", "gossling-monorepo", "monitor");
const HEADER = "Copy of gossling-monorepo/monitor/";
const COPIED = ["health-alert.sh", "Dockerfile"];

/** @returns {Map<string, string>} file name -> recorded hex digest */
function recordedHashes() {
  const lines = readFileSync(path.join(monitor, "health-alert.sha256"), "utf8")
    .trim()
    .split("\n");
  return new Map(
    lines.map((line) => {
      const [hash = "", name = ""] = line.trim().split(/\s+/, 2);
      return [name, hash];
    })
  );
}

/** @param {string} file */
function sha256(file) {
  return createHash("sha256").update(readFileSync(file)).digest("hex");
}

/** @param {string} cmd */
function hasTool(cmd) {
  return spawnSync("sh", ["-c", `command -v ${cmd}`]).status === 0;
}

/**
 * @param {string} predicate jq expression
 * @param {string} body JSON document
 * @returns {number | null} exit status of `jq -e`
 */
function jqStatus(predicate, body) {
  return spawnSync("jq", ["-e", predicate], { input: body }).status;
}

describe("monitor/ (copy of gossling-monorepo/monitor)", () => {
  const recorded = recordedHashes();

  it("records a hash for both copied files", () => {
    assert.sameMembers([...recorded.keys()], COPIED);
  });

  for (const [name, hash] of recorded) {
    it(`${name} is the unmodified copy recorded by make sync-monitor`, () => {
      assert.equal(sha256(path.join(monitor, name)), hash);
    });

    it(`${name} declares its origin`, () => {
      assert.include(
        readFileSync(path.join(monitor, name), "utf8"),
        `${HEADER}${name}; edit the source and run make sync-monitor`
      );
    });
  }

  // Only where the sibling checkout exists (balrog, or MONITOR_SRC set):
  // a change in the source that nobody synced shows up here.
  it("is in step with the source checkout", (t) => {
    if (!existsSync(path.join(source, "health-alert.sh"))) {
      t.skip(`source ${source} not present`);
      return;
    }
    for (const name of COPIED) {
      const copy = readFileSync(path.join(monitor, name), "utf8")
        .split("\n")
        .filter((line) => !line.includes(HEADER))
        .join("\n");
      assert.equal(
        copy,
        readFileSync(path.join(source, name), "utf8"),
        `${name} differs from ${source}; run make sync-monitor`
      );
    }
  });
});

describe("HEALTH_ALERT_EXPECT in the Compose files", () => {
  const files = ["docker-compose.yml", "docker-compose.internal.yml"];
  const predicates = files.map((f) => {
    const m = readFileSync(path.join(repo, f), "utf8").match(
      /HEALTH_ALERT_EXPECT: '(.+)'/
    );
    assert.ok(m, `${f} sets HEALTH_ALERT_EXPECT`);
    return m[1];
  });
  const predicate = predicates[0] ?? "";

  it("is the same in both files", () => {
    assert.equal(predicates[0], predicates[1]);
  });

  // GET /api/v2/health (src/api/health/index.js) answers
  //   200 { status: "ok", db: true, dns: true } or
  //   503 { status: "degraded", db, dns, error }.
  it("accepts the healthy body and rejects degraded ones", (t) => {
    if (!hasTool("jq")) {
      t.skip("jq not installed");
      return;
    }
    assert.equal(
      jqStatus(predicate, '{"status":"ok","db":true,"dns":true}'),
      0
    );
    assert.notEqual(
      jqStatus(
        predicate,
        '{"status":"degraded","db":false,"dns":true,"error":"db: x"}'
      ),
      0
    );
    assert.notEqual(
      jqStatus(predicate, '{"status":"ok","db":true,"dns":false}'),
      0
    );
    assert.notEqual(
      jqStatus(predicate, '{"status":"ok"}'),
      0,
      "gossling-shaped body"
    );
  });
});

describe("monitor/health-alert.sh without a mail key", () => {
  it("logs the would-be alert for a dead URL and exits 0", (t) => {
    if (["bash", "curl", "jq"].some((tool) => !hasTool(tool))) {
      t.skip("bash, curl or jq not installed");
      return;
    }
    const run = spawnSync("bash", [path.join(monitor, "health-alert.sh")], {
      env: {
        ...process.env,
        HEALTH_ALERT_URL: "http://127.0.0.1:9/api/v2/health",
        HEALTH_ALERT_SERVICE: "mdn-http-observatory",
        HEALTH_ALERT_HOST_LABEL: "testhost",
        HEALTH_ALERT_INTERVAL: "0",
        HEALTH_ALERT_THRESHOLD: "1",
        HEALTH_ALERT_TIMEOUT: "2",
        HEALTH_ALERT_MAX_CYCLES: "1",
        HEALTH_ALERT_MAIL_URL: "",
        HEALTH_ALERT_MAIL_KEY_FILE: "",
      },
      encoding: "utf8",
      timeout: 15_000,
    });
    assert.equal(run.status, 0, run.stderr);
    assert.include(run.stdout, "mail disabled");
    assert.include(
      run.stdout,
      "would send: [ALERT] mdn-http-observatory DOWN on testhost"
    );
  });
});
