import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import fs from "node:fs";
import { registerHooks, syncBuiltinESMExports } from "node:module";
import { createHash, randomUUID } from "node:crypto";
import { join } from "node:path";
import { PassThrough } from "node:stream";
import { fileURLToPath, pathToFileURL } from "node:url";
import test from "node:test";

import {
  repositoryRoot,
  trackerResourceDir,
} from "./support/tracker.mjs";

const extensionPath = join(trackerResourceDir, "extension.mjs");
const runtimeParent = join(repositoryRoot, "JSTests", ".tracker-operation-runtime");
const runtimes = new Set();
const originalDateNow = Date.now;
const originalSetInterval = globalThis.setInterval;
const originalClearInterval = globalThis.clearInterval;
const originalWatch = fs.watch;
const originalWriteFileSync = fs.writeFileSync;
const originalCreateReadStream = fs.createReadStream;
const originalOpenSync = fs.openSync;
const realMkdirSync = fs.mkdirSync.bind(fs);
const realReadFileSync = fs.readFileSync.bind(fs);
const realWriteFileSync = fs.writeFileSync.bind(fs);
const realRmSync = fs.rmSync.bind(fs);
const realExistsSync = fs.existsSync.bind(fs);

fs.watch = (path, callback) => {
  const runtime = [...runtimes].find((entry) =>
    String(path).startsWith(entry.root)
  );
  if (!runtime) return originalWatch(path, callback);
  runtime.watchCallback = callback;
  return { close() {} };
};
fs.writeFileSync = (path, ...args) => {
  const runtime = [...runtimes].find((entry) =>
    String(path).startsWith(entry.root)
  );
  if (runtime?.failWrite?.(String(path))) {
    throw new Error("injected tracker write failure");
  }
  const result = originalWriteFileSync(path, ...args);
  if (runtime && String(path).includes(".agent-activity.json.")) {
    runtime.activityWrites.push(JSON.parse(String(args[0])));
  }
  return result;
};
fs.readFileSync = (path, ...args) => {
  const result = realReadFileSync(path, ...args);
  // The tracker reads its own file through a URL.
  const name = path instanceof URL ? fileURLToPath(path) : String(path);
  const runtime = [...runtimes].find((entry) => name.startsWith(entry.root));
  runtime?.afterRead?.(name);
  return result;
};
fs.openSync = (path, ...args) => {
  const fd = originalOpenSync(path, ...args);
  const runtime = [...runtimes].find((entry) =>
    String(path).startsWith(entry.root)
  );
  runtime?.afterOpen?.(String(path));
  return fd;
};
fs.createReadStream = (path, ...args) => {
  const runtime = [...runtimes].find((entry) =>
    String(path).startsWith(entry.root)
  );
  const durable = runtime && String(path).endsWith("events.jsonl");
  if (durable) runtime.beforeDurableRead?.(String(path));
  const stream = originalCreateReadStream(path, ...args);
  if (durable) {
    stream.once("close", () => { runtime.durableReadsFinished += 1; });
  }
  return stream;
};
syncBuiltinESMExports();

const fakeSDKURL = `data:text/javascript,${encodeURIComponent(`
  export async function joinSession(...options) {
    globalThis.__copilotProjectsTrackerJoinOptions = options;
    const join = globalThis.__copilotProjectsTrackerJoin;
    if (join) return join();
    return globalThis.__copilotProjectsTrackerSession;
  }
`)}`;
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "@microsoft/copilot-sdk/extension") {
      return { url: fakeSDKURL, shortCircuit: true };
    }
    return nextResolve(specifier, context);
  },
});

test.after(() => {
  Date.now = originalDateNow;
  globalThis.setInterval = originalSetInterval;
  globalThis.clearInterval = originalClearInterval;
  fs.watch = originalWatch;
  fs.writeFileSync = originalWriteFileSync;
  fs.createReadStream = originalCreateReadStream;
  fs.openSync = originalOpenSync;
  syncBuiltinESMExports();
  realRmSync(runtimeParent, { recursive: true, force: true });
});

class FakeSession {
  constructor(sessionId) {
    this.sessionId = sessionId;
    this.namedListeners = new Map();
    this.genericListeners = [];
    this.userInputCalls = [];
    this.elicitationCalls = [];
    this.modelSwitchCalls = [];
    this.closeCalls = [];
    this.history = [];
    this.questionEvents = [];
    this.questionEventCalls = [];
    this.questionEventHandler = async ({ cursor, max }) => {
      const offset = Number(cursor ?? 0);
      const events = this.questionEvents.slice(offset, offset + max);
      return {
        events,
        cursor: String(offset + events.length),
        hasMore: offset + events.length < this.questionEvents.length,
        cursorStatus: "ok",
      };
    };
    // The newest page of the log as Copilot answers a backward read: the newest
    // matching events, in order, and whether it looked at the log's first event.
    this.eventLog = () => this.getEvents();
    this.eventLogTailCalls = [];
    this.eventLogTailHandler = async ({ max, types }) => {
      const log = await this.eventLog();
      const events = [];
      let oldest = log.length;
      while (oldest > 0 && events.length < max) {
        oldest -= 1;
        if (types.includes(log[oldest].type)) events.unshift(log[oldest]);
      }
      return { events, hasMore: oldest > 0 };
    };
    this.processing = false;
    this.runtimeCalls = [];
    this.workflowCalls = [];
    this.statusHandler = async () => ({ version: "1.0.113-0", protocolVersion: 4 });
    this.sessionLimits = null;
    this.metadataHandler = async ({ sessionId }) => ({
      sessionId, isRemote: false, sessionLimits: this.sessionLimits,
      workspace: { branch: "fixture", repository: "fixture/repo" },
    });
    this.sendHandler = async () => ({ messageId: randomUUID() });
    this.usageHandler = async () => ({ totalNanoAiu: 2_000_000_000 });
    this.diffHandler = async () => ({
      requestedMode: "session", mode: "unstaged", isFallback: true,
      unavailableReason: "file-change-tracking-disabled", changes: [],
    });
    this.budgetHandler = async () => ({ success: true });
    this.processingHandler = async () => ({ processing: this.processing });
    this.activityHandler = async () => ({ abortable: this.processing, hasActiveWork: this.processing });
    this.abortHandler = async () => this.emit("session.idle", { aborted: true });
    this.enqueueHandler = async () => ({ queued: true });
    this.queueActionHandler = async () => ({ steered: true, removed: true });
    this.nameSetHandler = async () => null;
    this.sideQuestionHandler = async ({ question }) => ({ answer: `Answer to: ${question}` });
    this.queueProcessCalls = [];
    this.queueProcessHandler = async () => null;
    this.extensionsReloadHandler = async () => null;
    this.scheduleListHandler = async () => ({ entries: [] });
    this.taskListHandler = async () => ({ tasks: [] });
    this.userInputHandler = async () => ({ success: true });
    this.elicitationHandler = async () => ({ success: true });
    this.modelSwitchHandler = async (request) => ({
      status: "applied", modelId: request.modelId, deferred: false,
    });
    this.modelListHandler = async () => ({
      list: [{
        id: "gpt-5.6-sol",
        name: "GPT-5.6 Sol",
        capabilities: { supports: { reasoning_effort: ["high"] } },
        billing: { token_prices: { long_context: {} } },
        model_picker_enabled: true,
      }],
    });
    this.rpc = {
      ui: {
        handlePendingUserInput: async (request) => {
          this.userInputCalls.push(request);
          return this.userInputHandler(request);
        },
        handlePendingElicitation: async (request) => {
          this.elicitationCalls.push(request);
          return this.elicitationHandler(request);
        },
      },
      model: {
        list: async () => this.modelListHandler(),
        switchTo: async (request) => {
          this.modelSwitchCalls.push(request);
          return this.modelSwitchHandler(request);
        },
      },
      schedule: {
        list: async () => this.scheduleListHandler({ sessionId: this.sessionId }),
      },
      permissions: {
        getMode: async () => ({ mode: "manual" }),
      },
      eventLog: {
        registerInterest: async ({ eventType }) => ({
          handle: `interest-${eventType}`,
        }),
        releaseInterest: async () => ({ success: true }),
      },
      commands: {
        enqueue: async (request) => {
          this.closeCalls.push({ ...request, sessionId: this.sessionId });
          return this.enqueueHandler(request);
        },
      },
    };
    this.connection = {
      sendRequest: async (method, params) => {
        if (method === "status.get") return this.statusHandler();
        if (method === "session.getForeground") {
          return { sessionId: this.foregroundSessionId ?? this.sessionId };
        }
        if (method === "session.eventLog.read") {
          if (params.direction === "backward") {
            this.eventLogTailCalls.push(params);
            return this.eventLogTailHandler(params);
          }
          this.questionEventCalls.push(params);
          return this.questionEventHandler(params);
        }
        if (method === "session.queue.pendingItems") {
          return this.pendingItemsHandler
            ? this.pendingItemsHandler(params)
            : { items: [], steeringMessages: [], inFlightSteeringCount: 0 };
        }
        if (method === "session.queue.process") {
          this.queueProcessCalls.push(params);
          return this.queueProcessHandler(params);
        }
        if (method === "session.tasks.list") return this.taskListHandler(params);
        this.runtimeCalls.push({ method, ...params });
        if (method === "session.metadata.snapshot") return this.metadataHandler(params);
        if (method === "session.metadata.isProcessing") return this.processingHandler(params);
        if (method === "session.metadata.activity") return this.activityHandler(params);
        if (method === "session.usage.getMetrics") return this.usageHandler(params);
        if (method === "session.workspaces.diff") return this.diffHandler(params);
        if (method === "session.model.getCurrent") return { modelId: "gpt-5.6-sol" };
        if (method === "session.model.list") return this.modelListHandler();
        if (method === "session.schedule.list") return this.scheduleListHandler(params);
        this.workflowCalls.push({ method, ...params });
        if (method === "session.commands.enqueue") return this.enqueueHandler(params);
        if (method === "session.extensions.reload") return this.extensionsReloadHandler(params);
        if (method === "session.send") return this.sendHandler(params);
        if (method === "session.queue.sendNow" || method === "session.queue.removeAt") {
          return this.queueActionHandler(params);
        }
        if (method === "session.name.set") return this.nameSetHandler(params);
        if (method === "session.ui.ephemeralQuery") return this.sideQuestionHandler(params);
        if (method === "session.abort") {
          await this.abortHandler();
          return { success: true };
        }
        if (method === "session.options.update") {
          // Like the runtime, take the limits under execution and not in the flat field.
          const limits = params.execution?.limits;
          if (limits !== undefined) this.sessionLimits = limits;
          return { success: true };
        }
        if (method === "session.ui.handlePendingSessionLimitsExhausted") {
          return this.budgetHandler(params);
        }
        throw Object.assign(new Error(`Unknown RPC: ${method}`), { code: -32601 });
      },
    };
  }

  on(type, callback) {
    if (typeof type === "function") {
      this.genericListeners.push(type);
      return;
    }
    const listeners = this.namedListeners.get(type) ?? [];
    listeners.push(callback);
    this.namedListeners.set(type, listeners);
  }

  async emit(type, data = {}, extra = {}, deliver = true) {
    if (!extra.agentId && type === "assistant.turn_start") this.processing = true;
    if (!extra.agentId && (type === "assistant.idle" || type === "session.idle")) {
      this.processing = false;
    }
    const event = {
      id: randomUUID(),
      type,
      timestamp: new Date().toISOString(),
      data,
      ...extra,
    };
    if (/^(user_input|elicitation)\.(requested|completed)$/.test(type)) {
      this.questionEvents.push(event);
    }
    if (!deliver) return event;
    const pending = [];
    for (const listener of this.namedListeners.get(type) ?? []) {
      pending.push(listener(event));
    }
    for (const listener of this.genericListeners) {
      pending.push(listener(event));
    }
    await Promise.all(pending.filter((value) => value?.then));
    return event;
  }

  async getEvents() {
    return this.history;
  }

  async abort() {
    return this.abortHandler();
  }
}

function uuid() {
  return randomUUID();
}

function saveEnvironment(keys) {
  return Object.fromEntries(keys.map((key) => [key, process.env[key]]));
}

function restoreEnvironment(saved) {
  for (const [key, value] of Object.entries(saved)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
}

function removeAddedProcessListeners(before) {
  for (const event of Object.keys(before)) {
    for (const listener of process.rawListeners(event)) {
      if (before[event].has(listener)) continue;
      process.removeListener(event, listener.listener ?? listener);
    }
  }
}

async function waitFor(predicate, message, timeoutMs = 2_000) {
  const deadline = originalDateNow() + timeoutMs;
  while (originalDateNow() <= deadline) {
    const value = predicate();
    if (value) return value;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  // A last look, so a process that stood still past the deadline cannot fail a wait whose condition
  // holds. On Dec 1 a 2 s wait gave up once on a busy machine; the rerun took 83 ms.
  const late = predicate();
  if (late) return late;
  assert.fail(message);
}

async function createRuntime(t, configure = () => {}, { ready = true, ownTracker = false } = {}) {
  const root = join(runtimeParent, uuid());
  const sessions = join(root, "sessions");
  realMkdirSync(sessions, { recursive: true });
  const runtime = {
    root,
    sessions,
    // A private copy lets a test replace the tracker's own file, as an app update does.
    trackerPath: ownTracker ? join(root, "extension.mjs") : extensionPath,
    appSessionId: uuid(),
    copilotSessionId: uuid(),
    watchCallback: null,
    intervalCallback: null,
    failWrite: null,
    activityWrites: [],
    durableReadsFinished: 0,
  };
  runtime.session = new FakeSession(runtime.copilotSessionId);
  await configure(runtime.session, runtime);
  runtimes.add(runtime);

  const environmentKeys = [
    "COPILOT_PROJECTS_SESSION",
    "COPILOT_PROJECTS_SOCKET",
    "COPILOT_EXTENSION_PARENT_PID",
    "COPILOT_HOME",
    "HOME",
  ];
  const savedEnvironment = saveEnvironment(environmentKeys);
  const listenersBefore = Object.fromEntries(
    ["SIGTERM", "SIGINT", "exit"].map((event) => [
      event,
      new Set(process.rawListeners(event)),
    ])
  );
  const savedSetInterval = globalThis.setInterval;
  const savedClearInterval = globalThis.clearInterval;
  process.env.COPILOT_PROJECTS_SESSION = runtime.appSessionId;
  process.env.COPILOT_PROJECTS_SOCKET = join(root, "dtach.sock");
  delete process.env.COPILOT_EXTENSION_PARENT_PID;
  process.env.COPILOT_HOME = join(root, "copilot-home");
  process.env.HOME = join(root, "home");
  globalThis.__copilotProjectsTrackerSession = runtime.session;
  globalThis.setInterval = (callback) => {
    runtime.intervalCallback = callback;
    return { unref() {} };
  };
  globalThis.clearInterval = () => {};

  runtime.snapshotPath = join(sessions, `${runtime.appSessionId}.agent-activity.json`);
  runtime.userInputPath = join(sessions, `${runtime.appSessionId}.user-input-response.json`);
  runtime.elicitationPath = join(sessions, `${runtime.appSessionId}.elicitation-response.json`);
  runtime.modelPath = join(sessions, `${runtime.appSessionId}.set-model-request.json`);
  runtime.ownerPath = join(sessions, `${runtime.appSessionId}.transcript-owner.json`);
  try {
    if (ownTracker) fs.copyFileSync(extensionPath, runtime.trackerPath);
    await import(`${pathToFileURL(runtime.trackerPath).href}?runtime=${uuid()}`);
    if (!ready) {
      await waitFor(() => runtime.intervalCallback, "tracker did not finish starting");
    } else {
      await waitFor(
        () => realExistsSync(runtime.snapshotPath),
        "tracker did not publish its initial snapshot"
      );
      await waitFor(
        () => readSnapshot(runtime).availableModels?.length === 1,
        "tracker did not publish the fake SDK model catalog"
      );
      await waitFor(
        () => readSnapshot(runtime).workflow?.observedAtMilliseconds > 0,
        "tracker did not settle its initial workflow observation"
      );
    }
  } finally {
    globalThis.setInterval = savedSetInterval;
    globalThis.clearInterval = savedClearInterval;
    delete globalThis.__copilotProjectsTrackerSession;
    restoreEnvironment(savedEnvironment);
    removeAddedProcessListeners(listenersBefore);
  }

  t.after(() => {
    runtimes.delete(runtime);
    realRmSync(root, { recursive: true, force: true });
  });
  return runtime;
}

function readSnapshot(runtime) {
  return JSON.parse(realReadFileSync(runtime.snapshotPath, "utf8"));
}

const hookReloadRace = "Request session.resume failed with message: session construction failed: "
  + "workspace changed while reloading native hooks";

function rpcFrame(body) {
  return Buffer.from(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
}

// Backoff sleeps, without the retry-window timers raced against each attempt
// or the harness's own short polls.
function backoff(delays) {
  return delays.filter((delay) => delay >= 250 && delay <= 4_000);
}

// Runs the tracker against a fake SDK whose joins attach a reader to stdin
// synchronously, as the real SDK does, over a stdin the test controls.
async function withJoinAttempts(join, body, { expireRetryWindow = false } = {}) {
  const recordedDelays = [];
  const savedSetTimeout = globalThis.setTimeout;
  const savedStdin = Object.getOwnPropertyDescriptor(process, "stdin");
  const input = new PassThrough();
  Object.defineProperty(process, "stdin", { configurable: true, get: () => input });
  globalThis.__copilotProjectsTrackerJoin = join;
  globalThis.setTimeout = (callback, delay, ...args) => {
    recordedDelays.push(delay);
    const immediate = expireRetryWindow || !(delay > 4_000);
    return savedSetTimeout(callback, immediate ? 0 : delay, ...args);
  };
  try {
    return await body(recordedDelays, input);
  } finally {
    globalThis.setTimeout = savedSetTimeout;
    delete globalThis.__copilotProjectsTrackerJoin;
    Object.defineProperty(process, "stdin", savedStdin);
    input.destroy();
  }
}

test("a join that loses the hook-reload race resumes on the next frame boundary", {
  timeout: 10_000,
}, async (t) => {
  const delivered = rpcFrame(JSON.stringify({ jsonrpc: "2.0", method: "session.lifecycle", params: {} }));
  const split = rpcFrame(JSON.stringify({ jsonrpc: "2.0", id: 1, result: { protocolVersion: 4 } }));
  const staleInput = () => {};
  const staleOutput = () => {};
  const keptInput = () => {};
  let attempts = 0;
  let session = null;
  let received = Buffer.alloc(0);
  await withJoinAttempts(async () => {
    attempts += 1;
    const stdin = process.stdin;
    // Pipe input arrives on a later turn than the one that attaches the reader.
    const nextTurn = () => new Promise((resolve) => setImmediate(resolve));
    if (attempts <= 2) {
      stdin.on("data", staleInput);
      process.stdout.on("close", staleOutput);
      await nextTurn();
      if (attempts === 1) stdin.write(Buffer.concat([delivered, split.subarray(0, 20)]));
      await nextTurn();
      throw new Error(hookReloadRace);
    }
    assert.equal(stdin.listeners("data").includes(staleInput), false);
    assert.equal(process.stdout.listeners("close").includes(staleOutput), false);
    assert.equal(stdin.listeners("end").includes(keptInput), true);
    stdin.on("data", (chunk) => { received = Buffer.concat([received, chunk]); });
    await nextTurn();
    stdin.write(split.subarray(20));
    await waitFor(() => received.length >= split.length, "the retried reader got no frame");
    return session;
  }, async (delays, input) => {
    input.on("end", keptInput);
    const runtime = await createRuntime(t, (fakeSession) => { session = fakeSession; });
    assert.equal(attempts, 3);
    assert.deepEqual(received, split);
    assert.deepEqual(backoff(delays).slice(0, 2), [250, 500]);
    assert.equal(
      realReadFileSync(join(runtime.sessions, `${runtime.appSessionId}.copilot-session`), "utf8"),
      runtime.copilotSessionId
    );
  });
});

test("a join error outside the hook-reload race still fails the load", async (t) => {
  let attempts = 0;
  await withJoinAttempts(async () => {
    attempts += 1;
    process.stdin.on("data", () => {});
    throw new Error("Request session.resume failed with message: permission denied");
  }, async () => {
    await assert.rejects(createRuntime(t), /permission denied/);
  });
  assert.equal(attempts, 1);
});

test("a join is not retried when the SDK has no stdin reader to follow", async (t) => {
  let attempts = 0;
  await withJoinAttempts(async () => {
    attempts += 1;
    throw new Error(hookReloadRace);
  }, async () => {
    await assert.rejects(createRuntime(t), /workspace changed while reloading native hooks/);
  });
  assert.equal(attempts, 1);
});

test("hook-reload races are retried on a bounded backoff before failing", async (t) => {
  let attempts = 0;
  await withJoinAttempts(async () => {
    attempts += 1;
    process.stdin.on("data", () => {});
    throw new Error(hookReloadRace);
  }, async (delays) => {
    await assert.rejects(createRuntime(t), /workspace changed while reloading native hooks/);
    assert.deepEqual(backoff(delays), [250, 500, 1_000, 2_000, 4_000]);
  });
  assert.equal(attempts, 6);
});

test("a retried join that never settles is abandoned within the retry window", {
  timeout: 10_000,
}, async (t) => {
  let attempts = 0;
  await withJoinAttempts(async () => {
    attempts += 1;
    process.stdin.on("data", () => {});
    if (attempts === 1) throw new Error(hookReloadRace);
    return new Promise(() => {});
  }, async (delays) => {
    await assert.rejects(
      createRuntime(t),
      /retry window elapsed after: .*workspace changed while reloading native hooks/
    );
    assert.equal(delays[0], 250);
    assert.ok(delays[1] > 0 && delays[1] <= 20_000);
  }, { expireRetryWindow: true });
  assert.equal(attempts, 2);
});

test("tracker joins without registering tools or handlers", async (t) => {
  await createRuntime(t);
  assert.deepEqual(globalThis.__copilotProjectsTrackerJoinOptions, []);
});

test("tracker never reads permission mode", async (t) => {
  let reads = 0;
  const runtime = await createRuntime(t, (session) => {
    session.rpc.permissions = {
      getMode: async () => { reads += 1; return { mode: "allow-all" }; },
      getAllowAll: async () => { reads += 1; return { enabled: true }; },
    };
  });
  await runtime.session.emit("session.permissions_changed", { mode: "allow-all" });
  runtime.session.sessionId = uuid();
  await runtime.session.emit("session.start", { sessionId: runtime.session.sessionId });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(reads, 0);
});

test("scheduled activity does not accept late intents while its agents drain", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  await emit("user.message", { content: "Scheduled check", source: "schedule-check" });
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.intent", { intent: "Checking the build" });
  assert.equal(readSnapshot(runtime).currentIntent, "Checking the build");
  await emit("subagent.started", { agentDisplayName: "Build" }, { agentId: "build" });
  await emit("assistant.idle");
  assert.equal(readSnapshot(runtime).scheduledTurnActive, true);
  await emit("assistant.intent", { intent: "Late stale action" });
  assert.equal(readSnapshot(runtime).currentIntent, "Build");
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.intent", { intent: "Checking new results" });
  assert.equal(readSnapshot(runtime).currentIntent, "Checking new results");
});

test("a message marks the snapshot scheduled or not before its turn starts", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  // Nov 11: a schedule's message landed in the middle of a foreground turn.
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("user.message", { content: "Scheduled check", source: "schedule-check" });
  assert.equal(readSnapshot(runtime).scheduledTurnActive, true);
  assert.equal(readSnapshot(runtime).foregroundTurnActive, false);
  // A foreground message that arrives before the next turn start takes it back.
  await emit("user.message", { content: "Now do this" });
  assert.equal(readSnapshot(runtime).scheduledTurnActive, false);
  assert.equal(readSnapshot(runtime).foregroundTurnActive, true);
});

test("live activity follows root intents and clears at work boundaries", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.intent", { intent: "  Running\n tests  " });
  assert.equal(readSnapshot(runtime).currentIntent, "Running tests");
  await emit("assistant.intent", { intent: "Child work" }, { agentId: "child" });
  await emit("assistant.turn_start", { turnId: "0" }, { agentId: "child" });
  await emit("assistant.idle", {}, { agentId: "child" });
  await emit("assistant.turn_end", { turnId: "0" });
  await emit("assistant.turn_start", { turnId: "1" });
  assert.equal(readSnapshot(runtime).currentIntent, "Running tests");
  await emit("assistant.intent", { intent: "" });
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.intent", { intent: "x".repeat(2000) });
  assert.equal(readSnapshot(runtime).currentIntent.length, 512);
  await emit("assistant.intent", { intent: " \n\t " });
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.intent", { intent: "Reviewing changes" });
  await emit("assistant.turn_start", { turnId: "0" });
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.intent", { intent: "Checking results" });
  await emit("subagent.started", { agentDisplayName: "Reviewer" }, { agentId: "reviewer" });
  await emit("assistant.idle");
  assert.equal(readSnapshot(runtime).currentIntent, "Reviewer");
  await emit("assistant.intent", { intent: "Late stale action" });
  assert.equal(readSnapshot(runtime).currentIntent, "Reviewer");
  await emit("session.idle");
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.intent", { intent: "Old work" });
  await emit("user.message", { content: "New work" });
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.intent", { intent: "Other old work" });
  runtime.session.sessionId = uuid();
  await emit("session.start", { sessionId: runtime.session.sessionId });
  assert.equal(readSnapshot(runtime).currentIntent, null);
});

test("background status uses short task descriptions and follows the remaining agents", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.intent", { intent: "Starting the preview" });
  await emit("subagent.started", {
    agentName: "task",
    agentDisplayName: "UX activity preview",
    agentDescription: "  Previewing background\nactivity indicator  ",
    prompt: "This full task prompt must not become the status",
  }, { agentId: "preview" });
  assert.equal(readSnapshot(runtime).currentIntent, "Starting the preview");
  await emit("assistant.idle");
  assert.equal(readSnapshot(runtime).currentIntent, "Previewing background activity indicator");
  await emit("assistant.intent", { intent: "Child inner activity" }, { agentId: "preview" });
  assert.equal(readSnapshot(runtime).currentIntent, "Previewing background activity indicator");
  await emit("subagent.started", {
    agentDisplayName: "Review",
    agentDescription: "Checking test results",
  }, { agentId: "review" });
  assert.equal(readSnapshot(runtime).currentIntent, "Previewing background activity indicator (+1 more)");
  await emit("subagent.completed", {}, { agentId: "preview" });
  assert.equal(readSnapshot(runtime).currentIntent, "Checking test results");
  await emit("subagent.failed", {}, { agentId: "review" });
  assert.equal(readSnapshot(runtime).currentIntent, null);
});

test("an agent is listed by the name its task call gave, not its custom agent's", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  const names = () => readSnapshot(runtime).workflow.agents.map((agent) => agent.name);
  // A custom agent's subagent.started carries the agent's own display name, as CLI 1.0.129 logged on Dec 20.
  await emit("tool.execution_start", {
    toolCallId: "call-1", toolName: "task",
    arguments: { name: "reviewer-1", agent_type: "code-review:reviewer", description: "Review", prompt: "Review it" },
  });
  await emit("subagent.started", {
    toolCallId: "call-1", agentName: "code-review:reviewer", agentDisplayName: "Code Review Reviewer",
  }, { agentId: "custom" });
  assert.deepEqual(names(), ["reviewer-1"]);
  await emit("subagent.started", {
    toolCallId: "call-2", agentName: "code-review:reviewer", agentDisplayName: "Code Review Reviewer",
  }, { agentId: "unnamed" });
  assert.deepEqual(names(), ["reviewer-1", "Code Review Reviewer"]);
  // An agent reported without an agentId is listed, and finished, by its tool call.
  await emit("tool.execution_start", {
    toolCallId: "call-3", toolName: "task", arguments: { name: "reviewer-3", agent_type: "code-review:reviewer" },
  });
  await emit("subagent.started", {
    toolCallId: "call-3", agentName: "code-review:reviewer", agentDisplayName: "Code Review Reviewer",
  });
  assert.deepEqual(names(), ["reviewer-1", "Code Review Reviewer", "reviewer-3"]);
  await emit("subagent.completed", { toolCallId: "call-3", agentDisplayName: "Code Review Reviewer" });
  assert.deepEqual(names(), ["reviewer-1", "Code Review Reviewer"]);
});

test("unknown background tasks do not hide useful labels or leak MCP task prompts", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  await emit("assistant.turn_start", {}, { agentId: "unknown" });
  assert.equal(readSnapshot(runtime).currentIntent, "Waiting for background agents");
  await emit("subagent.started", {
    agentDisplayName: " \n ", agentDescription: "\t",
  }, { agentId: "blank" });
  assert.equal(readSnapshot(runtime).currentIntent, "Waiting for background agents");
  await emit("subagent.started", {
    agentName: "mcp-task",
    agentDisplayName: "  Looking up documentation ",
    agentDescription: "Full prompt with private task details",
  }, { agentId: "mcp" });
  assert.equal(readSnapshot(runtime).currentIntent, "Looking up documentation (+2 more)");
  assert.equal(readSnapshot(runtime).workflow.agents.find((agent) => agent.id === "mcp").description, "");
  await emit("assistant.idle", {}, { agentId: "mcp" });
  assert.equal(readSnapshot(runtime).currentIntent, "Waiting for background agents");
  await emit("assistant.idle", {}, { agentId: "unknown" });
  await emit("assistant.idle", {}, { agentId: "blank" });
  assert.equal(readSnapshot(runtime).currentIntent, null);
});

test("background descriptions stay bounded and never become the next root intent", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  await emit("subagent.started", { agentDescription: "x".repeat(600) }, { agentId: "first" });
  await emit("subagent.started", { agentDisplayName: "Second task" }, { agentId: "second" });
  assert.equal(readSnapshot(runtime).currentIntent.length, 512);
  assert.ok(readSnapshot(runtime).currentIntent.endsWith(" (+1 more)"));
  await emit("assistant.turn_start", { turnId: "1" });
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.intent", { intent: "Coordinating the next step" });
  assert.equal(readSnapshot(runtime).currentIntent, "Coordinating the next step");
  await emit("assistant.idle");
  assert.equal(readSnapshot(runtime).currentIntent.length, 512);
  await emit("user.message", { content: "Scheduled check", source: "schedule-check" });
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.idle");
  await emit("assistant.idle", {}, { agentId: "first" });
  assert.equal(readSnapshot(runtime).currentIntent, "Second task");
  await emit("session.idle");
  assert.equal(readSnapshot(runtime).currentIntent, null);
  await emit("subagent.started", { agentDescription: "Previous conversation" }, { agentId: "old" });
  assert.equal(readSnapshot(runtime).currentIntent, "Previous conversation");
  runtime.session.sessionId = uuid();
  await emit("session.start", { sessionId: runtime.session.sessionId });
  assert.equal(readSnapshot(runtime).currentIntent, null);
});

function receipt(runtime, operationId) {
  return readSnapshot(runtime).operationReceipts.find(
    (entry) => entry.operationId === operationId
  );
}

function writeHandoff(runtime, path, payload) {
  realWriteFileSync(path, JSON.stringify(payload), { mode: 0o600 });
}

function trigger(runtime, filename) {
  assert.equal(typeof runtime.watchCallback, "function");
  runtime.watchCallback("rename", filename);
}

function operationFields(runtime, kind, operationId = `operation-${uuid()}`, fill = "a") {
  const snapshot = readSnapshot(runtime);
  return {
    operationId,
    conversationEpoch: snapshot.conversationEpoch,
    kind,
    payloadFingerprint: fill.repeat(64),
  };
}

async function workflowReady(runtime) {
  return waitFor(() => {
    const workflow = readSnapshot(runtime).workflow;
    return workflow?.capabilities.includes("session-send") && workflow.sendReady && workflow;
  }, "native workflow did not become available");
}

function workflowHandoff(runtime, kind, action, fields = operationFields(runtime, kind)) {
  const path = join(runtime.sessions, `${runtime.appSessionId}.${kind}.json`);
  const payload = {
    schemaVersion: 1, copilotSessionId: readSnapshot(runtime).copilotSessionId,
    ...fields, action: { kind, ...action },
  };
  writeHandoff(runtime, path, payload);
  trigger(runtime, `${runtime.appSessionId}.${kind}.json`);
  return { path, payload, operationId: fields.operationId };
}

test("restart enqueues Copilot's /restart for its owner once without sending a prompt", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  assert.ok((await workflowReady(runtime)).capabilities.includes("session-restart"));
  const request = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "restart not queued");
  assert.deepEqual(runtime.session.workflowCalls, [{
    method: "session.commands.enqueue", sessionId: runtime.copilotSessionId, command: "/restart",
  }]);
  assert.deepEqual(runtime.session.closeCalls, []);
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  assert.equal(readSnapshot(runtime).workflow.restartRequested, true);
  assert.equal(readSnapshot(runtime).availableModels, undefined);
  const acceptedSnapshots = runtime.activityWrites.filter(snapshot =>
    snapshot.operationReceipts.some(item => item.operationId === request.operationId && item.state === "accepted")
  );
  assert.ok(acceptedSnapshots.length > 0);
  assert.ok(acceptedSnapshots.every(snapshot =>
    snapshot.workflow.restartRequested === true && snapshot.availableModels === undefined
      && snapshot.workflow.capabilities.length === 0
  ));
  writeHandoff(runtime, request.path, request.payload);
  trigger(runtime, `${runtime.appSessionId}.session-restart.json`);
  const second = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, second.operationId)?.state === "rejected", "second restart not rejected");
  assert.equal(runtime.session.workflowCalls.length, 1);
});

test("an MCP reload enqueues Copilot's /mcp reload once and leaves the conversation usable", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const capabilities = (await workflowReady(runtime)).capabilities;
  assert.ok(capabilities.includes("session-reload-mcp"));
  const invalid = workflowHandoff(runtime, "session-reload-mcp", { prompt: "/quit" });
  await waitFor(() => receipt(runtime, invalid.operationId)?.state === "rejected", "payload not rejected");
  const request = workflowHandoff(runtime, "session-reload-mcp", {});
  await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "MCP reload not queued");
  writeHandoff(runtime, request.path, request.payload);
  trigger(runtime, `${runtime.appSessionId}.session-reload-mcp.json`);
  await waitFor(() => !realExistsSync(request.path), "replayed MCP reload not answered");
  assert.deepEqual(runtime.session.workflowCalls, [{
    method: "session.commands.enqueue", sessionId: runtime.copilotSessionId, command: "/mcp reload",
  }]);
  // Copilot keeps running, so nothing is fenced as it is for a restart.
  assert.deepEqual((await workflowReady(runtime)).capabilities, capabilities);
  assert.equal(readSnapshot(runtime).workflow.restartRequested, false);
});

test("the park check answers idle or busy and never sends anything to the runtime", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const capabilities = (await workflowReady(runtime)).capabilities;
  assert.ok(capabilities.includes("session-park-check"));
  const refusalsOf = captureRefusals(t);
  let asked;
  const ask = async () => {
    asked = workflowHandoff(runtime, "session-park-check", {});
    await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, asked.operationId)?.state),
      "park check was not answered");
    return receipt(runtime, asked.operationId).state;
  };
  // What the log says the last refusal read.
  const logged = (...fields) => fields.map((field) => refusalsOf(asked)[0][field]);
  assert.equal(await ask(), "applied");

  const idleActivity = runtime.session.activityHandler;
  runtime.session.activityHandler = async () => ({ abortable: false, hasActiveWork: true });
  assert.equal(await ask(), "rejected");
  runtime.session.activityHandler = idleActivity;
  runtime.session.scheduleListHandler = async () => ({ entries: [{ id: 1 }] });
  assert.equal(await ask(), "rejected");
  runtime.session.scheduleListHandler = async () => ({ entries: [] });
  // A turn that came and went while the question was being answered.
  runtime.session.activityHandler = async (params) => {
    await runtime.session.emit("session.idle", {});
    return idleActivity(params);
  };
  assert.equal(await ask(), "rejected");
  assert.deepEqual(logged("activityMoved"), [true]);
  runtime.session.activityHandler = idleActivity;
  await runtime.session.emit("elicitation.requested", pendingURLQuestion("open"));
  assert.equal(await ask(), "rejected");
  await runtime.session.emit("elicitation.completed", { requestId: "open" });
  // A queued item the published list leaves out, and a queue that can't be read.
  runtime.session.pendingItemsHandler = async () => ({
    items: [{ kind: "command", id: "queued" }], steeringMessages: [], inFlightSteeringCount: 0,
  });
  assert.equal(await ask(), "rejected");
  assert.deepEqual(logged("queueItems", "steeringMessages"), [1, 0]);
  // Steering messages that wait, and one a running turn has taken.
  runtime.session.pendingItemsHandler = async () => ({ items: [], steeringMessages: ["", ""], inFlightSteeringCount: 0 });
  assert.equal(await ask(), "rejected");
  assert.deepEqual(logged("queueItems", "steeringMessages", "inFlightSteeringCount"), [0, 2, 0]);
  runtime.session.pendingItemsHandler = async () => ({ items: [], steeringMessages: [], inFlightSteeringCount: 1 });
  assert.equal(await ask(), "rejected");
  assert.deepEqual(logged("queueItems", "steeringMessages", "inFlightSteeringCount"), [0, 0, 1]);
  runtime.session.pendingItemsHandler = async () => { throw new Error("unavailable"); };
  assert.equal(await ask(), "rejected");
  assert.deepEqual(logged("queueItems", "steeringMessages", "inFlightSteeringCount"), [null, null, null]);
  runtime.session.pendingItemsHandler = null;
  assert.equal(await ask(), "applied");

  // Asking never aborts, queues or changes the session.
  assert.deepEqual(runtime.session.workflowCalls, []);
  assert.deepEqual(runtime.session.closeCalls, []);
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, capabilities);
  assert.equal(readSnapshot(runtime).workflow.restartRequested, false);
});

test("restart rejects while initial question recovery is pending and until the recovered question completes", {
  concurrency: false,
}, async (t) => {
  let release;
  const runtime = await createRuntime(t, (session) => {
    session.questionEvents.push(questionEvent("elicitation.requested", pendingURLQuestion("recovering")));
    const read = session.questionEventHandler;
    session.questionEventHandler = (params) => session.questionEventCalls.length === 1
      ? new Promise(resolve => { release = () => resolve(read(params)); })
      : read(params);
  });
  t.after(() => release?.());
  await workflowReady(runtime);
  assert.equal(runtime.session.processing, false);
  assert.equal(runtime.session.questionEventCalls[0].sessionId, runtime.copilotSessionId);
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
  const pending = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, pending.operationId)?.state),
    "restart did not settle while question recovery was pending");
  assert.equal(receipt(runtime, pending.operationId).state, "rejected");
  assert.deepEqual(runtime.session.workflowCalls, []);

  release();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 1, "question was not recovered");
  const unanswered = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, unanswered.operationId)?.state === "rejected",
    "unanswered recovered question did not block restart");
  assert.deepEqual(runtime.session.workflowCalls, []);

  await runtime.session.emit("elicitation.completed", { requestId: "recovering" }, {}, false);
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 0, "completion was not recovered");
  const ready = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, ready.operationId)?.state === "applied", "completed recovery kept restart blocked");
  assert.equal(runtime.session.workflowCalls.length, 1);
});

test("restart rejects failed, unavailable, malformed, and incomplete question recovery", {
  concurrency: false,
}, async (t) => {
  for (const failure of ["failed", "unavailable", "malformed", "incomplete"]) {
    const runtime = await createRuntime(t, (session) => {
      session.questionEventHandler = async () => {
        if (failure === "failed") throw new Error("question recovery failed");
        if (failure === "unavailable") throw Object.assign(new Error("unavailable"), { code: -32601 });
        if (failure === "malformed") return { events: [] };
        return { events: [], cursor: String(session.questionEventCalls.length), hasMore: true, cursorStatus: "ok" };
      };
    });
    await workflowReady(runtime);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(runtime.session.processing, false);
    const request = workflowHandoff(runtime, "session-restart", {});
    await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, request.operationId)?.state),
      "restart did not settle after question recovery failed");
    assert.equal(receipt(runtime, request.operationId).state, "rejected", failure);
    assert.deepEqual(runtime.session.workflowCalls, [], failure);
  }
});

test("restart cannot reuse question recovery from a previous conversation", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  const oldID = runtime.session.sessionId;
  const nextID = uuid();
  let finishOld;
  let finishNew;
  const emptyPage = { events: [], cursor: "tail", hasMore: false, cursorStatus: "ok" };
  runtime.session.questionEventHandler = ({ sessionId }) => {
    if (sessionId === oldID && !finishOld) return new Promise(resolve => { finishOld = resolve; });
    if (sessionId !== oldID && !finishNew) return new Promise(resolve => { finishNew = resolve; });
    return Promise.resolve(emptyPage);
  };
  t.after(() => { finishOld?.(emptyPage); finishNew?.(emptyPage); });
  runtime.intervalCallback();
  await waitFor(() => finishOld, "old question recovery did not start");
  runtime.session.sessionId = nextID;
  await runtime.session.emit("session.start", { sessionId: nextID });
  await waitFor(() => finishNew, "current question recovery did not start");
  finishOld(emptyPage);
  await workflowReady(runtime);
  const pending = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, pending.operationId)?.state === "rejected",
    "old recovery admitted restart into the new conversation");
  assert.deepEqual(runtime.session.workflowCalls, []);
  finishNew(emptyPage);
  await new Promise(resolve => setImmediate(resolve));
  const ready = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, ready.operationId)?.state === "applied", "current recovery did not admit restart");
  assert.equal(runtime.session.workflowCalls[0].sessionId, nextID);
});

test("restart waits for questions that cannot be displayed remotely", {
  concurrency: false,
}, async (t) => {
  for (const kind of ["elicitation", "user_input"]) {
    for (const recovered of [false, true]) {
      // A form with no schema and no link, and a question with more than fifty choices, are left to the terminal.
      const data = kind === "elicitation"
        ? { requestId: "terminal-only", message: "Confirm in the terminal" }
        : { requestId: "terminal-only", question: "Which?", choices: Array.from({ length: 51 }, (_, index) => `${index}`) };
      const runtime = await createRuntime(t, (session) => {
        if (recovered) session.questionEvents.push(questionEvent(`${kind}.requested`, data));
      });
      await workflowReady(runtime);
      if (!recovered) await runtime.session.emit(`${kind}.requested`, data);
      assert.equal(runtime.session.processing, false);
      const field = kind === "elicitation" ? "trackedElicitations" : "trackedUserInputs";
      assert.deepEqual(readSnapshot(runtime)[field], []);
      const pending = workflowHandoff(runtime, "session-restart", {});
      await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, pending.operationId)?.state),
        "restart did not settle with a terminal-only question");
      assert.equal(receipt(runtime, pending.operationId).state, "rejected", `${kind} recovered=${recovered}`);
      assert.deepEqual(runtime.session.workflowCalls, []);

      await runtime.session.emit(`${kind}.completed`, { requestId: "terminal-only" }, {}, !recovered);
      if (recovered) runtime.intervalCallback();
      await new Promise(resolve => setImmediate(resolve));
      const ready = workflowHandoff(runtime, "session-restart", {});
      await waitFor(() => receipt(runtime, ready.operationId)?.state === "applied",
        "completed terminal-only question kept restart blocked");
      assert.equal(runtime.session.workflowCalls.length, 1);
    }
  }
});

test("a heartbeat restart, MCP reload or park check waits for question recovery without delaying exact receipt replay", {
  concurrency: false,
}, async (t) => {
  const kinds = ["session-restart", "session-reload-mcp", "session-park-check"];
  for (const [kind, delayed] of kinds.flatMap((kind) => [[kind, false], [kind, true]])) {
    // A park check sends nothing to the runtime.
    const calls = kind === "session-park-check" ? 0 : 1;
    const runtime = await createRuntime(t);
    await workflowReady(runtime);
    const emptyPage = { events: [], cursor: "tail", hasMore: false, cursorStatus: "ok" };
    let finish;
    if (delayed) runtime.session.questionEventHandler = () => finish
      ? Promise.resolve(emptyPage)
      : new Promise(resolve => { finish = resolve; });
    t.after(() => finish?.(emptyPage));
    const fields = operationFields(runtime, kind);
    const path = join(runtime.sessions, `${runtime.appSessionId}.${kind}.json`);
    const payload = {
      schemaVersion: 1, copilotSessionId: runtime.copilotSessionId,
      ...fields, action: { kind },
    };
    writeHandoff(runtime, path, payload);
    runtime.intervalCallback();
    if (delayed) {
      await waitFor(() => finish, "heartbeat question recovery did not start");
      assert.equal(receipt(runtime, fields.operationId), undefined);
      assert.deepEqual(runtime.session.workflowCalls, []);
      finish(emptyPage);
    }
    await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, fields.operationId)?.state),
      `heartbeat did not dispatch ${kind} after recovery`);
    assert.equal(receipt(runtime, fields.operationId).state, "applied");
    assert.equal(runtime.session.workflowCalls.length, calls);

    const applied = receipt(runtime, fields.operationId);
    runtime.session.questionEventHandler = () => new Promise(resolve => { finish = resolve; });
    writeHandoff(runtime, path, payload);
    runtime.intervalCallback();
    await waitFor(() => !realExistsSync(path), "receipt replay waited for question recovery");
    assert.deepEqual(receipt(runtime, fields.operationId), applied);
    assert.equal(runtime.session.workflowCalls.length, calls);
  }
});

test("watcher restart refreshes questions missed after startup without a heartbeat", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  const reads = runtime.session.questionEventCalls.length;
  await runtime.session.emit("elicitation.requested", pendingURLQuestion("missed"), {}, false);
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
  const request = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, request.operationId)?.state),
    "watcher restart did not settle");
  assert.equal(receipt(runtime, request.operationId).state, "rejected");
  assert.ok(runtime.session.questionEventCalls.length > reads);
  assert.equal(readSnapshot(runtime).trackedElicitations[0].requestId, "missed");
  assert.deepEqual(runtime.session.workflowCalls, []);
});

test("heartbeat rejects restart after failed or unsupported question recovery", {
  concurrency: false,
}, async (t) => {
  for (const code of [undefined, -32601]) {
    const runtime = await createRuntime(t);
    await workflowReady(runtime);
    runtime.session.questionEventHandler = async () => {
      throw Object.assign(new Error("question recovery failed"), { code });
    };
    const fields = operationFields(runtime, "session-restart");
    const path = join(runtime.sessions, `${runtime.appSessionId}.session-restart.json`);
    writeHandoff(runtime, path, {
      schemaVersion: 1, copilotSessionId: runtime.copilotSessionId,
      ...fields, action: { kind: "session-restart" },
    });
    runtime.intervalCallback();
    await waitFor(() => receipt(runtime, fields.operationId)?.state === "rejected",
      "failed question recovery left the restart handoff outstanding");
    assert.equal(realExistsSync(path), false);
    assert.deepEqual(runtime.session.workflowCalls, []);
  }
});

test("stalled question reads reject watcher and polling restart without releasing recovery ownership", {
  concurrency: false,
}, async (t) => {
  for (const watcher of [false, true]) {
    const runtime = await createRuntime(t);
    await workflowReady(runtime);
    const read = runtime.session.questionEventHandler;
    const reads = runtime.session.questionEventCalls.length;
    const emptyPage = { events: [], cursor: "0", hasMore: false, cursorStatus: "ok" };
    let finish;
    runtime.session.questionEventHandler = () => new Promise(resolve => { finish = resolve; });
    t.after(() => finish?.(emptyPage));
    const fields = operationFields(runtime, "session-restart");
    const path = join(runtime.sessions, `${runtime.appSessionId}.session-restart.json`);
    const payload = {
      schemaVersion: 1, copilotSessionId: runtime.copilotSessionId,
      ...fields, action: { kind: "session-restart" },
    };
    writeHandoff(runtime, path, payload);
    if (watcher) trigger(runtime, `${runtime.appSessionId}.session-restart.json`);
    else runtime.intervalCallback();
    await waitFor(() => finish, "question read did not stall");
    await waitFor(() => receipt(runtime, fields.operationId)?.state === "rejected",
      "stalled recovery did not reject restart within the existing recovery deadline", 4_000);
    assert.equal(realExistsSync(path), false);
    assert.deepEqual(runtime.session.workflowCalls, []);
    runtime.intervalCallback();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(runtime.session.questionEventCalls.length, reads + 1, "Recovery single-flight ownership was released");
    finish(emptyPage);
    runtime.session.questionEventHandler = read;
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(runtime.session.workflowCalls, [], "Late recovery executed an expired restart");
    writeHandoff(runtime, path, payload);
    trigger(runtime, `${runtime.appSessionId}.session-restart.json`);
    await waitFor(() => !realExistsSync(path), "expired restart receipt did not replay");
    assert.equal(receipt(runtime, fields.operationId).state, "rejected");
    assert.deepEqual(runtime.session.workflowCalls, []);
    const ready = workflowHandoff(runtime, "session-restart", {});
    await waitFor(() => receipt(runtime, ready.operationId)?.state === "applied",
      "expired preflight kept a new request reserved after recovery");
    assert.equal(runtime.session.workflowCalls.length, 1);
  }
});

// What the tracker logs for each refusal of a request, parsed.
function captureRefusals(t) {
  const logged = [];
  const savedError = console.error;
  console.error = (...args) => { logged.push(args.join(" ")); };
  t.after(() => { console.error = savedError; });
  return (request) => {
    const prefix = `[copilot-projects] refused ${request.payload.kind} ${request.operationId}: `;
    return logged.filter((line) => line.startsWith(prefix)).map((line) => JSON.parse(line.slice(prefix.length)));
  };
}

// What a refusal logs for the checks that read idle.
const idleChecks = {
  authority: true, operations: 0, questionsCaughtUp: true, restartRequested: false, processing: false,
  foregroundTurnActive: false, scheduledTurnActive: false, subagents: 0, questionEvents: 0, pendingInput: false,
};

test("the log says which check refused a busy session's restart or park check", {
  concurrency: false,
}, async (t) => {
  const refusalsOf = captureRefusals(t);
  for (const [busy, failed, kind = "session-restart"] of [
    ["question", { questionEvents: 1, pendingInput: true }],
    ["runtime", { freshActiveWork: true }],
    // What only a park check reads: here a schedule the tracker has not listed yet.
    ["schedule", {
      scheduleEntries: 1, queueItems: 0, steeringMessages: 0, inFlightSteeringCount: 0, activityMoved: false,
      schedules: 0, pendingMessages: 0,
    }, "session-park-check"],
  ]) {
    const runtime = await createRuntime(t);
    await workflowReady(runtime);
    if (busy === "question") {
      await runtime.session.emit("elicitation.requested", pendingURLQuestion("missed"), {}, false);
    } else if (busy === "runtime") {
      runtime.session.activityHandler = async () => ({ abortable: false, hasActiveWork: true });
    } else {
      runtime.session.scheduleListHandler = async () => ({ entries: [{ id: 1 }] });
    }
    const request = workflowHandoff(runtime, kind, {});
    await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", `busy ${kind} not rejected`);
    assert.deepEqual(refusalsOf(request), [{
      freshProcessing: false, freshActiveWork: false, sendStarted: false, ...idleChecks, ...failed,
    }]);
  }
});

test("the log of a restart or park check refused during a heartbeat's question read shows only questions not caught up", {
  concurrency: false,
}, async (t) => {
  const refusalsOf = captureRefusals(t);
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  const read = runtime.session.questionEventHandler;
  let finish;
  runtime.session.questionEventHandler = (params) => new Promise((resolve) => {
    finish = () => resolve(read(params));
  });
  t.after(() => finish?.());
  runtime.intervalCallback();
  await waitFor(() => finish, "heartbeat question read did not start");
  for (const kind of ["session-restart", "session-park-check"]) {
    const request = workflowHandoff(runtime, kind, {});
    await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", `${kind} not rejected`);
    assert.deepEqual(refusalsOf(request), [{
      payload: true, capable: true, ...idleChecks, questionsCaughtUp: false,
      ...(kind === "session-park-check" && { schedules: 0, pendingMessages: 0 }),
    }]);
  }
});

test("a completed native send invalidates restart preflight before a delayed turn-start event", {
  concurrency: false,
}, async (t) => {
  // A new prompt, or one queued from the terminal meanwhile and sent now: either starts work.
  const sends = [
    ["session-send", { prompt: "new work", mode: "enqueue" }, "session.send"],
    ["session-queue-send-now", { messageId: "typed" }, "session.queue.sendNow"],
  ];
  for (const [kind, action, method] of sends) {
    const runtime = await createRuntime(t);
    await workflowReady(runtime);
    const emptyPage = { events: [], cursor: "0", hasMore: false, cursorStatus: "ok" };
    let finishRecovery;
    runtime.session.questionEventHandler = () => new Promise(resolve => { finishRecovery = resolve; });
    t.after(() => finishRecovery?.(emptyPage));
    const restart = workflowHandoff(runtime, "session-restart", {});
    await waitFor(() => finishRecovery, "restart preflight did not wait for question recovery");
    runtime.session.pendingItemsHandler = async () => ({
      items: [{ id: "1", messageId: "typed", kind: "message", displayText: "typed" }],
      steeringMessages: [], inFlightSteeringCount: 0,
    });
    const send = workflowHandoff(runtime, kind, action);
    await waitFor(() => receipt(runtime, send.operationId)?.state === "applied", `${kind} did not complete`);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(runtime.session.processing, false, "The turn-start notification must still be delayed");
    assert.equal(receipt(runtime, restart.operationId), undefined, "The race must finish before preflight expiry");
    finishRecovery(emptyPage);
    await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, restart.operationId)?.state),
      "restart did not settle after the intervening send");
    assert.equal(receipt(runtime, restart.operationId).state, "rejected", kind);
    assert.deepEqual(runtime.session.workflowCalls.map(call => call.method), [method]);
  }
});

test("a reloaded tracker rejects restart over unfinished child work reported by the runtime", {
  concurrency: false,
}, async (t) => {
  const child = uuid();
  const runtime = await createRuntime(t, (session) => {
    session.history = [{
      id: uuid(), type: "subagent.started", timestamp: new Date().toISOString(), agentId: child,
      data: { toolCallId: "unfinished-child", agentName: "explore", agentDisplayName: "Child" },
    }];
    session.activityHandler = async () => ({ abortable: false, hasActiveWork: true });
  });
  await workflowReady(runtime);
  assert.equal(runtime.session.processing, false);
  assert.deepEqual(readSnapshot(runtime).activeSubagents, [], "Reload must not have a live child notification");
  const request = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, request.operationId)?.state),
    "restart did not settle for unfinished child work");
  assert.equal(receipt(runtime, request.operationId).state, "rejected");
  assert.deepEqual(runtime.session.runtimeCalls
    .filter(call => call.method === "session.metadata.activity")
    .map(call => call.sessionId), [runtime.copilotSessionId]);
  assert.deepEqual(runtime.session.workflowCalls, []);
  runtime.session.activityHandler = async () => ({ abortable: false, hasActiveWork: false });
  const idle = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, idle.operationId)?.state === "applied",
    "authoritatively idle child work kept restart blocked");
  assert.equal(runtime.session.workflowCalls.length, 1);
});

test("restart rejects unknown or unavailable session-wide activity", {
  concurrency: false,
}, async (t) => {
  for (const activity of [undefined, {}, {hasActiveWork: null}, {hasActiveWork: "false"}, new Error("unavailable")]) {
    const runtime = await createRuntime(t, (session) => {
      session.activityHandler = async () => {
        if (activity instanceof Error) throw Object.assign(activity, { code: -32601 });
        return activity;
      };
    });
    await workflowReady(runtime);
    const request = workflowHandoff(runtime, "session-restart", {});
    await waitFor(() => ["applied", "rejected"].includes(receipt(runtime, request.operationId)?.state),
      "restart did not settle with unknown background work");
    assert.equal(receipt(runtime, request.operationId).state, "rejected");
    assert.deepEqual(runtime.session.workflowCalls, []);
  }
});

test("restart and MCP reload recheck live processing and questions before dispatch", {
  concurrency: false,
}, async (t) => {
  for (const kind of ["session-restart", "session-reload-mcp"]) {
    for (const change of ["processing", "question"]) {
      const runtime = await createRuntime(t);
      await workflowReady(runtime);
      if (change === "processing") runtime.session.processing = true;
      if (change === "question") {
        const idleActivity = runtime.session.activityHandler;
        runtime.session.activityHandler = async (params) => {
          runtime.session.emit("session_limits_exhausted.requested", {
            requestId: "budget", maxAiCredits: 30, usedAiCredits: 30,
          });
          return idleActivity(params);
        };
      }
      const request = workflowHandoff(runtime, kind, {});
      await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", `unsafe ${kind} not rejected`);
      assert.deepEqual(runtime.session.workflowCalls, []);
    }
  }
});

test("restart rejects payloads and keeps an ambiguous dispatch from executing again", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.enqueueHandler = async () => { throw new Error("connection closed after enqueue"); };
  });
  await workflowReady(runtime);
  const invalid = workflowHandoff(runtime, "session-restart", { prompt: "/quit" });
  await waitFor(() => receipt(runtime, invalid.operationId)?.state === "rejected", "payload not rejected");
  assert.deepEqual(runtime.session.workflowCalls, []);
  const request = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, request.operationId)?.state === "indeterminate", "unknown restart not retained");
  const retry = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, retry.operationId)?.state === "rejected", "ambiguous restart retried");
  assert.equal(runtime.session.workflowCalls.length, 1);
});

test("a definitive restart or MCP reload refusal leaves the conversation usable", {
  concurrency: false,
}, async (t) => {
  for (const kind of ["session-restart", "session-reload-mcp"]) {
    const runtime = await createRuntime(t, (session) => {
      session.enqueueHandler = async () => ({ queued: false });
    });
    await workflowReady(runtime);
    const request = workflowHandoff(runtime, kind, {});
    await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", `${kind} refusal not reported`);
    assert.ok((await workflowReady(runtime)).capabilities.includes(kind));
    assert.equal(readSnapshot(runtime).workflow.restartRequested, false);
  }
});

test("duplicate restart watcher events during preflight neither reject nor execute twice", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  let release;
  const idleActivity = runtime.session.activityHandler;
  runtime.session.activityHandler = (params) => new Promise((resolve) => {
    release = () => resolve(idleActivity(params));
  });
  const request = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => release, "preflight did not start");
  trigger(runtime, `${runtime.appSessionId}.session-restart.json`);
  assert.equal(receipt(runtime, request.operationId), undefined);
  release();
  await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "restart not queued");
  assert.equal(runtime.session.workflowCalls.length, 1);
});

test("an unsupported enqueue RPC does not latch unrelated session controls off", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.enqueueHandler = async () => { throw Object.assign(new Error("unsupported"), { code: -32601 }); };
  });
  await workflowReady(runtime);
  const request = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", "unsupported RPC not rejected");
  assert.equal((await workflowReady(runtime)).capabilities.includes("session-restart"), false);
  assert.equal(readSnapshot(runtime).workflow.restartRequested, false);
});

test("the park check waits for live schedules instead of trusting the empty startup cache", {
  concurrency: false,
}, async (t) => {
  let release;
  const runtime = await createRuntime(t, (session) => {
    session.rpc.schedule.list = async () => new Promise(() => {});
    session.scheduleListHandler = () => new Promise(resolve => { release = resolve; });
  });
  await workflowReady(runtime);
  assert.deepEqual(readSnapshot(runtime).schedules, []);
  const request = workflowHandoff(runtime, "session-park-check", {});
  await waitFor(() => release, "park check did not request live schedules");
  assert.equal(receipt(runtime, request.operationId), undefined);
  assert.deepEqual(runtime.session.workflowCalls, []);
  const read = runtime.session.runtimeCalls.find(call => call.method === "session.schedule.list");
  assert.equal(read.sessionId, runtime.copilotSessionId);
  release({ entries: [{ id: "scheduled-work" }] });
  await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", "scheduled park was not rejected");
  assert.deepEqual(runtime.session.workflowCalls, []);
});

test("a waiting schedule does not block a restart or an MCP reload", {
  concurrency: false,
}, async (t) => {
  const refusalsOf = captureRefusals(t);
  for (const [kind, command] of [["session-restart", "/restart"], ["session-reload-mcp", "/mcp reload"]]) {
    const runtime = await createRuntime(t, (session) => {
      session.scheduleListHandler = async () => ({ entries: [{ id: "scheduled-work" }] });
    });
    await waitFor(() => (readSnapshot(runtime).workflow?.schedules ?? []).length === 1, "schedule not published");
    // It does block a park check, and the log says the tracker has it listed.
    const park = workflowHandoff(runtime, "session-park-check", {});
    await waitFor(() => refusalsOf(park)[0], "scheduled park check not refused");
    assert.deepEqual([refusalsOf(park)[0].schedules, refusalsOf(park)[0].pendingMessages], [1, 0]);
    const request = workflowHandoff(runtime, kind, {});
    await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", `scheduled ${kind} not queued`);
    assert.deepEqual(runtime.session.workflowCalls, [{
      method: "session.commands.enqueue", sessionId: runtime.copilotSessionId, command,
    }]);
  }
});

test("unavailable or malformed schedule observations cannot admit a park", {
  concurrency: false,
}, async (t) => {
  const refusalsOf = captureRefusals(t);
  for (const result of [null, {}, { entries: "unknown" }, new Error("schedule query failed")]) {
    const runtime = await createRuntime(t, (session) => {
      session.rpc.schedule.list = async () => ({ entries: [] });
      session.scheduleListHandler = async () => {
        if (result instanceof Error) throw result;
        return result;
      };
    });
    await workflowReady(runtime);
    const request = workflowHandoff(runtime, "session-park-check", {});
    await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", "unknown schedules were accepted");
    assert.deepEqual(runtime.session.workflowCalls, []);
    assert.equal(refusalsOf(request)[0].scheduleEntries, null);
  }
});

test("failed acceptance publication rolls back the restart fence without invoking RPC", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  let failedWrites = 0;
  runtime.failWrite = path => {
    if (!path.includes(".agent-activity.json")) return false;
    failedWrites++;
    return true;
  };
  const request = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => failedWrites > 0, "acceptance write did not fail");
  assert.deepEqual(runtime.session.workflowCalls, []);
  assert.equal(realExistsSync(request.path), true);
  runtime.failWrite = null;
  await runtime.session.emit("session.usage_info", { currentTokens: 1, tokenLimit: 10 });
  assert.equal(readSnapshot(runtime).workflow.restartRequested, false);
  assert.ok(readSnapshot(runtime).availableModels.length > 0);
});

test("restart fences new model switches but preserves exact replay", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  const fields = operationFields(runtime, "set-model");
  const payload = {
    schemaVersion: 1, copilotSessionId: runtime.copilotSessionId,
    modelId: "gpt-5.6-sol", ...fields,
  };
  writeHandoff(runtime, runtime.modelPath, payload);
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  await waitFor(() => receipt(runtime, fields.operationId)?.state === "applied", "initial model switch failed");
  const restart = workflowHandoff(runtime, "session-restart", {});
  await waitFor(() => receipt(runtime, restart.operationId)?.state === "applied", "restart not queued");
  writeHandoff(runtime, runtime.modelPath, payload);
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  await waitFor(() => !realExistsSync(runtime.modelPath), "exact replay was not consumed");
  assert.equal(receipt(runtime, fields.operationId).state, "applied");
  const next = operationFields(runtime, "set-model");
  writeHandoff(runtime, runtime.modelPath, { ...payload, ...next });
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  await waitFor(() => receipt(runtime, next.operationId)?.state === "rejected", "new model switch escaped fence");
  assert.equal(receipt(runtime, next.operationId).errorCode, "target-unavailable");
  assert.equal(runtime.session.modelSwitchCalls.length, 1);
});

// Replaces the runtime's private tracker the way an app update does: one
// atomic rename of a complete file. A suffix makes it a different release.
function installTracker(runtime, suffix = "") {
  const staged = `${runtime.trackerPath}.staged`;
  realWriteFileSync(staged, realReadFileSync(extensionPath, "utf8") + suffix);
  fs.renameSync(staged, runtime.trackerPath);
}

// Against this fake session the tracker's refreshes, question recovery, and
// reload check are promise-only, so one macrotask turn drains them.
const settled = () => new Promise((resolve) => setImmediate(resolve));

async function heartbeat(runtime) {
  runtime.intervalCallback();
  await settled();
}

function reloadCalls(runtime) {
  return runtime.session.workflowCalls.filter((call) => call.method === "session.extensions.reload");
}

function activityReads(runtime) {
  return runtime.session.runtimeCalls.filter((call) => call.method === "session.metadata.activity");
}

test("a tracker replaced on disk reloads the session's extensions once, after two idle heartbeats", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.scheduleListHandler = async () => ({ entries: [{ id: "scheduled-work" }] });
  }, { ownTracker: true });
  await workflowReady(runtime);
  await heartbeat(runtime);
  installTracker(runtime);
  await heartbeat(runtime);
  await heartbeat(runtime);
  assert.deepEqual(activityReads(runtime), [], "an identical rewrite must not be treated as an update");

  installTracker(runtime, "\n// next release\n");
  await heartbeat(runtime);
  assert.deepEqual(activityReads(runtime), [], "one idle heartbeat must not be enough");
  await heartbeat(runtime);
  // A waiting schedule does not block a reload.
  assert.deepEqual(readSnapshot(runtime).workflow.schedules, ["scheduled-work"]);
  assert.deepEqual(reloadCalls(runtime), [{
    method: "session.extensions.reload", sessionId: runtime.copilotSessionId,
  }]);
  // The fake runtime leaves this process running, like a reload that did not replace it.
  await heartbeat(runtime);
  await heartbeat(runtime);
  assert.equal(reloadCalls(runtime).length, 1);
  assert.equal(activityReads(runtime).length, 1);
});

test("the tracker reads its own file again only after the file is replaced", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, () => {}, { ownTracker: true });
  await workflowReady(runtime);
  let reads = 0;
  runtime.afterRead = (path) => { if (path === runtime.trackerPath) reads += 1; };
  for (let tick = 0; tick < 3; tick += 1) await heartbeat(runtime);
  assert.equal(reads, 0, "an unchanged tracker must not be read on every heartbeat");
  installTracker(runtime, "\n// next release\n");
  for (let tick = 0; tick < 3; tick += 1) await heartbeat(runtime);
  assert.equal(reads, 1, "a replaced tracker is hashed once");
});

test("a failed or unsupported tracker reload is logged once and waits for the next release", {
  concurrency: false,
}, async (t) => {
  const logged = [];
  const savedError = console.error;
  console.error = (...args) => { logged.push(args[0]); };
  t.after(() => { console.error = savedError; });
  const unsupported = async () => {
    throw Object.assign(new Error("Unhandled method"), { code: -32601 });
  };
  for (const missing of ["activityHandler", "extensionsReloadHandler"]) {
    const runtime = await createRuntime(t, () => {}, { ownTracker: true });
    await workflowReady(runtime);
    runtime.session[missing] = unsupported;
    logged.length = 0;
    installTracker(runtime, "\n// next release\n");
    for (let tick = 0; tick < 4; tick += 1) await heartbeat(runtime);
    assert.equal(activityReads(runtime).length, 1);
    assert.equal(reloadCalls(runtime).length, missing === "activityHandler" ? 0 : 1);
    assert.equal(logged.filter((message) => message === "[copilot-projects] tracker reload failed:").length, 1);
    await workflowReady(runtime);
    installTracker(runtime, "\n// the release after that\n");
    await heartbeat(runtime);
    await heartbeat(runtime);
    assert.equal(activityReads(runtime).length, 2);
  }
});

test("a replaced tracker waits out a turn and background work the runtime still reports", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, () => {}, { ownTracker: true });
  await workflowReady(runtime);
  installTracker(runtime, "\n// next release\n");
  await heartbeat(runtime);
  await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  await heartbeat(runtime);
  await runtime.session.emit("session.idle");
  await settled();
  await heartbeat(runtime);
  // A whole turn between two heartbeats, leaving child work this tracker never saw start.
  await runtime.session.emit("assistant.turn_start", { turnId: "1" });
  runtime.session.activityHandler = async () => ({ abortable: false, hasActiveWork: true });
  await runtime.session.emit("session.idle");
  await settled();
  await heartbeat(runtime);
  assert.deepEqual(activityReads(runtime), [], "a turn must restart the idle wait");
  await heartbeat(runtime);
  assert.equal(activityReads(runtime).length, 1);
  runtime.session.activityHandler = async () => ({});
  await heartbeat(runtime);
  assert.equal(activityReads(runtime).length, 2);
  assert.deepEqual(reloadCalls(runtime), [], "busy or unknown activity is not idle");
  runtime.session.activityHandler = async () => ({ abortable: false, hasActiveWork: false });
  await heartbeat(runtime);
  assert.equal(reloadCalls(runtime).length, 1);
});

test("work that arrives during the reload's activity read cancels that reload", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, () => {}, { ownTracker: true });
  await workflowReady(runtime);
  const idle = { abortable: false, hasActiveWork: false };
  let finishActivity;
  runtime.session.activityHandler = () => new Promise((resolve) => { finishActivity = resolve; });
  t.after(() => finishActivity?.(idle));
  installTracker(runtime, "\n// next release\n");
  await heartbeat(runtime);
  await heartbeat(runtime);
  assert.equal(activityReads(runtime).length, 1, "the reload must be reading activity");
  const send = workflowHandoff(runtime, "session-send", { prompt: "new work", mode: "enqueue" });
  await waitFor(() => receipt(runtime, send.operationId)?.state === "applied", "native send did not complete");
  await settled();
  assert.equal(runtime.session.processing, false, "The turn-start notification must still be delayed");
  finishActivity(idle);
  await settled();
  assert.deepEqual(reloadCalls(runtime), []);
  await heartbeat(runtime);
  assert.equal(activityReads(runtime).length, 2, "the cancelled reload must be reconsidered");
  await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  finishActivity(idle);
  await settled();
  assert.deepEqual(reloadCalls(runtime), []);
});

test("native send uses explicit owner and mode, and exact replay cannot submit twice", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  for (const mode of ["enqueue", "immediate"]) {
    const request = workflowHandoff(runtime, "session-send", { prompt: "Keep my desktop draft", mode });
    await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "send not accepted");
    const count = runtime.session.workflowCalls.length;
    writeHandoff(runtime, request.path, request.payload);
    trigger(runtime, `${runtime.appSessionId}.session-send.json`);
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(runtime.session.workflowCalls.length, count);
    const call = runtime.session.workflowCalls.at(-1);
    assert.equal(call.method, "session.send");
    assert.equal(call.sessionId, runtime.copilotSessionId);
    assert.equal(call.mode, mode);
    assert.equal(call.prompt, "Keep my desktop draft");
    assert.equal(Object.hasOwn(call, "source"), false);
  }
  assert.deepEqual(runtime.session.closeCalls, []);
});

test("native send receipts survive long disconnects without replaying messages", {
  concurrency: false,
}, async (t) => {
  let clock = originalDateNow();
  Date.now = () => clock;
  t.after(() => { Date.now = originalDateNow; });
  for (const mode of ["enqueue", "immediate"]) {
    const runtime = await createRuntime(t);
    await workflowReady(runtime);
    const request = workflowHandoff(runtime, "session-send", { prompt: "Send once", mode });
    await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "send not accepted");
    const applied = receipt(runtime, request.operationId);

    clock += 6 * 60 * 60 * 1_000;
    runtime.intervalCallback();
    await waitFor(
      () => readSnapshot(runtime).workflow?.observedAtMilliseconds === clock,
      "workflow did not refresh after reconnect"
    );
    await workflowReady(runtime);
    assert.deepEqual(receipt(runtime, request.operationId), applied);

    writeHandoff(runtime, request.path, request.payload);
    trigger(runtime, `${runtime.appSessionId}.session-send.json`);
    await waitFor(() => !realExistsSync(request.path), "replayed handoff was not acknowledged");
    assert.deepEqual(receipt(runtime, request.operationId), applied);
    assert.equal(runtime.session.workflowCalls.filter((call) => call.method === "session.send").length, 1);

    runtime.session.sessionId = uuid();
    await runtime.session.emit("session.start", { sessionId: runtime.session.sessionId });
    assert.equal(receipt(runtime, request.operationId), undefined);
    writeHandoff(runtime, request.path, request.payload);
    trigger(runtime, `${runtime.appSessionId}.session-send.json`);
    await waitFor(() => !realExistsSync(request.path), "old-conversation handoff was not discarded");
    assert.equal(runtime.session.workflowCalls.filter((call) => call.method === "session.send").length, 1);
  }
});

test("screenshots are captured as blobs for the exact conversation and cannot replay", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.modelListHandler = async () => ({ list: [{
      id: "gpt-5.6-sol", capabilities: {
        supports: { vision: true },
        limits: { vision: { max_prompt_images: 4, max_prompt_image_size: 2097152,
          supported_media_types: ["image/png", "image/jpeg"] } },
      },
    }] });
  });
  await workflowReady(runtime);
  const id = uuid();
  const bytes = Buffer.from("fixture image bytes");
  const directory = join(runtime.sessions, "attachments-v1");
  realMkdirSync(directory);
  const fields = operationFields(runtime, "session-send");
  const metadata = {
    id, sessionId: runtime.appSessionId, conversationEpoch: fields.conversationEpoch,
    mimeType: "image/png", byteCount: bytes.length, expiresAtMilliseconds: Date.now() + 60000,
  };
  realWriteFileSync(join(directory, `${id}.image`), bytes);
  realWriteFileSync(join(directory, `${id}.json`), JSON.stringify({
    attachment: metadata, sha256: createHash("sha256").update(bytes).digest("hex"),
  }));
  const request = workflowHandoff(runtime, "session-send", {
    prompt: "Inspect this screenshot", mode: "enqueue", attachmentIds: [id],
  }, fields);
  trigger(runtime, `${runtime.appSessionId}.session-send.json`);
  await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "attachment not delivered");
  const sends = runtime.session.workflowCalls.filter((call) => call.method === "session.send");
  assert.equal(sends.length, 1);
  assert.equal(sends[0].sessionId, runtime.copilotSessionId);
  assert.equal(sends[0].attachments[0].data, bytes.toString("base64"));
  assert.equal(sends[0].attachments[0].type, "blob");
  realRmSync(directory, { recursive: true });
  writeHandoff(runtime, request.path, request.payload);
  trigger(runtime, `${runtime.appSessionId}.session-send.json`);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.session.workflowCalls.filter((call) => call.method === "session.send").length, 1);
});

test("missing images, foreign epochs, and unsupported models reject the whole prompt", {
  concurrency: false,
}, async (t) => {
  for (const scenario of ["missing", "foreign", "model"]) {
    const runtime = await createRuntime(t, (session) => {
      session.modelListHandler = async () => ({ list: [{
        id: "gpt-5.6-sol", capabilities: {
          supports: { vision: scenario !== "model" },
          limits: { vision: { max_prompt_images: 4, max_prompt_image_size: 2097152,
            supported_media_types: ["image/png"] } },
        },
      }] });
    });
    await workflowReady(runtime);
    const id = uuid(), directory = join(runtime.sessions, "attachments-v1");
    realMkdirSync(directory);
    if (scenario === "foreign") {
      realWriteFileSync(join(directory, `${id}.json`), JSON.stringify({
        attachment: { id, sessionId: runtime.appSessionId, conversationEpoch: "other" },
      }));
    } else if (scenario === "model") {
      const bytes = Buffer.from("fixture image bytes");
      const fields = operationFields(runtime, "session-send");
      realWriteFileSync(join(directory, `${id}.image`), bytes);
      realWriteFileSync(join(directory, `${id}.json`), JSON.stringify({
        attachment: {
          id, sessionId: runtime.appSessionId, conversationEpoch: fields.conversationEpoch,
          mimeType: "image/png", byteCount: bytes.length, expiresAtMilliseconds: Date.now() + 60000,
        },
        sha256: createHash("sha256").update(bytes).digest("hex"),
      }));
    }
    const request = workflowHandoff(runtime, "session-send", {
      prompt: "Must never send text alone", mode: "immediate", attachmentIds: [id],
    });
    await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", scenario);
    assert.equal(runtime.session.workflowCalls.some((call) => call.method === "session.send"), false);
  }
});

test("JSON and Markdown file attachments are delivered on non-vision models and reject invalid text", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.modelListHandler = async () => ({ list: [{
      id: "gpt-5.6-sol", capabilities: {
        supports: { vision: false },
      },
    }] });
  });
  await workflowReady(runtime);
  assert.equal(readSnapshot(runtime).workflow.capabilities.includes("file-attachments-v1"), true);

  const directory = join(runtime.sessions, "attachments-v1");
  realMkdirSync(directory);
  const fields = operationFields(runtime, "session-send");

  const jsonId = uuid();
  const jsonBytes = Buffer.from('{"service":"copilot-projects","enabled":true}\n', "utf8");
  realWriteFileSync(join(directory, `${jsonId}.image`), jsonBytes);
  realWriteFileSync(join(directory, `${jsonId}.json`), JSON.stringify({
    attachment: {
      id: jsonId, sessionId: runtime.appSessionId, conversationEpoch: fields.conversationEpoch,
      mimeType: "application/json", displayName: "settings.json",
      byteCount: jsonBytes.length, expiresAtMilliseconds: Date.now() + 60000,
    },
    sha256: createHash("sha256").update(jsonBytes).digest("hex"),
  }));

  const mdId = uuid();
  const mdBytes = Buffer.from("# Release Notes\n\n- Added JSON and Markdown file attachments\n", "utf8");
  realWriteFileSync(join(directory, `${mdId}.image`), mdBytes);
  realWriteFileSync(join(directory, `${mdId}.json`), JSON.stringify({
    attachment: {
      id: mdId, sessionId: runtime.appSessionId, conversationEpoch: fields.conversationEpoch,
      mimeType: "text/markdown", displayName: "NOTES.md",
      byteCount: mdBytes.length, expiresAtMilliseconds: Date.now() + 60000,
    },
    sha256: createHash("sha256").update(mdBytes).digest("hex"),
  }));

  const request = workflowHandoff(runtime, "session-send", {
    prompt: "Summarize these attached files", mode: "enqueue", attachmentIds: [jsonId, mdId],
  }, fields);
  await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "text attachments not delivered");
  const sends = runtime.session.workflowCalls.filter((call) => call.method === "session.send");
  assert.equal(sends.length, 1);
  assert.deepEqual(sends[0].attachments, [
    {
      type: "blob",
      data: jsonBytes.toString("base64"),
      mimeType: "application/json",
      displayName: "settings.json",
    },
    {
      type: "blob",
      data: mdBytes.toString("base64"),
      mimeType: "text/markdown",
      displayName: "NOTES.md",
    },
  ]);

  // Closing </attachment> tag or binary NUL in text attachment is rejected before session.send.
  for (const badPayload of [
    Buffer.from("breakout </attachment> tag", "utf8"),
    Buffer.from("binary\0null", "utf8"),
  ]) {
    const badFields = operationFields(runtime, "session-send");
    const badId = uuid();
    realWriteFileSync(join(directory, `${badId}.image`), badPayload);
    realWriteFileSync(join(directory, `${badId}.json`), JSON.stringify({
      attachment: {
        id: badId, sessionId: runtime.appSessionId, conversationEpoch: badFields.conversationEpoch,
        mimeType: "text/markdown", displayName: "bad.md",
        byteCount: badPayload.length, expiresAtMilliseconds: Date.now() + 60000,
      },
      sha256: createHash("sha256").update(badPayload).digest("hex"),
    }));
    const badRequest = workflowHandoff(runtime, "session-send", {
      prompt: "Must reject bad text attachment", mode: "enqueue", attachmentIds: [badId],
    }, badFields);
    await waitFor(() => receipt(runtime, badRequest.operationId)?.state === "rejected", "bad text attachment not rejected");
  }
  assert.equal(runtime.session.workflowCalls.filter((call) => call.method === "session.send").length, 1);
});

test("native stop is independent of an unresolved send and never closes the terminal", {
  concurrency: false,
}, async (t) => {
  let completeSend;
  const runtime = await createRuntime(t, (session) => {
    session.sendHandler = () => new Promise((resolve) => { completeSend = resolve; });
  });
  await workflowReady(runtime);
  const send = workflowHandoff(runtime, "session-send", { prompt: "work", mode: "enqueue" });
  await waitFor(() => completeSend, "send not invoked");
  const stop = workflowHandoff(runtime, "session-abort", {});
  await waitFor(() => receipt(runtime, stop.operationId)?.state === "applied", "stop blocked behind send");
  assert.deepEqual(runtime.session.closeCalls, []);
  completeSend({ messageId: "accepted-send" });
  await waitFor(() => receipt(runtime, send.operationId)?.state === "applied", "send outcome missing");
});

test("queue actions find a queued prompt by its messageId and report one that has left the queue", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const { capabilities } = await workflowReady(runtime);
  assert.ok(capabilities.includes("session-queue-send-now"));
  assert.ok(capabilities.includes("session-queue-remove"));
  const queued = (id, messageId) => ({ id, messageId, kind: "message", displayText: `prompt ${id}` });
  let items = [queued("4", "message-a"), queued("5", "message-b"), queued("6", "message-c")];
  // The read of the queue that follows an action fails once, as a slow one would.
  let failNextRead = false;
  runtime.session.pendingItemsHandler = async () => {
    if (failNextRead) {
      failNextRead = false;
      throw new Error("queue read failed");
    }
    return { items, steeringMessages: [], inFlightSteeringCount: 0 };
  };
  const leaveQueue = async ({ id }) => {
    items = items.filter((item) => item.id !== id);
    failNextRead = true;
    return { steered: true, removed: true };
  };
  runtime.session.queueActionHandler = leaveQueue;
  const published = async () => {
    await runtime.session.emit("pending_messages.modified", {});
    const listed = () => (readSnapshot(runtime).workflow.pendingMessages ?? []).map((entry) => entry.messageId);
    await waitFor(() => listed().join() === items.map((item) => item.messageId).join(), "queue was not published");
  };
  await published();
  // A park check is refused while prompts are queued, and the log says how many.
  const refusalsOf = captureRefusals(t);
  const park = workflowHandoff(runtime, "session-park-check", {});
  await waitFor(() => refusalsOf(park)[0], "park check not refused over queued prompts");
  assert.deepEqual([refusalsOf(park)[0].schedules, refusalsOf(park)[0].pendingMessages], [0, 3]);
  const act = async (kind, messageId) => {
    const request = workflowHandoff(runtime, kind, { messageId });
    const answered = () => ["applied", "rejected"].includes(receipt(runtime, request.operationId)?.state);
    await waitFor(answered, `${kind} was not answered`);
    const { state, errorCode } = receipt(runtime, request.operationId);
    if (state === "applied") {
      // The snapshot that first says so no longer lists the prompt, though the next read failed.
      const first = runtime.activityWrites.find((snapshot) => snapshot.operationReceipts
        .some((entry) => entry.operationId === request.operationId && entry.state === state));
      assert.deepEqual((first.workflow.pendingMessages ?? []).map((entry) => entry.messageId),
        items.map((item) => item.messageId), kind);
    }
    return errorCode ? `${state} ${errorCode}` : state;
  };
  assert.equal(await act("session-queue-send-now", "message-b"), "applied");
  assert.equal(await act("session-queue-remove", "message-a"), "applied");
  assert.deepEqual(runtime.session.workflowCalls, [
    { method: "session.queue.sendNow", sessionId: runtime.copilotSessionId, id: "5" },
    { method: "session.queue.removeAt", sessionId: runtime.copilotSessionId, id: "4" },
  ]);
  items = [queued("4", "message-a"), queued("5", "message-b")];
  await published();
  // Copilot's own queue id never stands in for a messageId, and a prompt that
  // has left the queue is answered without a request.
  assert.equal(await act("session-queue-remove", "4"), "rejected not-queued");
  assert.equal(await act("session-queue-send-now", "message-gone"), "rejected not-queued");
  assert.equal(runtime.session.workflowCalls.length, 2);
  // Copilot's answer when a turn takes the prompt after the read.
  runtime.session.queueActionHandler = async () => {
    throw Object.assign(new Error("unknown queue item id '5'"), { code: -32602, data: { code: "unknown_id" } });
  };
  assert.equal(await act("session-queue-send-now", "message-b"), "rejected not-queued");
  assert.equal(await act("session-queue-remove", "message-a"), "rejected not-queued");
  // Send now makes a steer, so it is refused as a send is while Copilot waits
  // on a question. Taking a prompt back is not.
  runtime.session.queueActionHandler = leaveQueue;
  await runtime.session.emit("permission.requested", { requestId: "permission-1" });
  assert.equal(await act("session-queue-send-now", "message-b"), "rejected target-unavailable");
  assert.equal(await act("session-queue-remove", "message-b"), "applied");
});

test("a prompt queued as part of a batch is neither sent now nor taken back on its own", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  // What Copilot CLI 1.0.113 lists for two prompts sent together: two rows, one queue id.
  runtime.session.pendingItemsHandler = async () => ({
    items: ["batch-a", "batch-b"].map((messageId) => ({ id: "2", messageId, kind: "message", displayText: messageId })),
    steeringMessages: [], inFlightSteeringCount: 0,
  });
  for (const [kind, messageId] of [["session-queue-remove", "batch-a"], ["session-queue-send-now", "batch-b"]]) {
    const request = workflowHandoff(runtime, kind, { messageId });
    await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", `${kind} was not refused`);
    assert.equal(receipt(runtime, request.operationId).errorCode, undefined);
  }
  assert.deepEqual(runtime.session.workflowCalls, []);
});

// Hands the tracker an action and answers how it ended, with the error code when there is one.
async function workflowAnswer(runtime, kind, action) {
  const request = workflowHandoff(runtime, kind, action);
  const terminal = () => ["applied", "rejected", "indeterminate"].includes(receipt(runtime, request.operationId)?.state);
  await waitFor(terminal, `${kind} was not answered`);
  const { state, errorCode } = receipt(runtime, request.operationId);
  return errorCode ? `${state} ${errorCode}` : state;
}

test("a rename sets the session's name whatever Copilot is doing, and a bad name never reaches it", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  assert.ok((await workflowReady(runtime)).capabilities.includes("session-rename"));
  const answer = (kind, action) => workflowAnswer(runtime, kind, action);
  // Copilot is sent the name that was checked: the trimmed one.
  assert.equal(await answer("session-rename", { name: "  New name \n" }), "applied");
  // Copilot takes a name while it waits on a permission, where a send is refused.
  await runtime.session.emit("permission.requested", { requestId: "permission-1" });
  await waitFor(() => readSnapshot(runtime).workflow.sendReady === false, "the permission was not published");
  assert.equal(await answer("session-rename", { name: "a".repeat(100) }), "applied");
  const renames = ["New name", "a".repeat(100)].map((name) => ({
    method: "session.name.set", sessionId: runtime.copilotSessionId, name,
  }));
  assert.deepEqual(runtime.session.workflowCalls, renames);
  // Copilot's answer to a name it refuses reads like any other failure, so one is never sent to it.
  for (const name of ["", "   ", "a".repeat(101), 'say "hi"', "one\ntwo", "tab\there", "del\u007f", 42, undefined]) {
    assert.equal(await answer("session-rename", { name }), "rejected target-unavailable", JSON.stringify(name));
  }
  assert.equal(await answer("session-rename", { name: "New name", prompt: "text" }), "rejected target-unavailable");
  // No other action may carry a name.
  assert.equal(await answer("session-abort", { name: "New name" }), "rejected target-unavailable");
  assert.deepEqual(runtime.session.workflowCalls, renames);
});

test("a runtime without the rename request refuses a rename and stops offering it", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.nameSetHandler = async () => { throw Object.assign(new Error("method not found"), { code: -32601 }); };
  });
  await workflowReady(runtime);
  const request = workflowHandoff(runtime, "session-rename", { name: "New name" });
  await waitFor(() => receipt(runtime, request.operationId)?.state === "rejected", "unsupported rename not rejected");
  assert.equal(receipt(runtime, request.operationId).errorCode, "unsupported-runtime");
  const { capabilities } = await workflowReady(runtime);
  assert.equal(capabilities.includes("session-rename"), false);
  assert.ok(capabilities.includes("session-abort"));
});

test("an autopilot switch queues Copilot's /autopilot while Copilot works, with on or off only when asked", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  assert.ok((await workflowReady(runtime)).capabilities.includes("session-autopilot"));
  const answer = (action, kind = "session-autopilot") => workflowAnswer(runtime, kind, action);
  // A running turn refuses a restart. The switch waits its turn in Copilot's own queue.
  runtime.session.processing = true;
  assert.equal(await answer({}, "session-restart"), "rejected target-unavailable");
  for (const action of [{}, { autopilot: true }, { autopilot: false }]) {
    assert.equal(await answer(action), "applied", JSON.stringify(action));
  }
  const commands = ["/autopilot", "/autopilot on", "/autopilot off"].map((command) => ({
    method: "session.commands.enqueue", sessionId: runtime.copilotSessionId, command,
  }));
  assert.deepEqual(runtime.session.workflowCalls, commands);
  // On or off is all it says, and no other action may say either.
  for (const action of [{ autopilot: "on" }, { autopilot: 1 }, { prompt: "an objective" }]) {
    assert.equal(await answer(action), "rejected target-unavailable", JSON.stringify(action));
  }
  assert.equal(await answer({ autopilot: true }, "session-abort"), "rejected target-unavailable");
  assert.deepEqual(runtime.session.workflowCalls, commands);
  // Copilot queues no commands for a session that is not local.
  runtime.session.enqueueHandler = async () => ({ queued: false });
  assert.equal(await answer({}), "rejected");
});

const sideQuestion = "session-side-question";
const sideAnswerFile = (runtime) => join(runtime.sessions, `${runtime.appSessionId}.side-answer.json`);
const sideAnswer = (runtime) => JSON.parse(realReadFileSync(sideAnswerFile(runtime), "utf8"));

test("a side question is one question to Copilot that leaves the conversation alone, and its answer is filed with the request", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  assert.ok((await workflowReady(runtime)).capabilities.includes(sideQuestion));
  const before = Date.now();
  const idle = workflowHandoff(runtime, sideQuestion, { prompt: "Are we done?" });
  await waitFor(() => receipt(runtime, idle.operationId)?.state === "applied", "side question not answered");
  // Copilot is asked once, and nothing is sent to the conversation or queued for it.
  assert.deepEqual(runtime.session.workflowCalls, [{
    method: "session.ui.ephemeralQuery", sessionId: runtime.copilotSessionId, question: "Are we done?",
  }]);
  assert.deepEqual(runtime.session.closeCalls, []);
  const { askedAt, ...filed } = sideAnswer(runtime);
  assert.deepEqual(filed, {
    operationId: idle.operationId, copilotSessionId: runtime.copilotSessionId,
    question: "Are we done?", answer: "Answer to: Are we done?",
  });
  assert.ok(Date.parse(askedAt) >= before && Date.parse(askedAt) <= Date.now(), askedAt);
  assert.equal(fs.statSync(sideAnswerFile(runtime)).mode & 0o777, 0o600);
  assert.equal(realExistsSync(idle.path), false);

  // A question is answered while a turn runs, and while that turn waits on a form.
  for (const [event, data] of [
    ["user.message", { content: "Work on it" }], ["elicitation.requested", pendingURLQuestion("open")],
  ]) {
    await runtime.session.emit(event, data);
    const request = workflowHandoff(runtime, sideQuestion, { prompt: "What now?" });
    await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "side question not answered");
    assert.equal(sideAnswer(runtime).operationId, request.operationId);
  }
});

test("an empty side question never reaches Copilot", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  // An empty question costs model calls and gets no answer.
  for (const prompt of ["", " \n\t", undefined, 42]) {
    assert.equal(
      await workflowAnswer(runtime, sideQuestion, { prompt }), "rejected target-unavailable", JSON.stringify(prompt)
    );
  }
  assert.deepEqual(runtime.session.workflowCalls, []);
  assert.equal(realExistsSync(sideAnswerFile(runtime)), false);
});

test("a side question that Copilot ends or cannot answer is refused with its reason and files no answer", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  const fail = (code = -32603) => { throw Object.assign(new Error("the request failed"), { code }); };
  const answer = (handler) => {
    runtime.session.sideQuestionHandler = handler;
    return workflowAnswer(runtime, sideQuestion, { prompt: "Are we done?" });
  };
  // A question that a newer one replaced fails as any other does: every failure carries one error code.
  assert.equal(await answer(async () => fail()), "rejected no-answer");
  // An answer with nothing in it is no answer.
  for (const result of [{ answer: "" }, { answer: " \n" }, {}, null]) {
    assert.equal(await answer(async () => result), "rejected no-answer", JSON.stringify(result));
  }
  assert.equal(realExistsSync(sideAnswerFile(runtime)), false);
  // A Copilot without the question stops offering it.
  assert.equal(await answer(async () => fail(-32601)), "rejected unsupported-runtime");
  const { capabilities } = await workflowReady(runtime);
  assert.equal(capabilities.includes(sideQuestion), false);
  assert.ok(capabilities.includes("session-abort"));
});

test("a side question has 120 seconds, and an answer that comes after them is not filed", {
  concurrency: false,
}, async (t) => {
  let finish;
  const runtime = await createRuntime(t, (session) => {
    session.sideQuestionHandler = () => new Promise((resolve) => { finish = resolve; });
  });
  await workflowReady(runtime);
  const setTimeout = globalThis.setTimeout;
  globalThis.setTimeout = (callback, delay, ...args) =>
    setTimeout(callback, delay === 120_000 ? 5 : delay, ...args);
  t.after(() => { globalThis.setTimeout = setTimeout; });
  const request = workflowHandoff(runtime, sideQuestion, { prompt: "Are we done?" });
  await waitFor(() => receipt(runtime, request.operationId)?.state === "indeterminate", "the limit was not reported");
  assert.equal(receipt(runtime, request.operationId).errorCode, "receipt-timeout");
  finish({ answer: "Late" });
  await settled();
  await settled();
  // The receipt is the one the limit left.
  const { state, errorCode } = receipt(runtime, request.operationId);
  assert.deepEqual([state, errorCode], ["indeterminate", "receipt-timeout"]);
  assert.equal(realExistsSync(sideAnswerFile(runtime)), false);
});

test("a side question's answer is not filed by a tracker that another has displaced from the session's files", {
  concurrency: false,
}, async (t) => {
  let finish;
  const runtime = await createRuntime(t, (session) => {
    session.sideQuestionHandler = () => new Promise((resolve) => { finish = resolve; });
  });
  await workflowReady(runtime);
  const request = workflowHandoff(runtime, sideQuestion, { prompt: "Are we done?" });
  await waitFor(() => receipt(runtime, request.operationId)?.state === "accepted", "the question was not taken");
  // Another process takes the session's files while Copilot answers.
  realWriteFileSync(runtime.ownerPath, JSON.stringify({ copilotSessionId: runtime.copilotSessionId, pid: 1 }));
  finish({ answer: "Late" });
  await settled();
  await settled();
  assert.equal(realExistsSync(sideAnswerFile(runtime)), false);
});

test("the snapshot carries Copilot's mode from its metadata and its change event, while the tracker can see Copilot", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    const metadata = session.metadataHandler;
    session.currentMode = "autopilot";
    session.metadataHandler = async (params) => ({ ...await metadata(params), currentMode: session.currentMode });
  });
  await waitFor(() => readSnapshot(runtime).mode === "autopilot", "the mode at start was not published");
  // Copilot announces a change, and the snapshot has it before the next poll.
  runtime.session.currentMode = "interactive";
  await runtime.session.emit("session.mode_changed", { previousMode: "autopilot", newMode: "interactive" });
  assert.equal(readSnapshot(runtime).mode, "interactive");
  // A sub-agent's change is not the session's.
  await runtime.session.emit(
    "session.mode_changed", { previousMode: "interactive", newMode: "autopilot" }, { agentId: "agent-1" }
  );
  assert.equal(readSnapshot(runtime).mode, "interactive");
  // A poll finds a change that no event announced.
  runtime.session.currentMode = "plan";
  await heartbeat(runtime);
  await waitFor(() => readSnapshot(runtime).mode === "plan", "the polled mode was not published");
  // A read sent before a change and answered after its event does not put the old mode back.
  const answer = runtime.session.metadataHandler;
  const held = [];
  runtime.session.metadataHandler = async (params) => {
    const before = await answer(params);
    await new Promise((resolve) => held.push(resolve));
    return before;
  };
  runtime.intervalCallback();
  await waitFor(() => held.length > 0, "the read was not sent");
  runtime.session.metadataHandler = answer;
  runtime.session.currentMode = "autopilot";
  await runtime.session.emit("session.mode_changed", { previousMode: "plan", newMode: "autopilot" });
  held.forEach((release) => release());
  await settled();
  assert.equal(readSnapshot(runtime).mode, "autopilot");
  // A read sent after the event is applied.
  runtime.session.currentMode = "interactive";
  await heartbeat(runtime);
  await waitFor(() => readSnapshot(runtime).mode === "interactive", "a later poll's mode was not published");
  // A tracker that has lost Copilot cannot see the mode, and reports none.
  runtime.session.metadataHandler = async () => { throw new Error("Connection is closed."); };
  await heartbeat(runtime);
  await waitFor(
    () => readSnapshot(runtime).error?.includes("Connection is closed"), "the disconnect was not published"
  );
  assert.equal(readSnapshot(runtime).mode, undefined);
});

test("native sends are fenced by permissions and budget decisions", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  await runtime.session.emit("permission.requested", { requestId: "permission-1" });
  const permission = workflowHandoff(runtime, "session-send", { prompt: "continue", mode: "immediate" });
  await waitFor(() => receipt(runtime, permission.operationId)?.state === "rejected", "permission fence missing");
  await runtime.session.emit("permission.completed", { requestId: "permission-1" });
  await runtime.session.emit("session_limits_exhausted.requested", {
    requestId: "budget-1", usedAiCredits: 32, maxAiCredits: 30,
  });
  const budget = workflowHandoff(runtime, "session-send", { prompt: "continue", mode: "enqueue" });
  await waitFor(() => receipt(runtime, budget.operationId)?.state === "rejected", "budget fence missing");
  assert.equal(runtime.session.workflowCalls.filter((call) => call.method === "session.send").length, 0);
});

test("native actions after rotation never use the SDK's stale join-time session", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  const old = operationFields(runtime, "session-send");
  const next = uuid();
  runtime.session.foregroundSessionId = next;
  await runtime.session.emit("session.start", { sessionId: next });
  await workflowReady(runtime);
  const action = workflowHandoff(runtime, "session-send", { prompt: "new conversation", mode: "enqueue" });
  await waitFor(() => receipt(runtime, action.operationId)?.state === "applied", "rotated send missing");
  assert.equal(runtime.session.workflowCalls.at(-1).sessionId, next);
  const count = runtime.session.workflowCalls.length;
  workflowHandoff(runtime, "session-send", { prompt: "old conversation", mode: "enqueue" }, old);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.session.workflowCalls.length, count);
});

test("old runtime and missing budget metadata never advertise unsupported controls", {
  concurrency: false,
}, async (t) => {
  // Another protocol, another major version, and no version to read.
  for (const status of [
    { version: "1.0.112", protocolVersion: 3 },
    { version: "2.0.0", protocolVersion: 4 },
    { protocolVersion: 4 },
  ]) {
    const old = await createRuntime(t, (session) => {
      session.statusHandler = async () => status;
    });
    await waitFor(() => readSnapshot(old).workflow?.error, "missing unsupported state");
    assert.deepEqual(readSnapshot(old).workflow.capabilities, []);
  }
  const current = await createRuntime(t, (session) => {
    session.metadataHandler = async ({ sessionId }) => ({ sessionId, isRemote: false });
  });
  await workflowReady(current);
  assert.equal(readSnapshot(current).workflow.capabilities.includes("set-session-budget"), false);
});

test("unknown native outcomes are not replayed and missing methods disable only their action", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.sendHandler = async () => { throw new Error("reply lost"); };
  });
  await workflowReady(runtime);
  const request = workflowHandoff(runtime, "session-send", { prompt: "once", mode: "enqueue" });
  await waitFor(() => receipt(runtime, request.operationId)?.state === "indeterminate", "unknown not preserved");
  writeHandoff(runtime, request.path, request.payload);
  trigger(runtime, `${runtime.appSessionId}.session-send.json`);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.session.workflowCalls.filter((call) => call.method === "session.send").length, 1);
  runtime.session.sendHandler = async () => {
    throw Object.assign(new Error("method not found"), { code: -32601 });
  };
  const absent = workflowHandoff(runtime, "session-send", { prompt: "not supported", mode: "enqueue" });
  await waitFor(() => receipt(runtime, absent.operationId)?.state === "rejected", "missing method not rejected");
  assert.equal(readSnapshot(runtime).workflow.capabilities.includes("session-send"), false);
  assert.equal(readSnapshot(runtime).workflow.capabilities.includes("session-abort"), true);
});

test("budget changes read back the exact limit and answers use the current pending id", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  const invalid = workflowHandoff(runtime, "set-session-budget", { maxAiCredits: 1 });
  await waitFor(() => receipt(runtime, invalid.operationId)?.state === "rejected", "invalid minimum accepted");
  const set = workflowHandoff(runtime, "set-session-budget", { maxAiCredits: 30 });
  await waitFor(() => receipt(runtime, set.operationId)?.state === "applied", "budget change not verified");
  assert.deepEqual(runtime.session.sessionLimits, { maxAiCredits: 30 });
  await runtime.session.emit("session_limits_exhausted.requested", {
    requestId: "budget-current", usedAiCredits: 31, maxAiCredits: 30,
  });
  const stale = workflowHandoff(runtime, "answer-session-budget", { requestId: "budget-old", additionalAiCredits: 10 });
  await waitFor(() => receipt(runtime, stale.operationId)?.state === "rejected", "stale decision accepted");
  const answer = workflowHandoff(runtime, "answer-session-budget", { requestId: "budget-current", additionalAiCredits: 10 });
  await waitFor(() => receipt(runtime, answer.operationId)?.state === "applied", "budget decision missing");
  const call = runtime.session.workflowCalls.find((entry) =>
    entry.method === "session.ui.handlePendingSessionLimitsExhausted"
  );
  assert.deepEqual(call.response, { action: "add", additionalAiCredits: 10 });
  const unset = workflowHandoff(runtime, "set-session-budget", { maxAiCredits: null });
  await waitFor(() => receipt(runtime, unset.operationId)?.state === "applied", "budget removal missing");
  assert.equal(runtime.session.sessionLimits, null);
});

test("usage uses accumulated runtime totals without summing child or ephemeral usage", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  await runtime.session.emit("assistant.usage", { cost: 90, inputTokens: 100 }, { agentId: uuid() });
  await runtime.session.emit("session.usage_info", { currentTokens: 400, tokenLimit: 1000 });
  assert.equal(readSnapshot(runtime).workflow.totalAiCredits, 2);
  assert.equal(readSnapshot(runtime).workflow.contextTokens, 400);
  runtime.session.usageHandler = async () => { throw new Error("usage unavailable"); };
  await runtime.session.emit("session.usage_checkpoint", { totalNanoAiu: 9e9 });
  await waitFor(() => readSnapshot(runtime).workflow.totalAiCredits === null, "usage failure fabricated a total");
});

test("completed tasks preserve transcripts without diff capture", {
  concurrency: false,
}, async (t) => {
  let diffCalls = 0;
  const runtime = await createRuntime(t, (session) => {
    session.diffHandler = async () => { diffCalls += 1; return null; };
  });
  await workflowReady(runtime);
  const transcript = join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
  for (const status of ["finished", "blocked", "stopped"]) {
    const turnId = uuid();
    await runtime.session.emit("user.message", { content: status }, { id: turnId });
    await runtime.session.emit("assistant.turn_start");
    await runtime.session.emit("tool.execution_start", {
      toolCallId: turnId, toolName: "bash", arguments: { command: "npm test" },
    });
    await runtime.session.emit("tool.execution_complete", {
      toolCallId: turnId, success: true, result: { contents: [{ type: "shell_exit", exitCode: 0 }] },
    });
    await runtime.session.emit("assistant.message", { messageId: turnId, content: `Response: ${status}` });
    await runtime.session.emit("session.task_complete", { summary: status, success: status !== "blocked" });
    await runtime.session.emit("session.idle", { aborted: status === "stopped" });
    await waitFor(() => readMergedTranscript(transcript).turns
      .find((turn) => turn.id === turnId)?.endedAt, "completed turn missing");
    const saved = readMergedTranscript(transcript);
    assert.ok(saved.turns.find((turn) => turn.id === turnId).assistantMessages
      .some((message) => message.content === `Response: ${status}`));
    assert.equal(diffCalls, 0);
  }
});

test("live deltas are replaced by final messages without duplicate transcript text", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("user.message", { content: "stream" });
  await runtime.session.emit("assistant.message_delta", { messageId: "stream-1", deltaContent: "par" });
  await runtime.session.emit("assistant.message_delta", { messageId: "stream-1", deltaContent: "tial" });
  await runtime.session.emit("assistant.message", { messageId: "stream-1", content: "complete" });
  await runtime.session.emit("session.idle");
  const path = join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
  await waitFor(() => readMergedTranscript(path).turns.length, "transcript missing");
  const messages = readMergedTranscript(path).turns.at(-1).assistantMessages;
  assert.deepEqual(messages.map((message) => message.content), ["complete"]);
});

test("live transcripts omit blank assistant messages without dropping tools", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("user.message", { content: "review" });
  await runtime.session.emit("assistant.turn_start");
  await runtime.session.emit("assistant.message", { messageId: "reply", content: "Review complete." });
  const blanks = ["", "", " ", "\t", "\n", "\r\n", " \t\n "];
  for (const [index, content] of blanks.entries()) {
    const toolCallId = `tool-${index}`;
    await runtime.session.emit("assistant.message", {
      messageId: `blank-${index}`, content, toolRequests: [{ toolCallId }],
    });
    await runtime.session.emit("tool.execution_start", { toolCallId, toolName: "view" });
    await runtime.session.emit("tool.execution_complete", { toolCallId, success: true });
  }
  const path = join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
  const turn = await waitFor(() => {
    const turn = readMergedTranscript(path).turns.at(-1);
    return turn?.tools.length === blanks.length && turn.tools.every((tool) => tool.success) && turn;
  }, "tool-only messages did not reach the live transcript");
  assert.equal(turn.endedAt, null);
  assert.deepEqual(turn.assistantMessages.map(({ id, content }) => ({ id, content })), [
    { id: "reply", content: "Review complete." },
  ]);
  await runtime.session.emit("session.idle");
  const completed = await waitFor(() => {
    const turn = readMergedTranscript(path).turns.at(-1);
    return turn?.endedAt && turn;
  }, "completed transcript missing");
  assert.deepEqual(completed.assistantMessages, turn.assistantMessages);
  assert.deepEqual(completed.tools, turn.tools);
});

test("blank live deltas preserve whitespace and identity when text arrives", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("user.message", { content: "stream" });
  await runtime.session.emit("assistant.turn_start");
  await runtime.session.emit("assistant.message_delta", { messageId: "stream", deltaContent: " \n" });
  await runtime.session.emit("tool.execution_start", { toolCallId: "marker", toolName: "view" });
  const path = join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
  const readTurn = () => readMergedTranscript(path).turns.at(-1);
  await waitFor(() => readTurn()?.tools.length === 1, "live transcript not published");
  assert.deepEqual(readTurn().assistantMessages, []);

  await runtime.session.emit("assistant.message_delta", { messageId: "stream", deltaContent: "Reply" });
  await waitFor(() => readTurn().assistantMessages.some((message) => message.content === " \nReply"),
    "leading whitespace or streamed text was lost", 4_000);
  const finalContent = " \nReply complete.\n";
  await runtime.session.emit("assistant.message", { messageId: "stream", content: finalContent });
  await waitFor(() => readTurn().assistantMessages.some((message) => message.content === finalContent),
    "final text did not replace streamed text");
  assert.deepEqual(readTurn().assistantMessages.map(({ id, content }) => ({ id, content })), [
    { id: "stream", content: finalContent },
  ]);

  await runtime.session.emit("assistant.message_delta", { messageId: "discarded", deltaContent: "partial" });
  await waitFor(() => readTurn().assistantMessages.some((message) => message.id === "discarded"),
    "partial text missing", 4_000);
  await runtime.session.emit("assistant.message", { messageId: "discarded", content: "" });
  await waitFor(() => !readTurn().assistantMessages.some((message) => message.id === "discarded"),
    "empty final message left a stale partial or blank bubble");
});

const MAX_RECENTLY_DROPPED_BYTES = 256 * 1024;

function transcriptFile(runtime) {
  return join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
}

function readTranscript(runtime) {
  try {
    return readMergedTranscript(transcriptFile(runtime));
  } catch {
    return null;
  }
}

function liveTranscriptFile(path) {
  return path.replace(/\.transcript\.json$/, ".transcript-live.json");
}

// The transcript as the host reads it: the sealed file plus the live file's
// in-progress turn when that file extends the sealed revision (or the
// previous one it names) and does not repeat a sealed turn.
function readMergedTranscript(path) {
  // The live file first, as the host reads it.
  let live = null;
  try {
    live = JSON.parse(realReadFileSync(liveTranscriptFile(path), "utf8"));
  } catch {}
  const sealed = JSON.parse(realReadFileSync(path, "utf8"));
  if (sealed.schemaVersion !== 4) return sealed;
  const turn = live?.turn;
  const accepted = live?.schemaVersion === 1
    && live.copilotSessionId === sealed.copilotSessionId
    && (live.baseRevision === sealed.revision || live.baseRevision === sealed.previousRevision)
    && typeof turn?.id === "string"
    && !sealed.turns.some((stored) => stored.id === turn.id);
  return accepted ? { ...sealed, turns: [...sealed.turns, turn] } : sealed;
}

// Completed root turns as SDK history: a human message and its idle each.
function humanHistory(prefix, contents, startMilliseconds = 1_700_000_000_000) {
  return contents.flatMap((content, index) => {
    const at = (offset) => new Date(startMilliseconds + index * 1_000 + offset).toISOString();
    return [
      { id: `${prefix}-${index}`, type: "user.message", timestamp: at(0),
        data: { source: null, content } },
      { id: `${prefix}-idle-${index}`, type: "session.idle", timestamp: at(500),
        data: { aborted: false } },
    ];
  });
}

function numbered(prefix, count, padding = "") {
  return Array.from({ length: count }, (_, index) => `${prefix} ${index}${padding}`);
}

test("count-cap evictions publish the ten most recently dropped turns", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.history = humanHistory("human", numbered("human", 215));
  });
  const snapshot = await waitFor(() => {
    const value = readTranscript(runtime);
    return value?.turns.length === 200 && value;
  }, "replayed transcript missing");
  assert.equal(snapshot.turns[0].id, "human-15");
  // Oldest eviction first, bounded to the ten most recent.
  assert.deepEqual(
    snapshot.droppedTurns.map((turn) => turn.id),
    Array.from({ length: 10 }, (_, index) => `human-${index + 5}`)
  );
  assert.deepEqual(snapshot.droppedTurns[0], {
    ...snapshot.droppedTurns[0], userContent: "human 5", kind: "foreground",
  });

  // A live turn that pushes another one out joins the buffer immediately.
  await runtime.session.emit("user.message", { content: "live" }, { id: "live" });
  await runtime.session.emit("session.idle", { aborted: false });
  const live = await waitFor(() => {
    const value = readTranscript(runtime);
    return value?.turns.at(-1)?.id === "live" && value?.turns.at(-1)?.endedAt && value;
  }, "live turn missing");
  assert.equal(live.turns.length, 200);
  assert.deepEqual(
    live.droppedTurns.map((turn) => turn.id),
    Array.from({ length: 10 }, (_, index) => `human-${index + 6}`)
  );
});

test("the dropped-turn buffer stays within its serialized byte bound", {
  concurrency: false,
}, async (t) => {
  const big = numbered("big", 10, ` ${"x".repeat(40_000)}`);
  const runtime = await createRuntime(t, (session) => {
    session.history = [
      ...humanHistory("big", big),
      ...humanHistory("small", numbered("small", 200), 1_700_100_000_000),
    ];
  });
  const snapshot = await waitFor(() => {
    const value = readTranscript(runtime);
    return value?.turns[0]?.id === "small-0" && value;
  }, "replayed transcript missing");
  const sizes = snapshot.droppedTurns.map((turn) => Buffer.byteLength(JSON.stringify(turn)));
  const total = sizes.reduce((sum, size) => sum + size, 0);
  assert.ok(total <= MAX_RECENTLY_DROPPED_BYTES, `buffer holds ${total} bytes`);
  // Every big turn has the same size, so exactly as many as fit survive, and
  // they are the most recent evictions.
  const fit = Math.floor(MAX_RECENTLY_DROPPED_BYTES / Math.max(...sizes));
  assert.ok(fit < 10, "fixture must exceed the byte bound before the count bound");
  assert.deepEqual(
    snapshot.droppedTurns.map((turn) => turn.id),
    Array.from({ length: fit }, (_, index) => `big-${10 - fit + index}`)
  );
});

test("superseded resume markers are not buffered as dropped turns", {
  concurrency: false,
}, async (t) => {
  const resumed = await createRuntime(t, (session) => {
    session.history = [
      ...humanHistory("human", numbered("human", 3)),
      { id: "resume-old", type: "session.resume",
        timestamp: new Date(1_700_000_010_000).toISOString(), data: {} },
      { id: "resume-latest", type: "session.resume",
        timestamp: new Date(1_700_000_011_000).toISOString(), data: {} },
    ];
  });
  const withResume = await waitFor(() => {
    const value = readTranscript(resumed);
    return value?.turns.some((turn) => turn.id === "session-resume-resume-latest") && value;
  }, "resume marker missing");
  assert.deepEqual(
    withResume.turns.filter((turn) => turn.id.startsWith("session-resume-")).map((turn) => turn.id),
    ["session-resume-resume-latest"]
  );
  assert.equal("droppedTurns" in withResume, false);
});

test("a stale resume marker the count cap evicts is not buffered", {
  concurrency: false,
}, async (t) => {
  // Human messages after the resume clear its "latest" protection, so the
  // count cap evicts the marker first among the non-foreground turns.
  const runtime = await createRuntime(t, (session) => {
    session.history = [
      ...humanHistory("before", numbered("before", 5)),
      { id: "resume-stale", type: "session.resume",
        timestamp: new Date(1_700_000_010_000).toISOString(), data: {} },
      ...humanHistory("after", numbered("after", 200), 1_700_000_020_000),
    ];
  });
  const snapshot = await waitFor(() => {
    const value = readTranscript(runtime);
    return value?.turns[0]?.id === "after-0" && value;
  }, "replayed transcript missing");
  assert.equal(snapshot.turns.some((turn) => turn.id.startsWith("session-resume-")), false);
  assert.deepEqual(
    snapshot.droppedTurns.map((turn) => turn.id),
    ["before-0", "before-1", "before-2", "before-3", "before-4"]
  );
});

test("a conversation rotation clears the dropped-turn buffer", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.history = humanHistory("human", numbered("human", 205));
  });
  await waitFor(() => readTranscript(runtime)?.droppedTurns?.length === 5, "dropped turns missing");

  const next = uuid();
  runtime.session.foregroundSessionId = next;
  runtime.session.history = humanHistory("next", numbered("next", 2), 1_700_200_000_000);
  await runtime.session.emit("session.start", { sessionId: next });
  const rotated = await waitFor(() => {
    const value = readTranscript(runtime);
    return value?.copilotSessionId === next && value.turns.length === 2 && value;
  }, "rotated transcript missing");
  assert.equal("droppedTurns" in rotated, false);
});

test("a restarted tracker restores its dropped-turn buffer with the transcript", {
  concurrency: false,
}, async (t) => {
  const turn = (id, offset) => ({
    id,
    startedAt: new Date(1_700_000_000_000 + offset).toISOString(),
    endedAt: new Date(1_700_000_000_500 + offset).toISOString(),
    kind: "foreground",
    userContent: id,
    assistantMessages: [],
    tools: [],
    isAborted: false,
  });
  const dropped = [turn("evicted-1", 0), turn("evicted-2", 1_000)];
  const runtime = await createRuntime(t, (session, runtime) => {
    // No SDK history: the restored snapshot is all the tracker has.
    session.getEvents = async () => { throw new Error("history unavailable"); };
    realWriteFileSync(
      join(runtime.sessions, `${runtime.appSessionId}.transcript.json`),
      JSON.stringify({
        schemaVersion: 3,
        updatedAt: new Date(1_700_000_010_000).toISOString(),
        copilotSessionId: runtime.copilotSessionId,
        turns: [turn("kept-1", 5_000), turn("kept-2", 6_000)],
        droppedTurns: dropped,
      })
    );
  });
  await waitFor(() => readTranscript(runtime)?.ownerPid === process.pid, "restored transcript not republished");
  const restored = readTranscript(runtime);
  assert.deepEqual(restored.turns.map((entry) => entry.id), ["kept-1", "kept-2"]);
  assert.deepEqual(restored.droppedTurns, dropped);
});

function transcriptFileIdentity(path) {
  const stats = fs.statSync(path, { bigint: true });
  return `${stats.ino}:${stats.size}:${stats.mtimeNs}`;
}

async function startPendingTurn(runtime, content = "first") {
  await runtime.session.emit("user.message", { content: "work" });
  await runtime.session.emit("assistant.turn_start");
  await runtime.session.emit("assistant.message", { messageId: content, content });
  return waitFor(() => {
    const turn = readTranscript(runtime)?.turns.at(-1);
    return turn?.endedAt === null
      && turn.assistantMessages.some((message) => message.content === content)
      && turn;
  }, "in-progress turn missing");
}

test("an in-progress turn rewrites only the live transcript file", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const sealedPath = transcriptFile(runtime);
  const livePath = liveTranscriptFile(sealedPath);
  await startPendingTurn(runtime);
  const sealedBefore = transcriptFileIdentity(sealedPath);
  const liveBefore = transcriptFileIdentity(livePath);
  const sealed = JSON.parse(realReadFileSync(sealedPath, "utf8"));
  assert.equal(sealed.schemaVersion, 4);
  assert.equal(sealed.turns.some((turn) => turn.endedAt === null), false);

  await runtime.session.emit("tool.execution_start", { toolCallId: "tool", toolName: "view" });
  await runtime.session.emit("tool.execution_complete", { toolCallId: "tool", success: true });
  await waitFor(() => readTranscript(runtime)?.turns.at(-1)?.tools[0]?.success, "tool update missing");
  assert.equal(transcriptFileIdentity(sealedPath), sealedBefore, "the sealed file was rewritten mid-turn");
  assert.notEqual(transcriptFileIdentity(livePath), liveBefore);

  await runtime.session.emit("session.idle");
  await waitFor(() => !realExistsSync(livePath), "the live file outlived its turn");
  const finished = JSON.parse(realReadFileSync(sealedPath, "utf8")).turns.at(-1);
  assert.ok(finished.endedAt);
  assert.deepEqual(finished.tools.map((tool) => tool.id), ["tool"]);
});

test("a publish that changes nothing rewrites neither transcript file", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await startPendingTurn(runtime);
  const writes = [];
  runtime.failWrite = (path) => {
    if (path.includes(".transcript")) writes.push(path);
    return false;
  };
  // A loop iteration ending flushes progress without changing the turn.
  await runtime.session.emit("assistant.turn_end");
  await new Promise((resolve) => setTimeout(resolve, 600));
  assert.deepEqual(writes, []);

  await runtime.session.emit("assistant.message", { messageId: "second", content: "second" });
  await waitFor(() => writes.length > 0, "a changed turn was not published");
  assert.ok(writes.every((path) => path.includes(".transcript-live.json.")), writes.join(","));
});

test("a restarted tracker restores the in-progress turn from a matching live file", {
  concurrency: false,
}, async (t) => {
  const turn = (id, endedAt) => ({
    id,
    startedAt: new Date(1_700_000_000_000).toISOString(),
    endedAt,
    kind: "foreground",
    userContent: id,
    assistantMessages: [],
    tools: [],
    isAborted: false,
  });
  for (const [baseRevision, expected] of [
    ["sealed-revision", ["kept", "pending"]],
    ["previous-revision", ["kept", "pending"]],
    ["unrelated-revision", ["kept"]],
  ]) {
    const runtime = await createRuntime(t, (session, runtime) => {
      session.getEvents = async () => { throw new Error("history unavailable"); };
      const sealedPath = join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
      realWriteFileSync(sealedPath, JSON.stringify({
        schemaVersion: 4,
        copilotSessionId: runtime.copilotSessionId,
        ownerPid: 1,
        turns: [turn("kept", new Date(1_700_000_000_500).toISOString())],
        updatedAt: new Date(1_700_000_010_000).toISOString(),
        revision: "sealed-revision",
        previousRevision: "previous-revision",
      }));
      realWriteFileSync(liveTranscriptFile(sealedPath), JSON.stringify({
        schemaVersion: 1,
        copilotSessionId: runtime.copilotSessionId,
        baseRevision,
        updatedAt: new Date(1_700_000_010_000).toISOString(),
        turn: turn("pending", null),
      }));
    });
    const restored = await waitFor(() => {
      const value = readTranscript(runtime);
      return value?.ownerPid === process.pid && value;
    }, "restored transcript not republished");
    assert.deepEqual(restored.turns.map((entry) => entry.id), expected, baseRevision);
    assert.equal(realExistsSync(liveTranscriptFile(transcriptFile(runtime))), false, baseRevision);
  }
});

test("a restarted tracker reads the live file first, so a sealed rewrite between the reads keeps the turn", {
  concurrency: false,
}, async (t) => {
  const turn = (id, endedAt, content = id) => ({
    id,
    startedAt: new Date(1_700_000_000_000).toISOString(),
    endedAt,
    kind: "foreground",
    userContent: content,
    assistantMessages: [],
    tools: [],
    isAborted: false,
  });
  const ended = new Date(1_700_000_000_500).toISOString();
  const sealedDocument = (runtime, turns, revision, previousRevision) => JSON.stringify({
    schemaVersion: 4,
    copilotSessionId: runtime.copilotSessionId,
    ownerPid: 1,
    turns,
    updatedAt: new Date(1_700_000_010_000).toISOString(),
    revision,
    previousRevision,
  });
  const liveDocument = (runtime, baseRevision, content) => JSON.stringify({
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    baseRevision,
    updatedAt: new Date(1_700_000_010_000).toISOString(),
    turn: turn("pending", null, content),
  });
  // What the tracker writes between the restore's two reads: the turn
  // sealed with the live file gone, or a sealed advance mid-turn that names
  // the live file's previous base before the live file is rewritten.
  const rewrites = {
    sealed: (runtime, sealedPath) => {
      realWriteFileSync(sealedPath, sealedDocument(
        runtime, [turn("kept", ended), turn("pending", ended)], "r2", "r2"
      ));
      realRmSync(liveTranscriptFile(sealedPath));
    },
    advanced: (runtime, sealedPath) => {
      realWriteFileSync(sealedPath, sealedDocument(runtime, [turn("kept", ended)], "r2", "r1"));
      realWriteFileSync(liveTranscriptFile(sealedPath), liveDocument(runtime, "r2", "second"));
    },
  };
  for (const [name, rewrite] of Object.entries(rewrites)) {
    const runtime = await createRuntime(t, (session, runtime) => {
      session.getEvents = async () => { throw new Error("history unavailable"); };
      const sealedPath = join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
      realWriteFileSync(sealedPath, sealedDocument(runtime, [turn("kept", ended)], "r1", "r1"));
      realWriteFileSync(liveTranscriptFile(sealedPath), liveDocument(runtime, "r1", "first"));
      let rewritten = false;
      runtime.afterRead = (path) => {
        if (rewritten || !/\.transcript(-live)?\.json$/.test(path)) return;
        rewritten = true;
        rewrite(runtime, sealedPath);
      };
    });
    const restored = await waitFor(() => {
      const value = readTranscript(runtime);
      return value?.ownerPid === process.pid && value;
    }, "restored transcript not republished");
    assert.deepEqual(restored.turns.map((entry) => entry.id), ["kept", "pending"], name);
  }
});

test("a failed live write after the sealed file advances keeps the turn visible", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const sealedPath = transcriptFile(runtime);
  await startPendingTurn(runtime, "first");
  const first = JSON.parse(realReadFileSync(sealedPath, "utf8"));
  assert.equal(
    JSON.parse(realReadFileSync(liveTranscriptFile(sealedPath), "utf8")).baseRevision,
    first.revision
  );

  // Another process replaces the sealed file, so the next publish rewrites
  // it under a new revision, and the live rewrite that should follow fails.
  realWriteFileSync(`${sealedPath}.foreign`, realReadFileSync(sealedPath));
  fs.renameSync(`${sealedPath}.foreign`, sealedPath);
  runtime.failWrite = (path) => path.includes(".transcript-live.json.");
  await runtime.session.emit("assistant.message", { messageId: "second", content: "second" });
  const advanced = await waitFor(() => {
    const value = JSON.parse(realReadFileSync(sealedPath, "utf8"));
    return value.revision !== first.revision && value;
  }, "the sealed file was not republished");
  assert.equal(advanced.previousRevision, first.revision);
  assert.deepEqual(
    readTranscript(runtime).turns.at(-1).assistantMessages.map((message) => message.content),
    ["first"],
    "the last published state of the turn stays visible"
  );

  runtime.failWrite = null;
  await runtime.session.emit("assistant.message", { messageId: "third", content: "third" });
  await waitFor(() => readTranscript(runtime)?.turns.at(-1)?.assistantMessages
    .some((message) => message.content === "third"), "the live file was not repaired");
});

test("a conversation rotation discards the previous conversation's live file", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await startPendingTurn(runtime);
  const livePath = liveTranscriptFile(transcriptFile(runtime));
  assert.ok(realExistsSync(livePath));

  const next = uuid();
  runtime.session.foregroundSessionId = next;
  runtime.session.history = humanHistory("next", numbered("next", 2), 1_700_200_000_000);
  await runtime.session.emit("session.start", { sessionId: next });
  await waitFor(() => readTranscript(runtime)?.copilotSessionId === next, "rotated transcript missing");
  assert.equal(realExistsSync(livePath), false);
});

test("losing durable authority before its baseline keeps the restored dropped-turn buffer", {
  concurrency: false,
}, async (t) => {
  const turn = (id, offset) => ({
    id,
    startedAt: new Date(1_700_000_000_000 + offset).toISOString(),
    endedAt: new Date(1_700_000_000_500 + offset).toISOString(),
    kind: "foreground",
    userContent: id,
    assistantMessages: [],
    tools: [],
    isAborted: false,
  });
  const dropped = [turn("evicted-1", 0), turn("evicted-2", 1_000)];
  const runtime = await createRuntime(t, (session, runtime) => {
    realWriteFileSync(
      join(runtime.sessions, `${runtime.appSessionId}.transcript.json`),
      JSON.stringify({
        schemaVersion: 3,
        updatedAt: new Date(1_700_000_010_000).toISOString(),
        copilotSessionId: runtime.copilotSessionId,
        turns: [turn("kept-1", 5_000), turn("kept-2", 6_000)],
        droppedTurns: dropped,
      })
    );
    const directory = join(runtime.root, "copilot-home", "session-state", runtime.copilotSessionId);
    realMkdirSync(directory, { recursive: true });
    realWriteFileSync(join(directory, "events.jsonl"), `${JSON.stringify({
      id: uuid(), type: "session.info", timestamp: new Date().toISOString(), data: {},
    })}\n`);
    // The durable file vanishes as its first replay opens it: that replay
    // fails before completing a baseline, and the next one loses authority
    // and falls back to the restored state.
    runtime.beforeDurableRead = (path) => realRmSync(path, { force: true });
  });
  const savedEnvironment = saveEnvironment(["COPILOT_HOME"]);
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  t.after(() => restoreEnvironment(savedEnvironment));
  // Startup ends by scheduling that next replay on a zero-delay timer, which
  // fires (and synchronously loses authority) before this longer one.
  await new Promise((resolve) => setTimeout(resolve, 20));

  await runtime.session.emit("user.message", { content: "live" }, { id: "live" });
  await runtime.session.emit("session.idle", { aborted: false });
  const published = await waitFor(() => {
    const value = readTranscript(runtime);
    return value?.turns.at(-1)?.id === "live" && value?.turns.at(-1)?.endedAt && value;
  }, "live turn missing");
  assert.deepEqual(published.turns.map((entry) => entry.id), ["kept-1", "kept-2", "live"]);
  assert.deepEqual(published.droppedTurns, dropped);
});

function snapshotTurn(id, offset) {
  return {
    id,
    startedAt: new Date(1_700_000_000_000 + offset).toISOString(),
    endedAt: new Date(1_700_000_000_500 + offset).toISOString(),
    kind: "foreground",
    userContent: id,
    assistantMessages: [],
    tools: [],
    isAborted: false,
  };
}

function writeRestoredTranscript(runtime, turns, droppedTurns) {
  realWriteFileSync(transcriptFile(runtime), JSON.stringify({
    schemaVersion: 3,
    updatedAt: new Date(1_700_000_010_000).toISOString(),
    copilotSessionId: runtime.copilotSessionId,
    turns,
    droppedTurns,
  }));
}

function durableJournal(runtime) {
  return join(runtime.root, "copilot-home", "session-state", runtime.copilotSessionId, "events.jsonl");
}

// `createRuntime` restores COPILOT_HOME once startup returns; the 5s poll
// must keep resolving this runtime's journal, never the developer's.
function pinCopilotHome(t, runtime) {
  const savedEnvironment = saveEnvironment(["COPILOT_HOME"]);
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  t.after(() => restoreEnvironment(savedEnvironment));
}

// Runs 5s polls that find no durable journal around live turns: one that
// completes between polls and one still streaming while a poll runs. Losing
// durable authority does not publish, so a final live turn forces the
// transcript out before anything is asserted.
async function liveTurnsAcrossMissingJournalPolls(runtime, earlierTurnIds) {
  const poll = async () => {
    runtime.intervalCallback();
    // The poll reconciles on a zero-delay timer.
    await new Promise((resolve) => setTimeout(resolve, 20));
  };
  await poll();
  await runtime.session.emit("user.message", { content: "live 1" }, { id: "live-1" });
  await runtime.session.emit("assistant.turn_start");
  await runtime.session.emit("assistant.message", { messageId: "reply-1", content: "done 1" });
  await runtime.session.emit("session.idle", { aborted: false });
  await poll();
  await runtime.session.emit("user.message", { content: "live 2" }, { id: "live-2" });
  await runtime.session.emit("assistant.turn_start");
  await runtime.session.emit("assistant.message_delta", { messageId: "reply-2", deltaContent: "partial" });
  await poll();
  await runtime.session.emit("assistant.message", { messageId: "reply-2", content: "done 2" });
  await runtime.session.emit("session.idle", { aborted: false });
  await poll();
  await runtime.session.emit("user.message", { content: "live 3" }, { id: "live-3" });
  await runtime.session.emit("session.idle", { aborted: false });
  const published = await waitFor(() => {
    const value = readTranscript(runtime);
    return value?.turns.at(-1)?.id === "live-3" && value.turns.at(-1).endedAt && value;
  }, "final live turn missing");
  assert.deepEqual(
    published.turns.map((turn) => turn.id),
    [...earlierTurnIds, "live-1", "live-2", "live-3"]
  );
  const replies = (id) => published.turns.find((turn) => turn.id === id).assistantMessages
    .map((message) => message.content);
  assert.deepEqual(replies("live-1"), ["done 1"]);
  assert.deepEqual(replies("live-2"), ["done 2"]);
  return published;
}

test("polls without a durable journal keep SDK history, its model, and live turns", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.history = [
      { id: "model", type: "session.model_change", timestamp: new Date(1_699_999_999_000).toISOString(),
        data: { newModel: "fixture-model", reasoningEffort: "high" } },
      ...humanHistory("history", ["history 0", "history 1"]),
    ];
  });
  pinCopilotHome(t, runtime);
  await waitFor(() => readTranscript(runtime)?.turns.length === 2, "SDK history missing");

  await liveTurnsAcrossMissingJournalPolls(runtime, ["history-0", "history-1"]);
  assert.deepEqual(readSnapshot(runtime).model, { name: "fixture-model", reasoningEffort: "high" });
  assert.equal(runtime.session.eventLogTailCalls.length, 0, "without a journal only the whole history is read");
});

test("polls without a durable journal keep a restored transcript and its dropped turns", {
  concurrency: false,
}, async (t) => {
  const dropped = [snapshotTurn("evicted-1", 0), snapshotTurn("evicted-2", 1_000)];
  const runtime = await createRuntime(t, (session, runtime) => {
    session.getEvents = async () => { throw new Error("history unavailable"); };
    writeRestoredTranscript(runtime, [snapshotTurn("kept-1", 5_000), snapshotTurn("kept-2", 6_000)], dropped);
  });
  pinCopilotHome(t, runtime);
  await waitFor(() => readTranscript(runtime)?.ownerPid === process.pid, "restored transcript not republished");

  const published = await liveTurnsAcrossMissingJournalPolls(runtime, ["kept-1", "kept-2"]);
  assert.deepEqual(published.droppedTurns, dropped);
});

test("polls after a completed durable baseline loses its journal keep later live turns", {
  concurrency: false,
}, async (t) => {
  const event = (id, type, data) => ({ id, type, timestamp: new Date().toISOString(), data });
  const durableTurn = (id) => [
    event(id, "user.message", { content: `${id} task` }),
    event(`${id}-reply`, "assistant.message", { messageId: `${id}-reply`, content: `${id} result` }),
    event(`${id}-idle`, "session.idle", {}),
  ].map((entry) => `${JSON.stringify(entry)}\n`).join("");
  const runtime = await createRuntime(t, (session, runtime) => {
    const journal = durableJournal(runtime);
    realMkdirSync(join(journal, ".."), { recursive: true });
    realWriteFileSync(journal, durableTurn("durable"));
  });
  pinCopilotHome(t, runtime);
  await waitFor(() => runtime.durableReadsFinished > 0
    && readTranscript(runtime)?.turns.at(-1)?.id === "durable"
    && readTranscript(runtime).turns.at(-1).endedAt, "durable baseline missing");

  // An incremental read after the baseline does not refresh the fallback,
  // so rolling back on this loss would drop the appended turn.
  const readsBefore = runtime.durableReadsFinished;
  fs.appendFileSync(durableJournal(runtime), durableTurn("appended"));
  runtime.intervalCallback();
  await waitFor(() => runtime.durableReadsFinished > readsBefore
    && readTranscript(runtime)?.turns.at(-1)?.id === "appended"
    && readTranscript(runtime).turns.at(-1).endedAt, "incremental durable turn missing");

  realRmSync(durableJournal(runtime), { force: true });
  await liveTurnsAcrossMissingJournalPolls(runtime, ["durable", "appended"]);
});

test("polls after an incomplete durable replay rolls back keep later live turns", {
  concurrency: false,
}, async (t) => {
  const dropped = [snapshotTurn("evicted-1", 0), snapshotTurn("evicted-2", 1_000)];
  const runtime = await createRuntime(t, (session, runtime) => {
    writeRestoredTranscript(runtime, [snapshotTurn("kept-1", 5_000), snapshotTurn("kept-2", 6_000)], dropped);
    const journal = durableJournal(runtime);
    realMkdirSync(join(journal, ".."), { recursive: true });
    realWriteFileSync(journal, `${JSON.stringify({
      id: uuid(), type: "session.info", timestamp: new Date().toISOString(), data: {},
    })}\n`);
    // The first replay fails mid-read; startup's follow-up reconcile then
    // loses authority and rolls back to the restored state.
    runtime.beforeDurableRead = (path) => realRmSync(path, { force: true });
  });
  pinCopilotHome(t, runtime);
  await waitFor(() => runtime.durableReadsFinished > 0, "durable replay never started");
  await new Promise((resolve) => setTimeout(resolve, 20));

  const published = await liveTurnsAcrossMissingJournalPolls(runtime, ["kept-1", "kept-2"]);
  assert.deepEqual(published.droppedTurns, dropped);
});

test("an unknown native send outcome upgrades when its exact late SDK reply arrives", {
  concurrency: false,
}, async (t) => {
  let finish;
  const runtime = await createRuntime(t, (session) => {
    session.sendHandler = () => new Promise((resolve) => { finish = resolve; });
  });
  await workflowReady(runtime);
  const setTimeout = globalThis.setTimeout;
  globalThis.setTimeout = (callback, delay, ...args) =>
    setTimeout(callback, delay === 10_000 ? 5 : delay, ...args);
  t.after(() => { globalThis.setTimeout = setTimeout; });
  const request = workflowHandoff(runtime, "session-send", { prompt: "once", mode: "enqueue" });
  await waitFor(() => receipt(runtime, request.operationId)?.state === "indeterminate", "deadline not reported");
  finish({ messageId: "late-success" });
  await waitFor(() => receipt(runtime, request.operationId)?.state === "applied", "late authoritative reply lost");
  assert.equal(runtime.session.workflowCalls.filter((call) => call.method === "session.send").length, 1);
});

test("durable history streams the pending turn and live text follows newer input", {
  concurrency: false,
}, async (t) => {
  const event = (id, type, data) => ({ id, type, timestamp: new Date().toISOString(), data });
  const pendingID = uuid();
  const runtime = await createRuntime(t, (session, fixture) => {
    const directory = join(fixture.root, "copilot-home", "session-state", fixture.copilotSessionId);
    realMkdirSync(directory, { recursive: true });
    realWriteFileSync(join(directory, "events.jsonl"), [
      event("old-user", "user.message", { content: "old task" }),
      event("old-final", "assistant.message", { messageId: "old", content: "old result" }),
      event("old-idle", "session.idle", {}),
      event(pendingID, "user.message", { content: "current task" }),
      event("current-start", "assistant.turn_start", {}),
    ].map((entry) => JSON.stringify(entry)).join("\n") + "\n");
  });
  const home = process.env.COPILOT_HOME;
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  t.after(() => {
    if (home === undefined) delete process.env.COPILOT_HOME;
    else process.env.COPILOT_HOME = home;
  });
  await workflowReady(runtime);
  await runtime.session.emit("assistant.message_delta", { messageId: "current", deltaContent: "live text" });
  const transcript = join(runtime.sessions, `${runtime.appSessionId}.transcript.json`);
  await waitFor(() => readMergedTranscript(transcript).turns
    .find((turn) => turn.id === pendingID)?.assistantMessages.some((message) => message.content === "live text"),
  "durable-authoritative transcript did not expose live text", 4_000);
  const liveID = uuid();
  await runtime.session.emit("user.message", { content: "new input before journal catches up" }, { id: liveID });
  await runtime.session.emit("assistant.message_delta", { messageId: "new-live", deltaContent: "new live text" });
  const journal = join(runtime.root, "copilot-home", "session-state", runtime.copilotSessionId, "events.jsonl");
  fs.appendFileSync(journal, [
    event("previous-idle", "session.idle", {}),
    event(liveID, "user.message", { content: "new input before journal catches up" }),
    event("new-start", "assistant.turn_start", {}),
  ].map((entry) => JSON.stringify(entry)).join("\n") + "\n");
  await runtime.session.emit("assistant.message", { messageId: "new-live", content: "new final text" });
  await waitFor(() => readMergedTranscript(transcript).turns
    .find((turn) => turn.id === liveID)?.assistantMessages.some((message) => message.content === "new final text"),
  "live text did not follow the new turn after the journal caught up", 4_000);
  const previousTurn = readMergedTranscript(transcript).turns.find((turn) => turn.id === pendingID);
  assert.equal(previousTurn.assistantMessages.some((message) => message.content.startsWith("new ")), false);
});

const questionTime = (seconds) => new Date(1_700_000_000_000 + seconds * 1_000).toISOString();

function askUserStart(toolCallId, seconds) {
  return {
    id: `start-${toolCallId}`, type: "tool.execution_start", timestamp: questionTime(seconds),
    data: {
      toolCallId, toolName: "ask_user",
      arguments: {
        message: "Which database should I use?",
        requestedSchema: { properties: {
          engine: { type: "string", title: "Database engine", enum: ["PostgreSQL", "SQLite"] },
          migrate: { type: "boolean", title: "Run migrations" },
        } },
      },
    },
  };
}

// How an `ask_user` ends, in the CLI's wording for each outcome. A result with
// no log of its own can repeat `content` as `detailedContent`.
function askUserComplete(toolCallId, seconds, outcome) {
  const plain = (content) => ({ result: { content, detailedContent: content } });
  const { action, ...ending } = {
    accepted: { action: "accept", result: {
      content: "User responded: engine=PostgreSQL, migrate=true",
      detailedContent: "User responded:\nDatabase engine: PostgreSQL\nRun migrations: true",
    } },
    empty: { action: "accept", ...plain("User accepted but provided no values.") },
    declined: {
      action: "decline",
      ...plain("The user is not available to respond and will review your work later."),
    },
    cancelled: { action: "cancel", ...plain("User cancelled the request.") },
    failed: { error: { code: "failure", message: "Error asking user: the request timed out" } },
  }[outcome];
  return {
    id: `done-${toolCallId}`, type: "tool.execution_complete", timestamp: questionTime(seconds),
    data: {
      toolCallId, success: outcome !== "failed", ...ending,
      toolTelemetry: action ? { properties: { elicitation_action: action } } : { metrics: {} },
    },
  };
}

// One request in which Copilot asks, the person answers a minute later, and Copilot carries on.
function answeredQuestionEvents() {
  return [
    { id: "ask-turn", type: "user.message", timestamp: questionTime(0),
      data: { content: "Set up the database layer" } },
    { id: "ask-loop", type: "assistant.turn_start", timestamp: questionTime(1), data: {} },
    askUserStart("call-ask", 2),
    askUserComplete("call-ask", 60, "accepted"),
    { id: "after-message", type: "assistant.message", timestamp: questionTime(61),
      data: { messageId: "after", content: "I'll use PostgreSQL." } },
    { id: "view-start", type: "tool.execution_start", timestamp: questionTime(62),
      data: { toolCallId: "call-view", toolName: "view", arguments: { path: "schema.sql" } } },
    { id: "view-done", type: "tool.execution_complete", timestamp: questionTime(63),
      data: { toolCallId: "call-view", success: true } },
    { id: "ask-idle", type: "session.idle", timestamp: questionTime(64), data: { aborted: false } },
  ];
}

async function emitEvents(runtime, events) {
  for (const { type, data, ...extra } of events) {
    await runtime.session.emit(type, data, extra);
  }
}

function finishedTranscript(runtime) {
  return waitFor(() => {
    const transcript = readTranscript(runtime);
    return transcript?.turns.at(-1)?.endedAt && transcript;
  }, "the last turn did not finish");
}

function assertAnswerOpensTheNextTurn(turns) {
  const outline = ({ id, kind, userContent, startedAt, endedAt, isAborted }) =>
    ({ id, kind, userContent, startedAt, endedAt, isAborted });
  const rows = (turn) => turn.tools.map(({ id, name, success }) => ({ id, name, success }));
  const replies = (turn) => turn.assistantMessages.map((message) => message.content);
  assert.deepEqual(turns.map(outline), [
    { id: "ask-turn", kind: "foreground", userContent: "Set up the database layer",
      startedAt: questionTime(0), endedAt: questionTime(60), isAborted: false },
    { id: "ask-user-answer-done-call-ask", kind: "foreground",
      userContent: "Database engine: PostgreSQL\nRun migrations: true",
      startedAt: questionTime(60), endedAt: questionTime(64), isAborted: false },
  ]);
  const [question, answer] = turns;
  assert.deepEqual(replies(question), ["Which database should I use?"]);
  assert.deepEqual(rows(question), [{ id: "call-ask", name: "ask_user", success: true }]);
  assert.deepEqual(replies(answer), ["I'll use PostgreSQL."]);
  assert.deepEqual(rows(answer), [{ id: "call-view", name: "view", success: true }]);
}

test("an accepted answer opens the next turn when the journal is replayed", {
  concurrency: false,
}, async (t) => {
  const events = answeredQuestionEvents();
  const runtime = await createRuntime(t, (session, fixture) => {
    const journal = durableJournal(fixture);
    realMkdirSync(join(journal, ".."), { recursive: true });
    realWriteFileSync(journal, events.map((event) => JSON.stringify(event)).join("\n") + "\n");
    session.history = events;
  });
  const transcript = await waitFor(() => {
    const value = readTranscript(runtime);
    return runtime.durableReadsFinished > 0 && value?.turns.length === 2 && value;
  }, "the replayed journal did not give the question's turn and the answer's");
  assertAnswerOpensTheNextTurn(transcript.turns);
});

test("an accepted answer opens the next turn when its events arrive live", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await emitEvents(runtime, answeredQuestionEvents());
  assertAnswerOpensTheNextTurn((await finishedTranscript(runtime)).turns);
});

test("a question declined, cancelled, accepted with no values or failed opens no turn", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  // The accepted question comes last: its turn shows the four before it were read.
  const outcomes = ["declined", "cancelled", "empty", "failed", "accepted"];
  await emitEvents(runtime, [
    { id: "ask-turn", type: "user.message", timestamp: questionTime(0), data: { content: "Ask five times" } },
    { id: "ask-loop", type: "assistant.turn_start", timestamp: questionTime(1), data: {} },
    ...outcomes.flatMap((outcome, index) => [
      askUserStart(outcome, 2 + index * 2),
      askUserComplete(outcome, 3 + index * 2, outcome),
    ]),
    { id: "ask-idle", type: "session.idle", timestamp: questionTime(20), data: { aborted: false } },
  ]);
  const { turns } = await finishedTranscript(runtime);
  assert.deepEqual(turns.map((turn) => turn.id), ["ask-turn", "ask-user-answer-done-accepted"]);
  assert.deepEqual(
    turns[0].tools.map(({ id, success }) => ({ id, success })),
    outcomes.map((outcome) => ({ id: outcome, success: outcome !== "failed" }))
  );
  assert.deepEqual(turns[1].tools, []);
});

test("text streamed after an answer shows in the answer's turn before its message is final", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const untilAnswered = answeredQuestionEvents().slice(0, 4);
  assert.equal(untilAnswered.at(-1).id, "done-call-ask");
  await emitEvents(runtime, untilAnswered);
  await runtime.session.emit("assistant.message_delta", { messageId: "after", deltaContent: "I'll use" });
  // A tool start publishes the turn in progress without waiting out the delta throttle.
  await runtime.session.emit("tool.execution_start", { toolCallId: "marker", toolName: "view" });
  const turn = await waitFor(() => {
    const turn = readTranscript(runtime)?.turns.at(-1);
    return turn?.tools.some((tool) => tool.id === "marker") && turn;
  }, "the turn in progress was not published");
  assert.equal(turn.id, "ask-user-answer-done-call-ask");
  assert.equal(turn.endedAt, null);
  assert.deepEqual(turn.assistantMessages.map((message) => message.content), ["I'll use"]);
});

test("a tool still running when the answer arrives finishes on its own row in the answer's turn", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await emitEvents(runtime, [
    { id: "ask-turn", type: "user.message", timestamp: questionTime(0),
      data: { content: "Run the tests and ask me which database to use" } },
    { id: "ask-loop", type: "assistant.turn_start", timestamp: questionTime(1), data: {} },
    { id: "slow-start", type: "tool.execution_start", timestamp: questionTime(2),
      data: { toolCallId: "call-slow", toolName: "bash", arguments: { description: "Run the tests" } } },
    { id: "quick-start", type: "tool.execution_start", timestamp: questionTime(3),
      data: { toolCallId: "call-quick", toolName: "view", arguments: { path: "schema.sql" } } },
    { id: "quick-done", type: "tool.execution_complete", timestamp: questionTime(4),
      data: { toolCallId: "call-quick", success: true } },
    askUserStart("call-ask", 5),
    askUserComplete("call-ask", 60, "accepted"),
    { id: "slow-done", type: "tool.execution_complete", timestamp: questionTime(90),
      data: { toolCallId: "call-slow", success: true } },
    { id: "ask-idle", type: "session.idle", timestamp: questionTime(91), data: { aborted: false } },
  ]);
  const { turns } = await finishedTranscript(runtime);
  const rows = (turn) => turn.tools.map(({ id, name, title, success }) => ({ id, name, title, success }));
  assert.deepEqual(turns.map((turn) => turn.id), ["ask-turn", "ask-user-answer-done-call-ask"]);
  assert.deepEqual(rows(turns[0]), [
    { id: "call-quick", name: "view", title: "schema.sql", success: true },
    { id: "call-ask", name: "ask_user", title: "ask_user", success: true },
  ]);
  assert.deepEqual(rows(turns[1]), [
    { id: "call-slow", name: "bash", title: "Run the tests", success: true },
  ]);
});

function transcriptTurnsOf(runtime) {
  return readTranscript(runtime)?.turns ?? [];
}

const queryFailure = {
  errorType: "query",
  message: "Execution failed: 400 internal server error (Request ID: 00000-f881)",
  statusCode: 400,
  providerCallId: "00000-f881",
};

test("a failed request marks its turn and the session until the next request", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const request = await runtime.session.emit("user.message", { content: "record my voice" });
  await runtime.session.emit("assistant.turn_start", { turnId: "60" });
  await runtime.session.emit("assistant.message", { messageId: "progress", content: "Capturing playback." });
  await runtime.session.emit("tool.execution_start", { toolCallId: "capture", toolName: "bash" });
  await runtime.session.emit("tool.execution_complete", { toolCallId: "capture", success: true });
  await runtime.session.emit("assistant.turn_end", { turnId: "60" });
  await runtime.session.emit("assistant.turn_start", { turnId: "61" });
  await runtime.session.emit("assistant.turn_end", { turnId: "61" });
  const failure = await runtime.session.emit("session.error", queryFailure);
  await runtime.session.emit("session.idle");

  const failed = await waitFor(() => {
    const turn = transcriptTurnsOf(runtime).find((entry) => entry.id === request.id);
    return turn?.endedAt && turn.error && turn;
  }, "the failed request was not marked");
  const expected = {
    message: queryFailure.message,
    errorType: "query",
    timestamp: failure.timestamp,
    statusCode: 400,
  };
  assert.deepEqual(failed.error, expected);
  assert.deepEqual(failed.assistantMessages.map((message) => message.content), ["Capturing playback."]);
  assert.equal(failed.tools.length, 1);
  await waitFor(() => readSnapshot(runtime).lastTurnError, "the session did not report the failure");
  assert.deepEqual(readSnapshot(runtime).lastTurnError, expected);

  const next = await runtime.session.emit("user.message", { content: "Keep going!" });
  assert.equal(readSnapshot(runtime).lastTurnError, undefined);
  await waitFor(() => transcriptTurnsOf(runtime).some((turn) => turn.id === next.id),
    "the next request did not reach the transcript");
  const turns = transcriptTurnsOf(runtime);
  assert.deepEqual(turns.find((turn) => turn.id === request.id).error, expected);
  assert.equal("error" in turns.find((turn) => turn.id === next.id), false);
});

test("failures the agent recovers from within a request are cleared", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const request = await runtime.session.emit("user.message", { content: "retry" });
  await runtime.session.emit("assistant.turn_start", { turnId: "1" });
  await runtime.session.emit("assistant.turn_end", { turnId: "1" });
  await runtime.session.emit("session.error", queryFailure);
  await runtime.session.emit("assistant.turn_start", { turnId: "2" });
  await runtime.session.emit("assistant.message", { messageId: "done", content: "Done after all." });
  await runtime.session.emit("session.idle");
  const turn = await waitFor(() => {
    const entry = transcriptTurnsOf(runtime).find((candidate) => candidate.id === request.id);
    return entry?.endedAt && entry;
  }, "the recovered request did not finish");
  assert.equal("error" in turn, false);
  assert.equal(readSnapshot(runtime).lastTurnError, undefined);
});

test("failures outside a request get their own entry, and diagnostics are ignored", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const request = await runtime.session.emit("user.message", { content: "finish" });
  await runtime.session.emit("assistant.message", { messageId: "answer", content: "Finished." });
  await runtime.session.emit("session.idle");
  await waitFor(() => transcriptTurnsOf(runtime).find((turn) => turn.id === request.id)?.endedAt,
    "the request did not finish");

  await runtime.session.emit("session.error", {
    errorType: "model-provider-labels", message: "Failed to read model provider attribution",
  });
  await runtime.session.emit("session.error", {
    errorType: "persistence", message: "Failed to persist session events",
  }, { ephemeral: true });
  await runtime.session.emit("session.error", {
    errorType: "model_call", message: "Retrying",
  });
  await runtime.session.emit("session.error", queryFailure, { agentId: "background-1" });
  const gate = await runtime.session.emit("session.error", {
    errorType: "authentication",
    message: "You must be logged in to send messages. Please run /login",
  });

  const standalone = await waitFor(
    () => transcriptTurnsOf(runtime).find((turn) => turn.id === gate.id),
    "the out-of-request failure did not get its own entry"
  );
  assert.equal(standalone.kind, "automated");
  assert.equal(standalone.userContent, "");
  assert.equal(standalone.endedAt, gate.timestamp);
  assert.deepEqual(standalone.error, {
    message: "You must be logged in to send messages. Please run /login",
    errorType: "authentication",
    timestamp: gate.timestamp,
  });
  const turns = transcriptTurnsOf(runtime);
  assert.equal(turns.filter((turn) => turn.error).length, 1);
  assert.equal("error" in turns.find((turn) => turn.id === request.id), false);
  await waitFor(() => readSnapshot(runtime).lastTurnError?.errorType === "authentication",
    "the session did not report the out-of-request failure");
});

test("durable replay attributes failures by the live request boundary", {
  concurrency: false,
}, async (t) => {
  const event = (id, type, data, offset) => ({
    id, type, timestamp: new Date(Date.UTC(2026, 9, 10, 23, 37, offset)).toISOString(), data,
  });
  const runtime = await createRuntime(t, (session, fixture) => {
    const directory = join(fixture.root, "copilot-home", "session-state", fixture.copilotSessionId);
    realMkdirSync(directory, { recursive: true });
    realWriteFileSync(join(directory, "events.jsonl"), [
      event("done", "user.message", { content: "earlier" }, 0),
      event("done-answer", "assistant.message", { messageId: "a", content: "Earlier answer." }, 1),
      // A pre-send gate after an answer is its own entry.
      event("gate-error", "session.error", {
        errorType: "authentication", message: "You must be logged in to send messages.",
      }, 1.5),
      // The reported shape: progress, a failed retry, then the error.
      event("failed", "user.message", { content: "record my voice" }, 2),
      event("failed-start", "assistant.turn_start", { turnId: "60" }, 3),
      event("failed-progress", "assistant.message", { messageId: "p", content: "Capturing playback." }, 4),
      event("failed-end", "assistant.turn_end", { turnId: "60" }, 5),
      event("failed-retry", "assistant.turn_start", { turnId: "61" }, 6),
      event("failed-retry-end", "assistant.turn_end", { turnId: "61" }, 7),
      event("failed-error", "session.error", queryFailure, 8),
      // A background agent restarts the loop before the request ends.
      event("recovered", "user.message", { content: "fan out" }, 9),
      event("recovered-progress", "assistant.message", { messageId: "r", content: "Waiting on agents." }, 10),
      event("recovered-error", "session.error", { ...queryFailure, statusCode: 500 }, 11),
      event("recovered-wake", "system.notification", { content: "Agent finished" }, 12),
      event("recovered-start", "assistant.turn_start", { turnId: "1" }, 13),
      event("recovered-answer", "assistant.message", { messageId: "s", content: "Completed." }, 14),
      event("recovered-end", "assistant.turn_end", { turnId: "1" }, 14.5),
      // A prompt hook fails before the next request is sent.
      event("hook-start", "hook.start", { hookType: "userPromptTransformed" }, 15),
      event("hook-end", "hook.end", { hookType: "userPromptTransformed", success: false }, 16),
      event("hook-error", "session.error", { errorType: "query", message: "Prompt hook failed" }, 17),
      // A request with no answer yet owns the failure that follows it.
      event("unanswered", "user.message", { content: "try again" }, 18),
      event("unanswered-start", "assistant.turn_start", { turnId: "0" }, 19),
      event("unanswered-end", "assistant.turn_end", { turnId: "0" }, 20),
      event("unanswered-error", "session.error", { ...queryFailure, statusCode: 503 }, 21),
      // A sessionStart hook runs after the prompt's message; its failure is
      // that request's.
      event("starting", "user.message", { content: "new session" }, 21.2),
      event("starting-hook", "hook.start", { hookType: "sessionStart" }, 21.4),
      event("starting-hook-end", "hook.end", { hookType: "sessionStart", success: false }, 21.6),
      event("starting-error", "session.error", { errorType: "query", message: "sessionStart hook failed" }, 21.8),
      // A Mission Control prompt starts a new request without a user turn.
      event("remote", "user.message", { content: "remote", source: "command-1" }, 22),
      event("remote-start", "assistant.turn_start", { turnId: "0" }, 23),
      event("remote-answer", "assistant.message", { messageId: "m", content: "Remote reply." }, 24),
    ].map((entry) => JSON.stringify(entry)).join("\n") + "\n");
  });
  const home = process.env.COPILOT_HOME;
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  t.after(() => {
    if (home === undefined) delete process.env.COPILOT_HOME;
    else process.env.COPILOT_HOME = home;
  });
  await workflowReady(runtime);

  // A restarted tracker never saw these requests live.
  const turns = await waitFor(() => {
    const current = transcriptTurnsOf(runtime);
    return current.some((turn) => turn.assistantMessages.some((m) => m.content === "Remote reply."))
      && current;
  }, "cold replay did not finish", 4_000);
  const byId = (id) => turns.find((turn) => turn.id === id);
  assert.equal("error" in byId("done"), false);
  assert.equal(byId("gate-error")?.kind, "automated");
  assert.equal(byId("gate-error").error.errorType, "authentication");
  assert.equal(byId("failed").error?.statusCode, 400);
  assert.equal("error" in byId("recovered"), false, "a recovered failure must clear");
  assert.equal(byId("hook-error")?.kind, "automated");
  assert.equal(byId("hook-error").error.message, "Prompt hook failed");
  assert.equal(byId("unanswered").error?.statusCode, 503);
  assert.equal(byId("starting").error?.message, "sessionStart hook failed");
  const remote = turns.find((turn) => turn.assistantMessages.some((m) => m.content === "Remote reply."));
  assert.notEqual(remote.id, "unanswered");
  assert.equal("error" in remote, false);
  for (const id of ["failed-error", "recovered-error", "unanswered-error", "starting-error"]) {
    assert.equal(byId(id), undefined, id);
  }
  await waitFor(() => readSnapshot(runtime).workflow, "the heartbeat did not settle", 4_000);
  assert.equal(readSnapshot(runtime).lastTurnError, undefined);

  // Delivered live inside a request, the failure belongs to that request.
  const journal = join(runtime.root, "copilot-home", "session-state", runtime.copilotSessionId, "events.jsonl");
  const append = (...events) => fs.appendFileSync(
    journal, events.map((entry) => JSON.stringify(entry)).join("\n") + "\n"
  );
  const request = await runtime.session.emit("user.message", { content: "Keep going!" });
  const start = await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  const end = await runtime.session.emit("assistant.turn_end", { turnId: "0" });
  const live = await runtime.session.emit("session.error", queryFailure);
  append(request, start, end, live);
  const marked = await waitFor(
    () => transcriptTurnsOf(runtime).find((turn) => turn.id === request.id)?.error,
    "the live failure did not mark its request", 4_000
  );
  assert.equal(marked.timestamp, live.timestamp);
  assert.equal(transcriptTurnsOf(runtime).some((turn) => turn.id === live.id), false);

  // Durable replay never sees the idle that ended it; live delivery knows the
  // next failure came after the request, so it is its own entry.
  await runtime.session.emit("session.idle");
  const hook = await runtime.session.emit("session.error", {
    errorType: "query", message: "userPromptTransformed hook failed",
  });
  append(hook);
  const standalone = await waitFor(
    () => transcriptTurnsOf(runtime).find((turn) => turn.id === hook.id),
    "the post-request failure did not get its own entry", 4_000
  );
  assert.equal(standalone.error.message, "userPromptTransformed hook failed");
  assert.deepEqual(transcriptTurnsOf(runtime).find((turn) => turn.id === request.id).error, marked);
});

test("a later request without a user turn neither clears nor inherits a failure", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session, fixture) => {
    const directory = join(fixture.root, "copilot-home", "session-state", fixture.copilotSessionId);
    realMkdirSync(directory, { recursive: true });
    realWriteFileSync(join(directory, "events.jsonl"), JSON.stringify({
      id: "earlier", type: "user.message", timestamp: new Date().toISOString(),
      data: { content: "earlier" },
    }) + "\n");
  });
  const home = process.env.COPILOT_HOME;
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  t.after(() => {
    if (home === undefined) delete process.env.COPILOT_HOME;
    else process.env.COPILOT_HOME = home;
  });
  await workflowReady(runtime);
  const journal = join(runtime.root, "copilot-home", "session-state", runtime.copilotSessionId, "events.jsonl");
  // Durable mode: every event but the ephemeral idle reaches the journal.
  const emit = async (type, data, extra) => {
    const event = await runtime.session.emit(type, data, extra);
    if (type !== "session.idle") fs.appendFileSync(journal, JSON.stringify(event) + "\n");
    return event;
  };
  const turnWith = (content) => transcriptTurnsOf(runtime).find((turn) =>
    turn.assistantMessages.some((message) => message.content === content));

  const failed = await emit("user.message", { content: "record my voice" });
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.message", { messageId: "progress", content: "Capturing playback." });
  await emit("assistant.turn_end", { turnId: "0" });
  await emit("session.error", queryFailure);
  await emit("session.idle");
  const failure = await waitFor(
    () => transcriptTurnsOf(runtime).find((turn) => turn.id === failed.id)?.error,
    "the failure was not recorded", 4_000
  );

  // A remote command ends the turn before it and is a new request.
  await emit("user.message", { content: "remote", source: "command-1" });
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.message", { messageId: "remote", content: "Remote reply." });
  await emit("assistant.turn_end", { turnId: "0" });
  const reply = await waitFor(() => turnWith("Remote reply."), "the remote reply was not recorded", 4_000);
  assert.notEqual(reply.id, failed.id);
  assert.equal("error" in reply, false);
  assert.deepEqual(transcriptTurnsOf(runtime).find((turn) => turn.id === failed.id).error, failure);
  await emit("session.idle");
  await waitFor(() => readSnapshot(runtime).lastTurnError === undefined,
    "the earlier failure still marked the session", 4_000);

  await emit("user.message", { content: "remote again", source: "command-2" });
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.turn_end", { turnId: "0" });
  await emit("session.error", { ...queryFailure, statusCode: 503 });
  await emit("session.idle");
  const second = await waitFor(
    () => transcriptTurnsOf(runtime).find((turn) => turn.error?.statusCode === 503),
    "the second failure was not recorded", 4_000
  );
  assert.notEqual(second.id, failed.id);
  assert.notEqual(second.id, reply.id);
  assert.equal("error" in transcriptTurnsOf(runtime).find((turn) => turn.id === reply.id), false);
});

// The journal is read again a while after a live event, and the transcript is published a while
// after a live message, each on a timer of the tracker's. On a busy machine both ran late and back
// to back, so the publish came when the re-read had begun and had read nothing. A tracker from
// `journalTracker` never runs these two timers by itself: `runTimers` runs the ones armed so far,
// the re-read first, and its `waitFor` runs them while it waits. So no stall decides the order.
const reReadDelay = 200;
const publishDelay = 400;

// A journal that holds one request, left open.
function writeOpenRequest(journal, id) {
  realMkdirSync(join(journal, ".."), { recursive: true });
  realWriteFileSync(journal, JSON.stringify({
    id, type: "user.message", timestamp: new Date().toISOString(), data: { content: id },
  }) + "\n");
}

// A tracker whose transcript comes from such a journal, and an `emit` that journals each event it
// emits except the idle.
async function journalTracker(t) {
  const runtime = await createRuntime(t, (session, fixture) => {
    writeOpenRequest(durableJournal(fixture), "earlier");
  });
  pinCopilotHome(t, runtime);
  await workflowReady(runtime);
  const armed = [];
  const setTimeout = globalThis.setTimeout;
  globalThis.setTimeout = (callback, delay, ...args) => delay === reReadDelay || delay === publishDelay
    ? (armed.push({ callback, delay }), setTimeout(() => {}, 0))
    : setTimeout(callback, delay, ...args);
  t.after(() => { globalThis.setTimeout = setTimeout; });
  const runTimers = () => armed.splice(0).sort((a, b) => a.delay - b.delay).forEach(({ callback }) => callback());
  const emit = async (type, data) => {
    const event = await runtime.session.emit(type, data);
    if (type !== "session.idle") fs.appendFileSync(durableJournal(runtime), JSON.stringify(event) + "\n");
    return event;
  };
  const turn = (id) => transcriptTurnsOf(runtime).find((entry) => entry.id === id);
  // The transcript holds the journal's turn, so the tracker's first read of the journal is over.
  await waitFor(() => turn("earlier"), "the journal was not read at the start", 4_000);
  const waitForRunningTimers = (predicate, ...rest) => waitFor(() => (runTimers(), predicate()), ...rest);
  return { runtime, emit, turn, armed, runTimers, waitFor: waitForRunningTimers };
}
const shows = (text) => (turn) => turn?.assistantMessages.some((message) => message.content === text);

// Each case leaves one turn open in the transcript and names the event that starts the next
// request without a typed message. `before` returns the open turn's id.
const failedRequest = async ({ emit, turn, armed, waitFor }) => {
  const failed = await emit("user.message", { content: "record my voice" });
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.message", { messageId: "progress", content: "Capturing playback." });
  assert.ok(armed.some(({ delay }) => delay === publishDelay), "the publish of a live message is held");
  await emit("assistant.turn_end", { turnId: "0" });
  await emit("session.error", queryFailure);
  await emit("session.idle");
  await waitFor(() => turn(failed.id)?.error, "the failure was not recorded", 4_000);
  return failed.id;
};
const remoteCommand = (emit) => emit("user.message", { content: "remote", source: "command-1" });
for (const [name, { before, start }] of Object.entries({
  "a remote command after a failed request": { before: failedRequest, start: remoteCommand },
  "a remote command as the first live event": { before: async () => "earlier", start: remoteCommand },
  "a remote command during a typed request": {
    before: async ({ emit, turn, waitFor }) => {
      const typed = await emit("user.message", { content: "typed" });
      await emit("assistant.turn_start", { turnId: "0" });
      await emit("assistant.message", { messageId: "progress", content: "Working." });
      await waitFor(() => shows("Working.")(turn(typed.id)), "the typed request was not recorded", 4_000);
      return typed.id;
    },
    start: remoteCommand,
  },
  "a wake after an idle": {
    before: failedRequest,
    start: (emit) => emit("system.notification", { content: "Agent finished" }),
  },
})) {
  test(`a live reply is never shown in the turn before its request: ${name}`, {
    concurrency: false,
  }, async (t) => {
    const tracker = await journalTracker(t);
    const { runtime, emit, turn, armed, runTimers, waitFor } = tracker;
    const open = await before(tracker);
    await start(emit);
    await emit("assistant.turn_start", { turnId: "0" });
    await emit("assistant.message", { messageId: "reply", content: "Remote reply." });
    await runtime.session.emit("assistant.message_delta", { messageId: "more", deltaContent: "stream" });
    await emit("assistant.turn_end", { turnId: "0" });
    const delays = armed.map(({ delay }) => delay);
    runTimers();
    assert.equal(shows("Remote reply.")(turn(open)), false, "the reply was shown in the turn before its request");
    assert.deepEqual(delays, [reReadDelay], "one re-read is armed, and no publish for text that is not shown");

    const reply = await waitFor(
      () => transcriptTurnsOf(runtime).find(shows("Remote reply.")), "the reply was not recorded", 4_000
    );
    assert.notEqual(reply.id, open);
    assert.equal(shows("Remote reply.")(turn(open)), false);

    // Once the request's start is read from the journal, the open turn is the request's own. A
    // message still streaming (which never reaches the journal) is shown in it whole, with the
    // piece that came before the start was read.
    await runtime.session.emit("assistant.message_delta", { messageId: "more", deltaContent: "ed" });
    await emit("assistant.turn_start", { turnId: "1" });
    await waitFor(
      () => shows("streamed")(turn(reply.id)), "the message was not shown whole in the request's turn", 4_000
    );
  });
}

test("a message that starts streaming before its request has a turn is shown whole", {
  concurrency: false,
}, async (t) => {
  const { runtime, emit, turn, waitFor } = await journalTracker(t);
  // Here the journal's record of the remote command is read before its live event arrives.
  const command = await runtime.session.emit("user.message", { content: "remote", source: "command-1" }, {}, false);
  fs.appendFileSync(durableJournal(runtime), JSON.stringify(command) + "\n");
  runtime.intervalCallback();
  await waitFor(() => turn("earlier")?.endedAt, "the remote command was not read", 4_000);
  await runtime.session.emit(command.type, command.data, { id: command.id });
  // The request has no turn of its own until its first message or tool is read.
  await runtime.session.emit("assistant.message_delta", { messageId: "reply", deltaContent: "stream" });
  const tool = await emit("tool.execution_start", { toolCallId: "tool", toolName: "bash" });
  await waitFor(() => turn(tool.id), "the request's turn was not recorded", 4_000);
  await runtime.session.emit("assistant.message_delta", { messageId: "reply", deltaContent: "ed" });
  await emit("assistant.turn_start", { turnId: "1" });
  await waitFor(
    () => shows("streamed")(turn(tool.id)), "the message was not shown whole in the request's turn", 4_000
  );
});

test("live text is still shown after the journal is replaced by one without the request's start", {
  concurrency: false,
}, async (t) => {
  const { runtime, emit, turn, waitFor } = await journalTracker(t);
  await remoteCommand(emit);
  await waitFor(() => turn("earlier")?.endedAt, "the remote command was not read", 4_000);
  // A shorter journal that never held the remote command; a live event has it read.
  writeOpenRequest(durableJournal(runtime), "replaced");
  await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  await waitFor(() => turn("replaced"), "the new journal was not read", 4_000);
  await runtime.session.emit("assistant.message_delta", { messageId: "late", deltaContent: "streamed" });
  await emit("assistant.turn_start", { turnId: "1" });
  await waitFor(
    () => shows("streamed")(turn("replaced")), "live text was withheld after the journal was replaced", 4_000
  );
});

test("live text is shown after the journal is replaced before the request's start is read", {
  concurrency: false,
}, async (t) => {
  const { runtime, emit, turn, waitFor } = await journalTracker(t);
  const journal = durableJournal(runtime);
  await runtime.session.emit("user.message", { content: "remote", source: "command-1" });
  // The new journal never holds the remote command.
  realRmSync(journal);
  writeOpenRequest(journal, "replaced");
  await waitFor(() => turn("replaced"), "the new journal was not read", 4_000);
  await runtime.session.emit("assistant.message_delta", { messageId: "reply", deltaContent: "streamed" });
  await emit("tool.execution_start", { toolCallId: "tool", toolName: "bash" });
  await waitFor(
    () => shows("streamed")(turn("replaced")), "live text was withheld after the journal was replaced", 4_000
  );
});

test("live text is still shown when the journal is lost before a remote command is read from it", {
  concurrency: false,
}, async (t) => {
  const { runtime, emit, runTimers, waitFor } = await journalTracker(t);
  await remoteCommand(emit);
  realRmSync(durableJournal(runtime), { force: true });
  runTimers();
  // The transcript follows live events from here, and it never read the remote command.
  await runtime.session.emit("assistant.message_delta", { messageId: "late", deltaContent: "streamed" });
  await runtime.session.emit("tool.execution_start", { toolCallId: "tool", toolName: "bash" });
  await waitFor(
    () => transcriptTurnsOf(runtime).some(shows("streamed")),
    "live text was withheld after the journal was lost", 4_000
  );
});

test("a remote command of one conversation does not withhold live text in the next", {
  concurrency: false,
}, async (t) => {
  const { runtime, emit, turn, waitFor } = await journalTracker(t);
  await remoteCommand(emit);
  // The next conversation's journal holds a request that is still running.
  const next = uuid();
  const journal = durableJournal({ ...runtime, copilotSessionId: next });
  writeOpenRequest(journal, "running");
  runtime.session.sessionId = next;
  await runtime.session.emit("session.start", { sessionId: next });
  await waitFor(() => turn("running"), "the next conversation was not read", 4_000);

  await runtime.session.emit("assistant.message_delta", { messageId: "live", deltaContent: "streamed" });
  const started = await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  fs.appendFileSync(journal, JSON.stringify(started) + "\n");
  await waitFor(() => shows("streamed")(turn("running")), "live text was withheld in the next conversation", 4_000);
});

test("without a journal a remote command's live reply is not withheld with the typed request before it", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const emit = (type, data) => runtime.session.emit(type, data);
  const typed = await emit("user.message", { content: "typed" });
  await emit("assistant.turn_start", { turnId: "0" });
  await remoteCommand(emit);
  await emit("assistant.turn_start", { turnId: "0" });
  // The reply's first message opens its turn; the text that streams next is shown there.
  await emit("assistant.message", { messageId: "reply", content: "Remote reply." });
  await emit("assistant.message_delta", { messageId: "live", deltaContent: "streamed" });
  await waitFor(() => transcriptTurnsOf(runtime).some((turn) => turn.id !== typed.id && shows("streamed")(turn)),
    "the remote reply's live text was not shown in a turn of its own", 4_000);
});

test("in journal mode a request ends at its idle, and a stopped one keeps its stop before the next prompt", {
  concurrency: false,
}, async (t) => {
  const { runtime, emit, turn, waitFor } = await journalTracker(t);
  const asked = await emit("user.message", { content: "say OK" });
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.message", { messageId: "ok", content: "OK" });
  const answered = await emit("assistant.turn_end", { turnId: "0" });
  await waitFor(() => shows("OK")(turn(asked.id)), "the answer was not read", 4_000);
  const idle = await runtime.session.emit("session.idle", {}, { parentId: answered.id });
  const done = await waitFor(() => turn(asked.id)?.endedAt && turn(asked.id), "the idle did not end the request", 4_000);
  assert.equal(done.endedAt, idle.timestamp);
  assert.equal(realExistsSync(liveTranscriptFile(transcriptFile(runtime))), false);

  // This stop arrives after its parent is read, and the next prompt is journaled before the journal is read again.
  const stopped = await emit("user.message", { content: "work" });
  await emit("assistant.turn_start", { turnId: "1" });
  await emit("assistant.message", { messageId: "partial", content: "Partial." });
  const cut = await emit("assistant.turn_end", { turnId: "1" });
  await waitFor(() => shows("Partial.")(turn(stopped.id)), "the partial answer was not read", 4_000);
  const abort = await runtime.session.emit("session.idle", { aborted: true }, { parentId: cut.id });
  const next = await emit("user.message", { content: "next" });
  await waitFor(() => turn(next.id), "the next prompt was not read", 4_000);
  const ended = turn(stopped.id);
  assert.deepEqual([ended.endedAt, ended.isAborted, shows("Partial.")(ended)], [abort.timestamp, true, true]);

  // An end that arrives once a later event is read is stale, and the newer request stays open.
  await runtime.session.emit("session.idle", {}, { parentId: cut.id });
  const reads = runtime.durableReadsFinished;
  await emit("assistant.message", { messageId: "working", content: "Working." });
  await waitFor(() => runtime.durableReadsFinished > reads, "the journal was not read again", 4_000);
  assert.equal(turn(next.id).endedAt, null);
});

test("an autopilot request ends at its stop, not at an idle between its steps", {
  concurrency: false,
}, async (t) => {
  const { runtime, emit, turn, waitFor } = await journalTracker(t);
  const asked = await emit("user.message", { content: "two steps" });
  await emit("assistant.turn_start", { turnId: "0" });
  const step = await emit("assistant.turn_end", { turnId: "0" });
  await runtime.session.emit("session.idle", { mode: "autopilot" }, { parentId: step.id });
  await emit("user.message", { content: "continue", source: "autopilot" });
  await emit("assistant.turn_start", { turnId: "1" });
  await emit("assistant.message", { messageId: "done", content: "DONE" });
  const last = await emit("assistant.turn_end", { turnId: "1" });
  const stop = await runtime.session.emit("session.autopilot_stopped", { reason: "task_complete" }, { parentId: last.id });
  await runtime.session.emit("session.idle", { mode: "autopilot" }, { parentId: last.id });
  const done = await waitFor(() => turn(asked.id)?.endedAt && turn(asked.id), "the stop did not end the request", 4_000);
  assert.deepEqual([done.endedAt, done.isAborted, shows("DONE")(done)], [stop.timestamp, false, true]);
});

test("a request that ended before its journal existed stays ended once the journal is read", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  pinCopilotHome(t, runtime);
  const events = [];
  const emit = async (type, data) => events[events.push(await runtime.session.emit(type, data)) - 1];
  const asked = await emit("user.message", { content: "say READY" });
  await emit("assistant.turn_start", { turnId: "0" });
  await emit("assistant.message", { messageId: "ready", content: "READY" });
  const answered = await emit("assistant.turn_end", { turnId: "0" });
  const idle = await runtime.session.emit("session.idle", {}, { parentId: answered.id });
  const ended = () => transcriptTurnsOf(runtime).find((turn) => turn.id === asked.id)?.endedAt;
  await waitFor(ended, "the live idle did not end the request");
  realMkdirSync(join(durableJournal(runtime), ".."), { recursive: true });
  realWriteFileSync(durableJournal(runtime), events.map((event) => JSON.stringify(event) + "\n").join(""));
  runtime.intervalCallback();
  await waitFor(() => runtime.durableReadsFinished > 0, "the journal was not read", 4_000);
  assert.equal(ended(), idle.timestamp);
});

test("a tracker started after its request ended takes the end from Copilot's event buffer", {
  concurrency: false,
}, async (t) => {
  const at = (seconds) => new Date(Date.UTC(2026, 11, 20, 21, 47, seconds)).toISOString();
  const idle = { id: "idle", type: "session.idle", timestamp: at(4), parentId: "answered", ephemeral: true, data: {} };
  const runtime = await createRuntime(t, (session, fixture) => {
    realMkdirSync(join(durableJournal(fixture), ".."), { recursive: true });
    realWriteFileSync(durableJournal(fixture), [
      { id: "asked", type: "user.message", timestamp: at(0), data: { content: "say DIRECT-OK" } },
      { id: "answer", type: "assistant.message", timestamp: at(2), data: { messageId: "a", content: "DIRECT-OK" } },
      { id: "answered", type: "assistant.turn_end", timestamp: at(3), data: { turnId: "0" } },
    ].map((event) => JSON.stringify(event) + "\n").join(""));
    session.questionEvents.push(idle);
  });
  pinCopilotHome(t, runtime);
  const done = await waitFor(() => transcriptTurnsOf(runtime).find((turn) => turn.id === "asked" && turn.endedAt),
    "the buffered idle did not end the request", 4_000);
  assert.equal(done.endedAt, idle.timestamp);
});

test("a request whose end is gone ends once two heartbeats find the session idle, at the first", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session, fixture) => {
    writeOpenRequest(durableJournal(fixture), "earlier");
    session.activityHandler = async () => ({ abortable: false, hasActiveWork: true });
  });
  pinCopilotHome(t, runtime);
  // A scheduled request that fails and whose idle never comes.
  const events = [
    await runtime.session.emit("user.message", { content: "nightly", source: "schedule-1" }),
    await runtime.session.emit("assistant.turn_start", { turnId: "0" }),
    await runtime.session.emit("session.error", queryFailure),
  ];
  fs.appendFileSync(durableJournal(runtime), events.map((event) => JSON.stringify(event) + "\n").join(""));
  runtime.session.processing = false;
  const asked = () => transcriptTurnsOf(runtime).find((turn) => turn.id === events[0].id);
  await waitFor(asked, "the request was not read", 4_000);
  for (let beat = 0; beat < 3; beat += 1) {
    runtime.intervalCallback();
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  assert.equal(asked().endedAt, null, "a session with work in flight was ended");
  runtime.session.activityHandler = async () => ({ abortable: false, hasActiveWork: false });
  // Each heartbeat that finds the session idle reads Copilot's activity once.
  const heartbeat = async () => {
    const reads = activityReads(runtime).length;
    runtime.intervalCallback();
    await waitFor(() => activityReads(runtime).length > reads, "a heartbeat did not read Copilot's activity");
  };
  const idleFrom = new Date().toISOString();
  await heartbeat();
  assert.equal(asked().endedAt, null, "one idle reading ended the request");
  const secondFrom = new Date().toISOString();
  await heartbeat();
  const ended = await waitFor(() => asked().endedAt, "two idle readings did not end the request");
  assert.ok(idleFrom <= ended && ended < secondFrom, `ended at ${ended}, not between ${idleFrom} and ${secondFrom}`);
  await waitFor(() => readSnapshot(runtime).lastTurnError, "the request's failure was not published");
});

test("background agents keep a failure quiet until the request ends", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("user.message", { content: "fan out" });
  await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  await runtime.session.emit("assistant.turn_start", { turnId: "0" }, { agentId: "reviewer" });
  await runtime.session.emit("assistant.turn_end", { turnId: "0" });
  await runtime.session.emit("session.error", queryFailure);
  await runtime.session.emit("assistant.idle");
  assert.equal(readSnapshot(runtime).foregroundTurnActive, false);
  assert.equal(readSnapshot(runtime).lastTurnError, undefined);
  await runtime.session.emit("session.idle");
  await waitFor(() => readSnapshot(runtime).lastTurnError?.statusCode === 400,
    "the failure did not appear once the request ended");
});

test("a tracker started mid-request does not split it at the next turn start", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session, fixture) => {
    const directory = join(fixture.root, "copilot-home", "session-state", fixture.copilotSessionId);
    realMkdirSync(directory, { recursive: true });
    realWriteFileSync(join(directory, "events.jsonl"), [
      { id: "running", type: "user.message", data: { content: "long task" } },
      { id: "running-start", type: "assistant.turn_start", data: { turnId: "0" } },
      { id: "running-progress", type: "assistant.message", data: { messageId: "a", content: "Working." } },
      { id: "running-end", type: "assistant.turn_end", data: { turnId: "0" } },
    ].map((entry) => JSON.stringify({ ...entry, timestamp: new Date().toISOString() })).join("\n") + "\n");
  });
  const home = process.env.COPILOT_HOME;
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  t.after(() => {
    if (home === undefined) delete process.env.COPILOT_HOME;
    else process.env.COPILOT_HOME = home;
  });
  await workflowReady(runtime);
  const journal = join(runtime.root, "copilot-home", "session-state", runtime.copilotSessionId, "events.jsonl");
  for (const [type, data] of [
    ["assistant.turn_start", { turnId: "1" }],
    ["assistant.message", { messageId: "b", content: "Still the same request." }],
  ]) {
    fs.appendFileSync(journal, JSON.stringify(await runtime.session.emit(type, data)) + "\n");
  }
  const turn = await waitFor(() => transcriptTurnsOf(runtime).find((entry) =>
    entry.assistantMessages.some((message) => message.content === "Still the same request.")),
  "the continuation was not recorded", 4_000);
  assert.equal(turn.id, "running");
});

test("an attached shell keeps a failure quiet until the request ends", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("user.message", { content: "build in the background" });
  await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  await runtime.session.emit("assistant.turn_end", { turnId: "0" });
  await runtime.session.emit("session.error", queryFailure);
  await runtime.session.emit("assistant.idle");
  assert.equal(readSnapshot(runtime).foregroundTurnActive, false);
  assert.equal(readSnapshot(runtime).lastTurnError, undefined);
  await runtime.session.emit("session.idle");
  assert.equal(readSnapshot(runtime).lastTurnError?.statusCode, 400,
    "the idle publish must already see the request as ended");
});

for (const durable of [false, true]) {
  test(`a queued prompt's hook failure never marks the request before it (${durable ? "durable" : "live"})`, {
    concurrency: false,
  }, async (t) => {
    const runtime = await createRuntime(t, (session, fixture) => {
      if (!durable) return;
      const directory = join(fixture.root, "copilot-home", "session-state", fixture.copilotSessionId);
      realMkdirSync(directory, { recursive: true });
      realWriteFileSync(join(directory, "events.jsonl"), JSON.stringify({
        id: "earlier", type: "user.message", timestamp: new Date().toISOString(),
        data: { content: "earlier" },
      }) + "\n");
    });
    let journal = null;
    if (durable) {
      const home = process.env.COPILOT_HOME;
      process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
      t.after(() => {
        if (home === undefined) delete process.env.COPILOT_HOME;
        else process.env.COPILOT_HOME = home;
      });
      await workflowReady(runtime);
      journal = join(runtime.root, "copilot-home", "session-state", runtime.copilotSessionId, "events.jsonl");
    }
    const emit = async (type, data, extra) => {
      const event = await runtime.session.emit(type, data, extra);
      if (journal && type !== "session.idle") fs.appendFileSync(journal, JSON.stringify(event) + "\n");
      return event;
    };
    const first = await emit("user.message", { content: "first" });
    await emit("assistant.turn_start", { turnId: "0" });
    await emit("assistant.message", { messageId: "a", content: "First answer." });
    await emit("assistant.turn_end", { turnId: "0" });
    // The queued prompt's hook runs before the request above goes idle.
    await emit("hook.start", { hookType: "userPromptTransformed" });
    await emit("hook.end", { hookType: "userPromptTransformed", success: false });
    const hook = await emit("session.error", { errorType: "query", message: "Prompt hook failed" });
    await emit("session.idle");
    const entry = await waitFor(
      () => transcriptTurnsOf(runtime).find((turn) => turn.id === hook.id),
      "the queued prompt's failure did not get its own entry", 4_000
    );
    assert.equal(entry.error.message, "Prompt hook failed");
    assert.equal("error" in transcriptTurnsOf(runtime).find((turn) => turn.id === first.id), false);
  });
}

test("a failure outlives the turn cap and a later resume notice", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  for (let index = 0; index < 200; index += 1) {
    await runtime.session.emit("user.message", { content: `request ${index}` });
    await runtime.session.emit("assistant.message", { messageId: `answer-${index}`, content: "Done." });
    await runtime.session.emit("session.idle");
  }
  const gate = await runtime.session.emit("session.error", {
    errorType: "authentication", message: "You must be logged in to send messages.",
  });
  const turns = await waitFor(() => {
    const current = transcriptTurnsOf(runtime);
    return current.at(-1)?.id === gate.id && current;
  }, "the failure was trimmed from a full transcript");
  assert.equal(turns.length, 200);
  assert.equal(turns[0].userContent, "request 1");
  await waitFor(() => readSnapshot(runtime).lastTurnError?.errorType === "authentication",
    "a full transcript hid the failure");

  await runtime.session.emit("session.resume", {});
  await waitFor(() => transcriptTurnsOf(runtime).at(-1)?.id.startsWith("session-resume-"),
    "the resume notice did not appear");
  await runtime.session.emit("session.usage_info", { currentTokens: 1, tokenLimit: 10 });
  assert.equal(readSnapshot(runtime).lastTurnError?.errorType, "authentication",
    "a resume notice is not a request that succeeded");
});

function requestClose(runtime) {
  const name = `${runtime.appSessionId}.close-session-request`;
  realWriteFileSync(join(runtime.sessions, name), "");
  trigger(runtime, name);
}

function pendingURLQuestion(requestId = "url-request", toolCallId = "call-url") {
  return {
    requestId,
    toolCallId,
    message: "Paste a URL",
    requestedSchema: {
      type: "object",
      properties: { url: { type: "string", title: "URL" } },
    },
  };
}

function questionEvent(type, data) {
  return { id: uuid(), type, timestamp: new Date().toISOString(), data };
}

function writeDurableQuestion(runtime, question = pendingURLQuestion()) {
  const directory = join(
    runtime.root, "copilot-home", "session-state", runtime.copilotSessionId
  );
  realMkdirSync(directory, { recursive: true });
  const event = {
    id: uuid(),
    type: "tool.execution_start",
    timestamp: "2026-09-01T01:00:00.000Z",
    data: {
      toolName: "ask_user",
      toolCallId: question.toolCallId,
      arguments: {
        message: question.message,
        requestedSchema: { properties: question.requestedSchema.properties },
      },
    },
  };
  const path = join(directory, "events.jsonl");
  realWriteFileSync(path, `${JSON.stringify(event)}\n`);
  return { path, event };
}

test("late attach recovers a free-text form and answers its real request exactly once", {
  concurrency: false,
}, async (t) => {
  const question = pendingURLQuestion();
  let durable;
  const runtime = await createRuntime(t, (session, runtime) => {
    durable = writeDurableQuestion(runtime, question);
    session.questionEvents.push({
      ...questionEvent("elicitation.requested", question),
      // Older than the durable ask_user, so suppression relies on the matching toolCallId.
      timestamp: "2026-08-31T23:59:59.000Z",
    });
  });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 1
    && readSnapshot(runtime).trackedElicitations[0].requestId === question.requestId,
  "late attach did not recover the real form");
  let snapshot = readSnapshot(runtime);
  assert.equal(snapshot.trackedElicitations.length, 1);
  assert.equal(snapshot.trackedElicitations[0].requestId, question.requestId);
  assert.deepEqual(snapshot.trackedElicitations[0].schema, {
    ...question.requestedSchema,
    "x-copilot-projects-property-order": ["url"],
  });
  await waitFor(() => runtime.durableReadsFinished > 0, "initial durable read did not finish");
  const readsBefore = runtime.durableReadsFinished;
  realWriteFileSync(durable.path, `${JSON.stringify({ ...durable.event, id: uuid() })}\n`, { flag: "a" });
  const writesBefore = runtime.activityWrites.length;
  const savedEnvironment = saveEnvironment(["COPILOT_HOME"]);
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  try {
    runtime.intervalCallback();
    await waitFor(() => runtime.durableReadsFinished > readsBefore, "durable rescan did not finish");
    await new Promise((resolve) => setImmediate(resolve));
  } finally {
    restoreEnvironment(savedEnvironment);
  }
  const newWrites = runtime.activityWrites.slice(writesBefore);
  assert.ok(newWrites.length > 0);
  assert.ok(newWrites.some((entry) =>
    entry.trackedElicitations.some((request) => request.requestId === question.requestId)
  ));
  assert.ok(newWrites.every((entry) =>
    entry.trackedElicitations.every((request) => !request.requestId.startsWith("synthetic::"))
  ));

  const fields = operationFields(runtime, "answer-elicitation");
  writeHandoff(runtime, runtime.elicitationPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId: question.requestId,
    action: "accept",
    content: { url: "https://example.com" },
    ...fields,
  });
  trigger(runtime, `${runtime.appSessionId}.elicitation-response.json`);
  await waitFor(() => receipt(runtime, fields.operationId)?.state === "applied", "answer not applied");
  runtime.intervalCallback();
  assert.deepEqual(runtime.session.elicitationCalls, [{
    requestId: question.requestId,
    result: { action: "accept", content: { url: "https://example.com" } },
  }]);
  snapshot = readSnapshot(runtime);
  assert.deepEqual(snapshot.trackedElicitations, []);
});

test("a form's entry holds the tool call that its request names", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("elicitation.requested", pendingURLQuestion("asked", "call-asked"));
  await runtime.session.emit("elicitation.requested", {
    requestId: "unnamed", message: "Confirm?",
    requestedSchema: { type: "object", properties: { confirmed: { type: "boolean", default: true } } },
  });
  const entries = await waitFor(() => {
    const listed = readSnapshot(runtime).trackedElicitations;
    return listed.length === 2 && listed;
  }, "the forms were not published");
  assert.deepEqual(entries.map((entry) => [entry.requestId, entry.toolCallId]), [
    ["asked", "call-asked"], ["unnamed", null],
  ]);
});

const QUESTION_TEXT_LIMIT = 16_384;
const QUESTION_START_LEFT_OUT = "(The start of this message is left out here. See the session for all of it.)\n\n";
// What is left of the limit for a question's own text under that line.
const QUESTION_END_BYTES = QUESTION_TEXT_LIMIT - Buffer.byteLength(QUESTION_START_LEFT_OUT);

// A draft above the question that asks about it: 17,560 bytes in all with the question the form seen on
// Dec 4 2026 asked. `listed` is what the snapshot holds of it: as many whole lines of its end as fit
// under the line that says its start is left out.
function draftThenQuestion(ask = "Post this draft review?") {
  const lines = Array.from({ length: 247 }, (_, index) =>
    `${String(index).padStart(3, "0")}: ${"x".repeat(65)}\n`);
  const text = lines.join("") + ask;
  assert.equal(Buffer.byteLength(text), 17_537 + Buffer.byteLength(ask));
  let first = 0;
  while (Buffer.byteLength(lines.slice(first).join("") + ask) > QUESTION_END_BYTES) first += 1;
  return { text, listed: QUESTION_START_LEFT_OUT + lines.slice(first).join("") + ask };
}

test("a form whose message is over the limit is listed with the end of it and answered as asked", {
  concurrency: false,
}, async (t) => {
  for (const recovered of [false, true]) {
    const runtime = await createRuntime(t);
    const draft = draftThenQuestion();
    assert.equal(Buffer.byteLength(draft.text), 17_560);
    const asked = {
      requestId: "long-form", toolCallId: "call-long", message: draft.text,
      requestedSchema: {
        type: "object", properties: { decision: { type: "string", enum: ["Post it"] } }, required: ["decision"],
      },
    };
    await runtime.session.emit("elicitation.requested", asked, {}, !recovered);
    if (recovered) runtime.intervalCallback();
    const entry = await waitFor(() => readSnapshot(runtime).trackedElicitations[0],
      `a form with a long message was not listed (recovered=${recovered})`);
    assert.equal(entry.message, draft.listed);
    // All but the message is as the agent asked it.
    assert.equal(entry.requestId, asked.requestId);
    assert.equal(entry.toolCallId, asked.toolCallId);
    assert.deepEqual(entry.schema, {
      ...asked.requestedSchema, "x-copilot-projects-property-order": ["decision"],
    });

    const fields = operationFields(runtime, "answer-elicitation");
    writeHandoff(runtime, runtime.elicitationPath, {
      schemaVersion: 1, copilotSessionId: runtime.copilotSessionId,
      requestId: asked.requestId, action: "accept", content: { decision: "Post it" }, ...fields,
    });
    trigger(runtime, `${runtime.appSessionId}.elicitation-response.json`);
    await waitFor(() => receipt(runtime, fields.operationId)?.state === "applied", "answer not applied");
    assert.deepEqual(runtime.session.elicitationCalls, [{
      requestId: asked.requestId, result: { action: "accept", content: { decision: "Post it" } },
    }]);
  }
});

test("a question whose text is over the limit is listed with the end of it and every choice whole", {
  concurrency: false,
}, async (t) => {
  for (const recovered of [false, true]) {
    const runtime = await createRuntime(t);
    const draft = draftThenQuestion("Continue?");
    // With the text as it was asked, the text and the choices together are over their limit of
    // 32,768 bytes. With the text as it is listed, they are under it.
    const choices = ["Go", "y".repeat(8_000), "n".repeat(8_000)];
    await runtime.session.emit("user_input.requested", {
      requestId: "long-question", question: draft.text, choices, allowFreeform: false,
    }, {}, !recovered);
    if (recovered) runtime.intervalCallback();
    const entry = await waitFor(() => readSnapshot(runtime).trackedUserInputs[0],
      `a question with a long text was not listed (recovered=${recovered})`);
    assert.equal(entry.question, draft.listed);
    assert.equal(entry.requestId, "long-question");
    assert.deepEqual(entry.choices, choices);
    assert.equal(entry.allowFreeform, false);

    const fields = operationFields(runtime, "answer-user-input");
    writeHandoff(runtime, runtime.userInputPath, {
      schemaVersion: 1, copilotSessionId: runtime.copilotSessionId, requestId: "long-question",
      answer: choices[1], wasFreeform: false, ...fields,
    });
    trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
    await waitFor(() => receipt(runtime, fields.operationId)?.state === "applied", "answer not applied");
    assert.deepEqual(runtime.session.userInputCalls, [{
      requestId: "long-question", response: { answer: choices[1], wasFreeform: false },
    }]);
  }
});

test("a question the terminal asks whose message is over the limit is listed with the end of it, without its default", {
  concurrency: false,
}, async (t) => {
  const draft = draftThenQuestion();
  for (const [asked, listed, mode] of [
    ["Post this draft review?", "Post this draft review?", "terminal-default"],
    [draft.text, draft.listed, "terminal"],
  ]) {
    const runtime = await createRuntime(t, (session, runtime) => {
      writeDurableQuestion(runtime, {
        toolCallId: "call-post", message: asked,
        requestedSchema: { properties: { post: { type: "boolean", default: true } } },
      });
      session.questionEventHandler = async () => { throw new Error("event log unavailable"); };
    });
    await waitFor(() => runtime.session.questionEventCalls.length > 0, "cursor read was not attempted");
    const entry = await waitFor(() => readSnapshot(runtime).trackedElicitations[0],
      "the terminal's question was not listed");
    assert.equal(entry.requestId, "synthetic::durable-ask-user::call-post");
    assert.equal(entry.message, listed);
    // The app sends the default only while the terminal shows the listed message.
    assert.equal(entry.mode, mode);
    assert.equal("schema" in entry, mode === "terminal-default");
  }
});

async function listedQuestionTexts(t, texts) {
  const runtime = await createRuntime(t);
  for (const [index, text] of texts.entries()) {
    await runtime.session.emit("elicitation.requested", { ...pendingURLQuestion(`form-${index}`), message: text });
    await runtime.session.emit("user_input.requested", {
      requestId: `question-${index}`, question: text, choices: [], allowFreeform: true,
    });
  }
  const snapshot = readSnapshot(runtime);
  assert.deepEqual(snapshot.trackedElicitations.map((entry) => entry.requestId), texts.map((_, index) => `form-${index}`));
  assert.deepEqual(snapshot.trackedUserInputs.map((entry) => entry.requestId), texts.map((_, index) => `question-${index}`));
  const questions = snapshot.trackedUserInputs.map((entry) => entry.question);
  assert.deepEqual(snapshot.trackedElicitations.map((entry) => entry.message), questions);
  return questions;
}

test("a question's text at the limit is listed whole, and one byte over it is listed with its end", {
  concurrency: false,
}, async (t) => {
  const atLimit = "x".repeat(QUESTION_TEXT_LIMIT - 6) + "\nPost?";
  assert.deepEqual(await listedQuestionTexts(t, [atLimit, `x${atLimit}`]), [
    atLimit,
    QUESTION_START_LEFT_OUT + atLimit.slice(-QUESTION_END_BYTES),
  ]);
});

test("a long question's text is cut between characters, never inside one", {
  concurrency: false,
}, async (t) => {
  // Four bytes a character and no line to start at: each text puts the cut at another byte of a
  // character, by the length of what follows the characters.
  const character = "😀";
  const ends = ["", "a", "aa", "aaa"];
  assert.deepEqual(
    await listedQuestionTexts(t, ends.map((end) => character.repeat(5_000) + end)),
    ends.map((end) => QUESTION_START_LEFT_OUT
      + character.repeat(Math.floor((QUESTION_END_BYTES - end.length) / 4)) + end));
});

test("a long question's text starts at a line only where one starts near the cut", {
  concurrency: false,
}, async (t) => {
  // The cut is in a line of 9,000 bytes, more than 6,000 bytes before its end: too far to start there.
  const farFromALine = `${"x".repeat(9_000)}\n${"y".repeat(10_000)}\nPost?`;
  // The cut is where a line starts: that line is kept.
  const end = `first kept line\n${"z".repeat(QUESTION_END_BYTES - 22)}\nPost?`;
  assert.equal(Buffer.byteLength(end), QUESTION_END_BYTES);
  assert.deepEqual(await listedQuestionTexts(t, [farFromALine, `${"left out ".repeat(20)}\n${end}`]), [
    QUESTION_START_LEFT_OUT + farFromALine.slice(-QUESTION_END_BYTES),
    QUESTION_START_LEFT_OUT + end,
  ]);
});

test("published form schemas record the agent's property order and drop forged orders", {
  concurrency: false,
}, async (t) => {
  const question = {
    requestId: "ordered",
    message: "Where does it happen?",
    requestedSchema: {
      type: "object",
      properties: {
        where: { type: "string" },
        symptom: { type: "string" },
        example: { type: "string" },
      },
      "x-copilot-projects-property-order": ["example"],
    },
  };
  const unorderable = (requestId, extra) => ({
    requestId,
    message: "Anything else?",
    requestedSchema: {
      type: "object",
      ...extra,
      "x-copilot-projects-property-order": ["forged"],
    },
  });
  const runtime = await createRuntime(t, (session) => {
    for (const data of [
      question,
      unorderable("no-properties", {}),
      unorderable("array-properties", { properties: [] }),
    ]) {
      session.questionEvents.push(questionEvent("elicitation.requested", data));
    }
  });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 3,
    "recovered forms were not published");
  const entries = readSnapshot(runtime).trackedElicitations;
  const schemaFor = (requestId) =>
    entries.find((entry) => entry.requestId === requestId)?.schema;
  assert.deepEqual(schemaFor("ordered")["x-copilot-projects-property-order"], [
    "where", "symptom", "example",
  ]);
  assert.deepEqual(schemaFor("ordered").properties, question.requestedSchema.properties);
  assert.deepEqual(schemaFor("no-properties"), { type: "object" });
  assert.deepEqual(schemaFor("array-properties"), { type: "object", properties: [] });
});

test("unsupported or failed cursor recovery keeps the original terminal fallback", {
  concurrency: false,
}, async (t) => {
  for (const error of [
    Object.assign(new Error("method not found"), { code: -32601 }),
    new Error("event log unavailable"),
  ]) {
    const runtime = await createRuntime(t, (session, runtime) => {
      writeDurableQuestion(runtime);
      session.questionEventHandler = async () => { throw error; };
    });
    await waitFor(() => runtime.session.questionEventCalls.length > 0, "cursor read was not attempted");
    await new Promise((resolve) => setImmediate(resolve));
    const requests = readSnapshot(runtime).trackedElicitations;
    assert.equal(requests.length, 1);
    assert.equal(requests[0].requestId, "synthetic::durable-ask-user::call-url");
    assert.equal(requests[0].mode, "terminal");
  }
});

test("recovering an unrelated question does not suppress a terminal prompt", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session, runtime) => {
    writeDurableQuestion(runtime);
    session.questionEvents.push({
      ...questionEvent("elicitation.requested", pendingURLQuestion("other", "different-tool")),
      // Older than the durable ask_user, so only a matching toolCallId could suppress it.
      timestamp: "2026-08-31T23:59:59.000Z",
    });
  });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 2,
    "unrelated question was not recovered");
  assert.deepEqual(readSnapshot(runtime).trackedElicitations.map((entry) => entry.requestId), [
    "other", "synthetic::durable-ask-user::call-url",
  ]);
});

test("cursor reads recover text, boolean, choice, and multiselect when live notifications disappear", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  for (const [kind, field, answer] of [
    ["text", { type: "string" }, "https://example.com"],
    ["boolean", { type: "boolean", default: true }, true],
    ["boolean-other", { type: "boolean", default: true }, "Keep the deferred threads open."],
    ["boolean-other-literal", { type: "boolean" }, "false"],
    ["choice", { type: "string", enum: ["a", "b"] }, "b"],
    ["multiple", { type: "array", items: { type: "string", enum: ["a", "b"] } }, ["a", "b"]],
  ]) {
    const requestId = `missing-${kind}`;
    await runtime.session.emit("elicitation.requested", {
      requestId, toolCallId: `call-${kind}`, message: `Question ${kind}`,
      requestedSchema: { type: "object", properties: { answer: field } },
    }, {}, false);
    runtime.intervalCallback();
    const request = await waitFor(() => readSnapshot(runtime).trackedElicitations
      .find((entry) => entry.requestId === requestId), `missing ${kind} form`);
    assert.deepEqual(request.schema.properties.answer, field);
    const fields = operationFields(runtime, "answer-elicitation");
    writeHandoff(runtime, runtime.elicitationPath, {
      schemaVersion: 1, copilotSessionId: runtime.copilotSessionId,
      requestId, action: "accept", content: { answer }, ...fields,
    });
    trigger(runtime, `${runtime.appSessionId}.elicitation-response.json`);
    await waitFor(() => receipt(runtime, fields.operationId)?.state === "applied", "answer not applied");
    assert.deepEqual(runtime.session.elicitationCalls.at(-1).result.content, { answer });
    await runtime.session.emit("elicitation.completed", { requestId, action: "accept" }, {}, false);
    runtime.intervalCallback();
    await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 0, "answered form remained");
    await new Promise((resolve) => setImmediate(resolve));
  }
  assert.equal(runtime.session.elicitationCalls.length, 6);
  assert.ok(runtime.session.questionEventCalls.every((call) =>
    call.sessionId === runtime.copilotSessionId && call.includeEphemeral === true
      && call.types.length === 6 && call.agentScope === "all"
  ));
});

test("cursor catch-up never publishes a question completed on a later page", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    const requested = { id: uuid(), type: "elicitation.requested", timestamp: "2026-09-15T00:00:00Z", data: pendingURLQuestion() };
    const completed = { id: uuid(), type: "elicitation.completed", timestamp: "2026-09-15T00:00:01Z", data: { requestId: "url-request" } };
    session.questionEventHandler = async ({ cursor }) => cursor == null
      ? { events: [requested], cursor: "page-two", hasMore: true, cursorStatus: "ok" }
      : { events: [completed], cursor: "tail", hasMore: false, cursorStatus: "ok" };
  });
  await waitFor(() => runtime.session.questionEventCalls.length === 2, "catch-up did not read both pages");
  await new Promise((resolve) => setImmediate(resolve));
  assert.ok(runtime.activityWrites.every((snapshot) => snapshot.trackedElicitations.length === 0));
});

test("cursor replay cannot resurrect a live completion while reading", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  let finish;
  const question = await runtime.session.emit("elicitation.requested", pendingURLQuestion(), {}, false);
  runtime.session.questionEventHandler = () => new Promise((resolve) => { finish = resolve; });
  runtime.intervalCallback();
  await waitFor(() => finish, "cursor read did not start");
  await runtime.session.emit("elicitation.completed", { requestId: question.data.requestId });
  finish({ events: [question], cursor: "tail", hasMore: false, cursorStatus: "ok" });
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
});

test("cursor replay cannot resurrect an answer applied while reading", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const question = await runtime.session.emit("elicitation.requested", pendingURLQuestion());
  let finish;
  runtime.session.questionEventHandler = () => new Promise((resolve) => { finish = resolve; });
  runtime.intervalCallback();
  await waitFor(() => finish, "cursor read did not start");
  const fields = operationFields(runtime, "answer-elicitation");
  writeHandoff(runtime, runtime.elicitationPath, {
    schemaVersion: 1, copilotSessionId: runtime.copilotSessionId,
    requestId: question.data.requestId, action: "accept", content: { url: "https://example.com" }, ...fields,
  });
  trigger(runtime, `${runtime.appSessionId}.elicitation-response.json`);
  await waitFor(() => receipt(runtime, fields.operationId)?.state === "applied", "answer not applied");
  finish({ events: [question], cursor: "tail", hasMore: false, cursorStatus: "ok" });
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
  assert.equal(runtime.session.elicitationCalls.length, 1);
});

test("cursor rotation ignores old pages and recovers the new conversation", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const oldId = runtime.copilotSessionId;
  const newId = uuid();
  let finish;
  const nextQuestion = { id: uuid(), type: "elicitation.requested", timestamp: new Date().toISOString(), data: pendingURLQuestion("new") };
  runtime.session.questionEventHandler = ({ sessionId }) => sessionId === oldId
    ? new Promise((resolve) => { finish = resolve; })
    : Promise.resolve({ events: [nextQuestion], cursor: "new-tail", hasMore: false, cursorStatus: "ok" });
  runtime.intervalCallback();
  await waitFor(() => finish, "old read did not start");
  runtime.session.sessionId = newId;
  await runtime.session.emit("session.start", { sessionId: newId });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.some((entry) => entry.requestId === "new"), "new cursor not read");
  finish({ events: [{ ...nextQuestion, data: pendingURLQuestion("old") }], cursor: "old-tail", hasMore: false, cursorStatus: "ok" });
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(readSnapshot(runtime).trackedElicitations.map((entry) => entry.requestId), ["new"]);
});

test("an expired cursor is rebased without applying an incomplete page", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const question = { id: uuid(), type: "elicitation.requested", timestamp: new Date().toISOString(), data: pendingURLQuestion("expired") };
  runtime.session.questionEventHandler = async () => ({
    events: [question], cursor: "expired-tail", hasMore: false, cursorStatus: "expired",
  });
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
  runtime.session.questionEventHandler = async ({ cursor }) => {
    assert.equal(cursor, undefined);
    return { events: [], cursor: "rebased", hasMore: false, cursorStatus: "ok" };
  };
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
});

test("cursor recovery has a bounded page budget and retries without skipping events", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  let page = 0;
  runtime.session.questionEventHandler = async () => ({
    events: [], cursor: `page-${++page}`, hasMore: true, cursorStatus: "ok",
  });
  runtime.intervalCallback();
  await waitFor(() => page === 10, "cursor page budget was not reached");
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(page, 10);
  let resumedCursor;
  runtime.session.questionEventHandler = async ({ cursor }) => {
    resumedCursor = cursor;
    return { events: [], cursor: "recovered", hasMore: false, cursorStatus: "ok" };
  };
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(resumedCursor, `page-${page}`);
});

test("cursor reading is single-flight and does not block heartbeat publication", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  let finish;
  runtime.session.questionEventHandler = () => new Promise((resolve) => { finish = resolve; });
  const before = runtime.session.questionEventCalls.length;
  runtime.intervalCallback();
  await waitFor(() => finish, "cursor read did not start");
  const writes = runtime.activityWrites.length;
  runtime.intervalCallback();
  runtime.intervalCallback();
  assert.equal(runtime.session.questionEventCalls.length, before + 1);
  await waitFor(() => runtime.activityWrites.length > writes, "heartbeat was not published");
  finish({ events: [], cursor: "tail", hasMore: false, cursorStatus: "ok" });
  await new Promise((resolve) => setImmediate(resolve));
});

test("a late first cursor response still applies without blocking tracker startup", {
  concurrency: false,
}, async (t) => {
  let finish;
  const runtime = await createRuntime(t, (session) => {
    session.questionEventHandler = () => new Promise((resolve) => { finish = resolve; });
  });
  await new Promise((resolve) => setTimeout(resolve, 2050));
  runtime.intervalCallback();
  assert.equal(runtime.session.questionEventCalls.length, 1);
  finish({
    events: [{ id: uuid(), type: "elicitation.requested", timestamp: new Date().toISOString(), data: pendingURLQuestion("late") }],
    cursor: "tail", hasMore: false, cursorStatus: "ok",
  });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.some((entry) => entry.requestId === "late"), "late response ignored");
});

test("polled completions clear live cards", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const childId = uuid();
  await runtime.session.emit("user_input.requested", { requestId: "input", question: "Choose" }, { agentId: childId });
  await runtime.session.emit("elicitation.requested", pendingURLQuestion());
  await runtime.session.emit("user_input.completed", { requestId: "input" }, { agentId: childId }, false);
  await runtime.session.emit("elicitation.completed", { requestId: "url-request", action: "cancel" }, {}, false);
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 0 && readSnapshot(runtime).trackedUserInputs.length === 0, "completed cards remained");
});

test("cursor staging retains the newest pending question after old requests exceed the cap", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    for (let index = 0; index < 70; index++) {
      session.questionEvents.push({
        id: uuid(), type: "elicitation.requested", timestamp: new Date().toISOString(),
        data: pendingURLQuestion(`request-${index}`),
      });
    }
    for (let index = 0; index < 69; index++) {
      session.questionEvents.push({
        id: uuid(), type: "elicitation.completed", timestamp: new Date().toISOString(),
        data: { requestId: `request-${index}` },
      });
    }
  });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 1, "newest question not recovered");
  assert.equal(readSnapshot(runtime).trackedElicitations[0].requestId, "request-69");
});

for (const kind of ["elicitation", "user_input"]) {
  test(`cursor staging overflow recovers older unresolved ${kind} questions`, {
    concurrency: false,
  }, async (t) => {
    const runtime = await createRuntime(t, (session) => {
      for (let index = 0; index < 70; index++) {
        const requestId = `request-${index}`;
        session.questionEvents.push(questionEvent(`${kind}.requested`, kind === "elicitation"
          ? pendingURLQuestion(requestId) : { requestId, question: "Choose", choices: ["Go"] }));
      }
      for (let index = 20; index < 70; index++) {
        session.questionEvents.push(questionEvent(`${kind}.completed`, { requestId: `request-${index}` }));
      }
    });
    const field = kind === "elicitation" ? "trackedElicitations" : "trackedUserInputs";
    await waitFor(() => readSnapshot(runtime)[field].length === 20, "older active questions were lost");
    assert.deepEqual(readSnapshot(runtime)[field].map((entry) => entry.requestId),
      Array.from({ length: 20 }, (_, index) => `request-${index}`));
    assert.ok(runtime.activityWrites.every((snapshot) =>
      snapshot[field].every((entry) => Number(entry.requestId.slice(8)) < 20)));
    const reads = runtime.session.questionEventCalls.length;
    runtime.intervalCallback();
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(runtime.session.questionEventCalls.length, reads + 1);
    assert.equal(runtime.session.questionEventCalls.at(-1).cursor, "120");
  });

  test(`a losing ${kind} answer rejects its receipt without reopening the stale question`, {
    concurrency: false,
  }, async (t) => {
    const runtime = await createRuntime(t);
    const requestId = `already-answered-${kind}`;
    const elicitation = kind === "elicitation";
    const data = elicitation ? pendingURLQuestion(requestId)
      : { requestId, question: "Choose", choices: ["Go"] };
    const field = elicitation ? "trackedElicitations" : "trackedUserInputs";
    await runtime.session.emit(`${kind}.requested`, data, {}, false);
    runtime.intervalCallback();
    await waitFor(() => readSnapshot(runtime)[field].length === 1, "missed question was not recovered");
    runtime.session.elicitationHandler = runtime.session.userInputHandler = async () => ({ success: false });
    const fields = operationFields(runtime, elicitation ? "answer-elicitation" : "answer-user-input");
    const path = elicitation ? runtime.elicitationPath : runtime.userInputPath;
    writeHandoff(runtime, path, {
      schemaVersion: 1, copilotSessionId: runtime.copilotSessionId, requestId,
      ...(elicitation ? { action: "accept", content: { url: "https://example.com" } }
        : { answer: "Go", wasFreeform: false }),
      ...fields,
    });
    trigger(runtime, `${runtime.appSessionId}.${elicitation ? "elicitation" : "user-input"}-response.json`);
    await waitFor(() => receipt(runtime, fields.operationId)?.state === "rejected", "losing answer was not rejected");
    assert.equal(receipt(runtime, fields.operationId).errorCode, "rpc-rejected");
    assert.deepEqual(readSnapshot(runtime)[field], []);
    await runtime.session.emit(`${kind}.requested`, data);
    runtime.intervalCallback();
    await new Promise((resolve) => setImmediate(resolve));
    assert.deepEqual(readSnapshot(runtime)[field], []);
  });

  test(`a live ${kind} completion frees an overflowed staging slot before the replay tail`, {
    concurrency: false,
  }, async (t) => {
    let finishTail;
    let delayed = false;
    const runtime = await createRuntime(t, (session) => {
      const events = Array.from({ length: 51 }, (_, index) => {
        const requestId = `request-${index}`;
        return questionEvent(`${kind}.requested`, kind === "elicitation"
          ? pendingURLQuestion(requestId) : { requestId, question: "Choose", choices: ["Go"] });
      });
      session.questionEventHandler = async ({ cursor }) => {
        if (cursor === undefined) {
          return { events, cursor: "after-requests", hasMore: true, cursorStatus: "ok" };
        }
        if (!delayed) {
          delayed = true;
          return new Promise((resolve) => { finishTail = resolve; });
        }
        return { events: [], cursor: "tail", hasMore: false, cursorStatus: "ok" };
      };
    });
    await waitFor(() => finishTail, "tail read did not pause");
    await runtime.session.emit(`${kind}.completed`, { requestId: "request-50" });
    finishTail({ events: [], cursor: "tail", hasMore: false, cursorStatus: "ok" });
    const field = kind === "elicitation" ? "trackedElicitations" : "trackedUserInputs";
    await waitFor(() => readSnapshot(runtime)[field].length === 50, "live completion hid an overflow vacancy");
    assert.deepEqual(readSnapshot(runtime)[field].map((entry) => entry.requestId),
      Array.from({ length: 50 }, (_, index) => `request-${index}`));
    assert.equal(runtime.session.questionEventCalls.length, 4);
  });
}

test("overflow replay preserves the page budget across a full retained question window", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    for (let index = 0; index < 70; index++) {
      session.questionEvents.push(questionEvent("elicitation.requested", pendingURLQuestion(`request-${index}`)));
    }
    for (let index = 0; index < 3_976; index++) {
      session.questionEvents.push(questionEvent("elicitation.completed", { requestId: `unrelated-${index}` }));
    }
    for (let index = 20; index < 70; index++) {
      session.questionEvents.push(questionEvent("elicitation.completed", { requestId: `request-${index}` }));
    }
  });
  let previousReads = 0;
  for (let heartbeat = 0; heartbeat < 10; heartbeat++) {
    await new Promise((resolve) => setImmediate(resolve));
    const reads = runtime.session.questionEventCalls.length;
    assert.ok(reads - previousReads <= 10, "replay exceeded the per-heartbeat page budget");
    previousReads = reads;
    if (readSnapshot(runtime).trackedElicitations.length === 20) break;
    assert.deepEqual(readSnapshot(runtime).trackedElicitations, [], "published before the replay reached its tail");
    runtime.intervalCallback();
  }
  assert.equal(readSnapshot(runtime).trackedElicitations.length, 20);
  assert.equal(runtime.session.questionEventCalls.length, 82);
  assert.ok(runtime.activityWrites.every((snapshot) =>
    snapshot.trackedElicitations.every((entry) => Number(entry.requestId.slice(8)) < 20)));
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(runtime.session.questionEventCalls.at(-1).cursor, "4096");
});

test("overflow replay reselects again when later pages introduce new completions", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    for (let index = 0; index < 70; index++) {
      session.questionEvents.push(questionEvent("elicitation.requested", pendingURLQuestion(`request-${index}`)));
    }
    for (let index = 0; index < 31; index++) {
      session.questionEvents.push(questionEvent("elicitation.completed", {
        requestId: index === 30 ? "request-69" : `unrelated-${index}`,
      }));
    }
    const read = session.questionEventHandler;
    session.questionEventHandler = async (params) => {
      const result = await read(params);
      if (session.questionEventCalls.length === 3) {
        for (let index = 20; index < 70; index++) {
          session.questionEvents.push(questionEvent("elicitation.completed", { requestId: `request-${index}` }));
        }
      }
      return result;
    };
  });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 20, "moving replay tail lost active questions");
  assert.equal(runtime.session.questionEventCalls.length, 6);
  assert.ok(runtime.activityWrites.every((snapshot) =>
    snapshot.trackedElicitations.every((entry) => Number(entry.requestId.slice(8)) < 20)));
});

test("overflow replay starts at the captured cursor and stops with fifty genuinely pending questions", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("elicitation.completed", { requestId: "old" }, {}, false);
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  const before = runtime.session.questionEventCalls.length;
  for (let index = 0; index < 70; index++) {
    await runtime.session.emit("elicitation.requested", pendingURLQuestion(`request-${index}`), {
      timestamp: "2026-09-15T00:00:00.000Z",
    }, false);
  }
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 50, "bounded pending set not recovered");
  assert.deepEqual(readSnapshot(runtime).trackedElicitations.map((entry) => entry.requestId),
    Array.from({ length: 50 }, (_, index) => `request-${index + 20}`));
  assert.deepEqual(runtime.session.questionEventCalls.slice(before).map((call) => call.cursor), ["1"]);
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(runtime.session.questionEventCalls.length, before + 2);
  assert.equal(runtime.session.questionEventCalls.at(-1).cursor, "71");
});

for (const kind of ["elicitation", "user_input"]) {
  test(`unrelated ${kind} completions cannot keep a full pending set replaying`, {
    concurrency: false,
  }, async (t) => {
    const runtime = await createRuntime(t, (session) => {
      for (let index = 0; index < 70; index++) {
        session.questionEvents.push(questionEvent("elicitation.requested", pendingURLQuestion(`request-${index}`)));
      }
      const read = session.questionEventHandler;
      session.questionEventHandler = async (params) => {
        session.questionEvents.push(questionEvent(`${kind}.completed`, { requestId: uuid() }));
        return read(params);
      };
    });
    await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 50, "unrelated completions prevented publication");
    assert.equal(runtime.session.questionEventCalls.length, 1);
    runtime.intervalCallback();
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(runtime.session.questionEventCalls.length, 2);
    assert.equal(runtime.session.questionEventCalls.at(-1).cursor, "71");
    assert.equal(readSnapshot(runtime).trackedElicitations.length, 50);
  });
}

test("an expired overflow replay discards its old pass state and restarts retained history", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.questionEvents.push(questionEvent("elicitation.completed", { requestId: "old" }));
  });
  const history = (prefix) => [
    ...Array.from({ length: 51 }, (_, index) =>
      questionEvent("elicitation.requested", pendingURLQuestion(`${prefix}-${index}`))),
    ...Array.from({ length: 31 }, (_, index) =>
      questionEvent("elicitation.completed", { requestId: `${prefix}-${index + 20}` })),
  ];
  runtime.session.questionEvents.push(...history("request"));
  const read = runtime.session.questionEventHandler;
  let reads = 0;
  runtime.session.questionEventHandler = async (params) => {
    if (++reads === 2) {
      runtime.session.questionEvents = history("retained");
      return { events: [], cursor: "expired", hasMore: false, cursorStatus: "expired" };
    }
    return read(params);
  };
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
  assert.deepEqual(runtime.session.questionEventCalls.slice(1).map((call) => call.cursor), ["1", "1"]);
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 20, "retained questions not recovered");
  assert.deepEqual(readSnapshot(runtime).trackedElicitations.map((entry) => entry.requestId),
    Array.from({ length: 20 }, (_, index) => `retained-${index}`));
  assert.deepEqual(runtime.session.questionEventCalls.slice(3).map((call) => call.cursor), [undefined, undefined]);
});

test("a duplicate live request cannot replace a polled card or reopen a completed request", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const event = await runtime.session.emit("elicitation.requested", pendingURLQuestion(), {}, false);
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 1, "polled form missing");
  const before = runtime.activityWrites.length;
  await runtime.session.emit("elicitation.requested", { ...event.data, message: "duplicate mutation" });
  assert.equal(readSnapshot(runtime).trackedElicitations[0].message, event.data.message);
  assert.equal(runtime.activityWrites.length, before);
  await runtime.session.emit("elicitation.completed", { requestId: event.data.requestId });
  await runtime.session.emit("elicitation.requested", event.data);
  assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
});

test("cursor recovery answers a legacy free-text question with no live notifications", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("user_input.requested", {
    requestId: "legacy-text", question: "Which URL?", choices: [], allowFreeform: true,
  }, {}, false);
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedUserInputs.length === 1, "legacy question missing");
  const fields = operationFields(runtime, "answer-user-input");
  writeHandoff(runtime, runtime.userInputPath, {
    schemaVersion: 1, copilotSessionId: runtime.copilotSessionId, requestId: "legacy-text",
    answer: "https://example.com", wasFreeform: true, ...fields,
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(() => receipt(runtime, fields.operationId)?.state === "applied", "legacy answer failed");
  assert.deepEqual(runtime.session.userInputCalls, [{
    requestId: "legacy-text", response: { answer: "https://example.com", wasFreeform: true },
  }]);
});

test("cursor recovery replaces only an older card when the pending map is full", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  for (let index = 0; index < 50; index++) {
    await runtime.session.emit("elicitation.requested", pendingURLQuestion(`live-${index}`), {
      timestamp: `2026-09-15T00:00:${String(index).padStart(2, "0")}.000Z`,
    });
  }
  await runtime.session.emit("elicitation.requested", pendingURLQuestion("newest"), {
    timestamp: "2026-09-15T00:01:00.000Z",
  }, false);
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.some((entry) => entry.requestId === "newest"), "newest question was dropped");
  assert.equal(readSnapshot(runtime).trackedElicitations.length, 50);
  assert.ok(!readSnapshot(runtime).trackedElicitations.some((entry) => entry.requestId === "live-0"));
  await runtime.session.emit("elicitation.requested", pendingURLQuestion("older"), {
    timestamp: "2026-09-14T00:00:00.000Z",
  }, false);
  runtime.intervalCallback();
  await new Promise((resolve) => setImmediate(resolve));
  assert.ok(!readSnapshot(runtime).trackedElicitations.some((entry) => entry.requestId === "older"));
});

test("unrelated historical completions do not suppress a terminal-only question", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session, runtime) => {
    writeDurableQuestion(runtime);
    session.questionEvents.push({
      id: uuid(), type: "elicitation.completed", timestamp: "2026-09-15T00:00:00.000Z",
      data: { requestId: "unrelated-completed" },
    });
  });
  assert.equal(readSnapshot(runtime).trackedElicitations[0].requestId, "synthetic::durable-ask-user::call-url");
});

test("a polled real question suppresses its terminal fallback even after a later durable rescan", {
  concurrency: false,
}, async (t) => {
  let durable;
  const runtime = await createRuntime(t, (session, runtime) => {
    durable = writeDurableQuestion(runtime);
    session.questionEvents.push({
      id: uuid(), type: "elicitation.requested", timestamp: "2026-08-31T23:59:59.000Z",
      data: pendingURLQuestion(),
    });
  });
  await waitFor(() => readSnapshot(runtime).trackedElicitations.some((entry) => entry.requestId === "url-request"), "real form missing");
  await waitFor(() => runtime.durableReadsFinished > 0, "durable baseline missing");
  const before = runtime.durableReadsFinished;
  realWriteFileSync(durable.path, `${JSON.stringify({ ...durable.event, id: uuid() })}\n`, { flag: "a" });
  const saved = saveEnvironment(["COPILOT_HOME"]);
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  try {
    runtime.intervalCallback();
    await waitFor(() => runtime.durableReadsFinished > before, "durable rescan missing");
    await new Promise((resolve) => setImmediate(resolve));
  } finally {
    restoreEnvironment(saved);
  }
  assert.deepEqual(readSnapshot(runtime).trackedElicitations.map((entry) => entry.requestId), ["url-request"]);
});

test("invalid cursor pages never advance or publish a partial question", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const question = { id: uuid(), type: "elicitation.requested", timestamp: new Date().toISOString(), data: pendingURLQuestion() };
  for (const invalid of [
    { events: [question], cursor: "bad", hasMore: false, cursorStatus: "unknown" },
    { events: Array(101).fill(question), cursor: "bad", hasMore: false, cursorStatus: "ok" },
  ]) {
    runtime.session.questionEventHandler = async () => invalid;
    runtime.intervalCallback();
    await new Promise((resolve) => setImmediate(resolve));
    assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);
  }
  let lastCursor;
  runtime.session.questionEventHandler = async ({ cursor }) => {
    lastCursor = cursor;
    return { events: [question], cursor: "valid-tail", hasMore: false, cursorStatus: "ok" };
  };
  runtime.intervalCallback();
  await waitFor(() => readSnapshot(runtime).trackedElicitations.length === 1, "valid retry failed");
  assert.equal(lastCursor, "0");
});

async function waitForActivity(runtime, predicate) {
  return waitFor(
    () => predicate(readSnapshot(runtime).runtimeActivity),
    "runtime activity did not settle",
    4_000
  );
}

test("runtime activity distinguishes coordinator iterations from background work", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  const child = uuid();
  await runtime.session.emit("subagent.started", { agentDisplayName: "worker" }, { agentId: child });
  await runtime.session.emit("assistant.turn_start", { turnId: "1" });
  await waitForActivity(runtime, (activity) => activity?.processing === true);
  await runtime.session.emit("assistant.turn_end", { turnId: "1" });
  assert.equal(readSnapshot(runtime).foregroundTurnActive, true);
  assert.equal(readSnapshot(runtime).runtimeActivity.processing, true);
  await runtime.session.emit("assistant.idle");
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  assert.equal(readSnapshot(runtime).foregroundTurnActive, false);
  assert.equal(readSnapshot(runtime).activeSubagents.length, 1);
});

test("a child's idle event cannot idle the coordinator", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("assistant.turn_start");
  await waitForActivity(runtime, (activity) => activity?.processing === true);
  await runtime.session.emit("assistant.idle", {}, { agentId: uuid() });
  assert.equal(readSnapshot(runtime).foregroundTurnActive, true);
  assert.equal(readSnapshot(runtime).runtimeActivity.processing, true);
});

test("two idle heartbeats end a foreground turn whose idle events never arrive", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const turnActive = () => readSnapshot(runtime).foregroundTurnActive;
  // What the CLI logged for one session on Nov 11: the root starts a background
  // agent and ends its turn, and the agent works on for 3.5 hours. The tracker
  // showed the root's turn active for all of it.
  const child = uuid();
  await runtime.session.emit("user.message", { content: "Watch the checks" });
  await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  await waitForActivity(runtime, (activity) => activity?.processing === true);
  await runtime.session.emit("subagent.started", { agentDisplayName: "watcher" }, { agentId: child });
  await runtime.session.emit("assistant.turn_end", { turnId: "0" });
  await runtime.session.emit("user.message", { content: "Watch them" }, { agentId: child });
  await runtime.session.emit("assistant.turn_start", { turnId: "0" }, { agentId: child });
  runtime.session.processing = false;
  await heartbeat(runtime);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  assert.equal(turnActive(), true, "one idle reading can fall between two turns");

  // A turn that starts between two idle readings reads busy, so the second does not end it.
  await runtime.session.emit("assistant.turn_start", { turnId: "1" });
  await waitForActivity(runtime, (activity) => activity?.processing === true);
  runtime.session.processing = false;
  await heartbeat(runtime);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  assert.equal(turnActive(), true);

  const beforeSecondReading = new Date().toISOString();
  await heartbeat(runtime);
  await waitFor(() => turnActive() === false, "the turn stayed active without an idle event");
  assert.equal(readSnapshot(runtime).runtimeActivity.processing, false);
  assert.equal(readSnapshot(runtime).activeSubagents.length, 1, "the background agent still shows");

  // An idle event the CLI sent before that reading, delivered after it, still counts.
  const generation = readSnapshot(runtime).idleGeneration;
  await runtime.session.emit("session.idle", {}, { timestamp: beforeSecondReading });
  assert.equal(readSnapshot(runtime).idleGeneration, generation + 1);
});

test("an agent woken after it completed leaves the list once the runtime says it stopped", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  const listed = () => readSnapshot(runtime).activeSubagents.map((agent) => agent.id);
  // What the CLI logged for 20 agents on Nov 20 and 23: a multi-turn agent
  // completes, its parent's write_agent wakes it for more turns, and the last
  // of those ends with no event after it.
  const child = uuid();
  let status = "running";
  let reads = 0;
  runtime.session.taskListHandler = async () => {
    reads += 1;
    return { tasks: [{ type: "agent", id: child, status }] };
  };
  await emit("subagent.started", { agentDisplayName: "adv-review-gpt" }, { agentId: child });
  await emit("assistant.turn_start", { turnId: "0" }, { agentId: child });
  await emit("assistant.turn_end", { turnId: "0" }, { agentId: child });
  await emit("subagent.completed", {}, { agentId: child });
  await heartbeat(runtime);
  assert.equal(reads, 0, "an agent that completed needs no read");
  await emit("user.message", { content: "Host follow-up" }, { agentId: child });
  await emit("assistant.turn_start", { turnId: "0" }, { agentId: child });
  assert.deepEqual(listed(), [child]);
  assert.equal(readSnapshot(runtime).activeSubagents[0].name, "adv-review-gpt", "a woken agent keeps its name");

  // Between two turns of one run the runtime still reports it running.
  await emit("assistant.turn_end", { turnId: "0" }, { agentId: child });
  await heartbeat(runtime);
  assert.equal(reads, 1);
  assert.deepEqual(listed(), [child]);
  await emit("assistant.turn_start", { turnId: "1" }, { agentId: child });
  await heartbeat(runtime);
  assert.equal(reads, 1, "nor does one inside a turn");
  await emit("assistant.turn_end", { turnId: "1" }, { agentId: child });
  status = "idle";
  await heartbeat(runtime);
  assert.deepEqual(listed(), []);

  // An answer read before a message woke it again must not hide its new run.
  let answer;
  runtime.session.taskListHandler = () => {
    reads += 1;
    return new Promise((resolve) => { answer = resolve; });
  };
  await emit("assistant.turn_start", { turnId: "0" }, { agentId: child });
  await emit("assistant.turn_end", { turnId: "0" }, { agentId: child });
  runtime.intervalCallback();
  await waitFor(() => answer, "task list read did not start");
  await heartbeat(runtime);
  assert.equal(reads, 3, "a read still pending is not sent again");
  await emit("assistant.turn_start", { turnId: "1" }, { agentId: child });
  await emit("assistant.turn_end", { turnId: "1" }, { agentId: child });
  answer({ tasks: [{ type: "agent", id: child, status: "idle" }] });
  await settled();
  assert.deepEqual(listed(), [child]);
});

test("the task list is read for the tracker's own conversation, and once for an agent it leaves out", async (t) => {
  const runtime = await createRuntime(t);
  const emit = (...args) => runtime.session.emit(...args);
  // After /new the SDK's session still names the conversation the tracker left.
  const next = uuid();
  runtime.session.foregroundSessionId = next;
  await emit("session.start", { sessionId: next });
  await waitFor(() => readSnapshot(runtime).copilotSessionId === next, "owner did not rotate");
  const asked = [];
  runtime.session.taskListHandler = async ({ sessionId }) => {
    asked.push(sessionId);
    return { tasks: [] };
  };
  await emit("assistant.turn_start", { turnId: "0" }, { agentId: "sidekick" });
  await emit("assistant.turn_end", { turnId: "0" }, { agentId: "sidekick" });
  await heartbeat(runtime);
  await heartbeat(runtime);
  assert.deepEqual(asked, [next]);
  assert.equal(readSnapshot(runtime).activeSubagents.length, 1);
});

test("late idle query cannot overwrite a new foreground turn", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  let finish;
  runtime.session.processingHandler = () => new Promise((resolve) => { finish = resolve; });
  runtime.intervalCallback();
  await waitFor(() => finish, "idle query did not start");
  await runtime.session.emit("assistant.turn_start");
  const firstNewTurnWrite = runtime.activityWrites.length - 1;
  runtime.session.processingHandler = async () => ({ processing: true });
  finish({ processing: false });
  await waitForActivity(runtime, (activity) => activity?.processing === true);
  assert.ok(runtime.activityWrites.slice(firstNewTurnWrite)
    .every((snapshot) => snapshot.runtimeActivity.processing !== false));
});

test("runtime queries use the new owner even when SDK sessionId still points backward", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  let finishOld;
  const oldId = runtime.copilotSessionId;
  runtime.session.processingHandler = ({ sessionId }) => sessionId === oldId
    ? new Promise((resolve) => { finishOld = resolve; })
    : Promise.resolve({ processing: true });
  runtime.intervalCallback();
  await waitFor(() => finishOld, "old query did not start");
  const next = uuid();
  runtime.session.foregroundSessionId = next;
  runtime.session.processing = true;
  const firstNewCall = runtime.session.runtimeCalls.length;
  await runtime.session.emit("session.start", { sessionId: next });
  await waitFor(() => readSnapshot(runtime).copilotSessionId === next, "owner did not rotate");
  finishOld({ processing: false });
  await waitForActivity(runtime, (activity) => activity?.processing === true);
  assert.ok(runtime.session.runtimeCalls.slice(firstNewCall)
    .every((call) => call.sessionId === next));
  assert.equal(runtime.session.sessionId, oldId);
});

test("runtime failures are unknown and a later observation recovers", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  runtime.session.processingHandler = async () => { throw new Error("injected query failure"); };
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.error?.includes("injected query failure"));
  assert.equal(readSnapshot(runtime).runtimeActivity.processing, null);
  runtime.session.processingHandler = async () => ({ processing: false });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
});

test("runtime timeout does not republish the old idle observation as fresh", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  runtime.session.processingHandler = () => new Promise(() => {});
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.error?.includes("timed out"));
  assert.equal(readSnapshot(runtime).runtimeActivity.processing, null);
});

test("unsupported runtime API explicitly retains legacy activity behavior", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.processingHandler = async () => {
      throw Object.assign(new Error("method not found"), { code: -32601 });
    };
  });
  await waitForActivity(runtime, (activity) => activity?.error === "unsupported");
  const calls = runtime.session.runtimeCalls.length;
  runtime.intervalCallback();
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.session.runtimeCalls.length, calls);
});

test("remote sessions never turn the local processing false into idle authority", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.metadataHandler = async ({ sessionId }) => ({ sessionId, isRemote: true });
  });
  await waitForActivity(runtime, (activity) => activity?.error === "remote");
  assert.equal(readSnapshot(runtime).runtimeActivity.processing, null);
  runtime.session.metadataHandler = async ({ sessionId }) => ({ sessionId, isRemote: false });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.processing === false);
});

test("mismatched runtime response ownership fails closed", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.metadataHandler = async () => ({ sessionId: uuid(), isRemote: false });
  });
  await waitForActivity(runtime, (activity) => activity?.error?.includes("invalid runtime session metadata"));
  assert.equal(readSnapshot(runtime).runtimeActivity.processing, null);
});

test("an idle heartbeat is one write, carrying the observation taken that tick", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  const calls = runtime.session.runtimeCalls.length;
  const writes = runtime.activityWrites.length;
  await new Promise((resolve) => setTimeout(resolve, 5));
  const tickStart = Date.now();
  runtime.intervalCallback();
  await waitFor(() => runtime.activityWrites.length > writes, "observation was not published");
  // Long enough for the heartbeat timer to fire, had the observation not cancelled it.
  await new Promise((resolve) => setTimeout(resolve, 300));
  assert.equal(runtime.session.runtimeCalls.length - calls, 2);
  assert.equal(runtime.activityWrites.length - writes, 1);
  const published = runtime.activityWrites.at(-1);
  assert.ok(published.workflow.observedAtMilliseconds >= tickStart);
  assert.equal(published.runtimeActivity.observedAtMilliseconds, published.workflow.observedAtMilliseconds);
  assert.ok(Date.parse(published.updatedAt) - published.workflow.observedAtMilliseconds < 2_000);
  assert.ok(published.workflow.capabilities.includes("session-send"));
  assert.equal(published.workflow.sendReady, true);
});

test("a hung runtime query leaves each heartbeat's liveness publish to its timer", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  let release;
  runtime.session.processingHandler = () => new Promise((resolve) => { release = resolve; });
  const writes = runtime.activityWrites.length;
  const previous = readSnapshot(runtime).workflow.observedAtMilliseconds;
  await new Promise((resolve) => setTimeout(resolve, 5));
  const firstTick = Date.now();
  runtime.intervalCallback();
  assert.equal(typeof release, "function", "the tick did not start its query");
  const calls = runtime.session.runtimeCalls.length;
  await waitFor(() => runtime.activityWrites.length - writes >= 1, "liveness was not published");
  const secondTick = Date.now();
  runtime.intervalCallback();
  await waitFor(() => runtime.activityWrites.length - writes >= 2, "liveness was not published");
  for (const [index, tick] of [firstTick, secondTick].entries()) {
    const liveness = runtime.activityWrites[writes + index];
    assert.ok(Date.parse(liveness.updatedAt) >= tick);
    assert.equal(liveness.workflow.observedAtMilliseconds, previous);
  }
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.session.runtimeCalls.length, calls, "the hung query was not single-flight");
  assert.equal(runtime.activityWrites.length - writes, 2);

  release({ processing: false });
  await waitFor(() => runtime.activityWrites.length - writes >= 3, "observation was not published");
  await new Promise((resolve) => setTimeout(resolve, 20));
  // Both ticks joined one query, so it adds one write, not one per tick.
  assert.equal(runtime.activityWrites.length - writes, 3);
  const published = runtime.activityWrites.at(-1);
  assert.ok(published.workflow.observedAtMilliseconds >= firstTick);
  assert.ok(published.workflow.observedAtMilliseconds < secondTick);
});

test("a heartbeat or task-list read armed before shutdown does not write the snapshot back", {
  concurrency: false,
}, async (t) => {
  let shutdown;
  const once = process.once;
  process.once = function (event, listener) {
    if (event === "SIGTERM") shutdown = listener;
    return once.call(this, event, listener);
  };
  t.after(() => { process.once = once; });
  const runtime = await createRuntime(t);
  // Shutdown removes the snapshot, then waits on this RPC before it exits.
  runtime.session.rpc.eventLog.releaseInterest = () => new Promise(() => {});
  runtime.session.processingHandler = () => new Promise(() => {});
  const child = uuid();
  let answer;
  runtime.session.taskListHandler = () => new Promise((resolve) => { answer = resolve; });
  await runtime.session.emit("assistant.turn_start", { turnId: "0" }, { agentId: child });
  await runtime.session.emit("assistant.turn_end", { turnId: "0" }, { agentId: child });
  runtime.intervalCallback();
  shutdown();
  answer({ tasks: [{ type: "agent", id: child, status: "idle" }] });
  assert.equal(realExistsSync(runtime.snapshotPath), false);
  await new Promise((resolve) => setTimeout(resolve, 300));
  assert.equal(realExistsSync(runtime.snapshotPath), false);
});

test("a heartbeat observation that is not newer adds no write", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  const calls = runtime.session.runtimeCalls.length;
  const writes = runtime.activityWrites.length;
  const previous = readSnapshot(runtime).workflow.observedAtMilliseconds;
  Date.now = () => previous;
  t.after(() => { Date.now = originalDateNow; });
  runtime.intervalCallback();
  await waitFor(() => runtime.session.runtimeCalls.length >= calls + 2, "poll did not run");
  await waitFor(() => runtime.activityWrites.length > writes, "liveness was not published");
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.activityWrites.length - writes, 1);
  assert.equal(readSnapshot(runtime).workflow.observedAtMilliseconds, previous);
});

test("an older runtime read never overwrites a newer workflow observation", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  let release;
  runtime.session.sessionLimits = { maxAiCredits: 30 };
  runtime.session.processingHandler = () => new Promise((resolve) => { release = resolve; });
  runtime.intervalCallback();
  assert.equal(typeof release, "function", "the tick did not start its query");
  await new Promise((resolve) => setTimeout(resolve, 5));
  runtime.session.sessionLimits = { maxAiCredits: 60 };
  await runtime.session.emit("session.session_limits_changed", {});
  const newer = await waitFor(() => {
    const workflow = readSnapshot(runtime).workflow;
    return workflow.maxAiCredits === 60 && workflow;
  }, "the workflow refresh was not published");
  const writes = runtime.activityWrites.length;
  release({ processing: false });
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.activityWrites.length, writes, "an older read published");
  // This tick's query never answers, so its heartbeat shows what the tracker holds.
  runtime.session.processingHandler = () => new Promise(() => {});
  runtime.intervalCallback();
  const liveness = await waitFor(() => runtime.activityWrites[writes], "liveness was not published");
  assert.equal(liveness.workflow.observedAtMilliseconds, newer.observedAtMilliseconds);
  assert.equal(liveness.workflow.maxAiCredits, 60);
});

test("turn transitions and transient RPC errors keep fresh workflow capabilities intact", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  await waitForActivity(runtime, (activity) => activity?.processing === false);

  // 1. user.message and assistant.turn_start publish before refreshRuntimeActivity resolves;
  //    neither intermediate write may strip session-send while the observation is fresh.
  let releaseProcessing;
  runtime.session.processingHandler = () => new Promise((resolve) => { releaseProcessing = resolve; });
  const beforeTurnWrites = runtime.activityWrites.length;
  await runtime.session.emit("user.message", { content: "follow up" });
  await runtime.session.emit("assistant.turn_start", { turnId: "0" });
  const turnWrites = runtime.activityWrites.slice(beforeTurnWrites);
  assert.ok(turnWrites.length >= 2);
  for (const snapshot of turnWrites) {
    assert.equal(snapshot.runtimeActivity.error, "pending");
    assert.ok(snapshot.workflow.capabilities.includes("session-send"));
    assert.equal(snapshot.workflow.sendReady, true);
  }
  runtime.session.processingHandler = async () => ({ processing: true });
  releaseProcessing({ processing: true });
  await waitForActivity(runtime, (activity) => activity?.processing === true);

  // 2. A heartbeat metadata read interrupted by a turn transition still advances
  //    workflow observation immediately, even while the follow-up processing retry is in flight.
  const baselineObservedAt = readSnapshot(runtime).workflow.observedAtMilliseconds;
  await new Promise((resolve) => setTimeout(resolve, 5));
  let releaseInterrupted;
  runtime.session.processingHandler = () => new Promise((resolve) => { releaseInterrupted = resolve; });
  runtime.intervalCallback();
  await waitFor(() => releaseInterrupted, "heartbeat query did not start");
  await runtime.session.emit("assistant.idle");
  let releaseRetry;
  runtime.session.processingHandler = () => new Promise((resolve) => { releaseRetry = resolve; });
  releaseInterrupted({ processing: true });
  await waitFor(
    () => readSnapshot(runtime).workflow.observedAtMilliseconds > baselineObservedAt,
    "heartbeat metadata did not advance workflow observation across turn transition"
  );
  await waitFor(() => releaseRetry, "retry query did not start");
  runtime.session.processingHandler = async () => ({ processing: false });
  releaseRetry({ processing: false });
  await waitForActivity(runtime, (activity) => activity?.processing === false);

  // 3. A transient workflow refresh error preserves existing capabilities and retries on the next tick.
  let metadataFailures = 0;
  runtime.session.metadataHandler = async () => {
    metadataFailures += 1;
    throw new Error("workflow-read-timeout");
  };
  await runtime.session.emit("session.usage_checkpoint", { totalNanoAiu: 5e9 });
  await waitFor(() => metadataFailures > 0, "workflow refresh did not attempt metadata read");
  await new Promise((resolve) => setImmediate(resolve));
  assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));
  runtime.session.sessionLimits = { maxAiCredits: 90 };
  runtime.session.usageHandler = async () => ({ totalNanoAiu: 7e9 });
  runtime.session.metadataHandler = async ({ sessionId }) => ({
    sessionId, isRemote: false, sessionLimits: runtime.session.sessionLimits,
  });
  runtime.intervalCallback();
  await waitFor(
    () => {
      const workflow = readSnapshot(runtime).workflow;
      return workflow.maxAiCredits === 90 && workflow.totalAiCredits === 7;
    },
    "transient workflow refresh failure did not retry on the next heartbeat"
  );

  // 4. An older workflow refresh waiting on usage merges usage without rewinding a newer heartbeat.
  let releaseUsage;
  runtime.session.usageHandler = () => new Promise((resolve) => { releaseUsage = resolve; });
  await runtime.session.emit("session.usage_checkpoint", { totalNanoAiu: 11e9 });
  await waitFor(() => releaseUsage, "workflow usage query did not start");
  await new Promise((resolve) => setTimeout(resolve, 5));
  delete runtime.session.sessionLimits;
  runtime.session.metadataHandler = async ({ sessionId }) => ({ sessionId, isRemote: false });
  runtime.intervalCallback();
  await waitFor(
    () => readSnapshot(runtime).workflow.limitsKnown === false,
    "heartbeat did not update limitsKnown"
  );
  const heartbeatObservedAt = readSnapshot(runtime).workflow.observedAtMilliseconds;
  releaseUsage({ totalNanoAiu: 11e9 });
  await waitFor(
    () => readSnapshot(runtime).workflow.totalAiCredits === 11,
    "workflow refresh did not publish merged usage"
  );
  const merged = readSnapshot(runtime).workflow;
  assert.equal(merged.observedAtMilliseconds, heartbeatObservedAt);
  assert.equal(merged.limitsKnown, false);
  assert.equal(merged.maxAiCredits, null);
  assert.equal(merged.capabilities.includes("set-session-budget"), false);

  // 5. A runtime activity query timeout preserves fresh workflow capabilities until the observation
  //    ages past 15s, without advancing observedAtMilliseconds.
  runtime.session.usageHandler = async () => ({ totalNanoAiu: 11e9 });
  runtime.session.processingHandler = () => new Promise(() => {});
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.error?.includes("timed out"));
  const afterTimeout = readSnapshot(runtime);
  assert.equal(afterTimeout.runtimeActivity.processing, null);
  assert.equal(afterTimeout.workflow.observedAtMilliseconds, heartbeatObservedAt);
  assert.ok(afterTimeout.workflow.capabilities.includes("session-send"));
  assert.equal(afterTimeout.workflow.sendReady, true);
  let releaseExpiredPoll;
  runtime.session.processingHandler = () => new Promise((resolve) => { releaseExpiredPoll = resolve; });
  runtime.intervalCallback();
  Date.now = () => heartbeatObservedAt + 16_000;
  try {
    runtime.intervalCallback();
    const expired = await waitFor(() => {
      const workflow = readSnapshot(runtime).workflow;
      return workflow.capabilities.length === 0 && workflow;
    }, "the expired observation was not published");
    assert.equal(expired.sendReady, false);
  } finally {
    Date.now = originalDateNow;
  }
  runtime.session.processingHandler = async () => ({ processing: false });
  releaseExpiredPoll({ processing: false });
  await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
  assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));

  // 6. A user.message, transient rejection, or timeout after a remote-session heartbeat preserves
  //    the remote error and cleared workflow observation until locality recovers.
  runtime.session.metadataHandler = async ({ sessionId }) => ({ sessionId, isRemote: true });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.error === "remote");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  let releaseRemoteTurn;
  runtime.session.processingHandler = () => new Promise((resolve) => { releaseRemoteTurn = resolve; });
  await runtime.session.emit("user.message", { content: "still remote" });
  assert.equal(readSnapshot(runtime).runtimeActivity.error, "remote");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  releaseRemoteTurn?.({ processing: false });
  await new Promise((resolve) => setImmediate(resolve));
  runtime.session.processingHandler = async () => ({ processing: false });
  let transientRejections = 0;
  runtime.session.metadataHandler = async () => {
    transientRejections += 1;
    throw new Error("transient metadata failure");
  };
  runtime.intervalCallback();
  await waitFor(() => transientRejections > 0, "transient metadata failure did not run");
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(readSnapshot(runtime).runtimeActivity.error, "remote");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  runtime.session.metadataHandler = () => new Promise(() => {});
  runtime.intervalCallback();
  await new Promise((resolve) => setTimeout(resolve, 2_100));
  assert.equal(readSnapshot(runtime).runtimeActivity.error, "remote");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);

  // 7. Invalid runtime session metadata also stays sticky across transient failures until valid local metadata returns.
  runtime.session.metadataHandler = async () => ({ sessionId: uuid(), isRemote: false });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.error === "Error: invalid runtime session metadata");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  let invalidTransientRejections = 0;
  runtime.session.metadataHandler = async () => {
    invalidTransientRejections += 1;
    throw new Error("transient metadata failure");
  };
  runtime.intervalCallback();
  await waitFor(() => invalidTransientRejections > 0, "transient failure after invalid metadata did not run");
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(readSnapshot(runtime).runtimeActivity.error, "Error: invalid runtime session metadata");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);

  // 8. Deferred metadata responses arriving after timeout withdraw and restore capabilities
  //    in sequence order, and recovery while a workflow refresh is in flight retries that refresh.
  runtime.session.metadataHandler = async ({ sessionId }) => ({ sessionId, isRemote: false });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
  await waitFor(
    () => readSnapshot(runtime).workflow.capabilities.includes("session-send"),
    "capabilities did not recover before deferred metadata test"
  );
  const deferredMetadata = [];
  runtime.session.metadataHandler = () => new Promise((resolve) => {
    deferredMetadata.push(resolve);
  });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.error?.includes("timed out"));
  assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));
  runtime.intervalCallback();
  await new Promise((resolve) => setTimeout(resolve, 2_100));
  assert.equal(deferredMetadata.length, 2);
  // Poll 1 resolves late as remote -> withdraws capabilities.
  deferredMetadata[0]({ sessionId: runtime.copilotSessionId, isRemote: true });
  await waitForActivity(runtime, (activity) => activity?.error === "remote");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  // Poll 3 starts and stays deferred so we can test out-of-order late resolution.
  let resolveOlderRemote;
  runtime.session.metadataHandler = () => new Promise((resolve) => {
    resolveOlderRemote ??= resolve;
  });
  runtime.intervalCallback();
  await waitFor(() => resolveOlderRemote, "older deferred poll did not start");
  // Poll 2 resolves late as local -> releases the remote latch.
  deferredMetadata[1]({ sessionId: runtime.copilotSessionId, isRemote: false });
  await waitForActivity(runtime, (activity) => activity?.error?.includes("timed out"));
  // Wait for Poll 3 (and any in-flight workflow read) to time out, then start Poll 4 with valid local metadata.
  await new Promise((resolve) => setTimeout(resolve, 3_100));
  runtime.session.metadataHandler = async ({ sessionId }) => ({
    sessionId, isRemote: false, sessionLimits: { maxAiCredits: 120 },
  });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
  // Resolving Poll 3 late with remote metadata is ignored because Poll 4 has a newer sequence.
  resolveOlderRemote({ sessionId: runtime.copilotSessionId, isRemote: true });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(readSnapshot(runtime).runtimeActivity.error, null);
  assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));

  // Hold a workflow refresh open on usage, observe remote -> local recovery, then release usage
  // and verify the queued workflow refresh retry publishes the recovered limits.
  let releaseInFlightUsage;
  runtime.session.usageHandler = () => new Promise((resolve) => {
    releaseInFlightUsage = resolve;
  });
  await runtime.session.emit("session.usage_checkpoint", { totalNanoAiu: 9e9 });
  await waitFor(() => releaseInFlightUsage, "in-flight workflow usage read did not start");
  runtime.session.metadataHandler = async ({ sessionId }) => ({ sessionId, isRemote: true });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.error === "remote");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  runtime.session.metadataHandler = async ({ sessionId }) => ({
    sessionId, isRemote: false, sessionLimits: { maxAiCredits: 150 },
  });
  runtime.intervalCallback();
  await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
  runtime.session.usageHandler = async () => ({ totalNanoAiu: 12e9 });
  releaseInFlightUsage({ totalNanoAiu: 9e9 });
  await waitFor(
    () => {
      const workflow = readSnapshot(runtime).workflow;
      return workflow.maxAiCredits === 150 && workflow.totalAiCredits === 12;
    },
    "queued workflow refresh did not publish recovered capabilities and limits"
  );

  // 9. A terminal disconnect latches terminalDisconnectError even across turn-revision churn or after timeout.
  let rejectTurnDisconnect;
  runtime.session.processingHandler = () => new Promise((_, reject) => {
    rejectTurnDisconnect = reject;
  });
  runtime.intervalCallback();
  await waitFor(() => rejectTurnDisconnect, "disconnect poll did not start");
  await runtime.session.emit("assistant.turn_start", { turnId: "disconnect-turn" });
  rejectTurnDisconnect(new Error("Connection is closed."));
  await waitFor(
    () => readSnapshot(runtime).error?.includes("Connection is closed"),
    "terminal disconnect across turn-revision churn was not published"
  );
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
});

for (const handler of ["metadataHandler", "processingHandler"]) {
  test(`terminal disconnect after ${handler} timeout withdraws workflow capabilities`, {
    concurrency: false,
  }, async (t) => {
    const runtime = await createRuntime(t);
    await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
    assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));
    let rejectRequest;
    runtime.session[handler] = () => new Promise((_, reject) => {
      rejectRequest = reject;
    });
    runtime.intervalCallback();
    await waitFor(() => rejectRequest, "disconnect poll did not start");
    await waitForActivity(runtime, (activity) => activity?.error?.includes("timed out"));
    assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));
    rejectRequest(new Error("Connection is closed."));
    await waitFor(
      () => readSnapshot(runtime).error?.includes("Connection is closed"),
      "terminal disconnect after timeout was not published"
    );
    assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
  });
}

test("late -32601 after runtime activity timeout latches unsupported", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
  assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));
  let rejectProcessing;
  runtime.session.processingHandler = () => new Promise((_, reject) => {
    rejectProcessing = reject;
  });
  runtime.intervalCallback();
  await waitFor(() => rejectProcessing, "poll did not start");
  await waitForActivity(runtime, (activity) => activity?.error?.includes("timed out"));
  assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));
  rejectProcessing(Object.assign(new Error("method not found"), { code: -32601 }));
  await waitForActivity(runtime, (activity) => activity?.error === "unsupported");
  assert.deepEqual(readSnapshot(runtime).workflow.capabilities, []);
});

test("late workflow metadata reply after 3s timeout withdraws and recovers capabilities", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await workflowReady(runtime);
  await waitForActivity(runtime, (activity) => activity?.processing === false && activity.error === null);
  let resolveWorkflowMetadata;
  runtime.session.metadataHandler = () => new Promise((resolve) => {
    resolveWorkflowMetadata = resolve;
  });
  await runtime.session.emit("session.usage_checkpoint", { totalNanoAiu: 4e9 });
  await waitFor(() => resolveWorkflowMetadata, "workflow metadata request did not start");
  await new Promise((resolve) => setTimeout(resolve, 3_100));
  assert.ok(readSnapshot(runtime).workflow.capabilities.includes("session-send"));
  resolveWorkflowMetadata({ sessionId: runtime.copilotSessionId, isRemote: true });
  await waitFor(
    () => readSnapshot(runtime).workflow.capabilities.length === 0,
    "late remote workflow metadata did not withdraw capabilities"
  );
  runtime.session.metadataHandler = async ({ sessionId }) => ({
    sessionId, isRemote: false, sessionLimits: { maxAiCredits: 80 },
  });
  await runtime.session.emit("session.usage_checkpoint", { totalNanoAiu: 6e9 });
  await waitFor(
    () => readSnapshot(runtime).workflow.capabilities.includes("session-send")
      && readSnapshot(runtime).workflow.maxAiCredits === 80,
    "workflow metadata recovery did not restore capabilities"
  );
});

test("a permission request stays pending until its completion is observed", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  const child = uuid();
  await runtime.session.emit("permission.completed", { requestId: "unseen" }, { agentId: child });
  await runtime.session.emit("permission.requested", { requestId: "permission" }, { agentId: child });
  assert.deepEqual(readSnapshot(runtime).pendingPermissionRequestIds, ["permission"]);
  await runtime.session.emit("permission.completed", { requestId: "permission" }, { agentId: child });
  assert.deepEqual(readSnapshot(runtime).pendingPermissionRequestIds, []);
});

test("a permission requested while history loads is pending after startup", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.getEvents = async () => {
      await session.emit("permission.requested", { requestId: "startup" });
      return [];
    };
  });
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  assert.deepEqual(readSnapshot(runtime).pendingPermissionRequestIds, ["startup"]);
});

test("reused child agents leave and rejoin background activity independently of the coordinator", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  const child = uuid();
  await runtime.session.emit("subagent.started", {}, { agentId: child });
  await runtime.session.emit("assistant.idle", {}, { agentId: child });
  assert.deepEqual(readSnapshot(runtime).activeSubagents, []);
  await runtime.session.emit("assistant.turn_start", {}, { agentId: child });
  assert.equal(readSnapshot(runtime).activeSubagents[0].id, child);
  assert.equal(typeof readSnapshot(runtime).activeSubagents[0].name, "string");
  assert.equal(typeof readSnapshot(runtime).activeSubagents[0].description, "string");
  assert.equal(readSnapshot(runtime).foregroundTurnActive, false);
});

test("new child work invalidates whole-session idle without making the coordinator busy", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("session.idle");
  assert.equal(typeof readSnapshot(runtime).sessionIdleAtMilliseconds, "number");
  const child = uuid();
  await runtime.session.emit("assistant.turn_start", {}, { agentId: child });
  assert.equal(readSnapshot(runtime).sessionIdleAtMilliseconds, null);
  assert.equal(readSnapshot(runtime).foregroundTurnActive, false);
  await runtime.session.emit("assistant.idle", {}, { agentId: child });
  assert.equal(readSnapshot(runtime).sessionIdleAtMilliseconds, null);
});

test("background child iteration churn cannot starve coordinator observations", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await waitForActivity(runtime, (activity) => activity?.processing === false);
  const originalObservation = readSnapshot(runtime).runtimeActivity.observedAtMilliseconds;
  const calls = runtime.session.runtimeCalls.length;
  const finishers = [];
  runtime.session.processingHandler = () => new Promise((resolve) => { finishers.push(resolve); });
  await new Promise((resolve) => setTimeout(resolve, 5));
  runtime.intervalCallback();
  await waitFor(() => finishers.length > 0, "query did not start");
  const child = uuid();
  for (let index = 0; index < 20; index += 1) {
    await runtime.session.emit("assistant.turn_start", {}, { agentId: child });
    await runtime.session.emit("permission.requested", { requestId: `auto-${index}` }, { agentId: child });
    await runtime.session.emit("permission.completed", { requestId: `auto-${index}` }, { agentId: child });
    await runtime.session.emit("assistant.idle", {}, { agentId: child });
  }
  finishers[0]({ processing: false });
  await new Promise((resolve) => setTimeout(resolve, 15));
  try {
    assert.equal(runtime.session.runtimeCalls.length - calls, 2);
    runtime.intervalCallback();
    assert.ok(readSnapshot(runtime).runtimeActivity.observedAtMilliseconds > originalObservation);
  } finally {
    for (const finish of finishers) finish({ processing: false });
  }
});

test("whole-session idle clears pending permissions before its first publication", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await runtime.session.emit("permission.requested", { requestId: "aborted" }, { agentId: uuid() });
  const before = runtime.activityWrites.length;
  await runtime.session.emit("session.idle", { aborted: true });
  assert.ok(runtime.activityWrites.slice(before)
    .every((snapshot) => snapshot.pendingPermissionRequestIds.length === 0));
});

test("historical scheduled turns do not contaminate live idle classification on close", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.history = [{
      id: uuid(), type: "user.message", timestamp: new Date().toISOString(),
      data: { content: "old scheduled work", source: "schedule-fixture" },
    }, {
      id: uuid(), type: "assistant.turn_end", timestamp: new Date().toISOString(), data: {},
    }];
  });
  // Close still probes abort because history is uncertain, but the resulting
  // idle must not be attributed to a historic scheduled turn.
  requestClose(runtime);
  await waitFor(() => runtime.session.closeCalls.length === 1, "close was not queued");
  assert.equal(readSnapshot(runtime).lastIdleAborted, true);
  assert.equal(readSnapshot(runtime).lastIdleTurnKind, null);
  assert.equal(readSnapshot(runtime).scheduledTurnActive, false);
  assert.equal(runtime.session.closeCalls[0].command, "/exit");
});

test("close queues a plain exit, then processes that session's queue, after aborting any turn", {
  concurrency: false,
  timeout: 10_000,
}, async (t) => {
  for (const working of [false, true]) {
    const calls = [];
    let acceptExit;
    let queuing;
    const exitQueuing = new Promise((resolve) => { queuing = resolve; });
    let processed;
    const queueProcessed = new Promise((resolve) => { processed = resolve; });
    const runtime = await createRuntime(t, (session) => {
      session.abortHandler = async () => {
        calls.push("abort");
        await session.emit("session.idle", { aborted: true });
      };
      session.enqueueHandler = ({ command }) => {
        calls.push(`enqueue:${command}`);
        queuing();
        return new Promise((resolve) => { acceptExit = resolve; });
      };
      session.queueProcessHandler = async ({ sessionId }) => {
        calls.push(`process:${sessionId}`);
        processed();
      };
    });
    if (working) await runtime.session.emit("user.message", { content: "work", source: null });
    requestClose(runtime);
    await exitQueuing;
    await new Promise(setImmediate);
    assert.equal(runtime.session.queueProcessCalls.length, 0,
      "processed before the exit was queued");
    acceptExit({ queued: true });
    await queueProcessed;
    assert.deepEqual(calls, [
      ...(working ? ["abort"] : []),
      "enqueue:/exit",
      `process:${runtime.copilotSessionId}`,
    ]);
  }
});

test("a close whose queue cannot be processed still queues its exit once and reports no error", {
  concurrency: false,
  timeout: 10_000,
}, async (t) => {
  const logged = [];
  const savedError = console.error;
  console.error = (...args) => { logged.push(String(args[0])); };
  t.after(() => { console.error = savedError; });
  // An older CLI rejects the unknown method; a closed connection throws. A
  // rejection nothing handles fails this test through the runner.
  for (const fail of [
    () => Promise.reject(Object.assign(new Error("unsupported"), { code: -32601 })),
    () => { throw new Error("connection is closed"); },
  ]) {
    const runtime = await createRuntime(t);
    const send = runtime.session.connection.sendRequest;
    let attempts = 0;
    let attempted;
    const queueAttempted = new Promise((resolve) => { attempted = resolve; });
    runtime.session.connection.sendRequest = (method, params) => {
      if (method !== "session.queue.process") return send(method, params);
      attempts += 1;
      attempted();
      return fail();
    };
    requestClose(runtime);
    await queueAttempted;
    await new Promise(setImmediate);
    requestClose(runtime);
    await new Promise(setImmediate);
    assert.equal(attempts, 1);
    assert.equal(runtime.session.closeCalls.length, 1);
  }
  assert.deepEqual(logged.filter((message) => message.includes("graceful CLI exit")), []);
});

test("permanent close requeues after rotation discards the old session queue", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  requestClose(runtime);
  await waitFor(() => runtime.session.closeCalls.length === 1, "first close was not queued");
  const next = uuid();
  runtime.session.sessionId = next;
  await runtime.session.emit("session.start", { sessionId: next });
  await waitFor(() => runtime.session.closeCalls.length === 2, "rotated close was not queued");
  requestClose(runtime);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(runtime.session.closeCalls.map((call) => call.sessionId),
    [runtime.copilotSessionId, next]);
  assert.equal(runtime.session.queueProcessCalls.at(-1).sessionId, next);
});

test("late enqueue completion cannot suppress a rotated close or reset its in-flight guard", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  let finishOld;
  let finishNew;
  runtime.session.enqueueHandler = () => new Promise((resolve) => {
    if (!finishOld) finishOld = resolve;
    else finishNew = resolve;
  });
  requestClose(runtime);
  await waitFor(() => finishOld, "old enqueue did not start");
  const next = uuid();
  runtime.session.sessionId = next;
  await runtime.session.emit("session.start", { sessionId: next });
  await waitFor(() => finishNew, "new enqueue did not start");
  finishOld({ queued: true });
  await new Promise((resolve) => setTimeout(resolve, 10));
  requestClose(runtime);
  assert.equal(runtime.session.closeCalls.length, 2);
  finishNew({ queued: true });
  await new Promise((resolve) => setTimeout(resolve, 10));
  requestClose(runtime);
  assert.equal(runtime.session.closeCalls.length, 2);
});

test("late abort completion cannot enqueue another exit into the new conversation", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  let finishAbort;
  runtime.session.abortHandler = () => new Promise((resolve) => { finishAbort = resolve; });
  await runtime.session.emit("user.message", { content: "work", source: null });
  requestClose(runtime);
  await waitFor(() => finishAbort, "abort did not start");
  const next = uuid();
  runtime.session.sessionId = next;
  await runtime.session.emit("session.start", { sessionId: next });
  await waitFor(() => runtime.session.closeCalls.length === 1, "new close did not enqueue");
  await runtime.session.emit("session.idle", { aborted: true });
  finishAbort();
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(runtime.session.closeCalls.map((call) => call.sessionId), [next]);
});

async function emitUserInput(runtime, requestId, choices = ["Go", "Wait"]) {
  await runtime.session.emit("user_input.requested", {
    requestId,
    question: "Continue?",
    choices,
    allowFreeform: false,
  });
}

async function emitElicitation(runtime, requestId) {
  await runtime.session.emit("elicitation.requested", {
    requestId,
    message: "Pick a fruit",
    mode: "form",
    requestedSchema: {
      type: "object",
      properties: { fruit: { type: "string" } },
    },
  });
}

test("all SDK controls drop a handoff without an operation and publish correlated receipts", {
  concurrency: false,
}, async (t) => {
  const cases = [
    {
      name: "answer-user-input",
      suffix: "user-input-response.json",
      path: (runtime) => runtime.userInputPath,
      calls: (runtime) => runtime.session.userInputCalls,
      prepare: (runtime, requestId) => emitUserInput(runtime, requestId),
      payload: (runtime, requestId) => ({
        schemaVersion: 1,
        copilotSessionId: runtime.copilotSessionId,
        requestId,
        answer: "Go",
        wasFreeform: false,
      }),
      setHandler: (runtime, handler) => {
        runtime.session.userInputHandler = handler;
      },
    },
    {
      name: "answer-elicitation",
      suffix: "elicitation-response.json",
      path: (runtime) => runtime.elicitationPath,
      calls: (runtime) => runtime.session.elicitationCalls,
      prepare: (runtime, requestId) => emitElicitation(runtime, requestId),
      payload: (runtime, requestId) => ({
        schemaVersion: 1,
        copilotSessionId: runtime.copilotSessionId,
        requestId,
        action: "accept",
        content: { fruit: "apple" },
      }),
      setHandler: (runtime, handler) => {
        runtime.session.elicitationHandler = handler;
      },
    },
    {
      name: "set-model",
      suffix: "set-model-request.json",
      path: (runtime) => runtime.modelPath,
      calls: (runtime) => runtime.session.modelSwitchCalls,
      prepare: async () => {},
      payload: (runtime) => ({
        schemaVersion: 1,
        copilotSessionId: runtime.copilotSessionId,
        modelId: "gpt-5.6-sol",
        reasoningEffort: "high",
        contextTier: "long_context",
      }),
      setHandler: (runtime, handler) => {
        runtime.session.modelSwitchHandler = handler;
      },
    },
  ];

  for (const entry of cases) {
    await t.test(entry.name, async (t) => {
      const runtime = await createRuntime(t);
      const requestId = `request-${uuid()}`;
      await entry.prepare(runtime, requestId);
      // No operation means no receipt could report the outcome, so nothing is applied.
      writeHandoff(runtime, entry.path(runtime), entry.payload(runtime, requestId));
      trigger(runtime, `${runtime.appSessionId}.${entry.suffix}`);
      await waitFor(
        () => !realExistsSync(entry.path(runtime)),
        `${entry.name} handoff without an operation was not dropped`
      );
      assert.equal(entry.calls(runtime).length, 0);
      assert.deepEqual(readSnapshot(runtime).operationReceipts, []);

      const fields = operationFields(runtime, entry.name);
      let acceptedAtRPC = null;
      entry.setHandler(runtime, async (request) => {
        acceptedAtRPC = receipt(runtime, fields.operationId);
        return entry.name === "set-model"
          ? { status: "applied", modelId: request.modelId, deferred: false }
          : { success: true };
      });
      if (entry.name === "set-model") {
        runtime.session.modelListHandler = () => new Promise(() => {});
      }
      writeHandoff(runtime, entry.path(runtime), {
        ...entry.payload(runtime, requestId),
        ...fields,
      });
      trigger(runtime, `${runtime.appSessionId}.${entry.suffix}`);
      await waitFor(
        () => receipt(runtime, fields.operationId)?.state === "applied",
        `${entry.name} did not publish an applied receipt`
      );
      assert.equal(entry.calls(runtime).length, 1);
      assert.equal(acceptedAtRPC?.state, "accepted");
      assert.equal(acceptedAtRPC?.payloadFingerprint, fields.payloadFingerprint);
      assert.equal(realExistsSync(entry.path(runtime)), false);
    });
  }
});

test("accepted publication failure blocks RPC and identical operations deduplicate", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const requestId = `request-${uuid()}`;
  await emitUserInput(runtime, requestId);
  const fields = operationFields(runtime, "answer-user-input");
  const payload = {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId,
    answer: "Go",
    wasFreeform: false,
    ...fields,
  };

  runtime.failWrite = (path) => path.includes(".agent-activity.json.");
  writeHandoff(runtime, runtime.userInputPath, payload);
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(runtime.session.userInputCalls.length, 0);
  assert.equal(realExistsSync(runtime.userInputPath), true);
  assert.equal(receipt(runtime, fields.operationId), undefined);

  runtime.failWrite = null;
  let resolveRPC;
  runtime.session.userInputHandler = () => new Promise((resolve) => {
    resolveRPC = resolve;
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, fields.operationId)?.state === "accepted"
      && runtime.session.userInputCalls.length === 1,
    "retry did not publish accepted before invoking"
  );
  const acceptedTimestamp = receipt(runtime, fields.operationId).updatedAtMilliseconds;

  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(runtime.session.userInputCalls.length, 1);
  assert.equal(
    receipt(runtime, fields.operationId).updatedAtMilliseconds,
    acceptedTimestamp
  );

  writeHandoff(runtime, runtime.userInputPath, {
    ...payload,
    answer: "Wait",
    payloadFingerprint: "b".repeat(64),
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(runtime.session.userInputCalls.length, 1);
  assert.equal(receipt(runtime, fields.operationId).payloadFingerprint, "a".repeat(64));

  const competingFields = operationFields(
    runtime,
    "answer-user-input",
    `competing-${uuid()}`,
    "c"
  );
  writeHandoff(runtime, runtime.userInputPath, {
    ...payload,
    ...competingFields,
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  assert.equal(runtime.session.userInputCalls.length, 1);
  assert.equal(receipt(runtime, competingFields.operationId), undefined);
  assert.equal(realExistsSync(runtime.userInputPath), true);

  resolveRPC({ success: true });
  await waitFor(
    () => receipt(runtime, fields.operationId)?.state === "applied",
    "original operation did not become applied"
  );
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, competingFields.operationId)?.state === "rejected",
    "competing operation did not settle after in-flight lock released"
  );
  assert.equal(receipt(runtime, competingFields.operationId).errorCode, "invalid-request");
  assert.equal(realExistsSync(runtime.userInputPath), false);

  const appliedTimestamp = receipt(runtime, fields.operationId).updatedAtMilliseconds;
  writeHandoff(runtime, runtime.userInputPath, payload);
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => !realExistsSync(runtime.userInputPath),
    "terminal replay did not remove the duplicate handoff"
  );
  assert.equal(runtime.session.userInputCalls.length, 1);
  assert.equal(
    receipt(runtime, fields.operationId).updatedAtMilliseconds,
    appliedTimestamp
  );

  let resolveModelRPC;
  runtime.session.modelSwitchHandler = () => new Promise((resolve) => {
    resolveModelRPC = resolve;
  });
  runtime.session.modelListHandler = () => new Promise(() => {});
  const firstModelFields = operationFields(runtime, "set-model", `model-1-${uuid()}`, "d");
  const secondModelFields = operationFields(runtime, "set-model", `model-2-${uuid()}`, "e");
  const modelBase = {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    modelId: "gpt-5.6-sol",
    reasoningEffort: "high",
    contextTier: "long_context",
  };
  writeHandoff(runtime, runtime.modelPath, {
    ...modelBase,
    requestId: "ignored-1",
    ...firstModelFields,
  });
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  assert.equal(receipt(runtime, firstModelFields.operationId)?.state, "accepted");
  assert.equal(runtime.session.modelSwitchCalls.length, 1);

  writeHandoff(runtime, runtime.modelPath, {
    ...modelBase,
    requestId: { toString: null },
    ...secondModelFields,
  });
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  assert.equal(runtime.session.modelSwitchCalls.length, 1);
  assert.equal(receipt(runtime, secondModelFields.operationId), undefined);
  assert.equal(realExistsSync(runtime.modelPath), true);

  runtime.session.modelSwitchHandler = async (request) => ({
    status: "applied", modelId: request.modelId, deferred: false,
  });
  resolveModelRPC({ status: "applied", modelId: "gpt-5.6-sol", deferred: false });
  await waitFor(
    () => receipt(runtime, firstModelFields.operationId)?.state === "applied",
    "first model operation did not become applied"
  );
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  await waitFor(
    () => receipt(runtime, secondModelFields.operationId)?.state === "applied",
    "queued model operation did not complete after lock release"
  );
  assert.equal(runtime.session.modelSwitchCalls.length, 2);
  assert.equal(realExistsSync(runtime.modelPath), false);
});

test("model receipts interpret switchTo metadata without a model event", {
  concurrency: false,
}, async (t) => {
  const target = "gpt-5.6-sol";
  const applied = { status: "applied", modelId: target, deferred: false };
  const cases = [
    ["applied", applied, "applied"],
    ["unchanged", { ...applied, status: "unchanged" }, "applied"],
    ["legacy model id", { modelId: target }, "applied"],
    ["legacy immediate", { modelId: target, deferred: false }, "applied"],
    ["cancelled", { status: "cancelled", deferred: false }, "rejected"],
    ["confirmation", {
      status: "confirmation_required", modelId: "previous", deferred: false,
      confirmation: { currentTokens: 200, targetLimit: 100 },
    }, "rejected"],
    ["deferred", {
      ...applied, modelId: "previous", deferred: true,
    }, "indeterminate"],
    ["deferred same model", { ...applied, deferred: true }, "indeterminate"],
    ["legacy deferred", { modelId: target, deferred: true }, "indeterminate"],
    ["contradictory deferred cancellation", {
      ...applied, status: "cancelled", deferred: true,
    }, "indeterminate"],
    ["different model", { ...applied, modelId: "previous" }, "indeterminate"],
    ["missing model", { status: "applied", deferred: false }, "indeterminate"],
    ["unknown status", { ...applied, status: "queued" }, "indeterminate"],
    ["null status", { ...applied, status: null }, "indeterminate"],
    ["null deferral", { ...applied, deferred: null }, "indeterminate"],
    ["string deferral", { ...applied, deferred: "false" }, "indeterminate"],
    ["missing result", undefined, "indeterminate"],
    ["null result", null, "indeterminate"],
    ["boolean success", { success: true }, "indeterminate"],
    ["boolean failure", { success: false }, "indeterminate"],
    ["RPC exception", new Error("private RPC details"), "indeterminate"],
  ];
  for (const [name, result, state] of cases) {
    await t.test(name, async (t) => {
      const runtime = await createRuntime(t);
      const fields = operationFields(runtime, "set-model");
      let acceptedAtRPC;
      runtime.session.modelSwitchHandler = async () => {
        acceptedAtRPC = receipt(runtime, fields.operationId)?.state;
        if (result instanceof Error) throw result;
        return result;
      };
      const payload = {
        schemaVersion: 1,
        copilotSessionId: runtime.copilotSessionId,
        modelId: target,
        reasoningEffort: "high",
        contextTier: "long_context",
        ...fields,
      };
      writeHandoff(runtime, runtime.modelPath, payload);
      trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
      await waitFor(
        () => receipt(runtime, fields.operationId)?.state === state,
        `${name} did not publish a ${state} receipt`
      );
      const outcome = receipt(runtime, fields.operationId);
      assert.equal(acceptedAtRPC, "accepted");
      assert.equal(outcome.kind, "set-model");
      assert.equal(outcome.conversationEpoch, fields.conversationEpoch);
      assert.equal(outcome.payloadFingerprint, fields.payloadFingerprint);
      assert.equal(outcome.errorCode, state === "applied" ? undefined
        : state === "rejected" ? "rpc-rejected" : "rpc-indeterminate");
      assert.equal(JSON.stringify(outcome).includes("private RPC details"), false);
      assert.equal(realExistsSync(runtime.modelPath), false);
      assert.deepEqual(runtime.session.modelSwitchCalls, [{
        modelId: target, reasoningEffort: "high", contextTier: "long_context",
      }]);

      writeHandoff(runtime, runtime.modelPath, payload);
      trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
      await waitFor(
        () => !realExistsSync(runtime.modelPath),
        `${name} did not remove the replayed handoff`
      );
      assert.equal(runtime.session.modelSwitchCalls.length, 1);
      assert.deepEqual(receipt(runtime, fields.operationId), outcome);
    });
  }
});

test("a deferred model event updates the model without guessing its receipt", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const fields = operationFields(runtime, "set-model");
  runtime.session.modelSwitchHandler = async () => ({
    status: "applied", modelId: "previous", deferred: true,
  });
  writeHandoff(runtime, runtime.modelPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    modelId: "gpt-5.6-sol",
    reasoningEffort: "high",
    contextTier: "long_context",
    ...fields,
  });
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  await waitFor(
    () => receipt(runtime, fields.operationId)?.state === "indeterminate",
    "deferred model switch was treated as applied"
  );
  const outcome = receipt(runtime, fields.operationId);
  await runtime.session.emit("session.model_change", {
    newModel: "gpt-5.6-sol", reasoningEffort: "high", contextTier: "long_context",
  });
  assert.deepEqual(readSnapshot(runtime).model, {
    name: "gpt-5.6-sol", reasoningEffort: "high", contextTier: "long_context",
  });
  assert.deepEqual(receipt(runtime, fields.operationId), outcome);
});

// Model events a Copilot CLI 1.0.113 session start can log, trimmed.
async function emitStartupModelEvents(runtime, model) {
  await runtime.session.emit("session.start", {
    sessionId: runtime.copilotSessionId, selectedModel: model,
    reasoningEffort: "xhigh", contextTier: "long_context",
  });
  await runtime.session.emit("session.model_change", {
    source: "startup", previousModel: model, newModel: model,
    previousReasoningEffort: "xhigh", reasoningEffort: "xhigh", contextTier: "long_context",
  });
  await runtime.session.emit("session.model_change", {
    source: "startup", previousModel: model, newModel: model, autoTier: "balance",
  });
}

test("a change that names the same model keeps the effort and tier it leaves out", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await emitStartupModelEvents(runtime, "gpt-5.6-sol");
  assert.deepEqual(readSnapshot(runtime).model, {
    name: "gpt-5.6-sol", reasoningEffort: "xhigh", contextTier: "long_context",
  });

  await runtime.session.emit("session.model_change", {
    previousModel: "gpt-5.6-sol", newModel: "gpt-5.6-sol", reasoningEffort: null, contextTier: null,
  });
  assert.deepEqual(readSnapshot(runtime).model, { name: "gpt-5.6-sol" });
});

test("a change to another model that leaves out effort and tier publishes neither", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  await emitStartupModelEvents(runtime, "gpt-5.6-sol");
  await runtime.session.emit("session.model_change", {
    previousModel: "gpt-5.6-sol", newModel: "claude-opus-5.5",
  });
  assert.deepEqual(readSnapshot(runtime).model, { name: "claude-opus-5.5" });
});

test("rotation fences an old model callback from the new conversation handoff", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const oldFields = operationFields(runtime, "set-model");
  let resolveOld;
  runtime.session.modelSwitchHandler = () => new Promise((resolve) => {
    resolveOld = resolve;
  });
  writeHandoff(runtime, runtime.modelPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    modelId: "gpt-5.6-sol",
    reasoningEffort: "high",
    contextTier: "long_context",
    ...oldFields,
  });
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  await waitFor(
    () => receipt(runtime, oldFields.operationId)?.state === "accepted",
    "old conversation model operation was not accepted"
  );

  const oldEpoch = readSnapshot(runtime).conversationEpoch;
  runtime.copilotSessionId = uuid();
  runtime.session.sessionId = runtime.copilotSessionId;
  await runtime.session.emit("session.resume", {
    sessionId: runtime.copilotSessionId,
    selectedModel: "gpt-5.6-sol",
  });
  await waitFor(
    () => readSnapshot(runtime).conversationEpoch !== oldEpoch,
    "conversation epoch did not rotate"
  );
  await waitFor(
    () => readSnapshot(runtime).availableModels?.length === 1,
    "new conversation model catalog did not refresh"
  );
  const newFields = operationFields(runtime, "set-model");
  const newPayload = {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    modelId: "gpt-5.6-sol",
    reasoningEffort: "high",
    contextTier: "long_context",
    ...newFields,
  };
  writeHandoff(runtime, runtime.modelPath, newPayload);

  resolveOld({ status: "applied", modelId: "gpt-5.6-sol", deferred: false });
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(realExistsSync(runtime.modelPath), true);
  assert.deepEqual(
    JSON.parse(realReadFileSync(runtime.modelPath, "utf8")),
    newPayload
  );
  assert.equal(receipt(runtime, oldFields.operationId), undefined);

  runtime.session.modelSwitchHandler = async (request) => ({
    status: "applied", modelId: request.modelId, deferred: false,
  });
  trigger(runtime, `${runtime.appSessionId}.set-model-request.json`);
  await waitFor(
    () => receipt(runtime, newFields.operationId)?.state === "applied",
    "new conversation model handoff did not complete"
  );
  assert.equal(runtime.session.modelSwitchCalls.length, 2);
});

test("validation, explicit RPC false, and exceptions map to safe terminal states", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);

  const invalidFields = operationFields(runtime, "answer-user-input");
  writeHandoff(runtime, runtime.userInputPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId: "missing-question",
    answer: "Go",
    wasFreeform: false,
    ...invalidFields,
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, invalidFields.operationId)?.state === "rejected",
    "invalid request did not become rejected"
  );
  assert.equal(receipt(runtime, invalidFields.operationId).errorCode, "invalid-request");
  assert.equal(runtime.session.userInputCalls.length, 0);

  const falseRequestId = `request-${uuid()}`;
  await emitUserInput(runtime, falseRequestId);
  runtime.session.userInputHandler = async () => ({ success: false });
  const falseFields = operationFields(runtime, "answer-user-input");
  writeHandoff(runtime, runtime.userInputPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId: falseRequestId,
    answer: "Go",
    wasFreeform: false,
    ...falseFields,
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, falseFields.operationId)?.state === "rejected",
    "explicit RPC false did not become rejected"
  );
  assert.equal(receipt(runtime, falseFields.operationId).errorCode, "rpc-rejected");

  const missingResultRequestId = `request-${uuid()}`;
  await emitUserInput(runtime, missingResultRequestId);
  runtime.session.userInputHandler = async () => undefined;
  const missingResultFields = operationFields(runtime, "answer-user-input");
  writeHandoff(runtime, runtime.userInputPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId: missingResultRequestId,
    answer: "Go",
    wasFreeform: false,
    ...missingResultFields,
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, missingResultFields.operationId)?.state === "indeterminate",
    "an RPC result without explicit success was treated as applied"
  );
  assert.equal(
    receipt(runtime, missingResultFields.operationId).errorCode,
    "rpc-indeterminate"
  );

  const unknownRequestId = `request-${uuid()}`;
  await emitUserInput(runtime, unknownRequestId);
  runtime.session.userInputHandler = async () => {
    throw new Error("secret transport detail");
  };
  const unknownFields = operationFields(runtime, "answer-user-input");
  writeHandoff(runtime, runtime.userInputPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId: unknownRequestId,
    answer: "Go",
    wasFreeform: false,
    ...unknownFields,
  });
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, unknownFields.operationId)?.state === "indeterminate",
    "RPC exception did not become indeterminate"
  );
  assert.equal(
    receipt(runtime, unknownFields.operationId).errorCode,
    "rpc-indeterminate"
  );
  assert.equal(
    JSON.stringify(receipt(runtime, unknownFields.operationId))
      .includes("secret transport detail"),
    false
  );

  const durableFields = operationFields(runtime, "answer-elicitation");
  writeHandoff(runtime, runtime.elicitationPath, {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId: "synthetic::durable-ask-user::call",
    action: "accept",
    content: { value: true },
    ...durableFields,
  });
  trigger(runtime, `${runtime.appSessionId}.elicitation-response.json`);
  await waitFor(
    () => !realExistsSync(runtime.elicitationPath),
    "durable fallback receipt attempt was not discarded"
  );
  assert.equal(receipt(runtime, durableFields.operationId), undefined);
  assert.equal(runtime.session.elicitationCalls.length, 0);
});

test("terminal receipts remain count-bounded without expiring and accepted receipts bound new work", {
  concurrency: false,
}, async (t) => {
  let clock = 1_000_000;
  Date.now = () => clock;
  t.after(() => { Date.now = originalDateNow; });
  const terminalRuntime = await createRuntime(t);
  for (let index = 0; index < 70; index += 1) {
    clock += 1;
    const fields = operationFields(
      terminalRuntime,
      "answer-user-input",
      `terminal-${index}`
    );
    writeHandoff(terminalRuntime, terminalRuntime.userInputPath, {
      schemaVersion: 1,
      copilotSessionId: terminalRuntime.copilotSessionId,
      requestId: `missing-${index}`,
      answer: "Go",
      wasFreeform: false,
      ...fields,
    });
    trigger(
      terminalRuntime,
      `${terminalRuntime.appSessionId}.user-input-response.json`
    );
    assert.equal(realExistsSync(terminalRuntime.userInputPath), false);
  }
  const terminalReceipts = readSnapshot(terminalRuntime).operationReceipts;
  assert.equal(terminalReceipts.length, 64);
  assert.equal(
    terminalReceipts.some((entry) => entry.operationId === "terminal-0"),
    false
  );
  assert.equal(
    terminalReceipts.some((entry) => entry.operationId === "terminal-69"),
    true
  );
  clock += 120_001;
  terminalRuntime.intervalCallback();
  assert.deepEqual(readSnapshot(terminalRuntime).operationReceipts, terminalReceipts);

  Date.now = originalDateNow;
  const acceptedRuntime = await createRuntime(t);
  acceptedRuntime.session.userInputHandler = () => new Promise(() => {});
  let firstTimestamp = null;
  for (let index = 0; index < 64; index += 1) {
    const requestId = `inflight-request-${index}`;
    await emitUserInput(acceptedRuntime, requestId, ["Go"]);
    const fields = operationFields(
      acceptedRuntime,
      "answer-user-input",
      `inflight-${index}`
    );
    writeHandoff(acceptedRuntime, acceptedRuntime.userInputPath, {
      schemaVersion: 1,
      copilotSessionId: acceptedRuntime.copilotSessionId,
      requestId,
      answer: "Go",
      wasFreeform: false,
      ...fields,
    });
    trigger(
      acceptedRuntime,
      `${acceptedRuntime.appSessionId}.user-input-response.json`
    );
    const accepted = receipt(acceptedRuntime, fields.operationId);
    assert.equal(accepted?.state, "accepted");
    if (index === 0) firstTimestamp = accepted.updatedAtMilliseconds;
    realRmSync(acceptedRuntime.userInputPath, { force: true });
  }
  assert.equal(acceptedRuntime.session.userInputCalls.length, 64);
  acceptedRuntime.intervalCallback();
  assert.equal(
    receipt(acceptedRuntime, "inflight-0").updatedAtMilliseconds,
    firstTimestamp
  );
  assert.equal(readSnapshot(acceptedRuntime).operationReceipts.length, 64);

  const blockedRequestId = "inflight-request-64";
  await emitUserInput(acceptedRuntime, blockedRequestId, ["Go"]);
  const blockedFields = operationFields(
    acceptedRuntime,
    "answer-user-input",
    "inflight-64"
  );
  writeHandoff(acceptedRuntime, acceptedRuntime.userInputPath, {
    schemaVersion: 1,
    copilotSessionId: acceptedRuntime.copilotSessionId,
    requestId: blockedRequestId,
    answer: "Go",
    wasFreeform: false,
    ...blockedFields,
  });
  trigger(
    acceptedRuntime,
    `${acceptedRuntime.appSessionId}.user-input-response.json`
  );
  assert.equal(acceptedRuntime.session.userInputCalls.length, 64);
  assert.equal(receipt(acceptedRuntime, blockedFields.operationId), undefined);
  assert.equal(realExistsSync(acceptedRuntime.userInputPath), true);
});

test("an accepted operation orphaned by ownership loss is never invoked twice", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t);
  const requestId = "ownership-loss-question";
  const fields = operationFields(
    runtime,
    "answer-user-input",
    "ownership-loss-operation"
  );
  let finishRPC;
  runtime.session.userInputHandler = () => new Promise((resolve) => {
    finishRPC = resolve;
  });
  await emitUserInput(runtime, requestId, ["Go"]);
  const payload = {
    schemaVersion: 1,
    copilotSessionId: runtime.copilotSessionId,
    requestId,
    answer: "Go",
    wasFreeform: false,
    ...fields,
  };

  writeHandoff(runtime, runtime.userInputPath, payload);
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, fields.operationId)?.state === "accepted",
    "the operation was not accepted before the RPC"
  );
  assert.equal(runtime.session.userInputCalls.length, 1);

  const originalOwner = JSON.parse(realReadFileSync(runtime.ownerPath, "utf8"));
  realWriteFileSync(runtime.ownerPath, JSON.stringify({
    copilotSessionId: runtime.copilotSessionId,
    pid: 1,
  }));
  finishRPC({ success: true });
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.equal(
    receipt(runtime, fields.operationId)?.state,
    "accepted",
    "ownership loss must not claim a terminal SDK outcome"
  );
  assert.equal(
    realExistsSync(runtime.userInputPath),
    true,
    "the non-owner must leave the captured handoff for the current owner"
  );

  realWriteFileSync(runtime.ownerPath, JSON.stringify(originalOwner));
  trigger(runtime, `${runtime.appSessionId}.user-input-response.json`);
  await waitFor(
    () => receipt(runtime, fields.operationId)?.state === "indeterminate",
    "the orphaned accepted receipt did not fail closed"
  );
  assert.equal(runtime.session.userInputCalls.length, 1);
  assert.equal(
    receipt(runtime, fields.operationId)?.errorCode,
    "execution-ownership-lost"
  );
  assert.equal(realExistsSync(runtime.userInputPath), false);
});

// A displaceable owner forces the tracker through the owner lock to claim.
function seedDeadOwner(runtime) {
  const ownerPath = join(runtime.sessions, `${runtime.appSessionId}.transcript-owner.json`);
  realWriteFileSync(ownerPath, JSON.stringify({
    appSessionId: runtime.appSessionId,
    copilotSessionId: uuid(),
    pid: 0,
  }));
  return ownerPath;
}

test("another process holding the owner lock blocks the claim until it dies", async (t) => {
  let holder;
  let lockPath;
  const runtime = await createRuntime(t, async (_session, runtime) => {
    lockPath = `${seedDeadOwner(runtime)}.flock`;
    // O_EXLOCK is 0x20 in Darwin <fcntl.h>; Node doesn't export it.
    holder = spawn(process.execPath, ["-e", `
      const { openSync, constants: c } = require("node:fs");
      openSync(${JSON.stringify(lockPath)}, c.O_RDWR | c.O_CREAT | c.O_NONBLOCK | 0x20, 0o600);
      process.stdout.write("locked");
      setInterval(() => {}, 1_000);
    `]);
    t.after(() => holder.kill("SIGKILL"));
    const [output] = await once(holder.stdout, "data");
    assert.equal(String(output), "locked");
  }, { ready: false });
  assert.equal(realExistsSync(runtime.snapshotPath), false);
  runtime.intervalCallback();
  assert.equal(realExistsSync(runtime.snapshotPath), false);

  holder.kill("SIGKILL");
  await once(holder, "exit");
  assert.equal(realExistsSync(lockPath), true);
  runtime.intervalCallback();
  await waitFor(
    () => realExistsSync(runtime.snapshotPath),
    "tracker did not claim once the lock holder died"
  );
  assert.equal(
    JSON.parse(realReadFileSync(runtime.ownerPath, "utf8")).copilotSessionId,
    runtime.copilotSessionId
  );
});

// A tracker in its own process, as one loaded by a `copilot -p` run from the
// tab's shell: it runs one turn and exits, then prints every write it made to
// the tab's files.
const nestedTrackerSource = `
  import fs from "node:fs";
  import { registerHooks, syncBuiltinESMExports } from "node:module";

  const writes = [];
  for (const name of ["writeFileSync", "renameSync", "rmSync"]) {
    const original = fs[name];
    fs[name] = (path, ...rest) => {
      if (String(path).includes(process.env.COPILOT_PROJECTS_SESSION)) {
        writes.push(name + " " + path);
      }
      return original(path, ...rest);
    };
  }
  syncBuiltinESMExports();

  const listeners = [];
  const session = {
    sessionId: process.env.NESTED_COPILOT_SESSION,
    on(type, listener) {
      if (typeof type === "function") listeners.push([null, type]);
      else listeners.push([type, listener]);
    },
    async getEvents() { return []; },
    connection: {
      async sendRequest(method) {
        if (method === "session.getForeground") return { sessionId: session.sessionId };
        throw Object.assign(new Error("Unknown RPC: " + method), { code: -32601 });
      },
    },
    rpc: {
      schedule: { list: async () => ({ entries: [] }) },
      model: { list: async () => ({ list: [] }) },
      permissions: { getMode: async () => ({ mode: "manual" }) },
      eventLog: {
        registerInterest: async () => ({ handle: "interest" }),
        releaseInterest: async () => ({ success: true }),
      },
    },
  };
  globalThis.nestedCopilotSession = session;
  const sdk = "export const joinSession = async () => globalThis.nestedCopilotSession;";
  registerHooks({
    resolve(specifier, context, nextResolve) {
      if (specifier !== "@microsoft/copilot-sdk/extension") return nextResolve(specifier, context);
      return { url: "data:text/javascript," + encodeURIComponent(sdk), shortCircuit: true };
    },
  });
  let poll = null;
  globalThis.setInterval = (callback) => {
    poll = callback;
    return { unref() {} };
  };
  await import(process.env.TRACKER_URL);
  // Runs after the tracker's own exit cleanup.
  process.on("exit", () => fs.writeSync(1, JSON.stringify(writes)));

  for (const [type, data] of [
    ["user.message", { content: "Reply OK." }],
    ["assistant.turn_start", {}],
    ["assistant.message", { messageId: "reply", content: "OK." }],
    ["session.idle", { aborted: false }],
  ]) {
    const event = { id: "nested-" + type, type, timestamp: new Date().toISOString(), data };
    await Promise.all(listeners
      .filter(([name]) => name === null || name === type)
      .map(([, listener]) => listener(event)));
  }
  poll();
  await new Promise((resolve) => setImmediate(resolve));
  process.exit(0);
`;

test("a nested copilot -p tracker never takes the tab from its live interactive owner", async (t) => {
  const interactive = await createRuntime(t);
  const shared = ["transcript-owner.json", "copilot-session"].map((suffix) =>
    join(interactive.sessions, `${interactive.appSessionId}.${suffix}`)
  );
  const before = shared.map((path) => realReadFileSync(path, "utf8"));
  // kern.boottime moves within one boot. On Nov 10 a live owner recorded
  // usec = 695308 while a nested run read 872232.
  const [, seconds, micros, rest] = /sec = (\d+), usec = (\d+) (.*)/.exec(
    JSON.parse(before[0]).bootTime
  );
  const jittered = `{ sec = ${seconds}, usec = ${(Number(micros) + 176_924) % 1_000_000} ${rest}`;
  const bin = join(interactive.root, "nested-bin");
  realMkdirSync(bin);
  realWriteFileSync(join(bin, "sysctl"), `#!/bin/sh\necho '${jittered}'\n`, { mode: 0o755 });

  const nested = spawn(process.execPath, ["--input-type=module", "-e", nestedTrackerSource], {
    env: {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      HOME: join(interactive.root, "home"),
      COPILOT_HOME: join(interactive.root, "copilot-home"),
      COPILOT_PROJECTS_SESSION: interactive.appSessionId,
      COPILOT_PROJECTS_SOCKET: join(interactive.root, "dtach.sock"),
      // The nested `copilot -p` process that loaded this tracker.
      COPILOT_EXTENSION_PARENT_PID: "7777",
      NESTED_COPILOT_SESSION: uuid(),
      TRACKER_URL: pathToFileURL(extensionPath).href,
    },
  });
  t.after(() => nested.kill("SIGKILL"));
  let output = "";
  let errors = "";
  nested.stdout.on("data", (chunk) => { output += chunk; });
  nested.stderr.on("data", (chunk) => { errors += chunk; });
  const [code] = await once(nested, "close");

  assert.equal(code, 0, errors);
  assert.deepEqual(JSON.parse(output), []);
  assert.deepEqual(shared.map((path) => realReadFileSync(path, "utf8")), before);
  assert.equal(readSnapshot(interactive).copilotSessionId, interactive.copilotSessionId);
});

test("an owner lock file unlinked before it was locked does not admit a claim", async (t) => {
  let lockPath;
  const runtime = await createRuntime(t, (_session, runtime) => {
    lockPath = `${seedDeadOwner(runtime)}.flock`;
    // Leaves the tracker locking an unlinked file, as when host cleanup lands
    // between the tracker's lookup and its lock.
    runtime.afterOpen = (path) => { if (path === lockPath) realRmSync(path, { force: true }); };
  }, { ready: false });
  runtime.intervalCallback();
  assert.equal(realExistsSync(runtime.snapshotPath), false);

  runtime.afterOpen = null;
  runtime.intervalCallback();
  await waitFor(
    () => realExistsSync(runtime.snapshotPath),
    "tracker did not claim once its lock file stayed linked"
  );
});

test("cold resume with unflushed in-memory session.resume clears durable ask_user, seals the interrupted turn, and ignores deferred interrupted tool completion", {
  concurrency: false,
}, async (t) => {
  const crashedToolCallId = "call-crashed-ask";
  const resumeTimestamp = "2026-09-01T02:00:00.000Z";
  const resumeEvent = {
    id: uuid(),
    type: "session.resume",
    timestamp: resumeTimestamp,
    data: {
      resumeTime: resumeTimestamp,
      eventCount: 5,
      selectedModel: "gpt-5.6-sol",
    },
  };
  let durablePath;
  const runtime = await createRuntime(t, (session, runtime) => {
    const directory = join(
      runtime.root, "copilot-home", "session-state", runtime.copilotSessionId
    );
    realMkdirSync(directory, { recursive: true });
    durablePath = join(directory, "events.jsonl");
    const preCrashEvents = [
      {
        id: uuid(),
        type: "user.message",
        timestamp: "2026-09-01T01:00:00.000Z",
        data: { content: "Review PR #474926" },
      },
      {
        id: uuid(),
        type: "assistant.turn_start",
        timestamp: "2026-09-01T01:00:01.000Z",
        data: { turnId: "0" },
      },
      {
        id: uuid(),
        type: "assistant.message",
        timestamp: "2026-09-01T01:00:02.000Z",
        data: { content: "Checking whether to post the review." },
      },
      {
        id: uuid(),
        type: "tool.execution_start",
        timestamp: "2026-09-01T01:00:03.000Z",
        data: {
          toolName: "ask_user",
          toolCallId: crashedToolCallId,
          arguments: {
            message: "Post the adversarial review comment to github/github#474926?",
            requestedSchema: {
              properties: {
                post_review: {
                  type: "string",
                  enum: ["Post comment review", "Do not post"],
                },
              },
            },
          },
        },
      },
      {
        id: uuid(),
        type: "hook.start",
        timestamp: "2026-09-01T01:00:03.100Z",
        data: { hookInvocationId: "hook-1", hookType: "preToolUse" },
      },
      {
        id: uuid(),
        type: "hook.end",
        timestamp: "2026-09-01T01:00:03.200Z",
        data: { hookInvocationId: "hook-1", hookType: "preToolUse", success: true },
      },
      {
        id: uuid(),
        type: "session.resume",
        timestamp: "2026-09-01T01:00:03.500Z",
        data: {
          resumeTime: "2026-09-01T01:00:03.500Z",
          sessionWasActive: true,
        },
      },
    ];
    realWriteFileSync(
      durablePath,
      `${preCrashEvents.map((event) => JSON.stringify(event)).join("\n")}\n`
    );
    // Cold resume buffers session.resume (plus any startup warnings/system messages)
    // in memory without flushing them to events.jsonl. An earlier warm-attach
    // session.resume (sessionWasActive: true) persisted before the crash must not
    // be treated as an interrupting boundary when replayed.
    session.history = [
      ...preCrashEvents,
      resumeEvent,
      {
        id: uuid(),
        type: "session.model_change",
        timestamp: "2026-09-01T02:00:00.400Z",
        data: { newModel: "claude-opus-5.5" },
      },
      {
        id: uuid(),
        type: "session.warning",
        timestamp: "2026-09-01T02:00:00.500Z",
        data: { warningType: "mcp", message: "MCP connection failed" },
      },
      {
        id: uuid(),
        type: "system.message",
        timestamp: "2026-09-01T02:00:00.600Z",
        data: { role: "system", content: "startup notice" },
      },
    ];
    // With a journal the tracker reads the newest page of that log, which holds this resume,
    // and never all of it.
    session.eventLog = async () => session.history;
    session.getEvents = async () => { throw new Error("the whole history was read"); };
  });

  await waitFor(
    () => runtime.durableReadsFinished > 0,
    "initial durable read did not finish"
  );
  const transcriptPath = join(
    runtime.sessions, `${runtime.appSessionId}.transcript.json`
  );
  const liveTranscriptPath = join(
    runtime.sessions, `${runtime.appSessionId}.transcript-live.json`
  );
  await waitFor(
    () => realExistsSync(transcriptPath),
    "sealed transcript was not published"
  );

  let snapshot = readSnapshot(runtime);
  assert.deepEqual(snapshot.trackedElicitations, []);
  assert.deepEqual(snapshot.pendingPermissionRequestIds, []);
  assert.equal(snapshot.model?.name, "claude-opus-5.5");
  assert.equal(snapshot.workflow.sendReady, true);
  assert.equal(
    snapshot.sessionIdleAtMilliseconds,
    Date.parse(resumeTimestamp)
  );
  assert.ok(
    snapshot.runtimeActivity.idleAtMilliseconds >= Date.parse(resumeTimestamp)
  );
  assert.equal(realExistsSync(liveTranscriptPath), false);

  let transcript = JSON.parse(realReadFileSync(transcriptPath, "utf8"));
  assert.equal(transcript.turns.length, 2);
  assert.equal(transcript.turns[0].isAborted, true);
  assert.equal(transcript.turns[0].tools.length, 1);
  assert.equal(transcript.turns[0].tools[0].id, crashedToolCallId);
  assert.equal(transcript.turns[0].tools[0].success, null);
  assert.equal(transcript.turns[1].id, `session-resume-${resumeEvent.id}`);

  // A subsequent poll with unchanged events.jsonl size must keep the resume boundary intact.
  const savedEnvironment = saveEnvironment(["COPILOT_HOME"]);
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  try {
    runtime.intervalCallback();
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.deepEqual(readSnapshot(runtime).trackedElicitations, []);

    // When the user submits the next prompt, the runtime flushes session.resume,
    // emits the deferred interrupted tool.execution_complete, and runs the new turn.
    await runtime.session.emit("permission.requested", {
      requestId: "permission-after-resume",
    });
    const nextAskCallId = "call-next-ask";
    const flushedEvents = [
      resumeEvent,
      {
        id: uuid(),
        type: "tool.execution_complete",
        timestamp: "2026-09-01T02:05:00.000Z",
        data: {
          toolCallId: crashedToolCallId,
          model: "resumed",
          interactionId: "resume",
          success: false,
          error: {
            message: "Tool execution was interrupted before completion and did not finish.",
            code: "interrupted",
          },
        },
      },
      {
        id: uuid(),
        type: "user.message",
        timestamp: "2026-09-01T02:05:00.100Z",
        data: { content: "Please ask again" },
      },
      {
        id: uuid(),
        type: "assistant.turn_start",
        timestamp: "2026-09-01T02:05:01.000Z",
        data: { turnId: "1" },
      },
      {
        id: uuid(),
        type: "tool.execution_start",
        timestamp: "2026-09-01T02:05:02.000Z",
        data: {
          toolName: "ask_user",
          toolCallId: nextAskCallId,
          arguments: {
            message: "Confirm posting now?",
            requestedSchema: {
              properties: {
                confirm: { type: "boolean", title: "Confirm" },
              },
            },
          },
        },
      },
    ];
    const readsBefore = runtime.durableReadsFinished;
    realWriteFileSync(
      durablePath,
      `${flushedEvents.map((event) => JSON.stringify(event)).join("\n")}\n`,
      { flag: "a" }
    );
    runtime.session.history.push(...flushedEvents.slice(1));
    runtime.intervalCallback();
    await waitFor(
      () => runtime.durableReadsFinished > readsBefore,
      "flushed durable events were not read"
    );
    await waitFor(
      () => readSnapshot(runtime).trackedElicitations.some(
        (entry) => entry.requestId === `synthetic::durable-ask-user::${nextAskCallId}`
      ),
      "new post-resume ask_user was not surfaced"
    );
    // A warm observational session.resume arriving while the turn is active must not
    // clear live permissions or seal the active turn.
    await runtime.session.emit("session.resume", {
      sessionId: runtime.copilotSessionId,
      resumeTime: "2026-09-01T02:05:03.000Z",
    });
    runtime.intervalCallback();
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.deepEqual(
      readSnapshot(runtime).pendingPermissionRequestIds,
      ["permission-after-resume"],
      "flushing or warm-attaching session.resume must not clear a newer live permission"
    );
    assert.equal(realExistsSync(liveTranscriptPath), true);
  } finally {
    restoreEnvironment(savedEnvironment);
  }

  transcript = JSON.parse(realReadFileSync(transcriptPath, "utf8"));
  assert.equal(
    transcript.turns.some(
      (turn) => turn.kind === "automated" && !turn.id.startsWith("session-resume-")
    ),
    false,
    "interrupted resume tool completion must not synthesize a phantom automated turn"
  );
  assert.equal(
    transcript.turns.filter((turn) => turn.id.startsWith("session-resume-")).length,
    1,
    "flushed session.resume must not duplicate the resume turn"
  );
  assert.equal(transcript.turns[0].tools[0].success, null);
});

test("rotated /resume applies buffered lifecycle boundaries and newer in-memory activity suppresses stale durable idle", {
  concurrency: false,
}, async (t) => {
  const resumeTimestamp = "2026-09-01T03:00:00.000Z";
  const resumeEvent = {
    id: uuid(),
    type: "session.resume",
    timestamp: resumeTimestamp,
    data: { resumeTime: resumeTimestamp, eventCount: 2 },
  };
  const postResumePermission = {
    id: uuid(),
    type: "permission.requested",
    timestamp: resumeTimestamp,
    data: { requestId: "permission-post-resume" },
  };
  const runtime = await createRuntime(t, (session, runtime) => {
    const directory = join(
      runtime.root, "copilot-home", "session-state", runtime.copilotSessionId
    );
    realMkdirSync(directory, { recursive: true });
    realWriteFileSync(
      join(directory, "events.jsonl"),
      `${[resumeEvent, postResumePermission].map((event) => JSON.stringify(event)).join("\n")}\n`
    );
    // In-memory history resolves after durable replay and also overlaps with
    // queued live events at the exact same timestamp after the durable resume.
    const historyEvents = [
      resumeEvent,
      {
        id: uuid(),
        type: "subagent.started",
        agentId: "child-after-resume",
        timestamp: resumeTimestamp,
        data: { agentDisplayName: "Reviewer" },
      },
      postResumePermission,
    ];
    session.getEvents = async () => {
      for (const listener of session.genericListeners) {
        await listener(resumeEvent);
        await listener(postResumePermission);
      }
      await new Promise((resolve) => setTimeout(resolve, 20));
      return historyEvents;
    };
  });

  await waitFor(
    () => runtime.durableReadsFinished > 0,
    "initial durable read did not finish"
  );
  assert.equal(
    readSnapshot(runtime).sessionIdleAtMilliseconds,
    null,
    "newer in-memory turn activity must prevent seeding idle from an older durable resume"
  );
  assert.deepEqual(
    readSnapshot(runtime).pendingPermissionRequestIds,
    ["permission-post-resume"],
    "overlapping resume boundaries must not retire a permission requested after the boundary"
  );

  // Rotate via in-process /resume to a session whose durable log ended in ask_user
  // and whose rotation session.resume event is only in memory while getEvents() fails.
  const rotatedSessionId = uuid();
  const rotatedDirectory = join(
    runtime.root, "copilot-home", "session-state", rotatedSessionId
  );
  realMkdirSync(rotatedDirectory, { recursive: true });
  const preRotateEvents = [
    {
      id: uuid(),
      type: "user.message",
      timestamp: "2026-09-01T03:01:00.000Z",
      data: { content: "Interrupted before /resume" },
    },
    {
      id: uuid(),
      type: "assistant.turn_start",
      timestamp: "2026-09-01T03:01:01.000Z",
      data: { turnId: "0" },
    },
    {
      id: uuid(),
      type: "tool.execution_start",
      timestamp: "2026-09-01T03:01:02.000Z",
      data: {
        toolName: "bash",
        toolCallId: "call-rotated-unfinished-tool",
        arguments: { command: "sleep 10" },
      },
    },
    {
      id: uuid(),
      type: "assistant.turn_end",
      timestamp: "2026-09-01T03:01:02.500Z",
      data: { turnId: "0" },
    },
  ];
  realWriteFileSync(
    join(rotatedDirectory, "events.jsonl"),
    `${preRotateEvents.map((event) => JSON.stringify(event)).join("\n")}\n`
  );
  const rotatedResumeTimestamp = "2026-09-01T03:02:00.000Z";
  const savedEnvironment = saveEnvironment(["COPILOT_HOME"]);
  process.env.COPILOT_HOME = join(runtime.root, "copilot-home");
  try {
    runtime.session.sessionId = rotatedSessionId;
    const rotatedResume = await runtime.session.emit(
      "session.resume",
      { sessionId: rotatedSessionId, resumeTime: rotatedResumeTimestamp },
      { timestamp: rotatedResumeTimestamp },
      false
    );
    runtime.session.getEvents = async () => {
      throw new Error("history unavailable during rotation");
    };
    const readsBefore = runtime.durableReadsFinished;
    for (const listener of runtime.session.namedListeners.get("session.resume") ?? []) {
      await listener(rotatedResume);
    }
    for (const listener of runtime.session.genericListeners) {
      await listener(rotatedResume);
    }
    await waitFor(
      () => runtime.durableReadsFinished > readsBefore,
      "rotated durable read did not finish"
    );
    await waitFor(
      () => readSnapshot(runtime).copilotSessionId === rotatedSessionId
        && readSnapshot(runtime).sessionIdleAtMilliseconds === Date.parse(rotatedResumeTimestamp),
      "rotated session did not seed idle from buffered session.resume"
    );
  } finally {
    restoreEnvironment(savedEnvironment);
  }

  const snapshot = readSnapshot(runtime);
  assert.deepEqual(snapshot.trackedElicitations, []);
  const transcriptPath = join(
    runtime.sessions, `${runtime.appSessionId}.transcript.json`
  );
  const transcript = JSON.parse(realReadFileSync(transcriptPath, "utf8"));
  assert.equal(transcript.turns.length, 1);
  assert.equal(transcript.turns[0].isAborted, true);
  assert.equal(
    transcript.turns.some((turn) => turn.id.startsWith("session-resume-")),
    false,
    "rotationConsumedEventId must suppress the resume separator turn while still sealing the turn"
  );

  // Identity-only rotation (recovered from session.sessionId on a poll without a live
  // lifecycle event) must still seed sessionIdleAtMilliseconds from an older buffered resume.
  const polledSessionId = uuid();
  const polledResumeTimestamp = "2026-09-01T03:02:30.000Z";
  runtime.session.sessionId = polledSessionId;
  runtime.session.getEvents = async () => [{
    id: uuid(),
    type: "session.resume",
    timestamp: polledResumeTimestamp,
    data: { sessionId: polledSessionId, resumeTime: polledResumeTimestamp },
  }];
  runtime.intervalCallback();
  await waitFor(
    () => readSnapshot(runtime).copilotSessionId === polledSessionId
      && readSnapshot(runtime).sessionIdleAtMilliseconds === Date.parse(polledResumeTimestamp),
    "identity-only rotation did not seed idle from older buffered session.resume"
  );

  // A warm observational or continuing resume (sessionWasActive: true or
  // continuePendingWork: true) persisted in events.jsonl after an unfinished
  // ask_user must preserve the question and open transcript turn without
  // seeding whole-session idle.
  for (const warmData of [
    { sessionWasActive: true },
    { continuePendingWork: true },
  ]) {
    const warmRuntime = await createRuntime(t, (session, warm) => {
      const directory = join(
        warm.root, "copilot-home", "session-state", warm.copilotSessionId
      );
      realMkdirSync(directory, { recursive: true });
      const warmEvents = [
        {
          id: "warm-turn",
          type: "user.message",
          timestamp: "2026-09-01T03:02:58.000Z",
          data: { content: "Wait on warm ask_user" },
        },
        {
          id: uuid(),
          type: "assistant.turn_start",
          timestamp: "2026-09-01T03:02:59.000Z",
          data: { turnId: "0" },
        },
        {
          id: uuid(),
          type: "tool.execution_start",
          timestamp: "2026-09-01T03:02:59.500Z",
          data: {
            toolName: "ask_user",
            toolCallId: "call-warm-ask",
            arguments: {
              message: "Continue after warm attach?",
              requestedSchema: {
                properties: {
                  confirm: { type: "boolean", title: "Confirm", default: true },
                },
              },
            },
          },
        },
        {
          id: uuid(),
          type: "session.resume",
          timestamp: "2026-09-01T03:03:00.000Z",
          data: {
            resumeTime: "2026-09-01T03:03:00.000Z",
            ...warmData,
          },
        },
      ];
      realWriteFileSync(
        join(directory, "events.jsonl"),
        `${warmEvents.map((event) => JSON.stringify(event)).join("\n")}\n`
      );
      session.history = warmEvents;
    });
    await waitFor(
      () => warmRuntime.durableReadsFinished > 0
        && readTranscript(warmRuntime)?.turns.length === 1,
      "warm durable read did not finish"
    );
    const warmSnapshot = readSnapshot(warmRuntime);
    assert.equal(
      warmSnapshot.trackedElicitations[0]?.requestId,
      "synthetic::durable-ask-user::call-warm-ask"
    );
    assert.equal(warmSnapshot.sessionIdleAtMilliseconds, null);
    const warmTranscript = readTranscript(warmRuntime);
    assert.equal(warmTranscript.turns.length, 1);
    assert.equal(warmTranscript.turns[0].id, "warm-turn");
    assert.equal(warmTranscript.turns[0].endedAt, null);
    assert.equal(warmTranscript.turns[0].isAborted, false);
    assert.equal(
      realExistsSync(liveTranscriptFile(transcriptFile(warmRuntime))),
      true
    );
  }
});

// With a journal the tracker reads only the end of Copilot's log at its start. These give it a
// journal on disk and that log in memory: the journal's events, then those not yet written.
function journalAndLog(session, fixture, written, unwritten = []) {
  const journal = durableJournal(fixture);
  realMkdirSync(join(journal, ".."), { recursive: true });
  realWriteFileSync(journal, written.map((event) => JSON.stringify(event) + "\n").join(""));
  session.history = [...written, ...unwritten];
}
let loggedAt = Date.parse("2026-09-01T04:00:00.000Z");
const logged = (type, data = {}, extra = {}) =>
  ({ id: uuid(), type, timestamp: new Date(loggedAt += 1_000).toISOString(), data, ...extra });
const turnIds = (runtime) => transcriptTurnsOf(runtime).map((turn) => turn.id);
const fillers = (count) => Array.from({ length: count }, () => logged("assistant.turn_end"));
// What a close asks of Copilot, in order.
function recordClose(session) {
  const calls = [];
  session.abortHandler = async () => {
    calls.push("abort");
    await session.emit("session.idle", { aborted: true });
  };
  session.enqueueHandler = async ({ command }) => (calls.push(`enqueue:${command}`), { queued: true });
  return calls;
}

test("a resume's model is not overwritten by the journal's older one", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session, fixture) => {
    journalAndLog(session, fixture, [
      logged("session.start", { selectedModel: "journal-model" }),
      logged("user.message", { content: "work" }),
      logged("assistant.turn_start", { turnId: "0" }),
      logged("assistant.turn_end", { turnId: "0" }),
    ], [logged("session.resume", { selectedModel: "resumed-model" })]);
  });
  await waitFor(() => runtime.durableReadsFinished > 0, "the journal was not read");
  await waitFor(() => readSnapshot(runtime).model?.name === "resumed-model",
    "the journal's older model replaced the resume's");
});

test("without a journal the history's models are each applied once", {
  concurrency: false,
}, async (t) => {
  const runtime = await createRuntime(t, (session) => {
    session.history = [
      logged("session.start", { selectedModel: "first" }),
      logged("session.model_change", { newModel: "second" }),
    ];
  });
  const models = runtime.activityWrites.map((write) => write.model?.name);
  assert.ok(models.includes("second") && models.lastIndexOf("first") < models.indexOf("second"),
    `an older model was published again after a newer one: ${models}`);
});

test("close probes with an abort when the end of the log shows a turn that may be running", {
  concurrency: false,
}, async (t) => {
  let calls;
  const runtime = await createRuntime(t, (session, fixture) => {
    journalAndLog(session, fixture, [logged("assistant.turn_start", { turnId: "0" })]);
    calls = recordClose(session);
  });
  requestClose(runtime);
  await waitFor(() => calls.includes("enqueue:/exit"), "close was not queued");
  assert.deepEqual(calls, ["abort", "enqueue:/exit"]);
});

for (const [name, answered] of Object.entries({
  "is read": (answer) => answer(),
  "is not answered in time": () => new Promise(() => {}),
})) {
  test(`the whole history rebuilds the transcript when the journal is lost while the end of the log ${name}`, {
    concurrency: false,
  }, async (t) => {
    const runtime = await createRuntime(t);
    pinCopilotHome(t, runtime);
    // The next conversation's log: a turn, more events than a page holds, and a turn that is running.
    const next = { ...runtime, copilotSessionId: uuid() };
    const log = [
      logged("user.message", { content: "first" }, { id: "first" }),
      ...fillers(250),
      logged("user.message", { content: "last" }, { id: "last" }),
      logged("assistant.turn_start", { turnId: "0" }),
    ];
    journalAndLog(runtime.session, next, log);
    let wholeReads = 0;
    runtime.session.getEvents = async () => (wholeReads += 1, log);
    runtime.session.eventLog = async () => log;
    const answer = runtime.session.eventLogTailHandler;
    runtime.session.eventLogTailHandler = async (params) => {
      // The journal goes, and a poll finds that out, before the page is answered.
      realRmSync(durableJournal(next), { force: true });
      const reads = runtime.durableReadsFinished;
      runtime.intervalCallback();
      await waitFor(() => runtime.durableReadsFinished > reads, "the journal's first read did not end");
      await new Promise((resolve) => setTimeout(resolve, 0));
      return answered(() => answer(params));
    };
    runtime.session.sessionId = next.copilotSessionId;
    await runtime.session.emit("session.start", { sessionId: next.copilotSessionId });
    await waitFor(() => turnIds(runtime).join() === "first,last",
      "the transcript was not rebuilt from the whole history", 8_000);
    assert.equal(wholeReads, 1);
  });
}

// A tracker started on a journal that ends in a running turn, and on a log that adds what Copilot
// has not written: by default a resume. `page` answers the read of the end of the log, and
// `counts.whole` is how often the whole log was read.
async function startOnLogEnd(t, {
  page = (answer) => answer(), written = () => [], unwritten = () => [logged("session.resume")],
}) {
  const counts = { whole: 0 };
  const journal = [
    logged("user.message", { content: "work" }, { id: "work" }),
    logged("assistant.turn_start", { turnId: "0" }),
    ...written(),
  ];
  const runtime = await createRuntime(t, (session, fixture) => {
    journalAndLog(session, fixture, journal, unwritten());
    const answer = session.eventLogTailHandler;
    session.eventLogTailHandler = (params) => page(() => answer(params), session);
    session.eventLog = async () => session.history;
    session.getEvents = async () => (counts.whole += 1, session.history);
  });
  await waitFor(() => turnIds(runtime)[0] === "work", "the journal was not read");
  return { runtime, counts };
}

// The model shown tells which history the start took: the page's, or the whole log's.
const fromPage = () => logged("session.model_change", { newModel: "page" });
const rootTurnStart = () => logged("assistant.turn_start", { turnId: "1" });
for (const [name, page, whole] of [
  ["is the history's end when the log begins on it", () => ({ events: [fromPage()], hasMore: false }), 0],
  ["is the history's end when it holds the root's turn start",
    () => ({ events: [null, fromPage(), rootTurnStart()], hasMore: true }), 0],
  ["is the history's end when it holds a resume that ended the root's turn",
    () => ({ events: [fromPage(), logged("session.resume")], hasMore: true }), 0],
  ["leaves the whole history to be read when it holds only a sub-agent's turn start",
    () => ({ events: [fromPage(), { ...rootTurnStart(), agentId: "reviewer" }], hasMore: true }), 1],
  ["leaves the whole history to be read when it holds only a resume of a session that was working",
    () => ({ events: [fromPage(), logged("session.resume", { sessionWasActive: true })], hasMore: true }), 1],
  ["leaves the whole history to be read when it holds only a resume that goes on with the turn",
    () => ({ events: [fromPage(), logged("session.resume", { continuePendingWork: true })], hasMore: true }), 1],
  ["leaves the whole history to be read when it does not say that the log begins on it",
    () => ({ events: [fromPage()] }), 1],
  ["leaves the whole history to be read when the answer has no list of events", () => ({ hasMore: false }), 1],
  ["leaves the whole history to be read when it is refused", () => { throw new Error("Method not found"); }, 1],
]) {
  test(`the newest page of the log ${name}`, {
    concurrency: false,
  }, async (t) => {
    const { runtime, counts } = await startOnLogEnd(t, {
      page, unwritten: () => [logged("session.model_change", { newModel: "whole" })],
    });
    await waitFor(() => readSnapshot(runtime).model?.name === (whole ? "whole" : "page"),
      "the start took the other history");
    assert.equal(counts.whole, whole);
  });
}

test("an end of the log that is not answered in time leaves the history unread", {
  concurrency: false,
}, async (t) => {
  const { runtime, counts } = await startOnLogEnd(t, { page: () => new Promise(() => {}) });
  const calls = recordClose(runtime.session);
  requestClose(runtime);
  // Without a history the close cannot tell that the resume ended the turn.
  await waitFor(() => calls.includes("enqueue:/exit"), "close was not queued", 8_000);
  assert.deepEqual(calls, ["abort", "enqueue:/exit"]);
  assert.equal(counts.whole, 0, "the whole history is not read in its place");
});

test("a start that the next conversation overtakes does not go on to read the whole history", {
  concurrency: false,
}, async (t) => {
  const next = uuid();
  const { runtime, counts } = await startOnLogEnd(t, { page: async (answer, session) => {
    session.sessionId = next;
    await session.emit("session.start", { sessionId: next });
    return answer();
  } });
  assert.deepEqual(runtime.session.eventLogTailCalls.map(({ sessionId }) => sessionId),
    [runtime.copilotSessionId]);
  assert.equal(counts.whole, 1, "the next conversation has no journal, and reads its whole history once");
});

// Why each of these types is read from the end of the log: an event of it that Copilot has not
// written changes what the start may take from an unwritten resume, or from the journal.
for (const [type, data] of Object.entries({
  "user.message": { content: "next" },
  "assistant.turn_start": { turnId: "1" },
  "assistant.turn_end": { turnId: "0" },
  "assistant.message": { messageId: "reply", content: "text" },
  "tool.execution_start": { toolName: "view", toolCallId: "call", arguments: {} },
  "tool.execution_complete": { toolCallId: "call", success: true },
  "hook.start": { hookType: "userPromptTransformed" },
  "session.start": {},
  "session.error": queryFailure,
  "session.task_complete": { summary: "done" },
})) {
  test(`work after an unwritten resume keeps it from ending the turn: ${type}`, {
    concurrency: false,
  }, async (t) => {
    const { runtime } = await startOnLogEnd(t, {
      unwritten: () => [logged("session.resume"), logged(type, data)],
    });
    assert.deepEqual(turnIds(runtime), ["work"]);
  });
}

test("an unwritten shutdown ends the turn that was running", {
  concurrency: false,
}, async (t) => {
  const { runtime } = await startOnLogEnd(t, { unwritten: () => [logged("session.shutdown")] });
  assert.equal(transcriptTurnsOf(runtime)[0].isAborted, true);
});

test("unwritten permission requests and answers are counted with the journal's", {
  concurrency: false,
}, async (t) => {
  const { runtime, counts } = await startOnLogEnd(t, {
    // More than a page of events follows the journal's two requests, so they lie behind the page.
    // Less than a page, and more than half of one, follows the root's turn start.
    written: () => [
      logged("permission.requested", { requestId: "answered" }),
      logged("permission.requested", { requestId: "kept" }),
      ...fillers(200),
      rootTurnStart(),
      ...fillers(150),
    ],
    unwritten: () => [
      logged("permission.completed", { requestId: "answered" }),
      logged("permission.requested", { requestId: "asked" }),
    ],
  });
  await waitFor(() => readSnapshot(runtime).pendingPermissionRequestIds.sort().join() === "asked,kept",
    "the pending permission requests are not the two unanswered ones");
  assert.equal(counts.whole, 0);
});
