#!/usr/bin/env bash
# Uptime Kuma monitor reconcile — rendered by terraform templatefile(),
# executed on nomad01 by null_resource.uptime_kuma_monitors.
#
# Uptime Kuma has NO write API over HTTP. At 2.2.1 the whole of
# server/routers/api-router.js is seven read-only GETs (/api/entry-page and
# six /api/badge/* routes); every mutation — "add", "editMonitor",
# "getMonitorList", "deleteMonitor" — is a Socket.io event handled in
# server/server.js. So this talks Socket.io, using the socket.io-client that
# ships in the image's own production node_modules (it is a `dependencies`
# entry, so `npm ci --omit=dev` keeps it). The release image has WORKDIR /app
# and no USER, so it runs as root; NODE_PATH points require() at
# /app/node_modules while the script itself sits in /tmp.
#
# Auth: none. With "Disable Auth" set, server.js auto-logs-in on connect and
# emits `autoLogin` (uptime-kuma-server.js sends `monitorList` just before
# it), so no credentials are needed or stored anywhere. Any other state —
# `setup` (no admin yet) or `loginRequired` (auth still on) — is reported and
# skipped with exit 0, because a fresh deploy legitimately reaches here before
# the two manual setup steps have been done.
set -euo pipefail

CONTAINER_NAME="uptime-kuma"
REMOTE_SCRIPT="/tmp/uptime-kuma-sync.js"
REMOTE_JSON="/tmp/uptime-kuma-monitors.json"

cat > /tmp/uptime-kuma-monitors.json <<'MONITORS_JSON'
${monitors_json}
MONITORS_JSON

cat > /tmp/uptime-kuma-sync.js <<'SYNC_JS'
// Reconcile Uptime Kuma monitors over Socket.io. Create-if-absent, matched on
// monitor name: re-running never duplicates, and a monitor an operator has
// since tuned in the UI is left exactly as it is.
"use strict";

const fs = require("fs");
const { io } = require("socket.io-client");

const ENDPOINT = "http://127.0.0.1:3001";
const OVERALL_TIMEOUT_MS = 60000;

const desired = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));

// The payload Uptime Kuma's own "Add New Monitor" form posts (the
// monitorDefaults object in src/pages/EditMonitor.vue), with this lab's
// values substituted. Sending the full set matters: server.js JSON.stringifies
// kafkaProducerBrokers / kafkaProducerSaslOptions / conditions / rabbitmqNodes
// unconditionally, so omitting one stores the string "undefined".
function payload(m) {
  return {
    // "http" unless the entry asks for another type. "port" is a bare TCP
    // connect (hostname + port, url ignored) and "dns" resolves `hostname`
    // against `dns_resolve_server`. Both are what the AD DCs need: they
    // serve no HTTP at all.
    type: m.type || "http",
    name: m.name,
    description: m.description,
    parent: null,
    // Kuma's own form seeds url with the literal "https://" for non-http
    // types and validates the field regardless of type, so a port/dns entry
    // still needs something here.
    url: m.url || "https://",
    hostname: m.hostname === undefined ? null : m.hostname,
    port: m.port === undefined ? null : m.port,
    method: "GET",
    body: null,
    headers: null,
    protocol: null,
    location: "world",
    ipFamily: null,
    interval: m.interval,
    retryInterval: m.retry_interval,
    resendInterval: 0,
    maxretries: m.max_retries,
    timeout: m.timeout,
    retryOnlyOnStatusCodeFailure: false,
    notificationIDList: {},
    ignoreTls: m.ignore_tls === undefined ? false : m.ignore_tls,
    upsideDown: false,
    // Internal PKI certs rotate on their own schedule and these hostnames
    // have no WHOIS record, so neither expiry notifier is useful here.
    expiryNotification: false,
    domainExpiryNotification: false,
    maxredirects: 10,
    accepted_statuscodes: m.accepted_status_codes || [ "200-299" ],
    saveResponse: false,
    saveErrorResponse: true,
    responseMaxLength: 1024,
    // json-query only. jsonPath is a JSONATA expression (NOT JSONPath, despite
    // the field name) evaluated against the parsed body; it must reduce to a
    // single primitive, so aggregate with $sum()/$count() rather than letting
    // it return a sequence. Operators server-side are > >= < <= != == contains.
    jsonPath: m.json_path || "",
    jsonPathOperator: m.json_path_operator || "==",
    expectedValue: m.expected_value === undefined ? "" : String(m.expected_value),
    dns_resolve_type: m.dns_resolve_type || "A",
    dns_resolve_server: m.dns_resolve_server || "",
    docker_container: "",
    docker_host: null,
    proxyId: null,
    mqttUsername: "",
    mqttPassword: "",
    mqttTopic: "",
    mqttWebsocketPath: "",
    mqttSuccessMessage: "",
    mqttCheckType: "keyword",
    authMethod: null,
    oauth_auth_method: "client_secret_basic",
    httpBodyEncoding: "json",
    kafkaProducerBrokers: [],
    kafkaProducerSaslOptions: { mechanism: "None" },
    cacheBust: false,
    kafkaProducerSsl: false,
    kafkaProducerAllowAutoTopicCreation: false,
    gamedigGivenPortOnly: true,
    remote_browser: null,
    screenshot_delay: 0,
    rabbitmqNodes: [],
    rabbitmqUsername: "",
    rabbitmqPassword: "",
    conditions: [],
    system_service_name: "",
    active: true,
  };
}

