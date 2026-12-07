import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { crc32, deflateSync } from "node:zlib";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import test from "node:test";

// SDK protocol 4 (Copilot CLI 1.0.113) renamed the spawned connection and grouped the options.
const groupedOptions = ({ RuntimeConnection }) => typeof RuntimeConnection.forSpawnedStdio === "function";

function runtimeClient(sdk, { baseDirectory, workingDirectory, useLoggedInUser }) {
  const path = process.env.COPILOT_WORKFLOW_CLI || "copilot";
  return new sdk.CopilotClient(groupedOptions(sdk) ? {
    runtime: sdk.RuntimeConnection.forSpawnedStdio({ path, baseDirectory, workingDirectory }),
    mode: "empty", github: { useLoggedInUser },
  } : {
    connection: sdk.RuntimeConnection.forStdio({ path }),
    mode: "empty", useLoggedInUser, baseDirectory, workingDirectory,
  });
}

// Opt-in, offline wire-contract test against an installed CLI/SDK pair.
test("native workflow RPCs target the requested session", {
  skip: !process.env.COPILOT_WORKFLOW_SDK,
  timeout: 60_000,
}, async (t) => {
  const sdk = await import(pathToFileURL(join(process.env.COPILOT_WORKFLOW_SDK, "index.js")).href);
  const { ToolSet } = sdk;
  const grouped = groupedOptions(sdk);
  const root = await mkdtemp(join(tmpdir(), "copilot-workflow-rpc-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  execFileSync("git", ["init", "--quiet", root]);
  const requests = [];
  // A prompt that asks to be held keeps its turn running until the test lets it go.
  let holding, release;
  const held = new Promise((resolve) => { holding = resolve; });
  const released = new Promise((resolve) => { release = resolve; });
  // A failed assertion leaves the turn held, and the server can't close on an open response.
  t.after(() => release());
  const server = createServer(async (request, response) => {
    let body = "";
    for await (const chunk of request) body += chunk;
    const input = JSON.parse(body || "{}");
    requests.push(input);
    if (JSON.stringify(input.messages ?? []).includes("Hold this turn")) {
      holding();
      await released;
    }
    const id = "offline-workflow-fixture";
    if (input.stream) {
      response.writeHead(200, { "Content-Type": "text/event-stream" });
      response.write(`data: ${JSON.stringify({
        id, object: "chat.completion.chunk", model: "fixture",
        choices: [{ index: 0, delta: { role: "assistant", content: "fixture" }, finish_reason: null }],
      })}\n\n`);
      response.end(`data: ${JSON.stringify({
        id, object: "chat.completion.chunk", model: "fixture",
        choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
      })}\n\ndata: [DONE]\n\n`);
    } else {
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify({
        id, object: "chat.completion", model: "fixture",
        choices: [{ index: 0, message: { role: "assistant", content: "fixture" }, finish_reason: "stop" }],
        usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 },
      }));
    }
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise((resolve) => server.close(resolve)));
  const client = runtimeClient(sdk, {
    baseDirectory: join(root, "copilot-home"), workingDirectory: root, useLoggedInUser: false,
  });
  await client.start();
  t.after(() => client.stop());
  const provider = {
    type: "openai",
    baseUrl: `http://127.0.0.1:${server.address().port}/v1`,
    apiKey: "offline-fixture",
    wireApi: "completions",
  };
  const config = (capabilities) => grouped ? {
    model: "fixture/fixture",
    workingDirectory: root,
    tools: { availableTools: new ToolSet() },
    inference: {
      capabilities,
      providers: [{ name: "fixture", ...provider }],
      models: [{ provider: "fixture", id: "fixture" }],
    },
    github: { capi: { enabled: false } },
  } : {
    model: "fixture", workingDirectory: root, availableTools: new ToolSet(),
    modelCapabilities: capabilities, provider,
  };
  const vision = {
    supports: { vision: true },
    limits: { vision: { supported_media_types: ["image/png", "image/jpeg"],
      max_prompt_images: 4, max_prompt_image_size: 2097152 } },
  };
  const first = await client.createSession(config(vision));
  const second = await client.createSession(config(vision));
  const connection = first.connection;
  const call = (method, params = {}) => connection.sendRequest(method, {
    sessionId: second.sessionId, ...params,
  });
  const metadata = await call("session.metadata.snapshot");
  assert.equal(metadata.sessionId, second.sessionId);
  assert.equal(metadata.isRemote, false);
  assert.ok(Object.hasOwn(metadata, "sessionLimits"));
  // The tracker reports this as the session's mode.
  assert.equal(typeof metadata.currentMode, "string");
  const setBudget = (limits) => call("session.options.update",
    grouped ? { execution: { limits } } : { sessionLimits: limits });
  await setBudget({ maxAiCredits: 30 });
  assert.equal((await call("session.metadata.snapshot")).sessionLimits.maxAiCredits, 30);
  assert.equal((await first.rpc.metadata.snapshot()).sessionLimits, null);
  for (const mode of ["enqueue", "immediate"]) {
    const idle = new Promise((resolve) => {
      const unsubscribe = second.on("session.idle", () => {
        unsubscribe();
        resolve();
      });
    });
    const result = await call("session.send", {
      prompt: `Reply fixture ${mode}. Do not use tools.`, mode,
    });
    assert.equal(typeof result.messageId, "string");
    await idle;
  }
  const events = await second.getEvents();
  assert.equal(events.filter((event) =>
    event.type === "user.message" && event.data.content.startsWith("Reply fixture")
  ).length, 2);
  assert.equal((await first.getEvents()).some((event) =>
    event.type === "user.message" && event.data.content.startsWith("Reply fixture")
  ), false);
  // Exercise the real protocol's maximum frame, not merely a tiny image or
  // a session event which could report acceptance after silently omitting it.
  const png = maximumScreenshotPNG();
  assert.equal(png.length, 2097152);
  for (const mode of ["enqueue", "immediate"]) {
    const idle = new Promise((resolve) => {
      const unsubscribe = second.on("session.idle", () => { unsubscribe(); resolve(); });
    });
    const before = requests.length;
    await call("session.send", {
      prompt: `Inspect all four screenshots (${mode}).`, mode,
      attachments: Array.from({ length: 4 }, (_, i) => ({
        type: "blob", mimeType: "image/png", displayName: `Screenshot-${i}.png`,
        data: png.toString("base64"),
      })),
    });
    await idle;
    const images = requests.slice(before).flatMap((request) => request.messages ?? [])
      .filter((message) => message.role === "user" && Array.isArray(message.content))
      .at(-1)?.content.filter((part) => part.type === "image_url") ?? [];
    assert.equal(images.length, 4, "all image bytes must reach the provider");
    assert.ok(images.every((image) => image.image_url.url.startsWith("data:image/png;base64,")));
  }
  const textOnlySession = await client.createSession(config({ supports: { vision: false } }));
  const jsonPayload = '{"feature":"file-attachments","enabled":true}\n';
  const mdPayload = "# Spec\n\nSupport JSON and Markdown attachments.\n";
  for (const mode of ["enqueue", "immediate"]) {
    const idle = new Promise((resolve) => {
      const unsubscribe = textOnlySession.on("session.idle", () => { unsubscribe(); resolve(); });
    });
    const before = requests.length;
    await connection.sendRequest("session.send", {
      sessionId: textOnlySession.sessionId,
      prompt: `Inspect attached text files (${mode}).`,
      mode,
      attachments: [
        {
          type: "blob",
          mimeType: "application/json",
          displayName: "settings.json",
          data: Buffer.from(jsonPayload, "utf8").toString("base64"),
        },
        {
          type: "blob",
          mimeType: "text/markdown",
          displayName: "NOTES.md",
          data: Buffer.from(mdPayload, "utf8").toString("base64"),
        },
      ],
    });
    await idle;
    const serializedUserMessages = JSON.stringify(
      requests.slice(before).flatMap((request) => request.messages ?? [])
        .filter((message) => message.role === "user").at(-1) ?? null
    );
    assert.ok(serializedUserMessages.includes("settings.json"), "JSON filename must reach the provider");
    assert.ok(serializedUserMessages.includes(JSON.stringify('"feature":"file-attachments"').slice(1, -1)), "JSON content must reach the provider");
    assert.ok(serializedUserMessages.includes("NOTES.md"), "Markdown filename must reach the provider");
    assert.ok(serializedUserMessages.includes("Support JSON and Markdown attachments."), "Markdown content must reach the provider");
  }
  // A queued prompt is sent now or removed by the queue's own id, found by its messageId.
  const queueIdle = new Promise((resolve) => {
    const unsubscribe = second.on("session.idle", () => { unsubscribe(); resolve(); });
  });
  await call("session.send", { prompt: "Hold this turn. Do not use tools.", mode: "enqueue" });
  await held;
  // Copilot takes a new name while that turn runs, and refuses one it cannot keep as it answers any failure.
  await call("session.name.set", { name: "Renamed while working" });
  assert.deepEqual(await call("session.name.get"), { name: "Renamed while working" });
  await assert.rejects(call("session.name.set", { name: 'say "hi"' }), (error) => error?.code === -32603);
  const sentNow = await call("session.send", { prompt: "Reply queue-sent-now.", mode: "enqueue" });
  const takenBack = await call("session.send", { prompt: "Reply queue-taken-back.", mode: "enqueue" });
  const queue = await call("session.queue.pendingItems");
  assert.deepEqual(queue.items.map((item) => [item.kind, item.messageId]),
    [["message", sentNow.messageId], ["message", takenBack.messageId]]);
  const [sentNowId, takenBackId] = queue.items.map((item) => item.id);
  assert.deepEqual(await call("session.queue.removeAt", { id: takenBackId }), { removed: true });
  assert.deepEqual(await call("session.queue.sendNow", { id: sentNowId }), { steered: true });
  // What the tracker reads as "no longer queued": the id of a prompt that has left the queue.
  for (const method of ["session.queue.sendNow", "session.queue.removeAt"]) {
    await assert.rejects(call(method, { id: sentNowId }), (error) => error?.data?.code === "unknown_id");
  }
  assert.deepEqual((await call("session.queue.pendingItems")).items, []);
  release();
  await queueIdle;
  const queuedPrompts = (await second.getEvents())
    .filter((event) => event.type === "user.message" && event.data.content.startsWith("Reply queue-"))
    .map((event) => event.data.content);
  assert.deepEqual(queuedPrompts, ["Reply queue-sent-now."]);
  // With no turn running, a prompt sent now starts at once. Pausing the drain is what
  // holds it queued here; a background shell does the same to a real session.
  await call("session.queue.setDrainPaused", { paused: true });
  const startedIdle = new Promise((resolve) => {
    const unsubscribe = second.on("session.idle", () => { unsubscribe(); resolve(); });
  });
  const waiting = await call("session.send", { prompt: "Reply queue-started.", mode: "enqueue" });
  const [stalled] = (await call("session.queue.pendingItems")).items;
  assert.equal(stalled.messageId, waiting.messageId);
  assert.equal((await call("session.metadata.isProcessing")).processing, false);
  assert.deepEqual(await call("session.queue.sendNow", { id: stalled.id }), { steered: true });
  await startedIdle;
  await call("session.queue.setDrainPaused", { paused: false });
  assert.ok((await second.getEvents()).some((event) =>
    event.type === "user.message" && event.data.content === "Reply queue-started."));
  const metrics = await call("session.usage.getMetrics");
  assert.equal(typeof metrics.totalUserRequests, "number");
  const abort = await call("session.abort");
  assert.equal(typeof abort.success, "boolean");
  const expiredBudget = await call("session.ui.handlePendingSessionLimitsExhausted", {
    requestId: "not-pending", response: { action: "cancel" },
  });
  assert.equal(expiredBudget.success, false);
  await setBudget(null);
  assert.equal((await call("session.metadata.snapshot")).sessionLimits, null);
  console.log("Verified runtime:", await client.getStatus());
});

test("live selected model matches its own image-capability catalog", {
  skip: !process.env.COPILOT_WORKFLOW_SDK || !process.env.COPILOT_WORKFLOW_MODEL,
  timeout: 60_000,
}, async (t) => {
  const sdk = await import(pathToFileURL(join(process.env.COPILOT_WORKFLOW_SDK, "index.js")).href);
  const { ToolSet } = sdk;
  const root = await mkdtemp(join(tmpdir(), "copilot-image-model-"));
  const client = runtimeClient(sdk, { baseDirectory: root, workingDirectory: root, useLoggedInUser: true });
  t.after(async () => {
    await client.stop();
    await rm(root, { recursive: true, force: true });
  });
  await client.start();
  const session = await client.createSession({
    model: process.env.COPILOT_WORKFLOW_MODEL, workingDirectory: root,
    ...(groupedOptions(sdk) ? { tools: { availableTools: new ToolSet() } } : { availableTools: new ToolSet() }),
  });
  const current = await session.connection.sendRequest("session.model.getCurrent", { sessionId: session.sessionId });
  const catalog = await session.connection.sendRequest("session.model.list", { sessionId: session.sessionId });
  assert.equal(typeof current.modelId, "string");
  assert.ok(current.modelId.length > 0);
  const selected = catalog.list.find((model) => model.id === current.modelId);
  assert.ok(selected, "selected model must be found by ID, not display name");
  assert.equal(selected.capabilities?.supports?.vision, true);
  const limits = selected.capabilities?.limits?.vision;
  assert.ok(limits.max_prompt_images > 0);
  assert.ok(limits.max_prompt_image_size > 0);
  assert.ok(limits.supported_media_types.includes("image/png"));
});

function maximumScreenshotPNG() {
  function chunk(type, bytes) {
    const body = Buffer.concat([Buffer.from(type), bytes]);
    const length = Buffer.alloc(4), checksum = Buffer.alloc(4);
    length.writeUInt32BE(bytes.length); checksum.writeUInt32BE(crc32(body));
    return Buffer.concat([length, body, checksum]);
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(700, 0); header.writeUInt32BE(700, 4);
  header[8] = 8; header[9] = 6;
  const pixels = Buffer.alloc((700 * 4 + 1) * 700);
  let random = 1234567;
  for (let y = 0; y < 700; y++) {
    for (let x = 1; x <= 2800; x++) {
      random = (Math.imul(random, 1664525) + 1013904223) >>> 0;
      pixels[y * 2801 + x] = random >>> 24;
    }
  }
  const parts = [Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", header),
    chunk("IDAT", deflateSync(pixels))];
  const end = chunk("IEND", Buffer.alloc(0));
  const padding = Buffer.alloc(2097152 - Buffer.concat(parts).length - end.length - 12, 65);
  padding.write("Comment\0");
  return Buffer.concat([...parts, chunk("tEXt", padding), end]);
}