const socket = io(ENDPOINT, { transports: [ "websocket" ], reconnection: false });

let settled = false;
let monitorList = null;

function finish(code, message) {
  if (settled) {
    return;
  }
  settled = true;
  if (message) {
    console.log(message);
  }
  socket.close();
  process.exit(code);
}

const deadline = setTimeout(function () {
  finish(0, "[!] no usable response from Uptime Kuma within 60s, skipping monitor sync");
}, OVERALL_TIMEOUT_MS);
deadline.unref();

socket.on("connect_error", function (err) {
  finish(0, "[!] cannot reach Uptime Kuma at " + ENDPOINT + " (" + err.message + "), skipping monitor sync");
});

socket.on("setup", function () {
  finish(0, "[!] Uptime Kuma has no admin account yet, skipping monitor sync (create the first admin, then disable auth)");
});

socket.on("loginRequired", function () {
  finish(0, "[!] Uptime Kuma still requires login, skipping monitor sync (Settings > Security > Disable Auth)");
});

socket.on("monitorList", function (list) {
  monitorList = list;
});

function emitWithAck(event, arg) {
  return new Promise(function (resolve) {
    socket.emit(event, arg, resolve);
  });
}

function waitForMonitorList() {
  if (monitorList !== null) {
    return Promise.resolve();
  }
  // afterLogin() sends monitorList ahead of autoLogin, so this is only a
  // belt-and-braces path for an ordering change in a future release.
  return emitWithAck("getMonitorList").then(function () {
    return new Promise(function (resolve) {
      const started = Date.now();
      const poll = setInterval(function () {
        if (monitorList !== null || Date.now() - started > 15000) {
          clearInterval(poll);
          resolve();
        }
      }, 200);
    });
  });
}

socket.on("autoLogin", function () {
  waitForMonitorList()
    .then(async function () {
      const byName = {};
      for (const id in monitorList || {}) {
        byName[monitorList[id].name] = monitorList[id];
      }

      let failures = 0;
      let added = 0;
      let kept = 0;

      for (const m of desired) {
        if (byName[m.name]) {
          kept += 1;
          console.log("[=] " + m.name + " already present (id " + byName[m.name].id + ")");
          continue;
        }
        const res = await emitWithAck("add", payload(m));
        if (res && res.ok) {
          added += 1;
          console.log("[+] created " + m.name + " (id " + res.monitorID + ")");
        } else {
          failures += 1;
          console.error("[!] failed to create " + m.name + ": " + ((res && res.msg) || "no response"));
        }
      }

      const summary = "[+] monitors: " + added + " created, " + kept + " already present, " + failures + " failed";
      finish(failures > 0 ? 1 : 0, summary);
    })
    .catch(function (err) {
      finish(1, "[!] monitor sync failed: " + err.message);
    });
});
SYNC_JS

CID=$(docker ps -q --filter "name=$CONTAINER_NAME" | head -1)
if [ -z "$CID" ]; then
  echo "[!] no running $CONTAINER_NAME container on this node, skipping monitor sync"
  exit 0
fi

docker cp /tmp/uptime-kuma-sync.js "$CID:$REMOTE_SCRIPT"
docker cp /tmp/uptime-kuma-monitors.json "$CID:$REMOTE_JSON"

# EXIT trap, not a trailing rm: a trailing rm returns 0 and would mask a
# non-zero exit from the sync, reporting a failed reconcile as a clean apply.
trap 'docker exec "$CID" rm -f "$REMOTE_SCRIPT" "$REMOTE_JSON" >/dev/null 2>&1 || true' EXIT

echo "[+] reconciling Uptime Kuma monitors in container $CID"
docker exec -w /app -e NODE_PATH=/app/node_modules "$CID" node "$REMOTE_SCRIPT" "$REMOTE_JSON"
