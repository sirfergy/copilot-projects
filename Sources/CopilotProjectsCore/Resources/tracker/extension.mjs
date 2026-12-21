import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, relative } from "node:path";
import { isDeepStrictEqual } from "node:util";
import {
    closeSync, constants as fsConstants, createReadStream,
    existsSync as fileExistsSync, fstatSync, lstatSync, mkdirSync, openSync,
    readFileSync, renameSync, rmSync, watch, writeFileSync
} from "node:fs";
import { joinSession } from "@microsoft/copilot-sdk/extension";

// Digest of this tracker's file on disk, rehashed only when the file's size or
// modification time changes. The value at load identifies the source this
// process is running.
const trackerURL = new URL(import.meta.url);
let trackerFileStamp = null;
let trackerFileDigest = null;
function trackerDigestOnDisk() {
    try {
        const { size, mtimeNs } = lstatSync(trackerURL, { bigint: true });
        const stamp = `${size}:${mtimeNs}`;
        if (stamp !== trackerFileStamp) {
            trackerFileDigest = createHash("sha256").update(readFileSync(trackerURL)).digest("hex");
            trackerFileStamp = stamp;
        }
        return trackerFileDigest;
    } catch {
        return null;
    }
}
const loadedTrackerDigest = trackerDigestOnDisk();

const environmentAppSessionId = process.env.COPILOT_PROJECTS_SESSION;
const socketPath = process.env.COPILOT_PROJECTS_SOCKET;
const sessionIdPattern = /^[0-9A-Fa-f-]{36}$/;

// The environment can be stale or cross-contaminated in a long-lived shell.
// Ask the installed native helper to resolve this process through the actual
// dtach socket ancestry. If the helper is installed but cannot prove ownership,
// fail closed; only old installs without the helper retain the env fallback.
const sessionResolverPath = (() => {
    const home = typeof process.env.HOME === "string" ? process.env.HOME : "";
    const candidates = home ? [join(home, ".local/bin/copilot-projects")] : [];
    return candidates.find((candidate) => fileExistsSync(candidate)) || null;
})();

// Resolve the app (tab) session id a pid belongs to via the native helper's
// dtach-socket ancestry walk. Returns a valid session id, "" when the pid
// resolves to no managed tab (e.g. an orphan reparented to launchd), or null
// when resolution is unavailable/failed. Callers MUST treat null as "unknown"
// and never as a match. Results are cached per pid only briefly: a pid's
// ancestry CAN change (a live owner reparented to launchd stops resolving to
// its tab — the exact failure this repairs), so the cache is time-bounded to
// avoid re-running the resolver on every throttled publish while still letting
// a reparented owner become displaceable within one TTL.
const resolvedTabCache = new Map(); // pid -> { value, at }
const RESOLVED_TAB_TTL_MS = 5_000;
const STARTUP_RESOLVE_TIMEOUT_MS = 5_000;
const STARTUP_RESOLVE_ATTEMPTS = 3;
function resolveSessionForPid(pid, timeoutMs = 1_000) {
    if (!sessionResolverPath || !Number.isInteger(pid) || pid <= 0) return null;
    const cached = resolvedTabCache.get(pid);
    if (cached && Date.now() - cached.at < RESOLVED_TAB_TTL_MS) return cached.value;
    let result;
    try {
        const resolved = execFileSync(
            sessionResolverPath,
            ["resolve-session", "--pid", String(pid)],
            { encoding: "utf8", timeout: timeoutMs, stdio: ["ignore", "pipe", "ignore"] }
        ).trim();
        result = sessionIdPattern.test(resolved) ? resolved : "";
    } catch (error) {
        // `resolve-session` exits non-zero (status 1, no output) when the pid
        // belongs to no managed tab — a definitive "no tab", not a failure, so
        // treat it as "" (displaceable). Only a spawn failure or timeout (no
        // numeric exit status) is genuinely unknown -> null, so we stay
        // conservative and never displace a live owner on a flaky lookup. The
        // unknown case is not cached, so a transient failure isn't remembered.
        result = (error && typeof error.status === "number") ? "" : null;
    }
    if (result !== null) resolvedTabCache.set(pid, { value: result, at: Date.now() });
    return result;
}

function resolveAppSessionId() {
    if (!sessionResolverPath) {
        return {
            sessionId: sessionIdPattern.test(environmentAppSessionId || "")
                ? environmentAppSessionId
                : "",
            native: false,
        };
    }
    let resolved = null;
    for (let attempt = 0; attempt < STARTUP_RESOLVE_ATTEMPTS && resolved === null; attempt += 1) {
        resolved = resolveSessionForPid(process.pid, STARTUP_RESOLVE_TIMEOUT_MS);
    }
    return { sessionId: resolved === null ? "" : resolved, native: true };
}

const appSessionResolution = resolveAppSessionId();
const appSessionId = appSessionResolution.sessionId;
const validSessionId = /^[0-9A-Fa-f-]{36}$/.test(appSessionId || "");

// The CLI can reject an extension's join while it is still reloading hooks for
// the session it just started ("workspace changed while reloading native
// hooks"). The extension host never relaunches an extension that fails before
// it is ready, so a lost race would leave the session without a tracker until
// someone reloads extensions by hand. Retry only those optimistic-concurrency
// races, within a bounded window; every other error still fails the load.
const JOIN_RETRY_DELAYS_MS = [250, 500, 1_000, 2_000, 4_000];
const JOIN_RETRY_DEADLINE_MS = 20_000;
const retryableJoinError = /workspace changed (?:while reloading native hooks|before accepting repository hook trust)|hook reload changed repeatedly|plugins changed during hook adoption/;

function snapshotListeners(stream) {
    return new Map(stream.eventNames().map((name) => [name, new Set(stream.rawListeners(name))]));
}

function removeListenersAddedSince(stream, snapshot, keep) {
    for (const name of stream.eventNames()) {
        const before = snapshot.get(name);
        for (const listener of stream.rawListeners(name)) {
            if (listener !== keep && !before?.has(listener)) stream.removeListener(name, listener);
        }
    }
}

// Follows JSON-RPC framing (a `Content-Length` header block, then that many
// body bytes) on stdin alongside the SDK's reader, so a failed join can hand
// the next reader the part of a frame the abandoned reader had already taken.
function createFrameTracker() {
    let chunks = [];
    let bytes = 0;
    let frameEnd = null;
    let synced = true;

    function reset() {
        chunks = [];
        bytes = 0;
        frameEnd = null;
    }

    function observe(chunk) {
        if (!synced) return;
        try {
            chunks.push(chunk);
            bytes += chunk.length;
            while (bytes > 0) {
                if (frameEnd === null) {
                    const buffered = Buffer.concat(chunks, bytes);
                    chunks = [buffered];
                    const headerEnd = buffered.indexOf("\r\n\r\n");
                    if (headerEnd < 0) return;
                    const length = /(?:^|\r\n)content-length:[ \t]*(\d+)[ \t]*(?:\r\n|$)/i
                        .exec(buffered.toString("ascii", 0, headerEnd));
                    if (!length) {
                        synced = false;
                        reset();
                        return;
                    }
                    frameEnd = headerEnd + 4 + Number(length[1]);
                }
                if (bytes < frameEnd) return;
                const rest = Buffer.concat(chunks, bytes).subarray(frameEnd);
                chunks = rest.length > 0 ? [rest] : [];
                bytes = rest.length;
                frameEnd = null;
            }
        } catch {
            synced = false;
            reset();
        }
    }

    function takeIncompleteFrame() {
        const tail = Buffer.concat(chunks, bytes);
        reset();
        return tail;
    }

    return { observe, takeIncompleteFrame, isSynced: () => synced };
}

function withinRetryWindow(pending, deadline, lastFailure) {
    let timer;
    const elapsed = new Promise((_, reject) => {
        timer = setTimeout(() => {
            const error = new Error(`joinSession retry window elapsed after: ${lastFailure}`);
            error.retryWindowElapsed = true;
            reject(error);
        }, Math.max(0, deadline - performance.now()));
    });
    return Promise.race([pending, elapsed]).finally(() => clearTimeout(timer));
}

// Each joinSession() builds a new SDK client on this process's stdio, and a
// rejected join never disposes the old one. Before retrying, detach that
// client from both pipes, hold stdin, and put back any partial frame its
// reader consumed, so the next client's reader starts on a frame boundary.
// Retrying is only safe when the SDK attaches its reader synchronously inside
// joinSession(); otherwise the frame boundary cannot be followed.
async function joinSessionWithRetry() {
    const frames = createFrameTracker();
    let observing = false;
    let deadline = null;
    let lastFailure = "";
    try {
        for (let attempt = 0; ; attempt += 1) {
            const stdio = [process.stdin, process.stdout];
            const listenersBefore = stdio.map(snapshotListeners);
            const readersBefore = process.stdin.listenerCount("data");
            const pending = joinSession();
            if (!observing && process.stdin.listenerCount("data") > readersBefore) {
                process.stdin.on("data", frames.observe);
                observing = true;
            }
            if (attempt > 0) process.stdin.resume();
            try {
                return await (deadline === null
                    ? pending
                    : withinRetryWindow(pending, deadline, lastFailure));
            } catch (error) {
                const message = String(error?.message ?? error);
                lastFailure = message;
                const delay = JOIN_RETRY_DELAYS_MS[attempt];
                deadline ??= performance.now() + JOIN_RETRY_DEADLINE_MS;
                if (delay === undefined
                        || error?.retryWindowElapsed
                        || !observing
                        || !retryableJoinError.test(message)
                        || performance.now() + delay >= deadline) {
                    throw error;
                }
                stdio.forEach((stream, index) => {
                    removeListenersAddedSince(stream, listenersBefore[index], frames.observe);
                });
                process.stdin.pause();
                const partialFrame = frames.takeIncompleteFrame();
                if (!frames.isSynced()) throw error;
                if (partialFrame.length > 0) {
                    try {
                        process.stdin.unshift(partialFrame);
                    } catch {
                        throw error;
                    }
                }
                console.error(
                    `[copilot-projects] joinSession attempt ${attempt + 1} failed: ${message}; `
                        + `retrying in ${delay}ms`
                );
                await new Promise((resolve) => setTimeout(resolve, delay));
            }
        }
    } finally {
        if (observing) process.stdin.removeListener("data", frames.observe);
    }
}

const session = await joinSessionWithRetry();
const extensionParentPid = Number(process.env.COPILOT_EXTENSION_PARENT_PID);
const validExtensionParentPid = Number.isSafeInteger(extensionParentPid)
    && extensionParentPid > 1;
// The Copilot conversation this process is currently tracking. `/new` and
// `/resume` swap the conversation underneath a single long-lived extension
// process, so this is the ONE mutable source of truth for the current
// identity. `session.sessionId` is read only to seed it (and as a last
// resort when a lifecycle event omits the id); no other reader may consult
// it, otherwise a rotation would leave part of the extension pinned to the
// previous conversation.
let copilotSessionId = typeof session.sessionId === "string"
    ? session.sessionId
    : "";
let validCopilotSessionId = sessionIdPattern.test(copilotSessionId);
// Every Copilot session id this process has held. Deliberately uncapped and
// never evicted: it is what proves an owner marker left under a previous
// conversation is our own — so `/new` can roll it forward even after an
// earlier rotation failed to take — and what stops the poll safety net from
// ever rotating BACKWARD onto a conversation we already left. A bounded set
// would silently lose both guarantees once enough switches had happened;
// the entries are 36-byte ids, so unbounded growth is irrelevant here.
const ownedCopilotSessionIds = new Set(
    validCopilotSessionId ? [copilotSessionId] : []
);

if (validSessionId && socketPath) {
    const sessionsDir = join(dirname(socketPath), "sessions");
    const snapshotPath = join(sessionsDir, `${appSessionId}.agent-activity.json`);
    const transcriptPath = join(sessionsDir, `${appSessionId}.transcript.json`);
    const liveTranscriptPath = join(sessionsDir, `${appSessionId}.transcript-live.json`);
    const transcriptOwnerPath = join(sessionsDir, `${appSessionId}.transcript-owner.json`);
    const transcriptOwnerLockPath = `${transcriptOwnerPath}.flock`;
    const copilotSessionPath = join(sessionsDir, `${appSessionId}.copilot-session`);
    // The answer to the session's last side question. It names its conversation, and the tracker
    // never removes it: after a restart Copilot starts a tracker in a new conversation before it
    // resumes the old, so a tracker cannot tell that the answer's conversation was left.
    const sideAnswerPath = join(sessionsDir, `${appSessionId}.side-answer.json`);
    const userInputResponsePath = join(
        sessionsDir, `${appSessionId}.user-input-response.json`
    );
    const userInputResponseName = `${appSessionId}.user-input-response.json`;
    const elicitationResponsePath = join(
        sessionsDir, `${appSessionId}.elicitation-response.json`
    );
    const elicitationResponseName = `${appSessionId}.elicitation-response.json`;
    // Host-written model switch request; same single-outstanding lifecycle as
    // the user-input/elicitation responses. The host validates against the
    // published catalog before writing; we re-validate the session binding
    // before switching over RPC.
    const setModelRequestPath = join(
        sessionsDir, `${appSessionId}.set-model-request.json`
    );
    const setModelRequestName = `${appSessionId}.set-model-request.json`;
    // "session-park-check" is a question, not an action: it answers whether the
    // session is idle right now and never aborts, queues or changes anything.
    // "session-side-question" has Copilot answer a question about the conversation
    // without a turn, and leaves the conversation as it was. The host asks both and
    // "session-reload-mcp" itself and offers none of them to clients.
    const workflowKinds = [
        "session-send", "session-abort", "session-restart", "set-session-budget", "answer-session-budget",
        "session-queue-send-now", "session-queue-remove", "session-rename", "session-autopilot",
        "session-park-check", "session-reload-mcp", "session-side-question",
    ];
    // The kinds that queue one of Copilot's own slash commands for an idle session.
    const queuedCommands = new Map([["session-restart", "/restart"], ["session-reload-mcp", "/mcp reload"]]);
    // The kinds that need an idle session: those commands and the park check.
    const idleKinds = new Set([...queuedCommands.keys(), "session-park-check"]);
    const workflowPaths = new Map(workflowKinds.map((kind) => [
        kind, join(sessionsDir, `${appSessionId}.${kind}.json`),
    ]));
    const closeSessionRequestPath = join(
        sessionsDir, `${appSessionId}.close-session-request`
    );
    const closeSessionRequestName = `${appSessionId}.close-session-request`;
    const activeSubagents = new Map();
    // Each agent's name and description, by agent, for the conversation. An
    // agent that completed and is woken again sends no second subagent.started.
    const subagentLabels = new Map();
    // The name each `task` call gave, by tool call, until its agent starts: a
    // custom agent's subagent.started carries its definition's name instead.
    const taskNames = new Map();
    // Listed agents whose latest turn has ended, with the event that ended it;
    // see dropStoppedSubagents.
    const subagentsBetweenTurns = new Map();
    let subagentTasksReadGeneration = null;
    // All outstanding structured questions (root and subagent), keyed by
    // requestId. Rebuilt from live events and the runtime's question event
    // log, never resurrected from disk.
    const pendingUserInputs = new Map();
    // Outstanding elicitations (schema-form / url questions), keyed by
    // requestId. Same lifecycle as pendingUserInputs.
    const pendingElicitations = new Map();
    const recoveredQuestionToolCallIds = new Set();
    const completedQuestionRequests = new Set();
    const pendingQuestionRequestIds = new Set();
    let questionEventStream = null;
    const inFlightHandoffs = new Set();
    const operationReceipts = new Map();
    const activeOperationKeys = new Set();
    // Passive observation only: NEVER register interest / call setRequired for
    // permission events, or this extension would take prompt ownership away
    // from the CLI's terminal UI.
    const pendingPermissionRequests = new Set();
    const completedPermissionRequests = new Set();
    let terminalDisconnectError = null;
    let foregroundTurnActive = false;
    let currentIntent = null;
    // Wall-clock time of the most recent `foregroundTurnActive` transition
    // (root turn_start/turn_end/session.idle). Distinct from `updatedAt`,
    // which every publish() rewrites (heartbeats, questions, model/subagent
    // events). The macOS client starts its elapsed-turn timer from THIS value.
    // At each transition it's set to `normalizedTimestamp(event.timestamp)`,
    // the CLI event's causal time. A turn that two idle heartbeat readings end
    // keeps its start time here: no event says when it ended.
    let foregroundTransitionAt = null;
    let runtimeActivity = {
        processing: null, observedAtMilliseconds: null,
        idleAtMilliseconds: null, error: "pending",
    };
    let runtimeActivityUnsupported = false;
    let runtimeMetadataSeq = 0;
    let lastSettledMetadataSeq = 0;
    // The last metadata read sent before the session's last mode event.
    let modeEventMetadataSeq = 0;
    let runtimeMetadataError = null;
    let workflowRefreshNeedsRetry = false;
    let runtimeActivityRevision = 0;
    let runtimeActivityRefresh = null;
    let runtimeIdleAtMilliseconds = null;
    let sessionIdleAtMilliseconds = null;
    let shuttingDown = false;
    let scheduledTurnActive = false;
    let currentTurnKind = null;
    let idleGeneration = 0;
    let closeActivityIdleBaseline = idleGeneration;
    let closeActivityState = "pending";
    let closeActivityPendingSince = Date.now();
    let closeActivityRetryTimer = null;
    let lastIdleAborted = false;
    let lastIdleTurnKind = null;
    let currentModel = null;
    // Copilot's agent mode: interactive, plan or autopilot.
    let currentMode = null;
    // Compact, host-facing catalog of switchable models, refreshed from
    // `session.rpc.model.list()`. Null until the first successful fetch so the
    // client shows the read-only model line rather than an empty picker.
    let availableModels = null;
    // Single-flight guards. These hold the conversation generation that owns
    // the in-flight call rather than a plain boolean: after a `/new` /
    // `/resume` rotation the previous conversation's RPC may still be
    // outstanding, and a boolean would make the new conversation wait for it
    // (leaving the picker/schedules empty until the next 5s poll) and would
    // then be cleared by the OLD call's `finally`, releasing a lock it no
    // longer owns. Overlapping one old and one new call is safe because
    // every result mutation is fenced on `conversationGeneration`.
    let schedulesRefreshGeneration = null;
    let modelsRefreshGeneration = null;
    let closeSessionRequestInFlight = false;
    let closeSessionExitQueued = false;
    let schedules = [];
    const transcriptTurns = [];
    // The turns the count cap evicted most recently, oldest first, each with
    // its serialized size. Published as the snapshot's `droppedTurns` so the
    // host can still serve an evicted turn to a remote client whose
    // incremental cursor is newer than the eviction (a turn that was added
    // and evicted between two of its fetches).
    const recentlyDroppedTurns = [];
    let recentlyDroppedTurnBytes = 0;
    // Each stored turn's encoding, keyed by the turn object. A turn never
    // changes once it is stored, except for the byte budget's payload
    // shedding, which forgets the turn's entry.
    const encodedTranscriptTurns = new WeakMap();
    // What this process last published to each transcript file, so a publish
    // that changes neither leaves both alone.
    let publishedSealedTranscript = null;
    let publishedLiveTranscript = null;
    const transcriptEventIds = new Set();
    const queuedTranscriptEvents = [];
    let pendingTranscriptTurn = null;
    let pendingReasoningSteps = [];
    let startingPrompt = null;
    let pullRequestKeys = [];
    const PULL_REQUEST_KEYS_POLICY_TOKEN = "policy:strict-v1";
    const prCreateToolCallIds = new Set();
    let transcriptAssistantTurnActive = false;
    // `session.idle` is ephemeral, so durable replay cannot tell a failure
    // inside a request from one after it ended. Live delivery records which
    // it was for each root `session.error`, keyed by event id. `null` until a
    // request start or idle is seen live: a tracker can start mid-request.
    let liveRequestOpen = null;
    // Durable replay: a prompt hook ran and no request activity followed, so
    // a failure here happened before the request was sent.
    let transcriptPromptPhase = false;
    const liveTranscriptErrorScopes = new Map();
    // Root turn starts seen live after an idle: a new request with no
    // classified `user.message` (a remote command, a notification wake).
    // Replay ends the previous request there, as the unpersisted idle did.
    const liveRequestOpeners = new Set();
    // The event that last started a request live without a typed message (a
    // remote command, or a turn start after an idle), while the transcript has
    // not read it. The turn open before it ends only when the transcript reads
    // that event, which from the journal is a re-read later, so until then a
    // live reply is not shown in that turn.
    let liveRequestStartId = null;
    let latestResumeTranscriptTurnId = null;
    let synthesizedTaskCompletionContent = null;
    let transcriptInitialized = false;
    let transcriptPublishTimer = null;
    let transcriptDeltaPublishTimer = null;
    let durableReconcileTimer = null;
    let heartbeatTimer = null;
    let durableReconcileRun = null;
    let durableReconcileQueued = false;
    let durableFailureStreak = 0;
    let durableTranscriptAuthoritative = false;
    let durableHistoryIdentity = null;
    let durableDisabledIdentity = null;
    let durableHistoryOffset = 0;
    let durablePending = Buffer.alloc(0);
    let durableDroppingOversizedLine = false;
    let durableBaselineComplete = false;
    let durableFallbackTurns = [];
    let durableFallbackDroppedTurns = [];
    let durableFallbackModel = null;
    let durableAskUser = null;
    let durableAskUserScan = null;
    const durableLifecycleIdleState = {
        idleTimestamp: null,
        activityTimestamp: null,
    };
    const durableSeenEventIds = new Set();
    let lastDurableEventId = null;
    const pendingDurableLifecycleEvents = new Map();
    // Request ends seen live or read back from the CLI's event buffer, listed
    // under the id of the event each names as its parent.
    const stagedRequestEnds = new Map();
    let lastLiveQuestionAt = null;
    let sharedFilesOwnershipInitializedFor = null;
    let foregroundSessionActive = false;
    let foregroundObservationStartedAt = 0;
    let foregroundRefreshQueued = false;
    let foregroundRefreshPending = false;
    let foregroundHandlingReady = false;
    // Monotonic id for the conversation currently loaded into the state
    // above. Bumped by every `/new` / `/resume` identity rotation so async
    // work started for a previous conversation (durable replay, SDK history
    // bootstrap, schedule/model refreshes) can detect that it is
    // stale and abort before mutating the new conversation's state.
    let conversationGeneration = 0;
    const trackerInstanceId = randomUUID();
    let conversationEpoch = `${trackerInstanceId}:${conversationGeneration}`;
    // Whether the runtime is supported; null until it is known.
    let workflowRuntime = null;
    let restartRequested = false;
    let nativeSendRevision = 0;
    let workflowRefresh = null;
    let workflowRefreshAt = 0;
    let workflowObservation = null;
    let workflowContext = null;
    let pendingBudgetRequest = null;
    const pendingBudgetIds = new Set();
    const liveMessageStreams = new Map();
    let workflowLiveTurnId = null;
    const unavailableWorkflowActions = new Set();
    let pendingMessages = [];
    let pendingMessagesSeq = 0;
    // Id of the lifecycle event that performed the most recent rotation. The
    // SDK delivers one event to BOTH the named and the generic listener; the
    // one that fires second must not re-enter it as ordinary conversation
    // content, or a `/resume` would append a spurious resume separator to
    // the conversation that was just loaded — making behavior depend on a
    // dispatch order the SDK does not guarantee.
    let rotationConsumedEventId = null;

    const MAX_TRANSCRIPT_TURNS = 200;
    const MAX_TRANSCRIPT_BYTES = 5 * 1024 * 1024;
    // The transcript is two files: the sealed file (finished turns, rewritten
    // only when they change) and the live file (the turn in progress,
    // rewritten as it streams). Version 3 was a single file holding both.
    const LEGACY_TRANSCRIPT_SCHEMA_VERSION = 3;
    const SEALED_TRANSCRIPT_SCHEMA_VERSION = 4;
    const LIVE_TRANSCRIPT_SCHEMA_VERSION = 1;
    // Same-length stand-ins for a revision and an `updatedAt`, which the byte
    // budget counts before the real values exist.
    const TRANSCRIPT_REVISION_SHAPE = "00000000-0000-0000-0000-000000000000";
    const TRANSCRIPT_TIMESTAMP_SHAPE = "0000-00-00T00:00:00.000Z";
    const MAX_RECENTLY_DROPPED_TURNS = 10;
    const MAX_RECENTLY_DROPPED_BYTES = 256 * 1024;
    // `,"droppedTurns":[]` — the buffer's section of an encoded snapshot,
    // around its members and their separating commas.
    const DROPPED_TURNS_SECTION_BYTES = Buffer.byteLength(',"droppedTurns":[]');
    const RESUME_TRANSCRIPT_TURN_PREFIX = "session-resume-";
    // An answer's turn has no `user.message`, so the Mac's prompt-image loader skips this prefix.
    const ANSWER_TRANSCRIPT_TURN_PREFIX = "ask-user-answer-";
    const MAX_TRANSCRIPT_TEXT = 50_000;
    const MAX_TRANSCRIPT_METADATA_TEXT = 512;
    const MAX_TRANSCRIPT_REASONING_STEPS = 100;
    const MAX_TRANSCRIPT_ASSISTANT_MESSAGES = 250;
    const MAX_TRANSCRIPT_TOOLS = 400;
    const MAX_TRANSCRIPT_EVENT_IDS = 50_000;
    const MAX_TRANSCRIPT_ERROR_TEXT = 2_000;
    const MAX_LIVE_ERROR_SCOPES = 256;
    // `session.error` categories that fail a request. Others (model catalog,
    // attribution labels, IDE connection, logged notices) are background
    // diagnostics, and `model_call` errors are retried by the runtime.
    const REQUEST_FAILURE_ERROR_TYPES = new Set([
        "query", "authentication", "authorization", "rate_limit",
        "context_limit", "quota", "session_limits", "execution",
    ]);
    // Raised by the runtime's run-error planner. The CLI also logs
    // `execution` and `authentication` for terminal shell commands, user
    // switching, and pre-send gates.
    const MODEL_RUN_ERROR_TYPES = new Set([
        "query", "authorization", "rate_limit", "context_limit", "quota",
        "session_limits",
    ]);
    // The one hook that runs before a prompt's `user.message` and reports
    // its own failure as a `session.error`.
    const PROMPT_HOOK_TYPES = new Set(["userPromptTransformed"]);
    const REQUEST_ACTIVITY_EVENT_TYPES = new Set([
        "user.message", "system.notification", "assistant.turn_start",
        "assistant.turn_end", "assistant.message", "tool.execution_start",
        "tool.execution_complete",
    ]);
    const MAX_DURABLE_EVENT_BYTES = 4 * 1_024 * 1_024;
    // Every type that the readers of the history's end test, in
    // bootstrapConversation and the functions it hands the history to, but
    // session.idle, which Copilot's log never holds.
    const HISTORY_TAIL_EVENT_TYPES = [
        "user.message", "assistant.turn_start", "assistant.turn_end", "assistant.message",
        "tool.execution_start", "tool.execution_complete", "hook.start",
        "session.start", "session.resume", "session.shutdown", "session.error",
        "session.task_complete", "session.model_change", "subagent.started",
        "permission.requested", "permission.completed",
    ];
    const HISTORY_TAIL_PAGE_SIZE = 200;
    const HISTORY_REPLAY_TIMEOUT_MS = 5_000;
    const PENDING_QUESTIONS_TIMEOUT_MS = 2_000;
    const QUESTION_EVENT_TYPES = [
        "user_input.requested", "user_input.completed",
        "elicitation.requested", "elicitation.completed",
    ];
    // The events that end a request. Copilot's log holds neither.
    const REQUEST_END_EVENT_TYPES = ["session.idle", "session.autopilot_stopped"];
    const MAX_QUESTION_COMPLETIONS = 4_096;
    const QUESTION_EVENT_PAGE_SIZE = 100;
    const MAX_QUESTION_EVENT_PAGES = 10;
    const DURABLE_REPLAY_TIMEOUT_MS = 5_000;
    const DURABLE_RECONCILE_DEBOUNCE_MS = 200;
    const DURABLE_RECONCILE_POLL_MS = 5_000;
    const TRANSCRIPT_PUBLISH_THROTTLE_MS = 400;
    const CLOSE_ABORT_TIMEOUT_MS = 3_000;
    const CLOSE_IDLE_TIMEOUT_MS = 5_000;
    const CLOSE_ENQUEUE_TIMEOUT_MS = 3_000;
    const CLOSE_ACTIVITY_PENDING_TIMEOUT_MS = 1_000;

    const MAX_USER_INPUT_QUESTION_BYTES = 16_384;
    const MAX_USER_INPUT_CHOICE_BYTES = 8_192;
    const MAX_USER_INPUT_CHOICES = 50;
    const MAX_USER_INPUT_TOTAL_BYTES = 32_768;
    const MAX_USER_INPUT_ANSWER_BYTES = 8_192;
    const MAX_USER_INPUTS = 50;

    const MAX_ELICITATION_MESSAGE_BYTES = 16_384;
    const MAX_ELICITATION_SCHEMA_BYTES = 32_768;
    const MAX_ELICITATION_SCHEMA_DEPTH = 8;
    const MAX_ELICITATION_URL_BYTES = 4_096;
    const MAX_ELICITATION_CONTENT_BYTES = 32_768;
    const MAX_ELICITATIONS = 50;
    const ELICITATION_PROPERTY_ORDER_KEY = "x-copilot-projects-property-order";
    const DURABLE_ASK_USER_PREFIX = "synthetic::durable-ask-user::";
    const OPERATION_RECEIPT_VERSION = 1;
    const MAX_ACCEPTED_OPERATION_RECEIPTS = 64;
    const MAX_TERMINAL_OPERATION_RECEIPTS = 64;
    const OPERATION_KINDS = new Set([
        "answer-user-input",
        "answer-elicitation",
        "set-model",
        ...workflowKinds,
    ]);

    function truncatedText(value, maximumLength) {
        const text = typeof value === "string" ? value : "";
        if (text.length <= maximumLength) return text;
        let truncated = text.slice(0, maximumLength);
        const finalCodeUnit = truncated.charCodeAt(truncated.length - 1);
        if (finalCodeUnit >= 0xD800 && finalCodeUnit <= 0xDBFF) {
            truncated = truncated.slice(0, -1);
        }
        return truncated;
    }

    function boundedText(value) {
        const text = typeof value === "string" ? value : "";
        if (text.length <= MAX_TRANSCRIPT_TEXT) return text;
        return `${truncatedText(text, MAX_TRANSCRIPT_TEXT)}\n… truncated …`;
    }

    function boundedMetadataText(value) {
        return truncatedText(value, MAX_TRANSCRIPT_METADATA_TEXT);
    }

    function restoreMatchingTranscript() {
        try {
            // The live file first: it is replaced after the sealed file, so
            // read first it is never ahead of the sealed file read after it.
            const liveEncoded = readLiveTranscript();
            const encoded = readFileSync(transcriptPath, "utf8");
            if (Buffer.byteLength(encoded) > MAX_TRANSCRIPT_BYTES) return false;
            const snapshot = JSON.parse(encoded);
            if ((snapshot.schemaVersion !== LEGACY_TRANSCRIPT_SCHEMA_VERSION
                        && snapshot.schemaVersion !== SEALED_TRANSCRIPT_SCHEMA_VERSION)
                    || snapshot.copilotSessionId
                        !== boundedMetadataText(copilotSessionId)
                    || !Array.isArray(snapshot.turns)) return false;
            // A version 3 snapshot (from a tracker that predates the live
            // file) already carries its in-progress turn inline.
            const liveTurn = snapshot.schemaVersion === SEALED_TRANSCRIPT_SCHEMA_VERSION
                ? liveTranscriptTurn(snapshot, liveEncoded)
                : null;
            const turns = liveTurn ? [...snapshot.turns, liveTurn] : snapshot.turns;
            transcriptTurns.push(...turns.slice(-MAX_TRANSCRIPT_TURNS));
            if (Array.isArray(snapshot.droppedTurns)) {
                rememberDroppedTurns(snapshot.droppedTurns);
            }
            return true;
        } catch {
            return false;
        }
    }

    function readLiveTranscript() {
        try {
            return readFileSync(liveTranscriptPath, "utf8");
        } catch {
            return null;
        }
    }

    // The in-progress turn the live file adds to `sealed`, or null. The host
    // applies the same rule: the live file must extend this sealed file's
    // revision, or the previous revision it names while the same turn is
    // still in progress, and must not repeat a turn the sealed file holds.
    function liveTranscriptTurn(sealed, encoded) {
        if (encoded === null) return null;
        try {
            if (Buffer.byteLength(encoded) > MAX_TRANSCRIPT_BYTES) return null;
            const live = JSON.parse(encoded);
            const turn = live?.turn;
            const accepted = live.schemaVersion === LIVE_TRANSCRIPT_SCHEMA_VERSION
                && live.copilotSessionId === sealed.copilotSessionId
                && typeof live.baseRevision === "string"
                && (live.baseRevision === sealed.revision
                    || live.baseRevision === sealed.previousRevision)
                && turn !== null && typeof turn === "object"
                && typeof turn.id === "string"
                && !sealed.turns.some((stored) => stored?.id === turn.id);
            return accepted ? turn : null;
        } catch {
            return null;
        }
    }

    function promiseWithTimeout(promise, timeoutMs, message) {
        let timeout = null;
        const timeoutPromise = new Promise((_, reject) => {
            timeout = setTimeout(() => reject(new Error(message)), timeoutMs);
            timeout.unref?.();
        });
        return Promise.race([promise, timeoutPromise])
            .finally(() => {
                if (timeout) clearTimeout(timeout);
            });
    }

    async function waitForSessionIdle(afterGeneration) {
        const deadline = Date.now() + CLOSE_IDLE_TIMEOUT_MS;
        while (idleGeneration <= afterGeneration && Date.now() < deadline) {
            await new Promise((resolve) => setTimeout(resolve, 25));
        }
        return idleGeneration > afterGeneration;
    }

    function latestRootTurnKind(events) {
        let turnKind = null;
        for (const event of events) {
            if (!event || typeof event !== "object" || event.agentId) continue;
            if (event.type === "user.message") {
                turnKind = classifyUserMessage(event) ?? turnKind;
            } else if (event.type === "assistant.turn_start") {
                turnKind ??= "foreground";
            } else if (event.type === "session.idle"
                    || event.type === "session.start"
                    || event.type === "session.resume"
                    || event.type === "session.shutdown") {
                turnKind = null;
            }
        }
        return turnKind;
    }

    function isRootLifecycleActivityEvent(event) {
        if (!event || typeof event !== "object" || event.agentId) return false;
        if (event.type === "user.message") {
            return Boolean(classifyUserMessage(event) || isRemoteCommandMessage(event));
        }
        return event.type === "assistant.turn_start"
            || event.type === "tool.execution_start"
            || (event.type === "hook.start"
                && PROMPT_HOOK_TYPES.has(event.data?.hookType));
    }

    function isRootLifecycleBoundaryInvalidatingEvent(event) {
        if (isRootLifecycleActivityEvent(event)) return true;
        if (!event || typeof event !== "object" || event.agentId) return false;
        return event.type === "session.start"
            || event.type === "assistant.message"
            || event.type === "assistant.turn_end"
            || event.type === "tool.execution_complete"
            || event.type === "session.task_complete"
            || event.type === "session.idle"
            || (event.type === "session.error"
                && transcriptErrorFromEvent(event) !== null);
    }

    function isInterruptingLifecycleBoundary(event) {
        if (!event || typeof event !== "object" || event.agentId) return false;
        if (event.type === "session.shutdown") return true;
        if (event.type !== "session.resume") return false;
        return event.data?.sessionWasActive !== true
            && event.data?.continuePendingWork !== true;
    }

    function isSessionCurrentlyActive() {
        return foregroundTurnActive
            || scheduledTurnActive
            || activeSubagents.size > 0
            || liveRequestOpen === true
            || runtimeActivity?.processing === true;
    }

    function isSessionLifecycleActivityEvent(event) {
        if (!event || typeof event !== "object") return false;
        return event.type === "assistant.turn_start"
            || event.type === "subagent.started"
            || isRootLifecycleActivityEvent(event);
    }

    function stepLifecycleIdleState(state, event) {
        if (!event || typeof event !== "object") return;
        if (isInterruptingLifecycleBoundary(event)) {
            state.idleTimestamp = normalizedTimestamp(event.timestamp);
        } else if (isSessionLifecycleActivityEvent(event)) {
            state.idleTimestamp = null;
            state.activityTimestamp = normalizedTimestamp(event.timestamp);
        }
    }

    function observeDurableLifecycleIdleEvent(event) {
        stepLifecycleIdleState(durableLifecycleIdleState, event);
    }

    function latestRootLifecycleIdleState(events) {
        const state = { idleTimestamp: null, activityTimestamp: null };
        for (const event of events) {
            stepLifecycleIdleState(state, event);
        }
        return state;
    }

    function restoredLifecycleIdleTimestamp(history, historyLoaded) {
        const historyState = historyLoaded
            ? latestRootLifecycleIdleState(history)
            : { idleTimestamp: null, activityTimestamp: null };
        const durableIdle = durableLifecycleIdleState.idleTimestamp;
        const durableActivity = durableLifecycleIdleState.activityTimestamp;
        let candidate = historyState.idleTimestamp;
        if (durableIdle !== null
                && (candidate === null || durableIdle > candidate)) {
            candidate = durableIdle;
        }
        if (candidate === null) return null;
        if ((historyState.activityTimestamp !== null
                && (historyState.activityTimestamp > candidate
                    || (historyState.idleTimestamp === null
                        && historyState.activityTimestamp === candidate)))
                || (durableActivity !== null
                    && (durableActivity > candidate
                        || (durableIdle === null
                            && durableActivity === candidate)))) {
            return null;
        }
        return candidate;
    }

    function trailingRootLifecycleEvents(events) {
        const trailing = [];
        for (const event of events) {
            if (!event || typeof event !== "object" || event.agentId) continue;
            if (isInterruptingLifecycleBoundary(event)) {
                trailing.push(event);
            } else if (isRootLifecycleBoundaryInvalidatingEvent(event)) {
                trailing.length = 0;
            }
        }
        return trailing;
    }

    function recordDurableSeenEvent(event) {
        const id = event?.id;
        if (typeof id !== "string" || id.length === 0) return;
        durableSeenEventIds.add(id);
        while (durableSeenEventIds.size > MAX_TRANSCRIPT_EVENT_IDS) {
            durableSeenEventIds.delete(durableSeenEventIds.values().next().value);
        }
        pendingDurableLifecycleEvents.delete(id);
    }

    function stagePendingDurableLifecycleEvent(event) {
        if (!isInterruptingLifecycleBoundary(event)) return;
        if (event.type === "session.resume" && isSessionCurrentlyActive()) {
            return;
        }
        const id = event.id;
        if (typeof id !== "string" || id.length === 0
                || durableSeenEventIds.has(id)
                || pendingDurableLifecycleEvents.has(id)) {
            return;
        }
        pendingDurableLifecycleEvents.set(id, {
            event,
            applied: false,
        });
        while (pendingDurableLifecycleEvents.size > 16) {
            pendingDurableLifecycleEvents.delete(
                pendingDurableLifecycleEvents.keys().next().value
            );
        }
    }

    function hasUnappliedDurableLifecycleEvents() {
        for (const entry of pendingDurableLifecycleEvents.values()) {
            if (!entry.applied) return true;
        }
        return false;
    }

    function applyPendingDurableLifecycleEvents() {
        let changed = false;
        for (const [id, entry] of pendingDurableLifecycleEvents) {
            if (entry.applied) continue;
            entry.applied = true;
            if (entry.event.type === "session.resume"
                    && isSessionCurrentlyActive()) {
                continue;
            }
            observeDurableLifecycleIdleEvent(entry.event);
            applyDurableAskUserEvent(entry.event);
            try {
                processTranscriptEvent(entry.event, false);
                changed = true;
            } catch {
                transcriptEventIds.delete(id);
            }
        }
        return changed;
    }

    // The journal replay applies a request end while the last event it has read
    // is the one the end names as its parent. Once it reads a later event, the
    // end is stale.
    function stageRequestEnd(event) {
        if (event?.agentId || !REQUEST_END_EVENT_TYPES.includes(event?.type)
                || typeof event.id !== "string" || typeof event.parentId !== "string") return;
        const ends = stagedRequestEnds.get(event.parentId) ?? [];
        if (ends.some((end) => end.id === event.id)) return;
        ends.push(event);
        stagedRequestEnds.set(event.parentId, ends);
        if (stagedRequestEnds.size > 64) {
            stagedRequestEnds.delete(stagedRequestEnds.keys().next().value);
        }
        if (durableTranscriptAuthoritative) scheduleDurableReconcile();
    }

    function applyRequestEnds() {
        let changed = false;
        for (const end of stagedRequestEnds.get(lastDurableEventId) ?? []) {
            if (transcriptEventIds.has(end.id)) continue;
            processTranscriptEvent(end, false);
            changed = true;
        }
        return changed;
    }

    function seedRestoredLifecycleIdle(restoredIdleTimestamp) {
        if (typeof restoredIdleTimestamp !== "string"
                || restoredIdleTimestamp.length === 0) {
            return false;
        }
        const restoredIdleMs = Date.parse(restoredIdleTimestamp);
        if (!Number.isFinite(restoredIdleMs)) return false;
        if (idleGeneration !== closeActivityIdleBaseline
                || currentTurnKind !== null
                || isSessionCurrentlyActive()) {
            return false;
        }
        if (liveRequestOpen !== null
                && foregroundTransitionAt
                && restoredIdleTimestamp < foregroundTransitionAt) {
            return false;
        }
        if ((runtimeIdleAtMilliseconds !== null && restoredIdleMs < runtimeIdleAtMilliseconds)
                || (sessionIdleAtMilliseconds !== null && restoredIdleMs < sessionIdleAtMilliseconds)) {
            return false;
        }
        const nextForegroundTransitionAt =
            !foregroundTransitionAt || restoredIdleTimestamp > foregroundTransitionAt
                ? restoredIdleTimestamp
                : foregroundTransitionAt;
        foregroundTransitionAt = nextForegroundTransitionAt;
        runtimeIdleAtMilliseconds = restoredIdleMs;
        sessionIdleAtMilliseconds = restoredIdleMs;
        if (runtimeActivity?.processing === false && runtimeActivity.error === null) {
            runtimeActivity = {
                ...runtimeActivity,
                idleAtMilliseconds: runtimeIdleAtMilliseconds,
            };
        }
    }

    function clearCloseActivityRetry() {
        if (closeActivityRetryTimer === null) return;
        clearTimeout(closeActivityRetryTimer);
        closeActivityRetryTimer = null;
    }

    function retryCloseAfterActivityTimeout() {
        if (closeActivityRetryTimer !== null) return;
        const generation = conversationGeneration;
        const elapsed = Date.now() - closeActivityPendingSince;
        closeActivityRetryTimer = setTimeout(() => {
            closeActivityRetryTimer = null;
            if (generation === conversationGeneration) {
                processCloseSessionRequest();
            }
        }, Math.max(0, CLOSE_ACTIVITY_PENDING_TIMEOUT_MS - elapsed));
        closeActivityRetryTimer.unref?.();
    }

    async function processCloseSessionRequest() {
        if (closeSessionRequestInFlight
                || closeSessionExitQueued
                || !ownsSharedFiles()
                || !fileExistsSync(closeSessionRequestPath)) {
            return;
        }
        const activityActive = currentTurnKind !== null
            || foregroundTurnActive
            || scheduledTurnActive;
        let activityState = closeActivityState;
        if (!activityActive && activityState === "pending") {
            if (Date.now() - closeActivityPendingSince
                    < CLOSE_ACTIVITY_PENDING_TIMEOUT_MS) {
                retryCloseAfterActivityTimeout();
                return;
            }
            closeActivityState = "unknown";
            activityState = "unknown";
        }
        clearCloseActivityRetry();
        const generation = conversationGeneration;
        closeSessionRequestInFlight = true;
        try {
            const idleGenerationBeforeAbort = idleGeneration;
            if (activityActive || activityState === "unknown") {
                try {
                    await promiseWithTimeout(
                        session.abort(),
                        CLOSE_ABORT_TIMEOUT_MS,
                        "session abort timed out"
                    );
                } catch (error) {
                    if (activityState !== "unknown") throw error;
                }
                const becameIdle = await waitForSessionIdle(idleGenerationBeforeAbort);
                if (generation !== conversationGeneration || !ownsSharedFiles()) return;
                if (!becameIdle && activityState !== "unknown") {
                    throw new Error("session did not become idle after abort");
                }
            }
            const result = await promiseWithTimeout(
                session.rpc.commands.enqueue({command: "/exit"}),
                CLOSE_ENQUEUE_TIMEOUT_MS,
                "exit command enqueue timed out"
            );
            if (generation !== conversationGeneration || !ownsSharedFiles()) return;
            if (result?.queued !== true) {
                throw new Error("exit command was not queued");
            }
            // The app removes the request only after this tracker process exits
            // (or after its bounded force-cleanup fallback). Keeping it here lets
            // a failed attempt retry from the periodic poll.
            closeSessionExitQueued = true;
            // An idle runtime leaves a queued exit pending until its queue is
            // processed. The call is internal to the runtime, so it is not on
            // session.rpc. Best effort: the CLI usually exits before replying,
            // and the app's forced teardown covers a missing or failed call.
            Promise.resolve()
                .then(() => session.connection.sendRequest(
                    "session.queue.process", {sessionId: copilotSessionId}
                ))
                .catch(() => {});
        } catch (error) {
            console.error(
                "[copilot-projects] failed to request graceful CLI exit:",
                error
            );
        } finally {
            if (generation === conversationGeneration) {
                closeSessionRequestInFlight = false;
            }
        }
    }

    // Several Copilot processes can share one app session id: a `copilot -p`
    // classifier (or any spawned CLI) inherits COPILOT_PROJECTS_SESSION from
    // the terminal and would otherwise clobber the interactive session's
    // shared files (transcript, agent-activity) with
    // its own events. Only the process that owns the app session may write
    // them. Ownership is re-evaluated per write and reclaimed whenever the
    // recorded owner is gone, so the live interactive session recovers
    // automatically after a restart.
    function processAlive(pid) {
        if (!Number.isInteger(pid) || pid <= 0) return false;
        try {
            process.kill(pid, 0);
            return true;
        } catch (error) {
            return Boolean(error) && error.code === "EPERM";
        }
    }

    // A live-looking pid doesn't prove it's the same process that wrote the
    // marker: after a reboot (or once the pid counter wraps) an unrelated
    // process can be reassigned that exact pid, and `processAlive` alone
    // would treat that unrelated process as the still-live owner forever,
    // permanently blocking every new session for this tab from claiming or
    // publishing shared files. Cross-check the system boot time recorded
    // alongside the pid; a boot time mismatch proves the recorded process
    // is gone even though the pid number happens to be in use again.
    let cachedBootTime;
    function currentBootTime() {
        if (cachedBootTime !== undefined) return cachedBootTime;
        try {
            cachedBootTime = execFileSync(
                "sysctl",
                ["-n", "kern.boottime"],
                { encoding: "utf8", timeout: 1_000, stdio: ["ignore", "pipe", "ignore"] }
            ).trim();
        } catch {
            cachedBootTime = null;
        }
        return cachedBootTime;
    }

    // kern.boottime reads "{ sec = S, usec = U } <date>", and macOS moves it
    // within one boot: on Nov 10 a live owner's marker said usec = 695308
    // while a nested `copilot -p` read 872232, judged the owner dead and took
    // its tab. Compare whole seconds with the host's 5-second tolerance.
    function bootTimeSeconds(value) {
        return Number(/sec = (\d+)/.exec(value)?.[1]);
    }

    function ownerProcessAlive(owner) {
        if (!processAlive(owner.pid)) return false;
        if (typeof owner.bootTime !== "string" || !owner.bootTime) {
            // Marker predates boot-time tracking; fall back to pid-only.
            return true;
        }
        const current = currentBootTime();
        // Fail open (as elsewhere) if we can't determine the current boot
        // time rather than spuriously reclaiming a live owner.
        return current === null
            || Math.abs(bootTimeSeconds(current) - bootTimeSeconds(owner.bootTime)) <= 5;
    }

    // A live pid alone does not entitle a marker to keep this tab's shared
    // files: an orphaned or cross-tab copilot (e.g. one that grabbed the
    // marker via a stale COPILOT_PROJECTS_SESSION before native dtach
    // resolution existed, then was reparented to launchd) would otherwise
    // block this tab's real interactive session from ever claiming ownership
    // and republishing its transcript. Only an owner that actually belongs to
    // THIS app session may hold the claim. We make this judgment ONLY when our
    // own identity is natively resolved; otherwise we stay conservative and
    // never displace a live owner. A same-tab peer (e.g. a `copilot -p`
    // classifier under the same dtach master) still resolves to this tab and
    // is honored, preserving the original anti-clobber protection.
    function ownerBelongsToThisTab(owner) {
        if (!appSessionResolution.native || !validSessionId) return true;
        if (typeof owner.appSessionId === "string"
                && sessionIdPattern.test(owner.appSessionId)) {
            return owner.appSessionId === appSessionId;
        }
        const resolved = resolveSessionForPid(owner.pid);
        if (resolved === null) return true; // unknown -> do not displace
        return resolved === appSessionId;
    }

    // The marker keeps its claim only while its process is alive AND still
    // belongs to this tab. Everything else (dead, or alive-but-foreign) is
    // displaceable by this tab's own session.
    function ownerHoldsClaim(owner) {
        return ownerProcessAlive(owner) && ownerBelongsToThisTab(owner);
    }

    function recordedOwner() {
        try {
            return JSON.parse(readFileSync(transcriptOwnerPath, "utf8"));
        } catch {
            return null;
        }
    }

    function ownerMatchesCurrentProcess(owner) {
        return Boolean(owner)
            && owner.copilotSessionId === copilotSessionId
            && owner.pid === process.pid;
    }

    function ownerMatches(left, right) {
        return Boolean(left) && Boolean(right)
            && left.copilotSessionId === right.copilotSessionId
            && left.pid === right.pid;
    }

    // Read-only: are we the process currently recorded as owner? Never claims
    // or writes, so it is safe to call from cleanup without a live different
    // owner losing its marker to an exiting guest.
    function isRecordedOwner() {
        return ownerMatchesCurrentProcess(recordedOwner());
    }

    function ownerMarkerPayload(claimedAt = Date.now()) {
        return {
            ...(appSessionResolution.native ? {appSessionId} : {}),
            copilotSessionId,
            pid: process.pid,
            bootTime: currentBootTime() ?? undefined,
            ...(validExtensionParentPid
                ? { parentPid: extensionParentPid }
                : {}),
            ...(Number.isFinite(claimedAt) && claimedAt > 0
                ? { claimedAt }
                : {}),
        };
    }

    function writeOwnerMarker() {
        try {
            writeFileSync(
                transcriptOwnerPath,
                JSON.stringify(ownerMarkerPayload()),
                { flag: "wx", mode: 0o600 }
            );
            return true;
        } catch {
            return false;
        }
    }

    // Replaces an existing marker via write-then-rename so a concurrent
    // reader never observes a moment with no marker present at all (as a
    // plain remove-then-recreate would produce). `renameSync` within the
    // same directory is atomic on the filesystems this app supports.
    function replaceOwnerMarker(claimedAt) {
        const temporaryPath = `${transcriptOwnerPath}.${process.pid}.tmp`;
        try {
            writeFileSync(
                temporaryPath,
                JSON.stringify(ownerMarkerPayload(claimedAt)),
                { mode: 0o600 }
            );
            renameSync(temporaryPath, transcriptOwnerPath);
            return true;
        } catch {
            try { rmSync(temporaryPath, { force: true }); } catch {}
            return false;
        }
    }

    // The kernel holds this lock (O_EXLOCK) and releases it when the
    // descriptor closes, including when the holder dies, so a crash can never
    // leave the tab locked. The file stays after release (the host deletes it
    // only while holding the lock); only the lock matters.
    const exclusiveLockFlag = 0x20; // O_EXLOCK from Darwin <fcntl.h>; Node doesn't export it.

    function withTranscriptOwnerLock(action) {
        let fd;
        try {
            fd = openSync(
                transcriptOwnerLockPath,
                fsConstants.O_RDWR | fsConstants.O_CREAT | fsConstants.O_NONBLOCK
                    | exclusiveLockFlag,
                0o600
            );
        } catch {
            return false;
        }
        try {
            // The host deletes this file only while holding its lock, so a file
            // unlinked before we locked it no longer excludes anyone.
            if (fstatSync(fd).nlink === 0) return false;
            return action();
        } finally {
            closeSync(fd);
        }
    }

    function reclaimDisplaceableOwner(expectedOwner) {
        return withTranscriptOwnerLock(() => {
            const owner = recordedOwner();
            if (!owner) return writeOwnerMarker();
            if (ownerMatchesCurrentProcess(owner)) return true;
            if (ownerHoldsClaim(owner)) return false;
            if (!ownerMatches(owner, expectedOwner)) return false;
            return replaceOwnerMarker();
        });
    }

    // Is this marker one WE wrote for a conversation we have since left
    // (`/new` / `/resume`)? Several Copilot processes legitimately share one
    // app session id, so the pid check is what makes this a self-update: a
    // same-tab helper has a different pid and can never take this path, and
    // therefore can never displace the interactive owner. The session id
    // must be one this process actually held, and (when our tab identity is
    // natively resolved) the marker must name our tab.
    function ownerIsPreviousSelf(owner) {
        return Boolean(owner)
            && owner.pid === process.pid
            && typeof owner.copilotSessionId === "string"
            && owner.copilotSessionId !== copilotSessionId
            && ownedCopilotSessionIds.has(owner.copilotSessionId)
            && (!appSessionResolution.native
                || owner.appSessionId === appSessionId);
    }

    // The shared snapshot on disk still describes the conversation we just
    // left. Leaving it in place under an owner marker that now names a
    // different Copilot session is exactly the provenance mismatch the host
    // is entitled to quarantine permanently, so discard it. Idempotent, and
    // it only ever touches the host's snapshot — Copilot's durable
    // per-session history is never removed.
    function discardRotatedTranscript() {
        removeFile(transcriptPath);
        removeFile(liveTranscriptPath);
        publishedSealedTranscript = null;
        publishedLiveTranscript = null;
        clearRecentlyDroppedTurns();
    }

    // Roll our own marker forward onto the newly adopted conversation. The
    // host's shared snapshot is discarded inside the SAME critical section
    // as the marker write so no reader can sample the previous
    // conversation's transcript under the new marker.
    function rotateOwnerMarker(previousCopilotSessionId) {
        return withTranscriptOwnerLock(() => {
            const owner = recordedOwner();
            if (!ownerIsPreviousSelf(owner)) return false;
            if (owner.copilotSessionId !== previousCopilotSessionId) return false;
            discardRotatedTranscript();
            return replaceOwnerMarker();
        });
    }

    // Claiming: returns true if this process may write shared files. Claims
    // ownership atomically (exclusive create) when the marker is absent,
    // held by a dead process, or held by a live process that does not belong
    // to this tab (an orphaned/cross-tab copilot). Reclamation is serialized
    // so a process that read the stale marker cannot delete a fresh winner's
    // marker. Returns false only if a live owner that belongs to THIS tab
    // holds it or the claim is lost.
    function ownsSharedFiles() {
        for (let attempt = 0; attempt < 3; attempt += 1) {
            const owner = recordedOwner();
            if (owner) {
                if (ownerMatchesCurrentProcess(owner)) {
                    activateSharedFilesOwnership();
                    return true;
                }
                // Our own marker from a conversation we have left. Without
                // this, `ownerHoldsClaim` would see a live process that
                // belongs to this tab (us) and block the rotated
                // conversation from ever publishing for this tab.
                if (ownerIsPreviousSelf(owner)) {
                    if (rotateOwnerMarker(owner.copilotSessionId)) {
                        activateSharedFilesOwnership(true);
                        return true;
                    }
                    continue;
                }
                if (ownerHoldsClaim(owner)) return false;
                if (reclaimDisplaceableOwner(owner)) {
                    activateSharedFilesOwnership(true);
                    return true;
                }
            } else if (writeOwnerMarker()) {
                activateSharedFilesOwnership(true);
                return true;
            } else {
                // Lost the create race; re-read and re-evaluate.
            }
        }
        const owns = ownerMatchesCurrentProcess(recordedOwner());
        if (owns) activateSharedFilesOwnership();
        return owns;
    }

    // A foreground query is the only authority allowed to displace another
    // live process from this tab. The parent-pid match keeps a nested
    // `copilot -p` process (whose own server also calls itself foreground)
    // from stealing the interactive CLI's shared files.
    function foregroundOwnerBlocksClaim(owner) {
        return Boolean(owner) && ownerHoldsClaim(owner)
            && (owner.copilotSessionId === copilotSessionId
                || !validExtensionParentPid
                || owner.parentPid !== extensionParentPid
                || (Number.isFinite(owner.claimedAt)
                    && foregroundObservationStartedAt <= owner.claimedAt));
    }

    function claimForegroundOwnership() {
        if (!foregroundSessionActive) return false;
        if (isRecordedOwner()) {
            activateSharedFilesOwnership();
            return true;
        }
        if (foregroundOwnerBlocksClaim(recordedOwner())) return false;
        const claimed = withTranscriptOwnerLock(() => {
            const owner = recordedOwner();
            if (ownerMatchesCurrentProcess(owner)) return true;
            if (foregroundOwnerBlocksClaim(owner)) return false;
            // Keep the marker and transcript provenance in lockstep. A
            // reader that sees the new marker alongside the old bytes would
            // permanently quarantine the previous conversation.
            discardRotatedTranscript();
            return replaceOwnerMarker(foregroundObservationStartedAt);
        });
        if (claimed) activateSharedFilesOwnership(true);
        return claimed;
    }

    function activateForegroundSharedFiles() {
        if (!claimForegroundOwnership()) return;
        publish();
        publishTranscript(true);
        refreshRuntimeActivity(true);
    }

    async function refreshForegroundAuthority() {
        const generation = conversationGeneration;
        const observedAt = Date.now();
        let timeout = null;
        let shouldActivate = false;
        try {
            const timeoutPromise = new Promise((_, reject) => {
                timeout = setTimeout(
                    () => reject(new Error("foreground query timed out")),
                    10_000
                );
                timeout.unref?.();
            });
            const response = await Promise.race([
                session.connection.sendRequest("session.getForeground", {}),
                timeoutPromise,
            ]);
            if (generation !== conversationGeneration) {
                return;
            }
            const wasActive = foregroundSessionActive;
            foregroundSessionActive = response?.sessionId === copilotSessionId;
            // Confirming polls are not new foreground transitions. A stale
            // connection must not outbid the conversation that replaced it
            // every time its heartbeat runs.
            if (foregroundSessionActive && !wasActive) {
                foregroundObservationStartedAt = observedAt;
            }
            shouldActivate = foregroundHandlingReady
                && foregroundSessionActive
                && (!wasActive || !isRecordedOwner());
        } catch {
            // Older SDK servers have no foreground query. The existing
            // owner election remains authoritative in that compatibility mode.
        } finally {
            if (timeout) clearTimeout(timeout);
            if (generation !== conversationGeneration) {
                refreshForegroundAuthoritySoon();
            }
        }
        if (shouldActivate) activateForegroundSharedFiles();
    }

    function refreshForegroundAuthoritySoon() {
        if (foregroundRefreshQueued) {
            foregroundRefreshPending = true;
            return;
        }
        foregroundRefreshQueued = true;
        refreshForegroundAuthority()
            .finally(() => {
                foregroundRefreshQueued = false;
                if (foregroundRefreshPending) {
                    foregroundRefreshPending = false;
                    refreshForegroundAuthoritySoon();
                }
            });
    }

    function normalizedTimestamp(value) {
        const date = new Date(value);
        return Number.isNaN(date.getTime())
            ? new Date().toISOString()
            : date.toISOString();
    }

    function removeFile(path) {
        try {
            rmSync(path, { force: true });
        } catch {}
    }

    function writeMarker(path, value) {
        const temporaryPath = `${path}.${process.pid}.tmp`;
        try {
            writeFileSync(temporaryPath, value);
            renameSync(temporaryPath, path);
        } catch {
            removeFile(temporaryPath);
        }
    }

    function activateSharedFilesOwnership(force = false) {
        const ownershipKey = `${copilotSessionId}:${process.pid}`;
        if (!force && sharedFilesOwnershipInitializedFor === ownershipKey) return;
        sharedFilesOwnershipInitializedFor = ownershipKey;
        if (validCopilotSessionId) {
            writeMarker(copilotSessionPath, copilotSessionId);
        }
    }

    try {
        mkdirSync(sessionsDir, { recursive: true });
    } catch {}
    if (validCopilotSessionId && ownsSharedFiles()) {
        writeMarker(copilotSessionPath, copilotSessionId);
    }
    refreshForegroundAuthoritySoon();

    function isTerminalDisconnect(error) {
        if (!error) return false;
        const message = String(error).toLowerCase();
        return message.includes("connection is closed")
            || message.includes("connection is disposed");
    }

    function operationExecutionKey(epoch, operationId) {
        return `${epoch}\u0000${operationId}`;
    }

    function validOperationToken(value, maximumBytes) {
        return typeof value === "string"
            && value.length > 0
            && Buffer.byteLength(value) <= maximumBytes
            && /^[\x21-\x7e]+$/.test(value);
    }

    function operationContextCurrent(context) {
        return context.generation === conversationGeneration
            && context.conversationEpoch === conversationEpoch
            && context.copilotSessionId === copilotSessionId;
    }

    function operationAuthorityCurrent(context) {
        return operationContextCurrent(context) && ownsSharedFiles();
    }

    function removeCapturedHandoff(path, encoded, context = null) {
        if (context && !operationAuthorityCurrent(context)) return false;
        try {
            if (readFileSync(path, "utf8") !== encoded) return false;
            rmSync(path, { force: true });
            return true;
        } catch {
            return false;
        }
    }

    function pruneOperationReceipts() {
        // A mobile client may miss the outcome while offline. Retain bounded
        // confirmation and replay history until eviction or conversation reset.
        const terminal = [...operationReceipts.values()]
            .filter((receipt) => receipt.state !== "accepted");
        terminal.sort(
            (left, right) => left.updatedAtMilliseconds - right.updatedAtMilliseconds
        );
        while (terminal.length > MAX_TERMINAL_OPERATION_RECEIPTS) {
            operationReceipts.delete(terminal.shift().operationId);
        }
    }

    function operationReceiptSnapshot() {
        pruneOperationReceipts();
        return [...operationReceipts.values()].map((receipt) => ({
            operationId: receipt.operationId,
            conversationEpoch: receipt.conversationEpoch,
            kind: receipt.kind,
            state: receipt.state,
            updatedAtMilliseconds: receipt.updatedAtMilliseconds,
            ...(receipt.errorCode ? { errorCode: receipt.errorCode } : {}),
            payloadFingerprint: receipt.payloadFingerprint,
        }));
    }

    function parseOperationMetadata(response, expectedKind) {
        if (!response || typeof response !== "object"
                || !validOperationToken(response.operationId, 128)
                || !validOperationToken(response.conversationEpoch, 512)
                || !OPERATION_KINDS.has(response.kind)
                || !/^[0-9a-f]{64}$/.test(response.payloadFingerprint)) {
            return { mode: "invalid" };
        }
        const context = {
            generation: conversationGeneration,
            copilotSessionId,
            conversationEpoch: response.conversationEpoch,
            operationId: response.operationId,
            kind: response.kind,
            payloadFingerprint: response.payloadFingerprint,
        };
        if (response.conversationEpoch !== conversationEpoch
                || response.copilotSessionId !== copilotSessionId) {
            return { mode: "stale", context };
        }
        pruneOperationReceipts();
        const existing = operationReceipts.get(response.operationId);
        if (existing) {
            const same = existing.conversationEpoch === response.conversationEpoch
                && existing.kind === response.kind
                && existing.payloadFingerprint === response.payloadFingerprint;
            if (!same || response.kind !== expectedKind) {
                return { mode: "conflict", context };
            }
            if (existing.state !== "accepted") {
                return { mode: "terminal", context };
            }
            const key = operationExecutionKey(
                response.conversationEpoch,
                response.operationId
            );
            return {
                // An accepted receipt without this process's active execution
                // key may already have reached the SDK before ownership was
                // lost. Re-invoking would risk applying it twice.
                mode: activeOperationKeys.has(key) ? "inflight" : "indeterminate",
                context,
            };
        }
        if (response.kind !== expectedKind) return { mode: "invalid", context };
        const acceptedCount = [...operationReceipts.values()]
            .filter((receipt) => receipt.state === "accepted").length;
        if (acceptedCount >= MAX_ACCEPTED_OPERATION_RECEIPTS) {
            return { mode: "busy", context };
        }
        return { mode: "new", context };
    }

    function claimNewHandoff(payload, kind, path, encoded) {
        const operation = parseOperationMetadata(payload, kind);
        if (operation.mode === "busy" || operation.mode === "inflight") return null;
        if (operation.mode === "terminal") {
            if (publish()) removeCapturedHandoff(path, encoded, operation.context);
            return null;
        }
        if (operation.mode === "indeterminate") {
            if (publishTerminalReceipt(
                operation.context,
                "indeterminate",
                "execution-ownership-lost"
            )) {
                removeCapturedHandoff(path, encoded, operation.context);
            }
            return null;
        }
        if (operation.mode !== "new") {
            removeCapturedHandoff(path, encoded);
            return null;
        }
        return operation.context;
    }

    function publishAcceptedReceipt(context) {
        const receipt = {
            operationId: context.operationId,
            conversationEpoch: context.conversationEpoch,
            kind: context.kind,
            state: "accepted",
            updatedAtMilliseconds: Date.now(),
            payloadFingerprint: context.payloadFingerprint,
        };
        operationReceipts.set(context.operationId, receipt);
        if (publish()) return true;
        if (operationReceipts.get(context.operationId) === receipt) {
            operationReceipts.delete(context.operationId);
        }
        return false;
    }

    function publishTerminalReceipt(context, state, errorCode = null) {
        if (!operationAuthorityCurrent(context)) return false;
        const previous = operationReceipts.get(context.operationId);
        if (!previous
                || previous.conversationEpoch !== context.conversationEpoch
                || previous.kind !== context.kind
                || previous.payloadFingerprint !== context.payloadFingerprint) {
            return false;
        }
        operationReceipts.set(context.operationId, {
            operationId: previous.operationId,
            conversationEpoch: previous.conversationEpoch,
            kind: previous.kind,
            state,
            updatedAtMilliseconds: Date.now(),
            ...(errorCode ? { errorCode } : {}),
            payloadFingerprint: previous.payloadFingerprint,
        });
        pruneOperationReceipts();
        return publish();
    }

    function rpcReceiptOutcome(result) {
        if (result?.success === true) {
            return { state: "applied", errorCode: null };
        }
        if (result?.success === false) {
            return { state: "rejected", errorCode: "rpc-rejected" };
        }
        return { state: "indeterminate", errorCode: "rpc-indeterminate" };
    }

    function modelSwitchReceiptOutcome(result, requestedModelId) {
        // switchTo returns model metadata, not the boolean success used by UI
        // answers. Even status "applied" can describe a deferred queue entry.
        if (result?.deferred === undefined || result.deferred === false) {
            switch (result?.status) {
            case "cancelled":
            case "confirmation_required":
                return { state: "rejected", errorCode: "rpc-rejected" };
            case undefined: // Older runtimes returned only modelId and deferred.
            case "applied":
            case "unchanged":
                if (result?.modelId === requestedModelId) {
                    return { state: "applied", errorCode: null };
                }
            }
        }
        return { state: "indeterminate", errorCode: "rpc-indeterminate" };
    }

    function publishRejectedPreflight(context, errorCode, path, encoded) {
        if (!operationAuthorityCurrent(context)) return false;
        if (!operationReceipts.has(context.operationId)) {
            operationReceipts.set(context.operationId, {
                operationId: context.operationId,
                conversationEpoch: context.conversationEpoch,
                kind: context.kind,
                state: "rejected",
                updatedAtMilliseconds: Date.now(),
                errorCode,
                payloadFingerprint: context.payloadFingerprint,
            });
            pruneOperationReceipts();
            const published = publish();
            if (published) removeCapturedHandoff(path, encoded, context);
            return published;
        }
        const published = publishTerminalReceipt(
            context,
            "rejected",
            errorCode
        );
        if (published) removeCapturedHandoff(path, encoded, context);
        return published;
    }

    function completeQuestionAnswer(pendingMap, requestId, rpcResult) {
        // False means the request is no longer pending, not that our answer succeeded.
        if (typeof rpcResult?.success === "boolean") {
            noteQuestionCompleted(requestId);
            pendingMap.delete(requestId);
        }
        return rpcReceiptOutcome(rpcResult);
    }

    // Execute a single-file host handoff (user input, elicitation, or model
    // switch) through the receipt state machine: owner/session check,
    // parseOperationMetadata replay/dedup, synchronous preflight validation,
    // accepted receipt before RPC, post-publish target recheck, and terminal
    // receipt before removing the captured file.
    async function runHandoff(path, kind, prepare) {
        if (!ownsSharedFiles()) return;
        let encoded;
        try {
            encoded = readFileSync(path, "utf8");
        } catch {
            return;
        }
        let payload;
        try {
            payload = JSON.parse(encoded);
        } catch {
            removeCapturedHandoff(path, encoded);
            return;
        }
        if (!payload || typeof payload !== "object"
                || payload.schemaVersion !== 1
                || payload.copilotSessionId !== copilotSessionId
                || (kind !== "set-model" && typeof payload.requestId !== "string")
                || (kind === "answer-elicitation"
                    && payload.requestId.startsWith(DURABLE_ASK_USER_PREFIX))) {
            removeCapturedHandoff(path, encoded);
            return;
        }
        const context = claimNewHandoff(payload, kind, path, encoded);
        if (!context) return;
        const lockKey = `${context.generation}\u0000${kind}\u0000${kind === "set-model" ? "" : payload.requestId}`;
        if (inFlightHandoffs.has(lockKey)) return;
        const prepared = prepare(payload);
        if (prepared.errorCode) {
            publishRejectedPreflight(context, prepared.errorCode, path, encoded);
            return;
        }
        if (!publishAcceptedReceipt(context)) return;

        const operationKey = operationExecutionKey(
            context.conversationEpoch,
            context.operationId
        );
        inFlightHandoffs.add(lockKey);
        activeOperationKeys.add(operationKey);
        let invoked = false;
        try {
            if (!operationAuthorityCurrent(context) || !prepared.current()) {
                publishRejectedPreflight(context, "target-unavailable", path, encoded);
                return;
            }
            invoked = true;
            const rpcResult = await prepared.invoke();
            if (!operationAuthorityCurrent(context)) return;
            const outcome = prepared.complete(rpcResult);
            if (publishTerminalReceipt(context, outcome.state, outcome.errorCode)) {
                removeCapturedHandoff(path, encoded, context);
            }
            prepared.afterPublish?.(outcome);
        } catch {
            if (!operationAuthorityCurrent(context)) return;
            if (invoked && publishTerminalReceipt(context, "indeterminate", "rpc-indeterminate")) {
                removeCapturedHandoff(path, encoded, context);
            }
        } finally {
            inFlightHandoffs.delete(lockKey);
            activeOperationKeys.delete(operationKey);
        }
    }

    function invalidateRuntimeActivity() {
        runtimeActivityRevision += 1;
        runtimeIdleAtMilliseconds = null;
        sessionIdleAtMilliseconds = null;
        if (!runtimeActivityUnsupported) {
            runtimeActivity = {
                processing: null, observedAtMilliseconds: null,
                idleAtMilliseconds: null,
                error: runtimeActivity?.error ?? "pending",
            };
        }
    }

    function requestWorkflowRefresh() {
        if (shuttingDown || runtimeActivityUnsupported || workflowRuntime === false
            || !ownsSharedFiles()) return;
        if (workflowRefresh?.generation === conversationGeneration) {
            workflowRefreshNeedsRetry = true;
            return;
        }
        refreshWorkflow(true);
    }

    function applyMetadataObservation(metadata, seq, expectedSessionId, {
        refreshWorkflowOnRecovery = true,
    } = {}) {
        if (seq <= lastSettledMetadataSeq) return { accepted: false };
        lastSettledMetadataSeq = seq;
        if (metadata?.sessionId !== expectedSessionId
            || typeof metadata?.isRemote !== "boolean") {
            runtimeMetadataError = "Error: invalid runtime session metadata";
            return { accepted: true, status: "invalid" };
        }
        if (metadata.isRemote) {
            runtimeMetadataError = "remote";
            return { accepted: true, status: "remote" };
        }
        const recoveredFromNegative = runtimeMetadataError !== null;
        runtimeMetadataError = null;
        if (seq > modeEventMetadataSeq) applyMode(metadata.currentMode);
        if (refreshWorkflowOnRecovery && workflowRuntime !== false
            && (recoveredFromNegative || (workflowObservation && workflowObservation.capabilities.length === 0))) {
            requestWorkflowRefresh();
        }
        return { accepted: true, status: "local", recoveredFromNegative };
    }

    // `heartbeat` marks the poll's own query: even an unchanged result then
    // publishes once when it advances the workflow observation, so remote
    // clients see an observation from this tick rather than the previous one.
    async function refreshRuntimeActivity(forcePublish = false, { heartbeat = false } = {}) {
        if (shuttingDown || runtimeActivityUnsupported
            || !validCopilotSessionId || !ownsSharedFiles()) return;
        if (runtimeActivityRefresh?.generation === conversationGeneration) {
            runtimeActivityRefresh.forcePublish ||= forcePublish;
            runtimeActivityRefresh.heartbeat ||= heartbeat;
            return;
        }
        const metadataSeq = ++runtimeMetadataSeq;
        const token = {
            generation: conversationGeneration,
            revision: runtimeActivityRevision,
            sessionId: copilotSessionId,
            epoch: conversationEpoch,
            forcePublish,
            heartbeat,
        };
        runtimeActivityRefresh = token;
        const observedAtMilliseconds = Date.now();
        let timeout = null;
        let querySettled = false;
        let settledErrorMessage = null;
        let metadataOutcome = null;
        const sessionAuthorityCurrent = () => !shuttingDown
            && token.generation === conversationGeneration
            && token.sessionId === copilotSessionId
            && token.epoch === conversationEpoch
            && ownsSharedFiles();
        const authorityCurrent = () => sessionAuthorityCurrent()
            && !runtimeActivityUnsupported;
        const current = () => authorityCurrent()
            && token.revision === runtimeActivityRevision;
        const applyUnsupportedRuntimeActivity = () => {
            if (!sessionAuthorityCurrent() || runtimeActivityUnsupported) return;
            runtimeActivityUnsupported = true;
            runtimeActivity = {
                processing: null, observedAtMilliseconds,
                idleAtMilliseconds: null, error: "unsupported",
            };
            console.error("[copilot-projects] runtime activity API unavailable; using legacy signals");
            publish();
        };
        const applyNegativeMetadataOutcome = (status, force = false) => {
            if (!authorityCurrent()
                || runtimeMetadataError !== (status === "remote"
                    ? "remote" : "Error: invalid runtime session metadata")) return;
            if (status === "remote") {
                const changed = runtimeActivity?.error !== "remote";
                if (changed) {
                    console.error("[copilot-projects] remote session uses legacy activity signals");
                }
                runtimeActivity = {
                    processing: null, observedAtMilliseconds,
                    idleAtMilliseconds: null, error: "remote",
                };
                if (changed || force) publish();
                return;
            }
            const invalidError = new Error("invalid runtime session metadata");
            const message = String(invalidError);
            const changed = runtimeActivity?.error !== message;
            if (changed) {
                console.error("[copilot-projects] runtime activity query failed:", invalidError);
            }
            runtimeActivity = {
                processing: null,
                observedAtMilliseconds, idleAtMilliseconds: null, error: message,
            };
            if (changed || force) publish(terminalDisconnectError ?? invalidError);
        };
        try {
            const params = { sessionId: token.sessionId };
            const observeLateRuntimeFailure = (error) => {
                if (sessionAuthorityCurrent() && isTerminalDisconnect(error)) {
                    publish(error);
                }
                throw error;
            };
            const rawMetadataPromise = session.connection.sendRequest("session.metadata.snapshot", params)
                .catch(observeLateRuntimeFailure);
            const processingPromise = session.connection.sendRequest("session.metadata.isProcessing", params)
                .catch(observeLateRuntimeFailure);
            const processingRejection = new Promise((_, reject) => {
                processingPromise.catch((error) => {
                    if (error?.code === -32601) applyUnsupportedRuntimeActivity();
                    reject(error);
                });
            });
            processingRejection.catch(() => {});
            rawMetadataPromise.then(
                (metadata) => {
                    if (!authorityCurrent()) return;
                    const outcome = applyMetadataObservation(
                        metadata, metadataSeq, token.sessionId
                    );
                    metadataOutcome = outcome;
                    if (!querySettled || !outcome.accepted) return;
                    if (outcome.status === "remote" || outcome.status === "invalid") {
                        applyNegativeMetadataOutcome(outcome.status);
                    } else if (outcome.recoveredFromNegative
                        && (runtimeActivity?.error === "remote"
                            || runtimeActivity?.error === "Error: invalid runtime session metadata")) {
                        runtimeActivity = {
                            processing: null, observedAtMilliseconds,
                            idleAtMilliseconds: null,
                            error: settledErrorMessage ?? "Error: runtime activity query timed out",
                        };
                        publish();
                    }
                },
                (error) => {
                    if (error?.code === -32601) applyUnsupportedRuntimeActivity();
                }
            );
            const metadataAndProcessing = rawMetadataPromise.then(async (metadata) => {
                if (!authorityCurrent()) return [metadata, null];
                const outcome = metadataOutcome ?? applyMetadataObservation(
                    metadata, metadataSeq, token.sessionId
                );
                metadataOutcome = outcome;
                if (outcome.status === "invalid") {
                    throw new Error("invalid runtime session metadata");
                }
                if (outcome.status === "remote" || metadata?.isRemote === true) {
                    return [metadata, null];
                }
                return [metadata, await processingPromise];
            });
            const values = await Promise.race([
                metadataAndProcessing,
                processingRejection,
                new Promise((_, reject) => {
                    timeout = setTimeout(
                        () => reject(new Error("runtime activity query timed out")),
                        2_000
                    );
                }),
            ]);
            querySettled = true;
            if (!authorityCurrent()) return;
            const [metadata, processing] = values;
            if (metadataOutcome?.accepted === false
                && (metadata?.sessionId !== token.sessionId || metadata?.isRemote !== false)) return;
            if (metadataOutcome?.status === "remote" || runtimeMetadataError === "remote") {
                if (metadataOutcome?.accepted) {
                    applyNegativeMetadataOutcome("remote", token.forcePublish);
                } else if (token.forcePublish) {
                    publish();
                }
                return;
            }
            if (runtimeMetadataError === "Error: invalid runtime session metadata") {
                if (token.forcePublish) {
                    publish(terminalDisconnectError ?? new Error("invalid runtime session metadata"));
                }
                return;
            }
            let observationAdvanced = false;
            if (metadataOutcome?.accepted && workflowObservation && workflowRuntime
                && workflowObservation.capabilities.length > 0
                && metadataSeq >= (workflowObservation.metadataSeq ?? 0)
                && typeof processing?.processing === "boolean") {
                // A workflow refresh that settled first can already hold a
                // newer observation; never replace it with this older read.
                observationAdvanced = observedAtMilliseconds
                    > workflowObservation.observedAtMilliseconds;
                if (observedAtMilliseconds >= workflowObservation.observedAtMilliseconds) {
                    workflowObservation.observedAtMilliseconds = observedAtMilliseconds;
                }
                workflowObservation.metadataSeq = metadataSeq;
                workflowObservation.limitsKnown = Object.hasOwn(metadata, "sessionLimits")
                    && (metadata.sessionLimits === null || finiteNonnegative(metadata.sessionLimits?.maxAiCredits));
                workflowObservation.maxAiCredits = workflowObservation.limitsKnown
                    ? metadata.sessionLimits?.maxAiCredits ?? null : null;
            }
            if (!current()) {
                if (token.heartbeat && observationAdvanced) publish();
                return;
            }
            if (typeof processing?.processing !== "boolean") {
                throw new Error("invalid runtime activity response");
            }
            const changed = runtimeActivity?.processing !== processing.processing
                || runtimeActivity?.error != null;
            // A turn can end with no idle event taking effect here. On Nov 10 and
            // 11 that left the turn active after 13 turns that ended with a
            // background agent or an async shell still running (12 for up to 50
            // minutes, until the next message, and one for 3.5 hours) and after
            // two that ended in "session event delivery failed" (25 and 37 hours,
            // never cleared), so those sessions did not count as idle. A heartbeat
            // reading that finds the loop idle for the second reading running,
            // with no message or turn start in between, is the idle that never
            // came. The transition time stays, so a late idle event is still
            // taken.
            const missedIdle = token.heartbeat && !changed
                && processing.processing === false && (foregroundTurnActive || scheduledTurnActive);
            if (missedIdle) {
                foregroundTurnActive = false;
                scheduledTurnActive = false;
                currentIntent = null;
            }
            runtimeActivity = {
                processing: processing.processing,
                observedAtMilliseconds,
                idleAtMilliseconds: runtimeIdleAtMilliseconds,
                error: null,
            };
            // Transitions and input completions publish immediately. So does the
            // heartbeat's own observation: remote clients only act on an
            // observation younger than 15s, and riding the next tick would make
            // every published one ~5s old before it even left this machine.
            if (changed || missedIdle || token.forcePublish
                || (token.heartbeat && observationAdvanced)) publish();
        } catch (error) {
            querySettled = true;
            settledErrorMessage = String(error);
            if (error?.code === -32601) {
                applyUnsupportedRuntimeActivity();
                return;
            }
            if (error?.message === "invalid runtime session metadata") {
                if (metadataOutcome?.accepted) {
                    applyNegativeMetadataOutcome("invalid", token.forcePublish);
                } else if (token.forcePublish) {
                    publish(terminalDisconnectError ?? error);
                }
                return;
            }
            if (!authorityCurrent()) return;
            if (runtimeMetadataError === "remote"
                || runtimeMetadataError === "Error: invalid runtime session metadata") {
                if (runtimeActivity?.error !== runtimeMetadataError) {
                    runtimeActivity = {
                        processing: null, observedAtMilliseconds,
                        idleAtMilliseconds: null, error: runtimeMetadataError,
                    };
                    publish(runtimeMetadataError === "remote" && !isTerminalDisconnect(error)
                        ? undefined : (terminalDisconnectError ?? error));
                    return;
                }
                if (token.forcePublish || isTerminalDisconnect(error)) {
                    publish(terminalDisconnectError ?? error);
                }
                return;
            }
            if (!current()) return;
            const message = String(error);
            const changed = runtimeActivity?.error !== message;
            if (changed) {
                console.error("[copilot-projects] runtime activity query failed:", error);
            }
            runtimeActivity = {
                processing: null,
                observedAtMilliseconds, idleAtMilliseconds: null, error: message,
            };
            if (changed || token.forcePublish) publish(terminalDisconnectError ?? error);
        } finally {
            if (timeout) clearTimeout(timeout);
            if (runtimeActivityRefresh === token) {
                runtimeActivityRefresh = null;
                if (!shuttingDown && !runtimeActivityUnsupported
                    && token.generation === conversationGeneration
                    && token.revision !== runtimeActivityRevision) {
                    queueMicrotask(() => refreshRuntimeActivity(true, { heartbeat: token.heartbeat }));
                }
            }
        }
    }

    function workflowContextToken() {
        return { generation: conversationGeneration, copilotSessionId, conversationEpoch };
    }

    function workflowRPC(method, params, context) {
        if (method === "status.get") return session.connection.sendRequest(method, {});
        return session.connection.sendRequest(method, {
            ...params, sessionId: context.copilotSessionId,
        });
    }

    async function workflowRead(method, params, context) {
        let timeout;
        try {
            return await Promise.race([
                workflowRPC(method, params, context),
                new Promise((_, reject) => {
                    timeout = setTimeout(() => reject(new Error("workflow-read-timeout")), 3_000);
                }),
            ]);
        } finally {
            clearTimeout(timeout);
        }
    }

    function finiteNonnegative(value) {
        return typeof value === "number" && Number.isFinite(value) && value >= 0;
    }

    function workflowHasPendingInput() {
        return pendingUserInputs.size > 0 || pendingElicitations.size > 0
            || pendingPermissionRequests.size > 0 || durableAskUser !== null
            || pendingBudgetIds.size > 0;
    }

    function sessionIsIdle() {
        return questionEventStream?.sessionId === copilotSessionId && questionEventStream.caughtUp === true
            && !restartRequested && runtimeActivity?.processing === false
            && !foregroundTurnActive && !scheduledTurnActive
            && activeSubagents.size === 0
            && pendingQuestionRequestIds.size === 0
            && !workflowHasPendingInput();
    }

    // Parking stops the CLI, so a waiting schedule would never fire. A restart
    // keeps them: the CLI re-arms a persisted session's schedules on resume.
    function stopIsIdle(parkCheck) {
        return sessionIsIdle() && (!parkCheck || schedules.length === 0);
    }

    // A refused restart, MCP reload or park check answers `target-unavailable`
    // whichever check failed. On Nov 13 an idle session (F7F48511) refused a restart,
    // and on Dec 1 idle sessions of one host refused 416 park checks, and nothing
    // recorded which check, so the log carries what the checks read.
    function logRefusal(context, checks) {
        if (!idleKinds.has(context.kind)) return;
        console.error(`[copilot-projects] refused ${context.kind} ${context.operationId}:`, JSON.stringify({
            ...checks, authority: operationAuthorityCurrent(context), operations: activeOperationKeys.size,
            questionsCaughtUp: questionEventStream?.sessionId === copilotSessionId && questionEventStream.caughtUp === true,
            restartRequested, processing: runtimeActivity?.processing ?? null,
            foregroundTurnActive, scheduledTurnActive, subagents: activeSubagents.size,
            questionEvents: pendingQuestionRequestIds.size, pendingInput: workflowHasPendingInput(),
            ...(context.kind === "session-park-check" && { schedules: schedules.length, pendingMessages: pendingMessages.length }),
        }));
    }

    // Hot reload: once the app has installed a different tracker and the
    // session is idle on two consecutive heartbeats with no turn between them,
    // ask the runtime to reload this session's extensions, which replaces this
    // process. A source is requested at most once, so an identical rewrite
    // cannot trigger a reload and a failed, unsupported, or ineffective one is
    // never repeated. The wait lets a personal extension that reloads sooner
    // go first.
    let trackerReloadRequested = null;
    let trackerReloadArmedAtIdle = null;
    async function reloadNewerTracker() {
        const armedAtIdle = trackerReloadArmedAtIdle;
        const digest = trackerDigestOnDisk();
        trackerReloadArmedAtIdle = sessionIsIdle() && activeOperationKeys.size === 0
            && digest !== null && loadedTrackerDigest !== null
            && digest !== loadedTrackerDigest && digest !== trackerReloadRequested
            ? idleGeneration : null;
        if (trackerReloadArmedAtIdle === null || armedAtIdle !== idleGeneration) return;
        trackerReloadRequested = digest;
        const context = workflowContextToken();
        // A send RPC can finish before its turn-start notification arrives.
        const sendRevision = nativeSendRevision;
        try {
            const activity = await workflowRead("session.metadata.activity", {}, context);
            if (shuttingDown || activity?.hasActiveWork !== false || activeOperationKeys.size !== 0
                    || nativeSendRevision !== sendRevision
                    || !operationContextCurrent(context) || !sessionIsIdle()) {
                trackerReloadRequested = null;
                return;
            }
            await workflowRPC("session.extensions.reload", {}, context);
        } catch (error) {
            console.error("[copilot-projects] tracker reload failed:", error);
        }
    }

    // A request end can be missed: a tracker starts after it, once the CLI's
    // event buffer has dropped it, or it is never delivered. Two heartbeats in a
    // row that find the session idle, with no turn between them, end the open
    // turn at the first of them.
    let idleTurnSeal = null;
    async function sealTurnOfIdleSession() {
        const turnId = transcriptInitialized
            && (!durableTranscriptAuthoritative || durableBaselineComplete)
            && sessionIsIdle() && activeOperationKeys.size === 0
            ? pendingTranscriptTurn?.id : undefined;
        if (turnId === undefined) {
            idleTurnSeal = null;
            return;
        }
        const context = workflowContextToken();
        const revision = runtimeActivityRevision;
        // A send RPC can finish before its turn-start notification arrives.
        const sendRevision = nativeSendRevision;
        let idle = false;
        try {
            const activity = await workflowRead("session.metadata.activity", {}, context);
            idle = activity?.hasActiveWork === false && activeOperationKeys.size === 0
                && nativeSendRevision === sendRevision && runtimeActivityRevision === revision
                && operationContextCurrent(context) && sessionIsIdle()
                && transcriptInitialized && (!durableTranscriptAuthoritative || durableBaselineComplete)
                && pendingTranscriptTurn?.id === turnId;
        } catch {}
        const armed = idleTurnSeal;
        if (!idle) {
            idleTurnSeal = null;
        } else if (armed?.turnId !== turnId || armed.revision !== revision) {
            idleTurnSeal = { turnId, revision, at: new Date().toISOString() };
        } else {
            idleTurnSeal = null;
            // The idle that never came, through the handlers a live idle goes through.
            const missed = { type: "session.idle", id: `missed-idle-${turnId}`, timestamp: armed.at, data: {} };
            observeLiveRequestScope(missed);
            observeWorkflowEvent(missed);
            processTranscriptEvent(missed, true);
        }
    }

    async function recoverQuestionsBounded() {
        let timeout;
        try {
            // Bound admission without cancelling or releasing the shared recovery.
            await Promise.race([
                reconcileQuestionEvents(),
                new Promise(resolve => {
                    timeout = setTimeout(resolve, PENDING_QUESTIONS_TIMEOUT_MS);
                }),
            ]);
        } finally {
            clearTimeout(timeout);
        }
    }

    async function refreshPendingMessages() {
        if (shuttingDown || !ownsSharedFiles() || runtimeActivityUnsupported || workflowRuntime === false) return;
        const context = workflowContextToken();
        const seq = ++pendingMessagesSeq;
        try {
            const snapshot = await workflowRead("session.queue.pendingItems", {}, context);
            if (seq !== pendingMessagesSeq || !operationAuthorityCurrent(context)) return;
            const inFlight = Number.isSafeInteger(snapshot?.inFlightSteeringCount) && snapshot.inFlightSteeringCount >= 0
                ? snapshot.inFlightSteeringCount : null;
            const rawSteering = inFlight !== null && Array.isArray(snapshot?.steeringMessages)
                ? snapshot.steeringMessages.slice(inFlight) : [];
            const steered = rawSteering
                .filter((text) => typeof text === "string" && text.trim().length > 0)
                .map((text, index) => ({
                    messageId: `steering-${inFlight + index}`,
                    text: truncatedText(text, 8_192),
                    mode: "immediate",
                }));
            const items = Array.isArray(snapshot?.items) ? snapshot.items : [];
            const queued = items
                .filter((item) => item?.kind === "message"
                    && typeof item.displayText === "string"
                    && item.displayText.trim().length > 0)
                .map((item) => ({
                    messageId: boundedMetadataText(item.messageId || item.id),
                    text: truncatedText(item.displayText, 8_192),
                    mode: "enqueue",
                }))
                .filter((item) => item.messageId.length > 0);
            const next = [...steered, ...queued].slice(0, 32);
            if (!isDeepStrictEqual(pendingMessages, next)) {
                pendingMessages = next;
                publish();
            }
        } catch {}
    }

    function workflowSnapshot() {
        const observation = workflowObservation;
        const fresh = observation
            && !runtimeActivityUnsupported
            && runtimeMetadataError === null
            && runtimeActivity?.error !== "remote"
            && runtimeActivity?.error !== "Error: invalid runtime session metadata"
            && !terminalDisconnectError && Date.now() - observation.observedAtMilliseconds <= 15_000;
        const capabilities = fresh && !restartRequested ? observation.capabilities.filter(
            (kind) => !unavailableWorkflowActions.has(kind)
        ) : [];
        const activePendingMessages = fresh && !restartRequested ? pendingMessages : [];
        return {
            version: 1,
            observedAtMilliseconds: observation?.observedAtMilliseconds ?? 0,
            capabilities,
            sendReady: fresh === true && !restartRequested && !workflowHasPendingInput(),
            restartRequested,
            imageAttachments: fresh ? availableModels?.find(
                (model) => model.id === currentModel?.name
            )?.imageAttachments ?? null : null,
            ...(activePendingMessages.length > 0 ? { pendingMessages: activePendingMessages } : {}),
            totalAiCredits: observation?.totalAiCredits ?? null,
            contextTokens: workflowContext?.currentTokens ?? null,
            contextTokenLimit: workflowContext?.tokenLimit ?? null,
            limitsKnown: observation?.limitsKnown === true,
            maxAiCredits: observation?.maxAiCredits ?? null,
            budgetRequest: pendingBudgetRequest,
            agents: [...activeSubagents.values()].slice(0, 64).map(({ id, name, description }) => ({
                id: String(id), name, description,
            })),
            schedules: schedules.slice(0, 32).map((entry) =>
                boundedMetadataText(entry.description || entry.prompt || entry.id || "Scheduled work")
            ),
            error: observation ? observation.error : "Runtime information is not available yet",
        };
    }

    async function refreshWorkflow(force = false) {
        if (shuttingDown || !ownsSharedFiles()
                || runtimeActivityUnsupported
                || workflowRefresh?.generation === conversationGeneration
                || (!force && workflowObservation && Date.now() - workflowRefreshAt < 30_000)) return;
        const context = workflowContextToken();
        workflowRefresh = context;
        workflowRefreshNeedsRetry = false;
        const observedAtMilliseconds = Date.now();
        workflowRefreshAt = observedAtMilliseconds;
        try {
            if (workflowRuntime === null) {
                const status = await workflowRead("status.get", {}, context);
                const version = /^(\d+)\.(\d+)\.(\d+)(?:[-+].*)?$/.exec(status?.version || "");
                workflowRuntime = status?.protocolVersion === 4 && version !== null
                    && Number(version[1]) === 1;
            }
            if (!workflowRuntime) throw new Error("unsupported-runtime");
            const workflowMetadataSeq = ++runtimeMetadataSeq;
            let workflowMetadataSettled = false;
            let workflowMetadataOutcome = null;
            const rawWorkflowMetadata = workflowRPC("session.metadata.snapshot", {}, context);
            rawWorkflowMetadata.then(
                (metadata) => {
                    if (!operationAuthorityCurrent(context) || runtimeActivityUnsupported) return;
                    const outcome = applyMetadataObservation(
                        metadata, workflowMetadataSeq, context.copilotSessionId,
                        { refreshWorkflowOnRecovery: workflowMetadataSettled }
                    );
                    workflowMetadataOutcome = outcome;
                    if (!outcome.accepted) return;
                    if (outcome.status === "local"
                        && (runtimeActivity?.error === "remote"
                            || runtimeActivity?.error === "Error: invalid runtime session metadata")) {
                        runtimeActivity = {
                            ...runtimeActivity,
                            processing: null, idleAtMilliseconds: null, error: "pending",
                        };
                        if (workflowMetadataSettled) publish();
                    } else if (workflowMetadataSettled
                        && (outcome.status === "remote" || outcome.status === "invalid")) {
                        workflowObservation = {
                            observedAtMilliseconds, capabilities: [], limitsKnown: false,
                            error: "Native workflows require a supported local Copilot runtime",
                        };
                        publish();
                    }
                },
                (error) => {
                    if (!operationAuthorityCurrent(context)) return;
                    if (isTerminalDisconnect(error)) {
                        publish(error);
                    } else if (workflowMetadataSettled && error?.code === -32601 && !runtimeActivityUnsupported) {
                        workflowObservation = {
                            observedAtMilliseconds, capabilities: [], limitsKnown: false,
                            error: "Native workflows require a supported local Copilot runtime",
                        };
                        publish();
                    }
                }
            );
            let metadataTimeout;
            let metadata;
            try {
                metadata = await Promise.race([
                    rawWorkflowMetadata,
                    new Promise((_, reject) => {
                        metadataTimeout = setTimeout(
                            () => reject(new Error("workflow-read-timeout")),
                            3_000
                        );
                    }),
                ]);
            } finally {
                workflowMetadataSettled = true;
                clearTimeout(metadataTimeout);
            }
            if (!operationAuthorityCurrent(context)) return;
            const metadataOutcome = workflowMetadataOutcome ?? applyMetadataObservation(
                metadata, workflowMetadataSeq, context.copilotSessionId,
                { refreshWorkflowOnRecovery: false }
            );
            if (!metadataOutcome.accepted
                && (metadata?.sessionId !== context.copilotSessionId
                    || metadata?.isRemote !== false)) return;
            if (metadata?.sessionId !== context.copilotSessionId || typeof metadata.isRemote !== "boolean") {
                throw new Error("unsupported-session");
            }
            if (metadata.isRemote) {
                throw new Error("remote-session");
            }
            const limitsKnown = Object.hasOwn(metadata, "sessionLimits")
                && (metadata.sessionLimits === null
                    || finiteNonnegative(metadata.sessionLimits?.maxAiCredits));
            let totalAiCredits = null;
            let usageError = null;
            try {
                const metrics = await workflowRead("session.usage.getMetrics", {}, context);
                if (finiteNonnegative(metrics?.totalNanoAiu)) {
                    totalAiCredits = metrics.totalNanoAiu / 1e9;
                } else {
                    usageError = "Session credit usage is unavailable";
                }
            } catch (error) {
                usageError = "Session credit usage is unavailable";
                console.error("[copilot-projects] workflow usage query failed:", error);
            }
            if (!operationAuthorityCurrent(context) || runtimeMetadataError !== null) return;
            const newerHeartbeat = workflowObservation
                && workflowObservation.capabilities.length > 0
                && (workflowObservation.metadataSeq ?? 0) > workflowMetadataSeq
                ? workflowObservation : null;
            const effectiveLimitsKnown = newerHeartbeat ? newerHeartbeat.limitsKnown : limitsKnown;
            workflowObservation = {
                observedAtMilliseconds: newerHeartbeat
                    ? Math.max(newerHeartbeat.observedAtMilliseconds, observedAtMilliseconds)
                    : observedAtMilliseconds,
                metadataSeq: newerHeartbeat ? newerHeartbeat.metadataSeq : workflowMetadataSeq,
                capabilities: [
                    "session-send", "session-abort", "answer-session-budget",
                    "session-queue-send-now", "session-queue-remove", "session-rename", "session-autopilot",
                    "image-attachments-v1", "file-attachments-v1", "pending-messages-v1",
                    "session-park-check", "session-restart", "session-reload-mcp", "session-side-question",
                    ...(effectiveLimitsKnown ? ["set-session-budget"] : []),
                ],
                totalAiCredits,
                limitsKnown: effectiveLimitsKnown,
                maxAiCredits: newerHeartbeat
                    ? newerHeartbeat.maxAiCredits
                    : (metadata.sessionLimits?.maxAiCredits ?? null),
                error: usageError,
            };
            publish();
            refreshPendingMessages();
        } catch (error) {
            if (!operationAuthorityCurrent(context)) return;
            const unsupported = error?.message === "unsupported-runtime"
                || error?.message === "unsupported-session"
                || error?.message === "remote-session"
                || error?.code === -32601;
            if (!unsupported) {
                workflowRefreshAt = 0;
                console.error("[copilot-projects] workflow metadata query failed:", error);
                if (isTerminalDisconnect(error)) publish(error);
                return;
            }
            if ((error?.message === "unsupported-session" || error?.message === "remote-session")
                && runtimeMetadataError === null && error?.code !== -32601) {
                return;
            }
            workflowObservation = {
                observedAtMilliseconds, capabilities: [], limitsKnown: false,
                error: "Native workflows require a supported local Copilot runtime",
            };
            console.error("[copilot-projects] workflow metadata query failed:", error);
            publish();
        } finally {
            if (workflowRefresh === context) {
                workflowRefresh = null;
                if (workflowRefreshNeedsRetry && !shuttingDown
                    && !runtimeActivityUnsupported
                    && context.generation === conversationGeneration) {
                    workflowRefreshNeedsRetry = false;
                    queueMicrotask(() => refreshWorkflow(true));
                }
            }
        }
    }

    function validWorkflowAction(action, kind) {
        if (!action || action.kind !== kind) return false;
        if (action.attachmentIds != null && (kind !== "session-send"
                || !Array.isArray(action.attachmentIds)
                || action.attachmentIds.length < 1 || action.attachmentIds.length > 4
                || new Set(action.attachmentIds).size !== action.attachmentIds.length
                || !action.attachmentIds.every((id) =>
                    typeof id === "string"
                    && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(id)))) {
            return false;
        }
        // The two queue actions name a queued prompt; no other action may.
        const queueAction = kind === "session-queue-send-now" || kind === "session-queue-remove";
        const namesPrompt = typeof action.messageId === "string" && action.messageId.length > 0
            && Buffer.byteLength(action.messageId) <= 512;
        if (queueAction ? !namesPrompt : action.messageId != null) return false;
        // Copilot's own rule for a name. Its answer to one it refuses reads like any other failure.
        const name = typeof action.name === "string" ? action.name.trim() : "";
        const namesSession = name.length > 0 && name.length <= 100 && !/[\u0000-\u001f\u007f"]/.test(name);
        if (kind === "session-rename" ? !namesSession : action.name != null) return false;
        // Only the autopilot action says which way to switch; when it says neither, Copilot toggles.
        const switches = action.autopilot == null || typeof action.autopilot === "boolean";
        if (kind === "session-autopilot" ? !switches : action.autopilot != null) return false;
        const absent = (...keys) => keys.every((key) => action[key] == null);
        switch (kind) {
        case "session-send":
            return typeof action.prompt === "string" && action.prompt.trim().length > 0
                && Buffer.byteLength(action.prompt) <= 8_192
                && ["enqueue", "immediate"].includes(action.mode)
                && absent("maxAiCredits", "requestId", "additionalAiCredits");
        case "session-abort":
        case "session-restart":
        case "session-park-check":
        case "session-reload-mcp":
        case "session-queue-send-now":
        case "session-queue-remove":
        case "session-rename":
        case "session-autopilot":
            return absent("prompt", "mode", "maxAiCredits", "requestId", "additionalAiCredits");
        case "set-session-budget":
            return absent("prompt", "mode", "requestId", "additionalAiCredits")
                && (action.maxAiCredits == null
                    || (finiteNonnegative(action.maxAiCredits) && action.maxAiCredits >= 30));
        case "answer-session-budget":
            return absent("prompt", "mode", "maxAiCredits")
                && typeof action.requestId === "string" && action.requestId.length > 0
                && Buffer.byteLength(action.requestId) <= 200
                && (action.additionalAiCredits == null
                    || (finiteNonnegative(action.additionalAiCredits) && action.additionalAiCredits > 0));
        case "session-side-question":
            // An empty question costs model calls and gets no answer.
            return typeof action.prompt === "string" && action.prompt.trim().length > 0;
        default:
            return false;
        }
    }

    const IMAGE_ATTACHMENT_MIME_TYPES = new Set(["image/png", "image/jpeg"]);
    const TEXT_ATTACHMENT_MIME_TYPES = new Set([
        "application/json",
        "application/x-json5",
        "text/markdown",
        "text/plain",
        "text/csv",
        "text/xml",
        "text/html",
        "text/css",
        "application/x-yaml",
        "application/x-toml",
        "application/x-graphql",
        "text/javascript",
        "application/javascript",
        "application/typescript",
        "text/x-typescript",
        "text/x-python",
        "text/x-swift",
        "text/x-c++",
        "text/x-csharp",
        "text/x-go",
        "text/x-java",
        "text/x-ruby",
        "text/x-rust",
        "text/x-sh",
        "text/x-shellscript",
        "text/x-sql",
        "text/x-diff",
        "text/x-patch",
    ]);
    const DEFAULT_ATTACHMENT_NAMES = {
        "image/png": "Screenshot.png",
        "image/jpeg": "Screenshot.jpg",
        "application/json": "attachment.json",
        "application/x-json5": "attachment.json5",
        "text/markdown": "attachment.md",
        "text/csv": "attachment.csv",
        "text/xml": "attachment.xml",
        "text/html": "attachment.html",
        "text/css": "attachment.css",
        "application/x-yaml": "attachment.yaml",
        "application/x-toml": "attachment.toml",
        "application/x-graphql": "attachment.graphql",
        "text/javascript": "attachment.js",
        "application/javascript": "attachment.js",
        "application/typescript": "attachment.ts",
        "text/x-typescript": "attachment.ts",
        "text/x-python": "attachment.py",
        "text/x-swift": "attachment.swift",
        "text/x-c++": "attachment.cpp",
        "text/x-csharp": "attachment.cs",
        "text/x-go": "attachment.go",
        "text/x-java": "attachment.java",
        "text/x-ruby": "attachment.rb",
        "text/x-rust": "attachment.rs",
        "text/x-sh": "attachment.sh",
        "text/x-shellscript": "attachment.sh",
        "text/x-sql": "attachment.sql",
        "text/x-diff": "attachment.diff",
        "text/x-patch": "attachment.patch",
    };

    function validAttachmentDisplayName(name) {
        if (typeof name !== "string") return false;
        const byteLength = Buffer.byteLength(name, "utf8");
        return byteLength >= 1 && byteLength <= 128
            && name.trim() === name
            && !name.startsWith(".")
            && !/[/\\"'<>&\x00-\x1f\x7f]/.test(name);
    }

    function imageCapabilities(entry) {
        if (entry?.capabilities?.supports?.vision !== true) return null;
        const vision = entry.capabilities.limits?.vision;
        // CAPI only enforces registry `max_prompt_images` for Google; other
        // vendors publish a placeholder of 1 that the runtime ignores.
        const google = typeof entry.vendor === "string" && entry.vendor.trim().toLowerCase() === "google";
        const count = google ? pickKey(vision, "max_prompt_images", "maxPromptImages") : 4;
        const bytes = pickKey(vision, "max_prompt_image_size", "maxPromptImageSize");
        const types = pickKey(vision, "supported_media_types", "supportedMediaTypes");
        if (!Number.isSafeInteger(count) || count < 1
                || !Number.isSafeInteger(bytes) || bytes < 1 || !Array.isArray(types)) return null;
        const mimeTypes = ["image/png", "image/jpeg"].filter((type) => types.includes(type));
        return mimeTypes.length ? {
            maxImages: Math.min(4, count), maxBytes: Math.min(2 * 1024 * 1024, bytes), mimeTypes,
        } : null;
    }

    async function loadImageAttachments(action, context) {
        if (!action.attachmentIds) return undefined;
        // Read-only preflight runs before accepting the operation. A missing
        // attachment or unsupported model rejects the WHOLE message, never just its attachments.
        const root = join(sessionsDir, "attachments-v1");
        if (!lstatSync(root).isDirectory() || lstatSync(root).isSymbolicLink()) {
            throw new Error("Invalid attachment store");
        }
        const readBounded = (path, max) => {
            const stat = lstatSync(path);
            if (!stat.isFile() || stat.size < 1 || stat.size > max) throw new Error("Invalid attachment file");
            const bytes = readFileSync(path);
            if (bytes.length > max) throw new Error("Attachment is too large");
            return bytes;
        };
        const loaded = action.attachmentIds.map((id) => {
            const record = JSON.parse(readBounded(join(root, `${id}.json`), 4096));
            const metadata = record.attachment;
            const isImage = IMAGE_ATTACHMENT_MIME_TYPES.has(metadata?.mimeType);
            const isText = TEXT_ATTACHMENT_MIME_TYPES.has(metadata?.mimeType);
            const maxAllowedBytes = isImage ? 2 * 1024 * 1024 : 512 * 1024;
            if (metadata?.id !== id || metadata.sessionId !== appSessionId
                    || metadata.conversationEpoch !== context.conversationEpoch
                    || (!isImage && !isText)
                    || (metadata.displayName != null && !validAttachmentDisplayName(metadata.displayName))
                    || !Number.isSafeInteger(metadata.expiresAtMilliseconds)
                    || metadata.expiresAtMilliseconds <= Date.now()
                    || !Number.isSafeInteger(metadata.byteCount)
                    || metadata.byteCount < 1 || metadata.byteCount > maxAllowedBytes) {
                throw new Error("Attachment is expired or belongs to another conversation");
            }
            const bytes = readBounded(join(root, `${id}.image`), maxAllowedBytes);
            if (bytes.length !== metadata.byteCount
                    || createHash("sha256").update(bytes).digest("hex") !== record.sha256) {
                throw new Error("Attachment bytes changed");
            }
            if (isText) {
                if (bytes.includes(0)) throw new Error("Text attachment contains NUL bytes");
                const text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
                if (/<\s*\/\s*attachment\b/i.test(text)) {
                    throw new Error("Text attachment contains reserved wrapper tag");
                }
            }
            return { metadata, bytes, isImage };
        });
        const imageEntries = loaded.filter((entry) => entry.isImage);
        if (imageEntries.length > 0) {
            const current = await workflowRead("session.model.getCurrent", {}, context);
            const catalog = await workflowRead("session.model.list", {}, context);
            const limits = imageCapabilities(catalog?.list?.find((model) => model.id === current?.modelId));
            if (!limits || imageEntries.length > limits.maxImages
                    || imageEntries.some(({ metadata }) =>
                        !limits.mimeTypes.includes(metadata.mimeType) || metadata.byteCount > limits.maxBytes)) {
                throw new Error("The selected model does not support these screenshots");
            }
        }
        if (!operationAuthorityCurrent(context)) throw new Error("Conversation changed during attachment preflight");
        return loaded.map(({ metadata, bytes }) => ({
            type: "blob",
            mimeType: metadata.mimeType,
            displayName: metadata.displayName ?? DEFAULT_ATTACHMENT_NAMES[metadata.mimeType] ?? "attachment.txt",
            data: bytes.toString("base64"),
        }));
    }

    async function invokeWorkflowAction(action, context, attachments) {
        switch (action.kind) {
        case "session-send": {
            nativeSendRevision += 1;
            const result = await workflowRPC("session.send", {
                prompt: action.prompt, mode: action.mode,
                ...(attachments ? { attachments } : {}),
            }, context);
            return typeof result?.messageId === "string" && result.messageId.length > 0
                ? { state: "applied" } : { state: "indeterminate", errorCode: "rpc-indeterminate" };
        }
        case "session-abort":
            return rpcReceiptOutcome(await workflowRPC("session.abort", {}, context));
        case "session-queue-send-now":
        case "session-queue-remove": {
            // Copilot's requests take its own queue id, which is not published; a messageId names the prompt.
            const queue = await workflowRead("session.queue.pendingItems", {}, context);
            const item = queue?.items?.find((entry) =>
                entry?.kind === "message" && entry.messageId === action.messageId);
            if (!item) return { state: "rejected", errorCode: "not-queued" };
            // The rows of one batch share a queue id, and Copilot's requests act on all of them.
            if (queue.items.some((entry) => entry !== item && entry?.id === item.id)) return { state: "rejected" };
            const sendNow = action.kind === "session-queue-send-now";
            // Sent now, the prompt can start a turn, as a new send can.
            if (sendNow) nativeSendRevision += 1;
            try {
                const result = await workflowRPC(
                    sendNow ? "session.queue.sendNow" : "session.queue.removeAt", { id: item.id }, context
                );
                const outcome = rpcReceiptOutcome({ success: sendNow ? result?.steered : result?.removed });
                if (outcome.state === "applied") {
                    // The snapshot that says so no longer lists the prompt, whatever the next read finds.
                    pendingMessages = pendingMessages.filter((entry) => entry.messageId !== action.messageId);
                    refreshPendingMessages();
                }
                return outcome;
            } catch (error) {
                // Copilot answers `unknown_id` when a turn took the prompt first.
                if (error?.data?.code !== "unknown_id") throw error;
                return { state: "rejected", errorCode: "not-queued" };
            }
        }
        case "session-rename":
            // Copilot takes the name at once, during a turn too, and answers nothing. The
            // title it then gives its terminal is what renames the tab.
            await workflowRPC("session.name.set", { name: action.name.trim() }, context);
            return { state: "applied" };
        case "session-restart":
        case "session-reload-mcp": {
            // The direct `session.mcp.reload` holds its request open for the whole
            // reload (about 5 s with 22 servers), too close to the 10 s receipt timeout.
            const restart = action.kind === "session-restart";
            const result = await workflowRPC("session.commands.enqueue", {
                command: queuedCommands.get(action.kind),
            }, context);
            if (result?.queued === false) {
                if (restart && operationAuthorityCurrent(context)) restartRequested = false;
                return { state: "rejected", errorCode: restart ? "restart-unavailable" : "reload-unavailable" };
            }
            return result?.queued === true
                ? { state: "applied" } : { state: "indeterminate", errorCode: "rpc-indeterminate" };
        }
        case "session-autopilot": {
            // Copilot's own command, queued behind a running turn and anything queued before it.
            const setting = action.autopilot == null ? "" : action.autopilot ? " on" : " off";
            const result = await workflowRPC("session.commands.enqueue", { command: `/autopilot${setting}` }, context);
            if (result?.queued === false) return { state: "rejected" };
            return result?.queued === true
                ? { state: "applied" } : { state: "indeterminate", errorCode: "rpc-indeterminate" };
        }
        case "set-session-budget": {
            const limits = action.maxAiCredits == null ? null : { maxAiCredits: action.maxAiCredits };
            // The runtime takes the limits under execution and reports them in the flat field.
            await workflowRPC("session.options.update", { execution: { limits } }, context);
            if (!operationAuthorityCurrent(context)) return { state: "indeterminate" };
            const metadata = await workflowRead("session.metadata.snapshot", {}, context);
            return Object.hasOwn(metadata, "sessionLimits")
                && (metadata.sessionLimits?.maxAiCredits ?? null) === (action.maxAiCredits ?? null)
                ? { state: "applied" } : { state: "indeterminate", errorCode: "rpc-indeterminate" };
        }
        case "answer-session-budget":
            return rpcReceiptOutcome(await workflowRPC("session.ui.handlePendingSessionLimitsExhausted", {
                requestId: action.requestId,
                response: action.additionalAiCredits == null
                    ? { action: "cancel" }
                    : { action: "add", additionalAiCredits: action.additionalAiCredits },
            }, context));
        case "session-side-question": {
            const askedAt = new Date().toISOString();
            let result;
            try {
                result = await workflowRPC("session.ui.ephemeralQuery", { question: action.prompt }, context);
            } catch (error) {
                // A Copilot without the question is answered by the caller, which stops offering it.
                if (error?.code === -32601) throw error;
                console.error("[copilot-projects] side question failed:", error);
            }
            // An answer is not filed after the question's limit, after the conversation changed, or by a
            // tracker that another has displaced from the session's files.
            if (!operationAuthorityCurrent(context)
                    || operationReceipts.get(context.operationId)?.state !== "accepted") return null;
            const answer = typeof result?.answer === "string" ? result.answer : "";
            if (answer.trim().length === 0) {
                return { state: "rejected", errorCode: "no-answer" };
            }
            const temporaryPath = `${sideAnswerPath}.${process.pid}.tmp`;
            // Mode 0600 because the answer is drawn from the conversation.
            writeFileSync(temporaryPath, JSON.stringify({
                operationId: context.operationId, copilotSessionId: context.copilotSessionId,
                question: action.prompt, answer, askedAt,
            }), { mode: 0o600 });
            renameSync(temporaryPath, sideAnswerPath);
            return { state: "applied" };
        }
        }
    }

    async function processWorkflowAction(kind, allowNew = true) {
        if (!ownsSharedFiles()) return;
        const path = workflowPaths.get(kind);
        let encoded;
        try {
            const stat = lstatSync(path);
            if (stat.size > 65_536 || !stat.isFile()) {
                console.error("[copilot-projects] oversized or invalid session action");
                return;
            }
            encoded = readFileSync(path, "utf8");
        } catch (error) {
            if (error?.code !== "ENOENT") {
                console.error("[copilot-projects] could not read session action:", error);
            }
            return;
        }
        let request;
        try { request = JSON.parse(encoded); } catch {
            console.error("[copilot-projects] invalid session action JSON");
            removeCapturedHandoff(path, encoded);
            return;
        }
        const context = claimNewHandoff(request, kind, path, encoded);
        if (!context || !allowNew) return;
        const action = request.action;
        if (activeOperationKeys.has(operationExecutionKey(context.conversationEpoch, context.operationId))) return;
        const workflow = workflowSnapshot();
        // Parking stops the CLI as a restart does, so it asks the same question,
        // plus no waiting schedule and an empty message queue. An MCP reload asks
        // it too: restarting the servers would cut off a running turn's MCP calls.
        const parkCheck = kind === "session-park-check";
        const needsIdle = idleKinds.has(kind);
        const valid = request.schemaVersion === 1 && validWorkflowAction(action, kind)
            && workflow.capabilities.includes(kind)
            && ((kind !== "session-send" && kind !== "session-queue-send-now") || workflow.sendReady)
            && (!needsIdle || (stopIsIdle(parkCheck) && activeOperationKeys.size === 0))
            && (!parkCheck || pendingMessages.length === 0)
            && (kind !== "set-session-budget" || pendingBudgetRequest === null)
            && (kind !== "answer-session-budget"
                || pendingBudgetRequest?.requestId === action.requestId);
        if (!valid || !operationAuthorityCurrent(context)) {
            logRefusal(context, {
                payload: request.schemaVersion === 1 && validWorkflowAction(action, kind),
                capable: workflow.capabilities.includes(kind),
            });
            publishRejectedPreflight(context, "target-unavailable", path, encoded);
            return;
        }
        if (needsIdle) {
            // A send RPC can finish before its turn-start notification arrives.
            const sendRevision = nativeSendRevision;
            const activityRevision = runtimeActivityRevision;
            const preparingKey = operationExecutionKey(context.conversationEpoch, context.operationId);
            activeOperationKeys.add(preparingKey);
            let ready = false;
            let processing, activity, scheduled, queue;
            // A read that gave no list counts as null, so it never reads as empty.
            const count = (list) => Array.isArray(list) ? list.length : null;
            try {
                scheduled = parkCheck ? await workflowRead("session.schedule.list", {}, context) : null;
                processing = await workflowRead("session.metadata.isProcessing", {}, context);
                activity = await workflowRead("session.metadata.activity", {}, context);
                // The published list leaves out what it can't show, so read the queue itself.
                queue = parkCheck ? await workflowRead("session.queue.pendingItems", {}, context) : null;
                await recoverQuestionsBounded();
                ready = processing?.processing === false && activity?.hasActiveWork === false
                    && (!parkCheck || (count(scheduled?.entries) === 0 && count(queue?.items) === 0
                        && count(queue?.steeringMessages) === 0 && queue.inFlightSteeringCount === 0));
            } catch (error) {
                console.error("[copilot-projects] idle preflight failed:", error);
            } finally {
                activeOperationKeys.delete(preparingKey);
            }
            if (!ready || !operationAuthorityCurrent(context) || !stopIsIdle(parkCheck)
                    || nativeSendRevision !== sendRevision || activeOperationKeys.size !== 0
                    // A turn that came and went during the reads may have left work behind.
                    || (parkCheck && (pendingMessages.length !== 0
                        || runtimeActivityRevision !== activityRevision))) {
                // Copilot's answers to `isProcessing` and `activity` above, null when one gave no boolean.
                // The line's plain `processing` is the tracker's own reading when the line is written.
                logRefusal(context, {
                    freshProcessing: typeof processing?.processing === "boolean" ? processing.processing : null,
                    freshActiveWork: typeof activity?.hasActiveWork === "boolean" ? activity.hasActiveWork : null,
                    sendStarted: nativeSendRevision !== sendRevision,
                    ...(parkCheck && {
                        scheduleEntries: count(scheduled?.entries), queueItems: count(queue?.items),
                        steeringMessages: count(queue?.steeringMessages),
                        inFlightSteeringCount: queue?.inFlightSteeringCount ?? null,
                        activityMoved: runtimeActivityRevision !== activityRevision,
                    }),
                });
                publishRejectedPreflight(context, "target-unavailable", path, encoded);
                return;
            }
            if (parkCheck) {
                // The answer is the whole operation: nothing is sent to the runtime.
                if (publishAcceptedReceipt(context) && publishTerminalReceipt(context, "applied")) {
                    removeCapturedHandoff(path, encoded, context);
                }
                return;
            }
        }
        let attachments;
        if (kind === "session-send" && action.attachmentIds) {
            // Reserve execution before awaits so the filesystem watcher and
            // poll cannot preflight and dispatch the same operation twice.
            const preparingKey = operationExecutionKey(context.conversationEpoch, context.operationId);
            if (activeOperationKeys.has(preparingKey)) return;
            activeOperationKeys.add(preparingKey);
            try {
                attachments = await loadImageAttachments(action, context);
            } catch (error) {
                console.error("[copilot-projects] screenshot preflight failed:", error);
                publishRejectedPreflight(context, "attachments-unavailable", path, encoded);
                return;
            } finally {
                activeOperationKeys.delete(preparingKey);
            }
            if (!operationAuthorityCurrent(context) || workflowHasPendingInput()) {
                publishRejectedPreflight(context, "target-unavailable", path, encoded);
                return;
            }
        }
        // Publish the mutation fence atomically with acceptance, before the
        // command can run.
        if (kind === "session-restart") restartRequested = true;
        if (!publishAcceptedReceipt(context)) {
            if (kind === "session-restart") restartRequested = false;
            return;
        }
        const key = operationExecutionKey(context.conversationEpoch, context.operationId);
        activeOperationKeys.add(key);
        // Copilot answers a side question from the whole conversation, which takes a long session longer.
        const timeout = setTimeout(() => {
            if (publishTerminalReceipt(context, "indeterminate", "receipt-timeout")) {
                removeCapturedHandoff(path, encoded, context);
            }
        }, kind === "session-side-question" ? 120_000 : 10_000);
        try {
            const outcome = await invokeWorkflowAction(action, context, attachments);
            if (!outcome || !operationAuthorityCurrent(context)) return;
            if (kind === "session-send" && outcome.state === "applied") {
                refreshPendingMessages();
            }
            if (publishTerminalReceipt(context, outcome.state, outcome.errorCode)) {
                removeCapturedHandoff(path, encoded, context);
            }
            if (kind === "answer-session-budget" && outcome.state !== "indeterminate"
                    && pendingBudgetRequest?.requestId === action.requestId) {
                pendingBudgetRequest = null;
                pendingBudgetIds.delete(action.requestId);
            }
            refreshWorkflow(true);
        } catch (error) {
            if (!operationAuthorityCurrent(context)) return;
            const unsupported = error?.code === -32601;
            if (unsupported && kind === "session-restart") restartRequested = false;
            if (unsupported) unavailableWorkflowActions.add(kind);
            console.error("[copilot-projects] native session action failed:", error);
            if (publishTerminalReceipt(
                context, unsupported ? "rejected" : "indeterminate",
                unsupported ? "unsupported-runtime" : "rpc-indeterminate"
            )) removeCapturedHandoff(path, encoded, context);
        } finally {
            clearTimeout(timeout);
            activeOperationKeys.delete(key);
        }
    }

    function observeWorkflowEvent(event) {
        const root = !event.agentId;
        if (root && event.type === "user.message" && classifyUserMessage(event)) {
            workflowLiveTurnId = event.id;
            liveMessageStreams.clear();
            refreshPendingMessages();
        } else if (root && event.type === "user.message" && isRemoteCommandMessage(event)) {
            // A typed request's turn ends at a remote command, so its reply is not that turn's.
            workflowLiveTurnId = null;
        }
        if (root && event.type === "tool.execution_complete"
                && askUserAnswer(event.data) !== null) {
            workflowLiveTurnId = ANSWER_TRANSCRIPT_TURN_PREFIX + event.id;
        }
        if (root && event.type === "pending_messages.modified") {
            refreshPendingMessages();
        }
        if (root && ["assistant.message_delta", "assistant.message"].includes(event.type)
                && typeof event.data.messageId === "string") {
            const id = boundedMetadataText(event.data.messageId);
            // The open turn is this request's own once the transcript has read the
            // request's start. With no journal it reads live events at once. While a
            // journal is lost it reads no start from before the loss, so text that
            // arrives then is shown in the open turn. Text kept before the loss is
            // shown only with its message's next piece.
            const startRead = liveRequestStartId === null || !durableTranscriptAuthoritative;
            const turnId = workflowLiveTurnId || (startRead ? pendingTranscriptTurn?.id : null);
            // Text that has no turn yet is kept, unshown, so that a message still
            // streaming when its turn is known is shown whole, with its next piece.
            const previous = liveMessageStreams.get(id);
            const content = event.type === "assistant.message"
                ? event.data.content
                : (previous?.content || "") + (event.data.deltaContent || "");
            liveMessageStreams.set(id, {
                id, turnId, content: boundedText(content),
                timestamp: normalizedTimestamp(event.timestamp),
            });
            while (liveMessageStreams.size > 8) {
                liveMessageStreams.delete(liveMessageStreams.keys().next().value);
            }
            if (turnId) {
                if (event.type === "assistant.message_delta") {
                    if (!transcriptDeltaPublishTimer) {
                        transcriptDeltaPublishTimer = setTimeout(() => {
                            transcriptDeltaPublishTimer = null;
                            publishTranscript();
                        }, 2_000);
                    }
                } else {
                    schedulePublishTranscript();
                }
            }
        }
        if (root && event.type === "session.usage_info") {
            const { currentTokens, tokenLimit } = event.data;
            workflowContext = Number.isSafeInteger(currentTokens) && currentTokens >= 0
                && Number.isSafeInteger(tokenLimit) && tokenLimit > 0
                ? { currentTokens, tokenLimit } : null;
            publish();
        }
        if (event.type === "session_limits_exhausted.requested") {
            const { requestId, maxAiCredits, usedAiCredits } = event.data;
            if (typeof requestId === "string" && requestId.length > 0 && requestId.length <= 200
                    && finiteNonnegative(maxAiCredits) && finiteNonnegative(usedAiCredits)) {
                pendingBudgetIds.add(requestId);
                if (root) pendingBudgetRequest = { requestId, maxAiCredits, usedAiCredits };
                publish();
            }
        }
        if (event.type === "session_limits_exhausted.completed") {
            pendingBudgetIds.delete(event.data.requestId);
            if (pendingBudgetRequest?.requestId === event.data.requestId) pendingBudgetRequest = null;
            publish();
            refreshWorkflow(true);
        }
        if (root && ["session.usage_checkpoint", "session.session_limits_changed", "commands.changed"].includes(event.type)) {
            refreshWorkflow(true);
        }
        if (root && event.type === "session.idle") {
            pendingBudgetIds.clear();
            pendingBudgetRequest = null;
            workflowLiveTurnId = null;
            refreshPendingMessages();
            refreshWorkflow(true);
        }
        if (root && event.type === "session.autopilot_stopped") workflowLiveTurnId = null;
    }

    function isCoordinatorWorking() {
        return runtimeIdleAtMilliseconds === null
            && (foregroundTurnActive || currentTurnKind === "scheduled");
    }

    function currentActivityText() {
        if (isCoordinatorWorking()) return currentIntent;
        if (activeSubagents.size === 0) return null;
        for (const agent of activeSubagents.values()) {
            const description = boundedMetadataText(agent.description).replace(/\s+/g, " ").trim();
            const name = boundedMetadataText(agent.name).replace(/\s+/g, " ").trim();
            const text = description || (name !== "Background agent" ? name : "");
            if (!text) continue;
            const suffix = activeSubagents.size > 1 ? ` (+${activeSubagents.size - 1} more)` : "";
            return truncatedText(text, MAX_TRANSCRIPT_METADATA_TEXT - suffix.length) + suffix;
        }
        return "Waiting for background agents";
    }

    function publish(error) {
        if (!ownsSharedFiles()) return false;
        if (isTerminalDisconnect(error)) {
            terminalDisconnectError = String(error);
        }
        const reportedError = error ? String(error) : terminalDisconnectError;
        const lastTurnError = latestTranscriptError();
        const snapshot = {
            schemaVersion: 1,
            updatedAt: new Date().toISOString(),
            foregroundTurnActive,
            currentIntent: currentActivityText(),
            foregroundTransitionAt,
            runtimeActivity,
            sessionIdleAtMilliseconds,
            scheduledTurnActive,
            activeSubagents: [...activeSubagents.values()],
            schedules,
            idleGeneration,
            lastIdleAborted,
            lastIdleTurnKind,
            trackedUserInputs: [...pendingUserInputs.values()],
            trackedElicitations: durableAskUser
                ? [...pendingElicitations.values(), durableAskUser]
                : [...pendingElicitations.values()],
            // Always present (including []) so the host can distinguish this
            // extension from an older build that cannot validate prompts.
            pendingPermissionRequestIds: [...pendingPermissionRequests],
            ...(currentModel ? { model: currentModel } : {}),
            ...(currentMode && !terminalDisconnectError ? { mode: currentMode } : {}),
            ...(availableModels && !restartRequested ? { availableModels } : {}),
            copilotSessionId,
            conversationEpoch,
            operationReceiptVersion: OPERATION_RECEIPT_VERSION,
            operationReceipts: operationReceiptSnapshot(),
            workflow: workflowSnapshot(),
            ...(startingPrompt ? { startingPrompt } : {}),
            ...(pullRequestKeys.length > 0
                ? { pullRequestKeys: [PULL_REQUEST_KEYS_POLICY_TOKEN, ...pullRequestKeys] }
                : {}),
            ...(lastTurnError ? { lastTurnError } : {}),
            ...(reportedError ? { error: reportedError } : {}),
        };
        const temporaryPath = `${snapshotPath}.${process.pid}.tmp`;
        try {
            // Mode 0600 because the snapshot now carries question text.
            writeFileSync(temporaryPath, JSON.stringify(snapshot), { mode: 0o600 });
            renameSync(temporaryPath, snapshotPath);
            clearTimeout(heartbeatTimer);
            return true;
        } catch {
            removeFile(temporaryPath);
            return false;
        }
    }

    function userInputByteLength(value) {
        return typeof value === "string" ? Buffer.byteLength(value) : Infinity;
    }

    // A question's text over its limit is listed with the end of it, under a
    // first line that says its start is left out. The end, because the form
    // this was seen with asked its question below a draft, 17,560 bytes in
    // all: dropped for its text, it had no card and no notification, and its
    // session did not show as waiting. The cut is never inside a character,
    // and is at the start of a line where one starts near it.
    const QUESTION_START_LEFT_OUT =
        "(The start of this message is left out here. See the session for all of it.)\n\n";
    const QUESTION_LINE_START_WITHIN_BYTES = 1_024;

    function questionTextWithinLimit(text, maximumBytes) {
        const bytes = Buffer.from(text);
        if (bytes.length <= maximumBytes) return text;
        let start = bytes.length - maximumBytes + Buffer.byteLength(QUESTION_START_LEFT_OUT);
        // A byte 10xxxxxx continues a character.
        while ((bytes[start] & 0xC0) === 0x80) start += 1;
        // From the byte before the cut, so that a cut where a line starts stays there.
        const lineEnd = bytes.indexOf(0x0A, start - 1);
        if (lineEnd !== -1 && lineEnd - start < QUESTION_LINE_START_WITHIN_BYTES) {
            start = lineEnd + 1;
        }
        return QUESTION_START_LEFT_OUT + bytes.toString("utf8", start);
    }

    // Build a bounded question record, or return null to reject remote exposure
    // entirely. Only the question's text is ever shortened, never a selectable
    // choice, so the terminal fallback and an answer stay exact.
    function userInputEntry(event) {
        const data = event?.data;
        if (!data || typeof data !== "object") return null;
        const requestId = data.requestId;
        if (typeof requestId !== "string" || !requestId
                || requestId.length > 200) return null;
        if (requestId.startsWith(DURABLE_ASK_USER_PREFIX)) return null;
        if (typeof data.question !== "string") return null;
        const question = questionTextWithinLimit(data.question, MAX_USER_INPUT_QUESTION_BYTES);
        let totalBytes = userInputByteLength(question);
        const choices = [];
        if (data.choices != null) {
            if (!Array.isArray(data.choices)) return null;
            if (data.choices.length > MAX_USER_INPUT_CHOICES) return null;
            for (const choice of data.choices) {
                if (typeof choice !== "string") return null;
                const bytes = userInputByteLength(choice);
                if (bytes > MAX_USER_INPUT_CHOICE_BYTES) return null;
                totalBytes += bytes;
                if (totalBytes > MAX_USER_INPUT_TOTAL_BYTES) return null;
                choices.push(choice);
            }
        }
        const agentId = typeof event.agentId === "string" && event.agentId
            ? boundedMetadataText(event.agentId)
            : null;
        return {
            requestId,
            question,
            choices,
            allowFreeform: data.allowFreeform !== false,
            requestedAt: normalizedTimestamp(event.timestamp),
            agentId,
        };
    }

    function boundPendingUserInputs() {
        while (pendingUserInputs.size > MAX_USER_INPUTS) {
            pendingUserInputs.delete(pendingUserInputs.keys().next().value);
        }
    }

    // Answer a pending question from the host-written response file. Invalid
    // or stale responses only remove the file; validation failures publish a
    // rejected receipt. Preflight failures and indeterminate RPC outcomes
    // retain the pending question. Explicit boolean RPC results or
    // completion events retire it: success:false means the ID is no longer
    // pending, while the losing answer's receipt remains rejected.
    function processUserInputResponse() {
        return runHandoff(userInputResponsePath, "answer-user-input", (response) => {
            const { requestId, answer, wasFreeform } = response;
            const pending = pendingUserInputs.get(requestId);
            const valid = pending
                && typeof answer === "string"
                && userInputByteLength(answer) <= MAX_USER_INPUT_ANSWER_BYTES
                && typeof wasFreeform === "boolean"
                && (wasFreeform ? pending.allowFreeform : pending.choices.includes(answer));
            if (!valid) return { errorCode: "invalid-request" };
            return {
                current: () => pendingUserInputs.get(requestId) === pending,
                invoke: () => session.rpc.ui.handlePendingUserInput({
                    requestId,
                    response: { answer, wasFreeform },
                }),
                complete: (result) => completeQuestionAnswer(pendingUserInputs, requestId, result),
            };
        });
    }

    // Build a bounded elicitation record or return null to reject remote
    // exposure (the terminal keeps handling it). The requestedSchema is passed
    // through verbatim within a byte budget so the client renders exactly what
    // the agent asked, plus the reserved `x-copilot-projects-property-order`
    // key (see withElicitationPropertyOrder); oversized/complex schemas fall
    // back to the terminal.
    function jsonDepth(value, limit = MAX_ELICITATION_SCHEMA_DEPTH + 1) {
        if (limit <= 0) return Infinity;
        if (Array.isArray(value)) {
            let max = 0;
            for (const item of value) {
                max = Math.max(max, jsonDepth(item, limit - 1));
                if (max === Infinity) return Infinity;
            }
            return max + 1;
        }
        if (value && typeof value === "object") {
            let max = 0;
            for (const key of Object.keys(value)) {
                max = Math.max(max, jsonDepth(value[key], limit - 1));
                if (max === Infinity) return Infinity;
            }
            return max + 1;
        }
        return 0;
    }

    // The host decodes the schema into an unordered Swift dictionary, so record
    // the agent's property order for the remote forms. The key is reserved:
    // any value the agent supplied under it is replaced, or dropped when the
    // schema has no usable `properties` to order.
    function withElicitationPropertyOrder(schema) {
        if (Array.isArray(schema)) return schema;
        const {
            [ELICITATION_PROPERTY_ORDER_KEY]: _agentSupplied,
            ...published
        } = schema;
        const properties = schema.properties;
        if (properties && typeof properties === "object"
                && !Array.isArray(properties)) {
            published[ELICITATION_PROPERTY_ORDER_KEY] = Object.keys(properties);
        }
        return published;
    }

    function elicitationEntry(event) {
        const data = event?.data;
        if (!data || typeof data !== "object") return null;
        const requestId = data.requestId;
        if (typeof requestId !== "string" || !requestId
                || requestId.length > 200) return null;
        if (requestId.startsWith(DURABLE_ASK_USER_PREFIX)) return null;
        if (typeof data.message !== "string") return null;
        const message = questionTextWithinLimit(data.message, MAX_ELICITATION_MESSAGE_BYTES);
        const mode = typeof data.mode === "string" ? data.mode : null;
        if (mode === "terminal-default") return null;
        let url = null;
        if (data.url != null) {
            if (typeof data.url !== "string") return null;
            if (userInputByteLength(data.url) > MAX_ELICITATION_URL_BYTES) return null;
            url = data.url;
        }
        let schema = null;
        if (data.requestedSchema != null) {
            if (typeof data.requestedSchema !== "object") return null;
            let serialized;
            try {
                serialized = JSON.stringify(data.requestedSchema);
            } catch {
                return null;
            }
            if (Buffer.byteLength(serialized) > MAX_ELICITATION_SCHEMA_BYTES) return null;
            // Reject pathologically nested schemas: they can pass the byte
            // budget yet exceed the host JSON decoder's nesting limit, which
            // would fail the whole heartbeat decode and drop every pending
            // question. The remote form only renders a flat schema anyway.
            if (jsonDepth(data.requestedSchema) > MAX_ELICITATION_SCHEMA_DEPTH) return null;
            if (Object.prototype.hasOwnProperty.call(
                data.requestedSchema,
                "x-copilot-projects-terminal-default"
            )) return null;
            schema = withElicitationPropertyOrder(data.requestedSchema);
            if (Buffer.byteLength(JSON.stringify(schema))
                    > MAX_ELICITATION_SCHEMA_BYTES) return null;
        }
        // A form-mode elicitation with neither a schema nor a url isn't
        // remotely answerable; leave it to the terminal.
        if (!schema && !url) return null;
        const agentId = typeof event.agentId === "string" && event.agentId
            ? boundedMetadataText(event.agentId)
            : null;
        return {
            requestId,
            message,
            mode,
            url,
            schema,
            elicitationSource: typeof data.elicitationSource === "string"
                ? boundedMetadataText(data.elicitationSource)
                : null,
            toolCallId: typeof data.toolCallId === "string"
                ? boundedMetadataText(data.toolCallId)
                : null,
            requestedAt: normalizedTimestamp(event.timestamp),
            agentId,
        };
    }

    function boundPendingElicitations() {
        while (pendingElicitations.size > MAX_ELICITATIONS) {
            pendingElicitations.delete(pendingElicitations.keys().next().value);
        }
    }

    function suppressRecoveredDurableQuestion(toolCallId) {
        if (typeof toolCallId !== "string" || !toolCallId
                || toolCallId.length > 200) return;
        recoveredQuestionToolCallIds.add(toolCallId);
        while (recoveredQuestionToolCallIds.size > MAX_QUESTION_COMPLETIONS) {
            recoveredQuestionToolCallIds.delete(recoveredQuestionToolCallIds.values().next().value);
        }
        const requestId = DURABLE_ASK_USER_PREFIX + toolCallId;
        if (durableAskUser?.requestId === requestId) durableAskUser = null;
        if (durableAskUserScan?.requestId === requestId) durableAskUserScan = null;
    }

    function noteQuestionCompleted(requestId) {
        pendingQuestionRequestIds.delete(requestId);
        questionEventStream?.inputs.delete(requestId);
        questionEventStream?.elicitations.delete(requestId);
        // Runtime request IDs are unique; a delayed notification must not reopen an answered form.
        completedQuestionRequests.delete(requestId);
        completedQuestionRequests.add(requestId);
        while (completedQuestionRequests.size > MAX_QUESTION_COMPLETIONS) {
            completedQuestionRequests.delete(completedQuestionRequests.values().next().value);
        }
    }

    function applyQuestionEvent(event, recovered = false) {
        const requestId = event?.data?.requestId;
        if (!QUESTION_EVENT_TYPES.includes(event?.type)
                || typeof requestId !== "string" || !requestId
                || requestId.length > 200 || requestId.startsWith(DURABLE_ASK_USER_PREFIX)) return false;
        const elicitation = event.type.startsWith("elicitation.");
        const pending = elicitation ? pendingElicitations : pendingUserInputs;
        if (event.type.endsWith(".completed")) {
            noteQuestionCompleted(requestId);
            const entry = pending.get(requestId);
            const cleared = (!recovered || entry) ? observeLiveRootQuestion(event) : false;
            if (entry) pending.delete(requestId);
            return Boolean(entry) || cleared;
        }
        if (completedQuestionRequests.has(requestId)) return false;
        pendingQuestionRequestIds.add(requestId);
        const entry = elicitation ? elicitationEntry(event) : userInputEntry(event);
        const maximum = elicitation ? MAX_ELICITATIONS : MAX_USER_INPUTS;
        if (recovered) {
            if (!entry) return false;
            if (!pending.has(requestId) && pending.size >= maximum) {
                const oldest = [...pending.values()].reduce((oldest, item) =>
                    item.requestedAt < oldest.requestedAt ? item : oldest
                );
                if (entry.requestedAt <= oldest.requestedAt) return false;
                pending.delete(oldest.requestId);
            }
        }
        const cleared = observeLiveRootQuestion(event);
        if (!entry) return cleared;
        if (recovered && !entry.agentId) suppressRecoveredDurableQuestion(event.data.toolCallId);
        if (pending.has(requestId)) return cleared;
        pending.set(requestId, entry);
        if (elicitation) boundPendingElicitations();
        else boundPendingUserInputs();
        return true;
    }

    async function reconcileQuestionEvents() {
        if (shuttingDown) return;
        const generation = conversationGeneration;
        const stream = questionEventStream ??= {
            sessionId: copilotSessionId,
            cursor: undefined,
            startCursor: undefined,
            inputsOverflowed: false,
            elicitationsOverflowed: false,
            inputs: new Map(),
            elicitations: new Map(),
            completed: new Map(),
            inFlight: false,
            caughtUp: false,
            unsupported: false,
            error: null,
        };
        if (stream.inFlight || stream.unsupported) return;
        stream.inFlight = true;
        stream.caughtUp = false;
        const current = () => !shuttingDown && questionEventStream === stream
            && generation === conversationGeneration && stream.sessionId === copilotSessionId;
        const report = (message) => {
            if (current() && stream.error !== message) {
                stream.error = message;
                console.error("[copilot-projects] question event recovery:", message);
            }
        };
        let timeout = null;
        try {
            if (!ownsSharedFiles()) return;
            if (typeof session.connection?.sendRequest !== "function") {
                throw Object.assign(new Error("question event API unavailable"), { code: -32601 });
            }
            const startedAt = Date.now();
            for (let page = 0; page < MAX_QUESTION_EVENT_PAGES; page++) {
                timeout = setTimeout(
                    () => report("event read is slow; keeping the existing questions while it finishes"),
                    PENDING_QUESTIONS_TIMEOUT_MS
                );
                // Keep the single-flight guard until the RPC settles, even when it is slow.
                const result = await session.connection.sendRequest("session.eventLog.read", {
                    sessionId: stream.sessionId,
                    ...(stream.cursor === undefined ? {} : { cursor: stream.cursor }),
                    types: [...QUESTION_EVENT_TYPES, ...REQUEST_END_EVENT_TYPES],
                    agentScope: "all",
                    direction: "forward",
                    includeEphemeral: true,
                    max: QUESTION_EVENT_PAGE_SIZE,
                    waitMs: 0,
                });
                clearTimeout(timeout);
                timeout = null;
                if (!current()) return;
                if (!Array.isArray(result?.events) || result.events.length > QUESTION_EVENT_PAGE_SIZE
                        || typeof result.cursor !== "string" || !result.cursor
                        || typeof result.hasMore !== "boolean"
                        || !["ok", "expired"].includes(result.cursorStatus)) {
                    throw new Error("invalid question event page");
                }
                if (result.cursorStatus === "expired") {
                    stream.cursor = undefined;
                    stream.startCursor = undefined;
                    stream.inputsOverflowed = false;
                    stream.elicitationsOverflowed = false;
                    stream.inputs.clear();
                    stream.elicitations.clear();
                    stream.completed.clear();
                    report("cursor expired; restarting retained question history");
                    return;
                }
                if (result.hasMore && result.cursor === stream.cursor) {
                    throw new Error("question event cursor did not advance");
                }
                // Stage the whole catch-up before publishing: a later page may complete a request.
                for (const event of result.events) {
                    stageRequestEnd(event);
                    const requestId = event?.data?.requestId;
                    if (!QUESTION_EVENT_TYPES.includes(event?.type)
                            || typeof requestId !== "string" || !requestId || requestId.length > 200
                            || !Number.isFinite(Date.parse(event.timestamp))) continue;
                    if (event.type.endsWith(".completed")) {
                        noteQuestionCompleted(requestId);
                        stream.completed.set(requestId, event);
                        while (stream.completed.size > MAX_QUESTION_COMPLETIONS) {
                            stream.completed.delete(stream.completed.keys().next().value);
                        }
                    } else if (!stream.completed.has(requestId) && !completedQuestionRequests.has(requestId)) {
                        if (!requestId.startsWith(DURABLE_ASK_USER_PREFIX)) pendingQuestionRequestIds.add(requestId);
                        const entry = event.type === "elicitation.requested"
                            ? elicitationEntry(event) : userInputEntry(event);
                        if (!entry) continue;
                        const pending = event.type === "elicitation.requested" ? stream.elicitations : stream.inputs;
                        const maximum = event.type === "elicitation.requested" ? MAX_ELICITATIONS : MAX_USER_INPUTS;
                        if (!pending.has(requestId)) pending.set(requestId, event);
                        while (pending.size > maximum) {
                            if (pending === stream.inputs) stream.inputsOverflowed = true;
                            else stream.elicitationsOverflowed = true;
                            pending.delete(pending.keys().next().value);
                        }
                    }
                }
                stream.cursor = result.cursor;
                if (!result.hasMore && (
                    (stream.inputsOverflowed && stream.inputs.size < MAX_USER_INPUTS)
                    || (stream.elicitationsOverflowed && stream.elicitations.size < MAX_ELICITATIONS)
                )) {
                    // Completions freed capped slots; reselect with their tombstones before publishing.
                    stream.cursor = stream.startCursor;
                    stream.inputsOverflowed = false;
                    stream.elicitationsOverflowed = false;
                    stream.inputs.clear();
                    stream.elicitations.clear();
                } else if (!result.hasMore) {
                    let changed = false;
                    for (const event of stream.completed.values()) {
                        changed = applyQuestionEvent(event, true) || changed;
                    }
                    for (const event of [...stream.inputs.values(), ...stream.elicitations.values()]) {
                        changed = applyQuestionEvent(event, true) || changed;
                    }
                    stream.inputs.clear();
                    stream.elicitations.clear();
                    stream.completed.clear();
                    stream.startCursor = stream.cursor;
                    stream.inputsOverflowed = false;
                    stream.elicitationsOverflowed = false;
                    stream.error = null;
                    stream.caughtUp = true;
                    if (changed) publish();
                    return;
                }
                if (Date.now() - startedAt >= PENDING_QUESTIONS_TIMEOUT_MS) return;
            }
        } catch (error) {
            if (!current()) return;
            stream.unsupported = error?.code === -32601;
            report(stream.unsupported ? "event API unavailable; keeping terminal fallback" : String(error));
        } finally {
            clearTimeout(timeout);
            stream.inFlight = false;
        }
    }

    function clearDurableAskUser() {
        const changed = durableAskUser !== null
            || durableAskUserScan !== null;
        durableAskUser = null;
        durableAskUserScan = null;
        return changed;
    }

    function observeLiveRootQuestion(event) {
        if (event.agentId) return false;
        const observedAt = normalizedTimestamp(event.timestamp);
        if (!lastLiveQuestionAt || observedAt > lastLiveQuestionAt) {
            lastLiveQuestionAt = observedAt;
        }
        let changed = false;
        if (durableAskUser?.requestedAt <= observedAt) {
            durableAskUser = null;
            changed = true;
        }
        if (durableAskUserScan?.requestedAt <= observedAt) {
            durableAskUserScan = null;
            changed = true;
        }
        return changed;
    }

    function durableAskUserMessage(event) {
        const data = event.data;
        if (!data || typeof data !== "object"
                || data.toolName !== "ask_user"
                || data.parentToolCallId != null) {
            return null;
        }
        const message = data.arguments?.message;
        return typeof message === "string" ? message : null;
    }

    function durableAskUserBooleanSchema(event) {
        const schema = event.data?.arguments?.requestedSchema;
        if (!schema || typeof schema !== "object" || Array.isArray(schema)) {
            return null;
        }
        if (Object.keys(schema).some((key) => key !== "properties")) {
            return null;
        }
        const properties = schema.properties;
        if (!properties || typeof properties !== "object"
                || Array.isArray(properties)
                || Object.keys(properties).length !== 1) {
            return null;
        }
        const field = properties[Object.keys(properties)[0]];
        if (!field || typeof field !== "object" || Array.isArray(field)
                || field.type !== "boolean"
                || Object.keys(field).some((key) =>
                    !["type", "title", "description", "default"].includes(key))
                || (field.title != null && typeof field.title !== "string")
                || (field.description != null
                    && typeof field.description !== "string")
                || typeof field.default !== "boolean") {
            return null;
        }
        const publishedSchema = {
            ...schema,
            "x-copilot-projects-terminal-default": true,
        };
        let serialized;
        try {
            serialized = JSON.stringify(publishedSchema);
        } catch {
            return null;
        }
        if (Buffer.byteLength(serialized) > MAX_ELICITATION_SCHEMA_BYTES) {
            return null;
        }
        return publishedSchema;
    }

    function durableAskUserEntry(event) {
        const message = durableAskUserMessage(event);
        const toolCallId = event.data?.toolCallId;
        if (message === null
                || typeof toolCallId !== "string" || !toolCallId
                || toolCallId.length > 200
                || recoveredQuestionToolCallIds.has(toolCallId)) {
            return null;
        }
        const requestedAt = normalizedTimestamp(event.timestamp);
        if (lastLiveQuestionAt && requestedAt <= lastLiveQuestionAt) {
            return null;
        }
        const listed = questionTextWithinLimit(message, MAX_ELICITATION_MESSAGE_BYTES);
        // The app sends the terminal's default only while the terminal shows
        // the listed message, and it never shows a shortened one's first line.
        const schema = listed === message ? durableAskUserBooleanSchema(event) : null;
        return {
            requestId: DURABLE_ASK_USER_PREFIX + toolCallId,
            message: listed,
            mode: schema ? "terminal-default" : "terminal",
            ...(schema ? { schema } : {}),
            elicitationSource: "durable-ask-user",
            requestedAt,
        };
    }

    function durableHookMayFollowAskUser(event) {
        const type = event.data?.hookType;
        return (event.type === "hook.start" || event.type === "hook.end")
            && (type === "preToolUse" || type === "notification");
    }

    // A root `ask_user` blocks the terminal. When its gated SDK event is
    // missing, expose one read-only terminal card only while the ask start
    // remains the last significant root event in durable history.
    function applyDurableAskUserEvent(event) {
        if (event.agentId) return;
        if (durableAskUserScan
                && (durableHookMayFollowAskUser(event)
                    || (event.type === "session.resume"
                        && !isInterruptingLifecycleBoundary(event)))) {
            return;
        }
        durableAskUserScan = event.type === "tool.execution_start"
            ? durableAskUserEntry(event)
            : null;
    }

    // Answer a pending elicitation from the host-written response file. Mirrors
    // processUserInputResponse: owner-only, validates against the pending record,
    // and retains the card on preflight/indeterminate failures. Explicit
    // success:false retires the no-longer-pending request with a rejected receipt.
    function processElicitationResponse() {
        return runHandoff(elicitationResponsePath, "answer-elicitation", (response) => {
            const { requestId, action } = response;
            const pending = pendingElicitations.get(requestId);
            let valid = Boolean(pending)
                && (action === "accept" || action === "decline" || action === "cancel");
            const result = { action };
            if (valid && action === "accept") {
                if (pending.mode === "url" || typeof pending.url === "string") {
                    if (response.content != null) valid = false;
                } else {
                    const content = response.content;
                    if (!content || typeof content !== "object" || Array.isArray(content)) {
                        valid = false;
                    }
                    let serialized;
                    try {
                        serialized = JSON.stringify(content);
                    } catch {
                        valid = false;
                    }
                    if (valid && Buffer.byteLength(serialized) > MAX_ELICITATION_CONTENT_BYTES) {
                        valid = false;
                    }
                    if (valid) result.content = content;
                }
            } else if (valid && response.content != null) {
                valid = false;
            }
            if (!valid) return { errorCode: "invalid-request" };
            return {
                current: () => pendingElicitations.get(requestId) === pending,
                invoke: () => session.rpc.ui.handlePendingElicitation({ requestId, result }),
                complete: (rpcResult) => completeQuestionAnswer(pendingElicitations, requestId, rpcResult),
            };
        });
    }

    function trimTranscriptTurns(maximumTurns = MAX_TRANSCRIPT_TURNS) {
        // Keep the transcript bounded. Drop the oldest disposable turn
        // first; if only foreground conversation, failures, and the resume
        // marker remain, sacrifice the oldest of those so the restart
        // boundary is visible.
        while (transcriptTurns.length > maximumTurns) {
            let index = transcriptTurns.findIndex(isDisposableTranscriptTurn);
            if (index === -1) {
                index = transcriptTurns.findIndex(
                    (turn) => turn.id !== latestResumeTranscriptTurnId
                );
            }
            if (index === -1) index = 0;
            rememberDroppedTurns(transcriptTurns.splice(index, 1));
        }
    }

    // Only count-cap evictions are remembered: a superseded resume marker is
    // not conversation, and the byte budget drops turns precisely because the
    // snapshot has no room for them. A resume marker the count cap evicts
    // (any but the latest can be) is skipped too, so a stale one is never
    // served beside the current one. Bounded by count and serialized size,
    // oldest out first; a turn too large to ever fit is skipped rather than
    // flushing the smaller turns already kept.
    function rememberDroppedTurns(turns) {
        for (const turn of turns) {
            if (typeof turn?.id === "string"
                    && turn.id.startsWith(RESUME_TRANSCRIPT_TURN_PREFIX)) {
                continue;
            }
            let bytes;
            try {
                bytes = encodedTranscriptTurn(turn).bytes;
            } catch {
                continue;
            }
            if (bytes > MAX_RECENTLY_DROPPED_BYTES) continue;
            recentlyDroppedTurns.push({ turn, bytes });
            recentlyDroppedTurnBytes += bytes;
        }
        while (recentlyDroppedTurns.length > MAX_RECENTLY_DROPPED_TURNS
                || recentlyDroppedTurnBytes > MAX_RECENTLY_DROPPED_BYTES) {
            recentlyDroppedTurnBytes -= recentlyDroppedTurns.shift().bytes;
        }
    }

    function clearRecentlyDroppedTurns() {
        recentlyDroppedTurns.length = 0;
        recentlyDroppedTurnBytes = 0;
    }

    // Scheduled and automated turns go first when the transcript must
    // shrink, except the latest resume marker and failed requests, which are
    // kept like human conversation so a failure stays visible.
    function isDisposableTranscriptTurn(turn) {
        return turn.kind !== "foreground"
            && !turn.error
            && turn.id !== latestResumeTranscriptTurnId;
    }

    function serializedPendingTurn() {
        const turn = pendingTranscriptTurn;
        if (!turn) return null;
        if (!turn.userContent
                && turn.assistantMessages.length === 0
                && !(turn.reasoningSteps?.length > 0)
                && turn.tools.length === 0
                && !turn.error) return null;
        const assistantMessages = turn.assistantMessages.slice();
        for (const stream of liveMessageStreams.values()) {
            if (stream.turnId === turn.id && stream.content.trim().length > 0
                    && !assistantMessages.some((message) => message.id === stream.id)
                    && assistantMessages.length < MAX_TRANSCRIPT_ASSISTANT_MESSAGES) {
                assistantMessages.push({ id: stream.id, timestamp: stream.timestamp, content: stream.content });
            }
        }
        return {
            id: turn.id,
            startedAt: turn.startedAt,
            endedAt: null,
            kind: turn.kind,
            userContent: turn.userContent,
            assistantMessages,
            tools: turn.tools,
            isAborted: false,
            ...(turn.reasoningSteps?.length > 0 ? { reasoningSteps: turn.reasoningSteps.slice() } : {}),
            ...(turn.error ? { error: turn.error } : {}),
        };
    }

    // Serializes the transcript within the byte budget while protecting the
    // human conversation. The budget covers both files together. Reduction
    // order sacrifices the least valuable
    // content first: whole non-foreground turns, then non-foreground payload
    // (including an in-progress scheduled/automated turn), then whole
    // foreground turns, then foreground payload — never the in-progress
    // turn as a whole. Whole-turn drops mutate transcriptTurns and payload
    // shedding mutates the shared turn objects, so repeated publishes don't
    // redo the work.
    //
    // Reduction is driven by exact encoded-byte accounting instead of
    // re-encoding the whole document after every removal. A transcript that
    // has to shed hundreds of messages used to cost hundreds of full
    // `JSON.stringify` passes over a multi-megabyte document (gigabytes of
    // throwaway string churn for a single publish). Here every item is
    // measured once — `JSON.stringify` of the item itself, counted in UTF-8
    // bytes exactly as the enclosing document counts it, escaping and lone
    // surrogates included — and each removal subtracts that item's bytes
    // plus the separating comma it takes with it, so the running total
    // tracks the final encoding byte for byte.
    //
    // Returns the sealed file up to its volatile tail (`sealedBody`), the
    // in-progress turn's encoding (`pendingJson`, or null), and the exact
    // UTF-8 size of both files once written (`bytes`).
    function encodedTranscriptWithinBudget(pending, droppedTurns = []) {
        // `droppedTurns` holds `{ turn, bytes }` entries, oldest first. Their
        // sizes come from the encoding cache rather than `bytes`, so the room
        // they need is exact.
        //
        // `n` array members carry `n - 1` separating commas.
        const separators = (count) => (count > 0 ? count - 1 : 0);
        const sum = (values) => values.reduce((carry, value) => carry + value, 0);
        const sectionBytes = (count, memberBytes) => (count === 0
            ? 0
            : DROPPED_TURNS_SECTION_BYTES + memberBytes + count - 1);
        const envelope = transcriptEnvelopeBytes(pending !== null);
        const storedBytes = () => {
            const sizes = transcriptTurns.map((turn) => encodedTranscriptTurn(turn).bytes);
            return sum(sizes) + separators(sizes.length);
        };
        const parts = (pendingJson, dropped, bytes) => {
            const stored = transcriptTurns
                .map((turn) => encodedTranscriptTurn(turn).json)
                .join(",");
            const droppedSection = dropped.length > 0
                ? `,"droppedTurns":[${dropped.map((turn) => encodedTranscriptTurn(turn).json).join(",")}]`
                : "";
            return {
                sealedBody: `${sealedTranscriptHead()}${stored}]${droppedSection}`,
                pendingJson,
                bytes,
            };
        };

        // Overwhelmingly common case: only the in-progress turn is encoded.
        const pendingJson = pending ? encodedTranscriptItem(pending) : null;
        const liveBytes = envelope + storedBytes()
            + (pendingJson === null ? 0 : Buffer.byteLength(pendingJson));
        if (liveBytes <= MAX_TRANSCRIPT_BYTES) {
            // Already-evicted turns only help a client catch up, so they get
            // only the room the live transcript leaves: the newest of them
            // that fit, and none when the live transcript itself is over (the
            // accounting below never sees them).
            const room = MAX_TRANSCRIPT_BYTES - liveBytes;
            let kept = 0;
            let keptBytes = 0;
            while (kept < droppedTurns.length) {
                const { turn } = droppedTurns[droppedTurns.length - 1 - kept];
                const { bytes } = encodedTranscriptTurn(turn);
                if (sectionBytes(kept + 1, keptBytes + bytes) > room) break;
                kept += 1;
                keptBytes += bytes;
            }
            return parts(
                pendingJson,
                droppedTurns.slice(droppedTurns.length - kept).map(({ turn }) => turn),
                liveBytes + sectionBytes(kept, keptBytes)
            );
        }

        const encodedBytes = (value) => Buffer.byteLength(encodedTranscriptItem(value));
        // Measures one turn: the shell it encodes to with all payload
        // arrays empty, plus every member's own encoded size. A turn from a
        // restored snapshot whose payload is not an array is measured
        // verbatim inside the shell and simply has nothing to shed.
        const measure = (turn) => {
            const reasoning = Array.isArray(turn.reasoningSteps)
                ? turn.reasoningSteps
                : null;
            const messages = Array.isArray(turn.assistantMessages)
                ? turn.assistantMessages
                : null;
            const tools = Array.isArray(turn.tools) ? turn.tools : null;
            const shell = { ...turn };
            if (reasoning) shell.reasoningSteps = [];
            if (messages) shell.assistantMessages = [];
            if (tools) shell.tools = [];
            const reasoningBytes = reasoning ? reasoning.map(encodedBytes) : [];
            const messageBytes = messages ? messages.map(encodedBytes) : [];
            const toolBytes = tools ? tools.map(encodedBytes) : [];
            return {
                turn,
                reasoning,
                messages,
                tools,
                reasoningBytes,
                messageBytes,
                toolBytes,
                bytes: Buffer.byteLength(JSON.stringify(shell))
                    + sum(reasoningBytes) + separators(reasoningBytes.length)
                    + sum(messageBytes) + separators(messageBytes.length)
                    + sum(toolBytes) + separators(toolBytes.length),
            };
        };

        const turns = pending ? [...transcriptTurns, pending] : transcriptTurns.slice();
        const entries = turns.map(measure);
        // `turns` mirrors `transcriptTurns` with `pending` appended, so a
        // stored turn shares its index across both arrays. Only the stored
        // turns share the sealed file's array (and its commas); the pending
        // turn is the live file's whole `turn`.
        let storedCount = pending ? turns.length - 1 : turns.length;
        let total = envelope
            + sum(entries.map((entry) => entry.bytes))
            + separators(storedCount);
        const overBudget = () => total > MAX_TRANSCRIPT_BYTES;
        const dropStoredTurn = (index) => {
            total -= entries[index].bytes + (storedCount > 1 ? 1 : 0);
            transcriptTurns.splice(index, 1);
            turns.splice(index, 1);
            entries.splice(index, 1);
            storedCount -= 1;
        };
        const droppableStoredIndex = (predicate) => entries.findIndex(
            (entry, index) => index < storedCount && predicate(entry.turn)
        );
        const shedOldestPayload = (predicate) => {
            for (const entry of entries) {
                if (!predicate(entry.turn)) continue;
                for (const [sizes, items] of [
                    [entry.reasoningBytes, entry.reasoning],
                    [entry.messageBytes, entry.messages],
                    [entry.toolBytes, entry.tools],
                ]) {
                    if (sizes.length === 0) continue;
                    // The comma disappears with the member only while
                    // another member survives beside it.
                    const removed = sizes.shift() + (sizes.length > 0 ? 1 : 0);
                    items.shift();
                    encodedTranscriptTurns.delete(entry.turn);
                    entry.bytes -= removed;
                    total -= removed;
                    return true;
                }
            }
            return false;
        };

        // Phase 1: drop whole non-foreground stored turns (oldest first).
        while (overBudget()) {
            const index = droppableStoredIndex(isDisposableTranscriptTurn);
            if (index === -1) break;
            dropStoredTurn(index);
        }
        // Phase 2: shed payload from any remaining non-foreground turn (i.e. an
        // in-progress scheduled/automated turn) before touching foreground.
        while (overBudget()) {
            if (!shedOldestPayload(isDisposableTranscriptTurn)) break;
        }
        // Phase 3: drop whole foreground stored turns (oldest), never pending,
        // leaving at least one turn for payload shedding below.
        const minStored = pending ? 0 : 1;
        while (overBudget() && storedCount > minStored) {
            const index = droppableStoredIndex(
                (turn) => turn.id !== latestResumeTranscriptTurnId
            );
            if (index === -1) break;
            dropStoredTurn(index);
        }
        // Phase 4: shed payload from the last remaining turn(s).
        while (overBudget()) {
            if (!shedOldestPayload(() => true)) break;
        }

        // Payload shedding left the shed turns' cache entries gone, so this
        // re-encodes only those turns and the pending one.
        const trimmedPendingJson = pending ? encodedTranscriptItem(pending) : null;
        const trimmedBytes = envelope + storedBytes()
            + (trimmedPendingJson === null ? 0 : Buffer.byteLength(trimmedPendingJson));
        // Reject an impossible budget rather than discard protected turns or
        // overwrite the last good snapshot with an oversized document.
        if (trimmedBytes > MAX_TRANSCRIPT_BYTES) {
            throw new RangeError("Transcript exceeds its byte budget after trimming");
        }
        return parts(trimmedPendingJson, [], trimmedBytes);
    }

    // Item encodings exactly as an enclosing array emits them: a member that
    // stringifies to `undefined` is written as `null`.
    function encodedTranscriptItem(value) {
        return JSON.stringify(value) ?? "null";
    }

    // A stored turn's encoding and UTF-8 size, computed once per turn object
    // instead of once per publish.
    function encodedTranscriptTurn(turn) {
        const cacheable = turn !== null && typeof turn === "object";
        let entry = cacheable ? encodedTranscriptTurns.get(turn) : undefined;
        if (!entry) {
            const json = encodedTranscriptItem(turn);
            entry = { json, bytes: Buffer.byteLength(json) };
            if (cacheable) encodedTranscriptTurns.set(turn, entry);
        }
        return entry;
    }

    // The sealed file is `head`, the stored turns, `]`, the optional dropped
    // turns, then `tail`. The volatile fields come last so everything before
    // them identifies the content.
    function sealedTranscriptHead() {
        return `{"schemaVersion":${SEALED_TRANSCRIPT_SCHEMA_VERSION}`
            + `,"copilotSessionId":${JSON.stringify(boundedMetadataText(copilotSessionId))}`
            + `,"ownerPid":${process.pid},"turns":[`;
    }

    function sealedTranscriptTail(updatedAt, revision, previousRevision) {
        return `,"updatedAt":${JSON.stringify(updatedAt)}`
            + `,"revision":${JSON.stringify(revision)}`
            + `,"previousRevision":${JSON.stringify(previousRevision)}}`;
    }

    function liveTranscriptDocument(baseRevision, updatedAt, turnJson) {
        return `{"schemaVersion":${LIVE_TRANSCRIPT_SCHEMA_VERSION}`
            + `,"copilotSessionId":${JSON.stringify(boundedMetadataText(copilotSessionId))}`
            + `,"baseRevision":${JSON.stringify(baseRevision)}`
            + `,"updatedAt":${JSON.stringify(updatedAt)},"turn":${turnJson}}`;
    }

    // Bytes both files spend outside their turns: the sealed file's envelope
    // and closing `]`, plus the live file's envelope when a turn is pending.
    function transcriptEnvelopeBytes(hasPending) {
        const sealed = Buffer.byteLength(sealedTranscriptHead()) + 1
            + Buffer.byteLength(sealedTranscriptTail(
                TRANSCRIPT_TIMESTAMP_SHAPE,
                TRANSCRIPT_REVISION_SHAPE,
                TRANSCRIPT_REVISION_SHAPE
            ));
        if (!hasPending) return sealed;
        return sealed + Buffer.byteLength(liveTranscriptDocument(
            TRANSCRIPT_REVISION_SHAPE,
            TRANSCRIPT_TIMESTAMP_SHAPE,
            ""
        ));
    }

    function writeTranscriptSnapshot(force = false) {
        const pending = serializedPendingTurn();
        trimTranscriptTurns(pending ? MAX_TRANSCRIPT_TURNS - 1 : MAX_TRANSCRIPT_TURNS);
        let encoded;
        try {
            encoded = encodedTranscriptWithinBudget(pending, recentlyDroppedTurns);
        } catch (error) {
            console.error("copilot-projects: could not publish transcript", error);
            return;
        }
        const updatedAt = new Date().toISOString();
        const sealed = publishedSealedTranscript;
        const sealedCurrent = !force && sealed !== null
            && sealed.body === encoded.sealedBody
            && transcriptFileStillPublished(transcriptPath, sealed.signature);
        if (!sealedCurrent) {
            const revision = randomUUID();
            // A new sealed revision orphans the live file until its own
            // rewrite lands. While the same turn is still in progress, name
            // the revision the live file on disk extends, so readers keep
            // showing that turn if the rewrite fails or never happens.
            const live = publishedLiveTranscript;
            const carried = pending !== null && live !== null
                && live.turnId === pending.id
                && transcriptFileStillPublished(liveTranscriptPath, live.signature)
                ? live.baseRevision
                : revision;
            const signature = publishTranscriptFile(
                transcriptPath,
                encoded.sealedBody + sealedTranscriptTail(updatedAt, revision, carried)
            );
            if (signature === null) {
                publishedSealedTranscript = null;
                return;
            }
            publishedSealedTranscript = { body: encoded.sealedBody, signature, revision };
        }
        const revision = publishedSealedTranscript.revision;
        if (encoded.pendingJson === null) {
            if (publishedLiveTranscript !== null || !sealedCurrent) {
                removeFile(liveTranscriptPath);
                publishedLiveTranscript = null;
            }
            return;
        }
        const live = publishedLiveTranscript;
        if (live !== null && live.body === encoded.pendingJson
                && live.baseRevision === revision
                && transcriptFileStillPublished(liveTranscriptPath, live.signature)) {
            return;
        }
        const signature = publishTranscriptFile(
            liveTranscriptPath,
            liveTranscriptDocument(revision, updatedAt, encoded.pendingJson)
        );
        // A failed write leaves the previous live file, and the record of
        // it, in place.
        if (signature !== null) {
            publishedLiveTranscript = {
                body: encoded.pendingJson,
                signature,
                baseRevision: revision,
                turnId: pending.id,
            };
        }
    }

    // Writes `contents` to `path` atomically and returns the new file's
    // signature, taken before the rename so it describes this write even if
    // another process replaces the file right after.
    function publishTranscriptFile(path, contents) {
        const temporaryPath = `${path}.${process.pid}.tmp`;
        try {
            writeFileSync(temporaryPath, contents, { mode: 0o600 });
            const signature = transcriptFileSignature(temporaryPath);
            renameSync(temporaryPath, path);
            return signature;
        } catch (error) {
            console.error("copilot-projects: could not publish transcript", error);
            removeFile(temporaryPath);
            return null;
        }
    }

    function transcriptFileSignature(path) {
        const stats = lstatSync(path, { bigint: true });
        return `${stats.ino}:${stats.size}:${stats.mtimeNs}`;
    }

    // Whether `path` is still the file this process last published there.
    function transcriptFileStillPublished(path, signature) {
        try {
            return transcriptFileSignature(path) === signature;
        } catch {
            return false;
        }
    }

    function publishTranscript(force = false) {
        if (!ownsSharedFiles()) return;
        if (!force && durableTranscriptAuthoritative
                && !durableBaselineComplete) {
            return;
        }
        clearTimeout(transcriptPublishTimer);
        clearTimeout(transcriptDeltaPublishTimer);
        transcriptDeltaPublishTimer = null;
        transcriptPublishTimer = null;
        writeTranscriptSnapshot(force);
    }

    function schedulePublishTranscript() {
        if (transcriptPublishTimer) return;
        transcriptPublishTimer = setTimeout(() => {
            transcriptPublishTimer = null;
            publishTranscript();
        }, TRANSCRIPT_PUBLISH_THROTTLE_MS);
    }

    // A transcript turn spans a whole user request: the visible user message
    // plus every agentic loop iteration (assistant.turn_start/turn_end fire
    // many times per request) until the next visible user message or
    // session.idle. `kind` is "foreground" (typed by a person), "scheduled"
    // (a recurring prompt), or "automated" (assistant activity with no
    // preceding visible message).
    function startTranscriptTurn(event, kind) {
        pendingReasoningSteps = [];
        pendingTranscriptTurn = {
            id: boundedMetadataText(event.id),
            startedAt: normalizedTimestamp(event.timestamp),
            endedAt: null,
            kind,
            userContent: kind === "automated"
                ? ""
                : boundedText(event.data.content),
            assistantMessages: [],
            tools: [],
            isAborted: false,
        };
        if (kind === "foreground"
                && pendingTranscriptTurn.userContent.trim().length > 0) {
            if (startingPrompt === null) {
                startingPrompt = pendingTranscriptTurn.userContent;
            }
            recordPullRequestUrlsFromText(pendingTranscriptTurn.userContent);
        }
    }

    function recordPullRequestUrlsFromText(text) {
        if (typeof text !== "string"
                || text.length === 0
                || pullRequestKeys.length >= 3) {
            return false;
        }
        const matches = [];
        const pattern = /https:\/\/github\.com\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)\/pull\/([1-9][0-9]{0,9})(?![A-Za-z0-9_%-])/gi;
        let match;
        while ((match = pattern.exec(text)) !== null) {
            const [, owner, repo, number] = match;
            if (owner === "." || owner === ".." || repo === "." || repo === "..") {
                continue;
            }
            const key = `${owner.toLowerCase()}/${repo.toLowerCase()}#${Number(number)}`;
            if (!matches.includes(key)) {
                matches.push(key);
                if (matches.length > 3) return false;
            }
        }
        let changed = false;
        for (const key of matches) {
            if (!pullRequestKeys.includes(key)) {
                pullRequestKeys.push(key);
                changed = true;
                if (pullRequestKeys.length >= 3) break;
            }
        }
        return changed;
    }

    function isGhPrCreateCommand(data) {
        if (data?.toolName !== "bash" && data?.toolName !== "powershell") {
            return false;
        }
        const command = data?.arguments?.command;
        if (typeof command !== "string" || command.length === 0) {
            return false;
        }
        let unsafeQuotedExpansion = false;
        const stripped = command
            .replace(data.toolName === "powershell" ? /`\r?\n/g : /\\\r?\n/g, "")
            .replace(/(?:^|\s)#[^\n]*|'([^']*)'|"((?:\\.|[^"\\])*)"/g, (_, s, d) => {
                if (s === undefined && d === undefined) {
                    return " ";
                }
                if (d !== undefined && /[$`]/.test(d)) {
                    unsafeQuotedExpansion = true;
                }
                return /^--dry-run(?:=|$)/.test(s ?? d ?? "") ? "--dry-run" : "__quoted__";
            });
        if (unsafeQuotedExpansion) {
            return false;
        }
        if (/[;|()`\\{}]|<<|\$|[^\s=]__quoted__|__quoted__\S|(?:^|[^&])&(?:$|[^&])|(?:^|&&|\n)\s*&&|&&\s*(?:$|\n)|(?:^|\s)--dry-run\b/.test(stripped)) {
            return false;
        }
        const clauses = stripped.split(/\n|&&/).map((clause) => clause.trim()).filter(Boolean);
        if (clauses.length === 0 || clauses.slice(0, -1).some((clause) => !/^(?:export\s+[A-Za-z_][A-Za-z0-9_]*=\S*(?:\s+[A-Za-z_][A-Za-z0-9_]*=\S*)*|cd\s+\S+)$/.test(clause))) {
            return false;
        }
        return /^(?:(?:env\s+)?(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*)?(?:command\s+)?gh\s+(?:(?:--repo(?:=|\s+)|-R\s*)\S+\s+)*pr\s+create\b/.test(clauses[clauses.length - 1]);
    }

    function recordPullRequestUrlsFromToolResult(data) {
        if (!data || typeof data !== "object" || pullRequestKeys.length >= 3) {
            return false;
        }
        const before = pullRequestKeys.length;
        const result = data.result;
        if (typeof result === "string") {
            recordPullRequestUrlsFromText(result);
        } else if (result && typeof result === "object") {
            if (typeof result.content === "string") {
                recordPullRequestUrlsFromText(result.content);
            }
            for (const list of [result.content, result.contents]) {
                if (!Array.isArray(list)) continue;
                for (const item of list) {
                    if (typeof item === "string") {
                        recordPullRequestUrlsFromText(item);
                    } else if (item && typeof item === "object") {
                        recordPullRequestUrlsFromText(item.text);
                        recordPullRequestUrlsFromText(item.content);
                    }
                }
            }
            if (typeof result.detailedContent === "string") {
                recordPullRequestUrlsFromText(result.detailedContent);
            }
        }
        if (typeof data.content === "string") {
            recordPullRequestUrlsFromText(data.content);
        }
        return pullRequestKeys.length !== before;
    }

    function syncPullRequestKeysFromTranscript() {
        let changed = false;
        for (const turn of transcriptTurns) {
            if (turn?.kind === "foreground" && typeof turn.userContent === "string") {
                changed = recordPullRequestUrlsFromText(turn.userContent) || changed;
            }
        }
        if (pendingTranscriptTurn?.kind === "foreground"
                && typeof pendingTranscriptTurn.userContent === "string") {
            changed = recordPullRequestUrlsFromText(pendingTranscriptTurn.userContent) || changed;
        }
        return changed;
    }

    function syncStartingPromptFromTranscript() {
        if (startingPrompt !== null) return false;
        if (recentlyDroppedTurns.length > 0
                || transcriptTurns.length >= MAX_TRANSCRIPT_TURNS) {
            return false;
        }
        for (const turn of transcriptTurns) {
            if (turn?.kind === "foreground"
                    && typeof turn.userContent === "string"
                    && turn.userContent.trim().length > 0) {
                startingPrompt = turn.userContent;
                return true;
            }
        }
        if (pendingTranscriptTurn?.kind === "foreground"
                && typeof pendingTranscriptTurn.userContent === "string"
                && pendingTranscriptTurn.userContent.trim().length > 0) {
            startingPrompt = pendingTranscriptTurn.userContent;
            return true;
        }
        return false;
    }

    function ensureSyntheticTranscriptTurn(event) {
        if (pendingTranscriptTurn) return;
        startTranscriptTurn(event, "automated");
    }

    function appendTranscriptReasoningStep(event, value) {
        if (typeof value !== "string" || value.trim().length === 0) return;
        ensureSyntheticTranscriptTurn(event);
        const text = boundedText(value.trim());
        const id = boundedMetadataText(event.data?.messageId || event.id);
        const existing = id.length > 0
            ? pendingReasoningSteps.find((step) => step.id === id)
            : undefined;
        if (existing) {
            existing.text = text;
        } else {
            if (pendingReasoningSteps.length >= MAX_TRANSCRIPT_REASONING_STEPS) {
                pendingReasoningSteps.shift();
            }
            pendingReasoningSteps.push({ id, text });
        }
        pendingTranscriptTurn.reasoningSteps = pendingReasoningSteps.map(
            (step) => step.text
        );
    }

    function appendTranscriptAssistantMessage(event, value) {
        if (typeof value !== "string" || value.trim().length === 0) return;
        ensureSyntheticTranscriptTurn(event);
        const content = boundedText(value);
        const id = boundedMetadataText(event.data.messageId || event.id);
        const existing = pendingTranscriptTurn.assistantMessages.find((message) => message.id === id);
        if (existing) {
            existing.content = content;
            return;
        }
        if (pendingTranscriptTurn.assistantMessages.length
                >= MAX_TRANSCRIPT_ASSISTANT_MESSAGES) {
            pendingTranscriptTurn.assistantMessages.shift();
        }
        pendingTranscriptTurn.assistantMessages.push({
            id,
            timestamp: normalizedTimestamp(event.timestamp),
            content,
        });
    }

    function resetPendingTranscriptTurn() {
        pendingTranscriptTurn = null;
        pendingReasoningSteps = [];
        synthesizedTaskCompletionContent = null;
    }

    function finishTranscriptTurn(aborted, endedAt) {
        const turn = pendingTranscriptTurn;
        resetPendingTranscriptTurn();
        if (!turn) return;
        turn.isAborted = aborted === true;
        let end = endedAt ? normalizedTimestamp(endedAt) : turn.startedAt;
        // A boundary event (e.g. a queued live idle) can carry a timestamp
        // earlier than this turn's start; never record a negative duration.
        if (end < turn.startedAt) end = turn.startedAt;
        turn.endedAt = end;
        if (!turn.userContent
                && turn.assistantMessages.length === 0
                && !(turn.reasoningSteps?.length > 0)
                && turn.tools.length === 0
                && !turn.error) return;
        transcriptTurns.push(turn);
        trimTranscriptTurns();
    }

    function appendLatestResumeTurn(event) {
        const prefix = RESUME_TRANSCRIPT_TURN_PREFIX;
        for (let index = transcriptTurns.length - 1; index >= 0; index -= 1) {
            if (transcriptTurns[index].id.startsWith(prefix)) {
                transcriptTurns.splice(index, 1);
            }
        }
        const timestamp = normalizedTimestamp(event.timestamp);
        latestResumeTranscriptTurnId =
            `${prefix}${boundedMetadataText(event.id)}`;
        transcriptTurns.push({
            id: latestResumeTranscriptTurnId,
            startedAt: timestamp,
            endedAt: timestamp,
            kind: "automated",
            userContent: "",
            assistantMessages: [{
                id: boundedMetadataText(event.id),
                timestamp,
                content: "Session resumed. Terminal startup details are available in Terminal.",
            }],
            tools: [],
            isAborted: false,
        });
        trimTranscriptTurns();
    }

    // Classifies a root-level user.message. Genuine human input arrives with
    // no source; recurring prompts use "schedule-*". Every other source
    // (skill context, system reminders) is injected machinery that must not
    // become its own turn — its work folds into the current human turn.
    // NB: parentAgentTaskId is set on real human messages too, so it must not
    // be used to suppress input.
    function classifyUserMessage(event) {
        const source = event.data.source;
        if (source === null || source === undefined) return "foreground";
        if (typeof source === "string" && source.startsWith("schedule-")) {
            return "scheduled";
        }
        return null;
    }

    const TOOL_TITLE_FIELDS = {
        bash: "description", view: "path", edit: "path", create: "path",
        grep: "pattern", glob: "pattern", task: "description",
    };

    function toolTitle(data, cwd = process.cwd()) {
        const field = Object.hasOwn(TOOL_TITLE_FIELDS, data?.toolName)
            ? TOOL_TITLE_FIELDS[data.toolName] : undefined;
        const text = field && typeof data?.arguments?.[field] === "string"
            ? data.arguments[field].trim() : "";
        if (text.length > 0) {
            if (field === "path" && isAbsolute(text)) {
                const rel = relative(cwd, text);
                if (rel !== ".." && !rel.startsWith("../") && !isAbsolute(rel)) return rel || ".";
            }
            return text;
        }
        return data?.toolDescription?.name || data?.toolName || "Tool";
    }

    function boundCompletedPermissionIds() {
        while (completedPermissionRequests.size > 128) {
            completedPermissionRequests.delete(
                completedPermissionRequests.keys().next().value
            );
        }
    }

    function applyPermissionEvent(event, live) {
        if (event.type === "session.idle") {
            if (event.agentId) return;
            if (pendingPermissionRequests.size > 0) {
                pendingPermissionRequests.clear();
                if (live) publish();
            }
            return;
        }
        const requestId = event.data?.requestId;
        if (typeof requestId !== "string" || requestId.length === 0) return;
        let changed = false;
        if (event.type === "permission.requested") {
            if (!completedPermissionRequests.has(requestId)
                    && !pendingPermissionRequests.has(requestId)
                    && pendingPermissionRequests.size < 64) {
                pendingPermissionRequests.add(requestId);
                changed = true;
            }
        } else if (event.type === "permission.completed") {
            completedPermissionRequests.add(requestId);
            boundCompletedPermissionIds();
            changed = pendingPermissionRequests.delete(requestId);
        }
        if (live && changed) publish();
    }

    function rememberTranscriptEvent(event) {
        const id = event?.id;
        if (typeof id !== "string" || id.length === 0) return true;
        if (transcriptEventIds.has(id)) return false;
        transcriptEventIds.add(id);
        // Read once is read for good, whatever a replaced journal forgets.
        if (id === liveRequestStartId) liveRequestStartId = null;
        while (transcriptEventIds.size > MAX_TRANSCRIPT_EVENT_IDS) {
            transcriptEventIds.delete(transcriptEventIds.values().next().value);
        }
        return true;
    }

    function clearTranscriptEventIds() {
        transcriptEventIds.clear();
        // A start that is still unread may never be read again, and waiting for
        // it would withhold live text for the rest of that request.
        liveRequestStartId = null;
    }

    function transcriptErrorFromEvent(event) {
        const data = event?.data;
        if (event?.ephemeral === true || !data || typeof data !== "object") {
            return null;
        }
        if (!REQUEST_FAILURE_ERROR_TYPES.has(data.errorType)) return null;
        const message = typeof data.message === "string"
            ? truncatedText(data.message.trim(), MAX_TRANSCRIPT_ERROR_TEXT)
            : "";
        if (message.length === 0) return null;
        const error = {
            message,
            errorType: data.errorType,
            timestamp: normalizedTimestamp(event.timestamp),
        };
        if (Number.isSafeInteger(data.statusCode)
                && data.statusCode >= 100 && data.statusCode <= 599) {
            error.statusCode = data.statusCode;
        }
        return error;
    }

    function isModelRunFailure(error) {
        return MODEL_RUN_ERROR_TYPES.has(error.errorType)
            || (error.errorType === "authentication"
                && error.statusCode !== undefined);
    }

    // Mission Control echoes each remote prompt as a `user.message` with a
    // `command-…` source. It is not shown as a turn, but it starts a request.
    function isRemoteCommandMessage(event) {
        return typeof event.data?.source === "string"
            && event.data.source.startsWith("command-");
    }

    function observeLiveRequestScope(event) {
        if (event.agentId) return;
        if (event.type === "session.error") {
            if (typeof event.id !== "string" || event.id.length === 0) return;
            liveTranscriptErrorScopes.set(event.id, liveRequestOpen);
            while (liveTranscriptErrorScopes.size > MAX_LIVE_ERROR_SCOPES) {
                liveTranscriptErrorScopes.delete(
                    liveTranscriptErrorScopes.keys().next().value
                );
            }
        } else if (event.type === "assistant.turn_start"
                || (event.type === "user.message"
                    && (classifyUserMessage(event) || isRemoteCommandMessage(event)
                        // An autopilot step goes on with its request.
                        || event.data?.source === "autopilot"))) {
            // Only after an idle seen live is a bare turn start a new request.
            if (liveRequestOpen === false && event.type === "assistant.turn_start"
                    && typeof event.id === "string" && event.id.length > 0) {
                liveRequestOpeners.add(event.id);
                while (liveRequestOpeners.size > MAX_LIVE_ERROR_SCOPES) {
                    liveRequestOpeners.delete(liveRequestOpeners.values().next().value);
                }
                liveRequestStartId = event.id;
            } else if (isRemoteCommandMessage(event)
                    && typeof event.id === "string" && event.id.length > 0) {
                liveRequestStartId = event.id;
            }
            // The journal can be read before the live event arrives.
            if (transcriptEventIds.has(liveRequestStartId)) liveRequestStartId = null;
            liveRequestOpen = true;
        } else if (event.type === "session.idle" || event.type === "session.shutdown") {
            liveRequestOpen = false;
        }
    }

    // The agent kept working after a failure (a retry, or a background agent
    // restarting the loop), so the request did not end there.
    function clearRecoveredTranscriptError() {
        if (pendingTranscriptTurn) delete pendingTranscriptTurn.error;
    }

    function recordTranscriptError(event, error) {
        // A failure right after a prompt hook happened before that prompt was
        // sent, even when it was queued behind a request still running.
        // Otherwise the live boundary decides; replay without it (a restarted
        // tracker) treats a running loop, an unanswered request, or a
        // model-run failure as part of the open request. Pre-send and
        // terminal failures are their own entries, so a successful answer is
        // never marked failed.
        const unanswered = pendingTranscriptTurn !== null
            && pendingTranscriptTurn.assistantMessages.length === 0
            && pendingTranscriptTurn.tools.length === 0;
        const inRequest = !transcriptPromptPhase
            && (liveTranscriptErrorScopes.get(event.id)
                ?? (transcriptAssistantTurnActive || unanswered
                    || isModelRunFailure(error)));
        if (inRequest) {
            // A failure before `user.message` (a prompt hook, say) has no
            // turn yet; it still gets one so the failure is visible.
            ensureSyntheticTranscriptTurn(event);
            pendingTranscriptTurn.error = error;
            return;
        }
        // Outside a request the failure is its own entry. Durable replay
        // keeps the previous request open (its idle is never persisted), and
        // that answer must not be marked failed.
        finishTranscriptTurn(false, event.timestamp);
        startTranscriptTurn(event, "automated");
        pendingTranscriptTurn.error = error;
        finishTranscriptTurn(false, event.timestamp);
    }

    function latestTranscriptError() {
        // The named turn handlers set these before they publish, so a new
        // request hides the old failure even while durable replay catches up.
        // Background agents keep the request open after the main loop idles,
        // and they can still restart it.
        // Attached shells can keep it open with no subagent; a request seen
        // starting live stays open until its idle.
        if (foregroundTurnActive || scheduledTurnActive || activeSubagents.size > 0
                || liveRequestOpen === true) {
            return null;
        }
        if (pendingTranscriptTurn) return pendingTranscriptTurn.error ?? null;
        // A resume notice is not a request; the one before it is the latest.
        const latest = transcriptTurns.findLast(
            (turn) => !turn.id?.startsWith?.(RESUME_TRANSCRIPT_TURN_PREFIX)
        );
        return latest?.error ?? null;
    }

    function resetTranscriptReplayState(turns, model, droppedTurns = []) {
        transcriptTurns.length = 0;
        transcriptTurns.push(...turns);
        clearRecentlyDroppedTurns();
        rememberDroppedTurns(droppedTurns);
        resetPendingTranscriptTurn();
        transcriptAssistantTurnActive = false;
        transcriptPromptPhase = false;
        latestResumeTranscriptTurnId = null;
        currentModel = model;
        clearTranscriptEventIds();
        prCreateToolCallIds.clear();
        syncStartingPromptFromTranscript();
        syncPullRequestKeysFromTranscript();
    }

    function processTranscriptEvent(event, live) {
        if (event.agentId) return;
        if (!rememberTranscriptEvent(event)) return;
        if (event.type === "hook.start"
                && PROMPT_HOOK_TYPES.has(event.data?.hookType)) {
            transcriptPromptPhase = true;
        } else if (REQUEST_ACTIVITY_EVENT_TYPES.has(event.type)) {
            transcriptPromptPhase = false;
        }

        switch (event.type) {
        case "user.message": {
            const kind = classifyUserMessage(event);
            if (kind) {
                const prCountBefore = pullRequestKeys.length;
                latestResumeTranscriptTurnId = null;
                finishTranscriptTurn(false, event.timestamp);
                startTranscriptTurn(event, kind);
                if (live) {
                    if (pullRequestKeys.length !== prCountBefore) publish();
                    publishTranscript();
                }
            } else if (isRemoteCommandMessage(event)) {
                finishTranscriptTurn(false, event.timestamp);
                if (live) publishTranscript();
            }
            // Injected context (skill/system) is not its own turn; the work
            // it triggers folds into the current human turn.
            break;
        }
        case "assistant.turn_start":
            if (liveRequestOpeners.has(event.id)) {
                finishTranscriptTurn(false, event.timestamp);
            }
            transcriptAssistantTurnActive = true;
            clearRecoveredTranscriptError();
            break;
        case "assistant.message":
            if (typeof event.data.reasoningText === "string"
                    && event.data.reasoningText.trim().length > 0) {
                clearRecoveredTranscriptError();
                appendTranscriptReasoningStep(event, event.data.reasoningText);
                if (live) schedulePublishTranscript();
            }
            if (event.data.content) {
                const content = boundedText(event.data.content);
                if (content.trim().length > 0) clearRecoveredTranscriptError();
                if (content === synthesizedTaskCompletionContent) {
                    synthesizedTaskCompletionContent = null;
                } else {
                    appendTranscriptAssistantMessage(event, content);
                    if (live) schedulePublishTranscript();
                }
            }
            break;
        case "tool.execution_start": {
            ensureSyntheticTranscriptTurn(event);
            clearRecoveredTranscriptError();
            const toolId = boundedMetadataText(event.data.toolCallId);
            if (toolId && isGhPrCreateCommand(event.data)) {
                prCreateToolCallIds.add(toolId);
            }
            const existing = pendingTranscriptTurn.tools.find(
                (tool) => tool.id === toolId
            );
            const askUserMessage = durableAskUserMessage(event);
            const messageId = boundedMetadataText(
                event.data.messageId || event.id
            );
            if (askUserMessage !== null
                    && !existing
                    && !pendingTranscriptTurn.assistantMessages.some(
                        (message) => message.id === messageId
                    )) {
                appendTranscriptAssistantMessage(event, askUserMessage);
            }
            if (!existing
                    && pendingTranscriptTurn.tools.length
                        < MAX_TRANSCRIPT_TOOLS) {
                pendingTranscriptTurn.tools.push({
                    id: toolId,
                    name: boundedMetadataText(event.data.toolName),
                    title: boundedMetadataText(toolTitle(event.data)),
                    success: null,
                });
            }
            if (live) schedulePublishTranscript();
            break;
        }
        case "tool.execution_complete": {
            const toolId = boundedMetadataText(event.data.toolCallId);
            const prChanged = prCreateToolCallIds.delete(toolId)
                && event.data?.success === true
                && recordPullRequestUrlsFromToolResult(event.data);
            const pendingTool = pendingTranscriptTurn?.tools.find(
                (candidate) => candidate.id === toolId
            );
            if (!pendingTool && isResumeToolCompletion(event.data)) {
                if (live && prChanged) publish();
                break;
            }
            ensureSyntheticTranscriptTurn(event);
            let tool = pendingTool ?? pendingTranscriptTurn.tools.find(
                (candidate) => candidate.id === toolId
            );
            if (!tool
                    && pendingTranscriptTurn.tools.length
                        < MAX_TRANSCRIPT_TOOLS) {
                tool = {
                    id: toolId,
                    name: "tool",
                    title: boundedMetadataText(
                        event.data.toolDescription?.name || "Tool"
                    ),
                    success: null,
                };
                pendingTranscriptTurn.tools.push(tool);
            }
            if (tool) tool.success = event.data.success === true;
            const answer = askUserAnswer(event.data);
            if (answer !== null) {
                // The answer opens the next turn and takes the tools still
                // running with it, so each finishes on its own row.
                const { tools } = pendingTranscriptTurn;
                pendingTranscriptTurn.tools = tools.filter((row) => row.success !== null);
                finishTranscriptTurn(false, event.timestamp);
                startTranscriptTurn({
                    id: ANSWER_TRANSCRIPT_TURN_PREFIX + event.id,
                    timestamp: event.timestamp,
                    data: { content: answer },
                }, "foreground");
                pendingTranscriptTurn.tools = tools.filter((row) => row.success === null);
            }
            if (live) {
                if (prChanged) publish();
                schedulePublishTranscript();
            }
            break;
        }
        case "session.task_complete": {
            const summary = typeof event.data.summary === "string"
                ? boundedText(event.data.summary)
                : "";
            // Older durable events omit success; like the SDK consumers,
            // treat only an explicit false as rejected/blocked.
            if (event.data.success !== false && summary.length > 0) {
                ensureSyntheticTranscriptTurn(event);
                const alreadyPresent = pendingTranscriptTurn.assistantMessages.some(
                    (message) => message.content === summary
                );
                if (!alreadyPresent) {
                    appendTranscriptAssistantMessage(event, summary);
                    synthesizedTaskCompletionContent = summary;
                }
                if (live) schedulePublishTranscript();
            }
            break;
        }
        case "assistant.turn_end":
            transcriptAssistantTurnActive = false;
            // One agentic loop iteration finished, not the whole request.
            // Do not end the transcript turn here; just flush progress.
            if (live && pendingTranscriptTurn) schedulePublishTranscript();
            break;
        case "session.shutdown": {
            const shutdownWasActive = transcriptAssistantTurnActive
                || pendingTranscriptTurn?.tools.some(
                    (tool) => tool.success === null
                ) === true;
            transcriptAssistantTurnActive = false;
            // Shutdown is a hard boundary even when turn_end was never
            // persisted (crash, kill, reboot). Preserve partial output but
            // mark the interrupted turn as stopped.
            finishTranscriptTurn(shutdownWasActive, event.timestamp);
            if (live) schedulePublishTranscript();
            break;
        }
        case "session.resume": {
            const racingLiveTurn = (live && transcriptAssistantTurnActive)
                || event.data?.sessionWasActive === true
                || event.data?.continuePendingWork === true;
            if (!racingLiveTurn) {
                const resumeWasActive = transcriptAssistantTurnActive
                    || pendingTranscriptTurn?.tools.some(
                        (tool) => tool.success === null
                    ) === true;
                transcriptAssistantTurnActive = false;
                finishTranscriptTurn(resumeWasActive, event.timestamp);
                if (event.id !== rotationConsumedEventId) {
                    appendLatestResumeTurn(event);
                }
            }
            if (live) schedulePublishTranscript();
            break;
        }
        case "session.idle":
            transcriptAssistantTurnActive = false;
            // An autopilot request ends at its session.autopilot_stopped.
            if (event.data?.mode !== "autopilot") {
                finishTranscriptTurn(event.data?.aborted === true, event.timestamp);
            }
            if (live) publishTranscript();
            break;
        case "session.autopilot_stopped":
            finishTranscriptTurn(event.data?.reason === "aborted", event.timestamp);
            if (live) publishTranscript();
            break;
        case "session.error": {
            const error = transcriptErrorFromEvent(event);
            if (!error) break;
            recordTranscriptError(event, error);
            if (live) {
                publishTranscript();
                publish();
            }
            break;
        }
        }
    }

    function isResumeToolCompletion(data) {
        return Boolean(
            data && typeof data === "object"
                && (data.interactionId === "resume" || data.model === "resumed")
        );
    }

    // What the person answered to the `ask_user` this event completes, as the
    // CLI's own `Title: value` lines, or null. Only an accepted answer with
    // values has a `detailedContent` that starts `User responded:`.
    function askUserAnswer(data) {
        const lead = "User responded:\n";
        const text = data?.toolTelemetry?.properties?.elicitation_action === "accept"
            ? data.result?.detailedContent : null;
        return typeof text === "string" && text.startsWith(lead) ? text.slice(lead.length) : null;
    }

    function replayHistoryEvent(
        event,
        includePermissions,
        includePermissionIdle = includePermissions
    ) {
        if (!event || typeof event !== "object"
                || typeof event.type !== "string") {
            return false;
        }
        try {
            if (includePermissions
                    && (includePermissionIdle
                        || event.type !== "session.idle")) {
                applyPermissionEvent(event, false);
            }
            applyModelFromEvent(event);
            processTranscriptEvent(event, false);
            return !event.agentId;
        } catch {
            if (typeof event.id === "string") {
                transcriptEventIds.delete(event.id);
            }
            return false;
        }
    }

    session.on((event) => {
        if (!event.agentId && (event.type === "user.message"
                || event.type === "session.start"
                || event.type === "session.resume")) {
            refreshForegroundAuthoritySoon();
        }
        // Any delivered event proves the SDK connection is live again.
        terminalDisconnectError = null;
        // Identity first: a `/new` / `/resume` event must rotate before any
        // of the state below can be attributed to the wrong conversation.
        // The rotation reloads history itself, so the event is not queued.
        if (maybeRotateCopilotSession(event)) return;
        if (typeof event?.id === "string"
                && event.id === rotationConsumedEventId) {
            return;
        }
        observeLiveRequestScope(event);
        observeWorkflowEvent(event);
        stageRequestEnd(event);
        if (!transcriptInitialized) {
            queuedTranscriptEvents.push(event);
        } else {
            applyPermissionEvent(event, true);
            applyModelFromEvent(event);
            if (durableTranscriptAuthoritative) {
                scheduleDurableReconcile();
            } else {
                processTranscriptEvent(event, true);
            }
        }
    });

    async function refreshSchedules() {
        const generation = conversationGeneration;
        if (schedulesRefreshGeneration === generation) return;
        schedulesRefreshGeneration = generation;
        try {
            const result = await session.rpc.schedule.list();
            if (generation !== conversationGeneration) return;
            const entries = result.entries;
            // A successful call also proves the connection recovered, so a
            // cleared terminal disconnect counts as a change even when the
            // entries are identical.
            const changed = terminalDisconnectError !== null
                || !isDeepStrictEqual(entries, schedules);
            schedules = entries;
            terminalDisconnectError = null;
            // The poll's own heartbeat refreshes `updatedAt` this
            // tick; republishing an identical snapshot would only double the
            // background write rate.
            if (changed) publish();
        } catch (error) {
            if (generation !== conversationGeneration) return;
            publish(error);
        } finally {
            // Release only OUR lock; a newer generation's refresh keeps its.
            if (schedulesRefreshGeneration === generation) {
                schedulesRefreshGeneration = null;
            }
        }
    }

    async function sdkHistoryWithTimeout(read = () => session.getEvents()) {
        let timeout;
        const historyPromise = Promise.resolve().then(read);
        historyPromise.catch(() => {});
        try {
            return await Promise.race([
                historyPromise,
                new Promise((_, reject) => {
                    timeout = setTimeout(
                        () => reject(new Error("history replay timed out")),
                        HISTORY_REPLAY_TIMEOUT_MS
                    );
                }),
            ]);
        } finally {
            clearTimeout(timeout);
        }
    }

    // With a journal on disk the transcript is read from the journal, and the
    // history adds only what Copilot has not written there yet: the end of its
    // log. This reads the newest page of that log. The page is that end when
    // the log begins on it, or when it holds a root turn start or an event
    // that ended the root's turn: no reader of the history's end looks behind
    // those for the open turn, the idle time or an unwritten resume, and older
    // model and permission events are in the journal once Copilot has written
    // them. For any other answer, and where Copilot offers no such read, it
    // answers null.
    async function sdkHistoryTail() {
        let result;
        try {
            result = await session.connection.sendRequest("session.eventLog.read", {
                sessionId: copilotSessionId, types: HISTORY_TAIL_EVENT_TYPES,
                direction: "backward", max: HISTORY_TAIL_PAGE_SIZE,
            });
        } catch {}
        const events = result?.events;
        return Array.isArray(events) && (result.hasMore === false || events.some((event) =>
                (event?.type === "assistant.turn_start" && !event.agentId)
                || isInterruptingLifecycleBoundary(event)))
            ? events : null;
    }

    function durableEventsPath() {
        if (!validCopilotSessionId) {
            throw new Error("invalid Copilot session id");
        }
        const copilotHome = process.env.COPILOT_HOME
            || join(homedir(), ".copilot");
        return join(
            copilotHome,
            "session-state",
            copilotSessionId,
            "events.jsonl"
        );
    }

    function durableIdentity(attributes) {
        return [
            attributes.dev,
            attributes.ino,
            attributes.birthtimeMs,
        ].join(":");
    }

    function resetDurableCursor(identity) {
        clearTimeout(transcriptPublishTimer);
        clearTimeout(transcriptDeltaPublishTimer);
        transcriptDeltaPublishTimer = null;
        transcriptPublishTimer = null;
        if (durableHistoryIdentity === null || durableBaselineComplete) {
            durableFallbackTurns = [...transcriptTurns];
            durableFallbackDroppedTurns =
                recentlyDroppedTurns.map(({ turn }) => turn);
            durableFallbackModel = currentModel;
        }
        durableHistoryIdentity = identity;
        durableHistoryOffset = 0;
        durablePending = Buffer.alloc(0);
        durableDroppingOversizedLine = false;
        durableBaselineComplete = false;
        durableAskUser = null;
        durableAskUserScan = null;
        durableLifecycleIdleState.idleTimestamp = null;
        durableLifecycleIdleState.activityTimestamp = null;
        durableSeenEventIds.clear();
        lastDurableEventId = null;
        for (const entry of pendingDurableLifecycleEvents.values()) {
            entry.applied = false;
        }
        resetTranscriptReplayState([], currentModel);
    }

    function loseDurableAuthority(disableCurrentIdentity = false) {
        if (disableCurrentIdentity) {
            durableDisabledIdentity = durableHistoryIdentity;
        }
        // Roll back only a replay this tracker started (resetDurableCursor
        // cleared the transcript and set the identity) that never completed
        // its baseline. Without one, the live transcript is already the
        // best state we have, and restoring the fallback would discard it.
        if (durableHistoryIdentity !== null && !durableBaselineComplete) {
            resetTranscriptReplayState(
                durableFallbackTurns,
                durableFallbackModel,
                durableFallbackDroppedTurns
            );
        }
        durableTranscriptAuthoritative = false;
        durableFailureStreak = 0;
        durableHistoryIdentity = null;
        durableHistoryOffset = 0;
        durablePending = Buffer.alloc(0);
        durableDroppingOversizedLine = false;
        durableBaselineComplete = false;
        durableLifecycleIdleState.idleTimestamp = null;
        durableLifecycleIdleState.activityTimestamp = null;
        durableSeenEventIds.clear();
        lastDurableEventId = null;
        pendingDurableLifecycleEvents.clear();
        if (clearDurableAskUser()) publish();
    }

    function durableHistoryAvailable() {
        try {
            const attributes = lstatSync(durableEventsPath());
            return attributes.isFile();
        } catch {
            return false;
        }
    }

    async function reconcileDurableHistoryOnce() {
        // A `/new` / `/resume` rotation swaps the durable file this replay
        // is streaming AND clears the state it feeds. Anything read for the
        // previous conversation must be discarded rather than appended to
        // the new one, so re-check the generation at every point where the
        // stream would otherwise mutate shared state.
        const generation = conversationGeneration;
        const stale = () => generation !== conversationGeneration;
        const eventsPath = durableEventsPath();
        let attributes;
        try {
            attributes = lstatSync(eventsPath);
        } catch {
            loseDurableAuthority();
            return;
        }
        if (!attributes.isFile()) {
            loseDurableAuthority();
            return;
        }
        const identity = durableIdentity(attributes);
        if (!durableTranscriptAuthoritative
                && durableDisabledIdentity === identity) {
            return;
        }
        if (durableDisabledIdentity !== identity) {
            durableDisabledIdentity = null;
        }
        if (!durableTranscriptAuthoritative) {
            durableTranscriptAuthoritative = true;
            resetDurableCursor(identity);
        } else if (durableHistoryIdentity !== identity
                || attributes.size < durableHistoryOffset) {
            resetDurableCursor(identity);
        }

        if (attributes.size === durableHistoryOffset) {
            const endsChanged = applyRequestEnds();
            const lifecycleChanged = applyPendingDurableLifecycleEvents() || endsChanged;
            const questionChanged =
                durableAskUser?.requestId !== durableAskUserScan?.requestId;
            durableAskUser = durableAskUserScan;
            const startingPromptRecovered = lifecycleChanged
                ? syncStartingPromptFromTranscript()
                : false;
            const pullRequestsRecovered = lifecycleChanged
                ? syncPullRequestKeysFromTranscript()
                : false;
            if (!durableBaselineComplete
                    || lifecycleChanged
                    || questionChanged
                    || startingPromptRecovered
                    || pullRequestsRecovered) {
                durableBaselineComplete = true;
                publish();
                publishTranscript();
            }
            return;
        }

        const input = createReadStream(eventsPath, {
            start: durableHistoryOffset,
            end: attributes.size - 1,
        });
        input.on("error", () => {});
        const timeout = setTimeout(
            () => input.destroy(new Error("durable history replay timed out")),
            DURABLE_REPLAY_TIMEOUT_MS
        );
        let changed = false;
        try {
            for await (const chunk of input) {
                // Abort before touching any state: the conversation this
                // stream belongs to is no longer the one being tracked.
                if (stale()) return;
                durableHistoryOffset += chunk.length;
                let offset = 0;
                while (offset < chunk.length) {
                    const newline = chunk.indexOf(0x0A, offset);
                    const end = newline === -1 ? chunk.length : newline;
                    const segment = chunk.subarray(offset, end);
                    if (durableDroppingOversizedLine) {
                        if (newline !== -1) {
                            durableDroppingOversizedLine = false;
                        }
                    } else if (durablePending.length + segment.length
                            > MAX_DURABLE_EVENT_BYTES) {
                        durablePending = Buffer.alloc(0);
                        durableDroppingOversizedLine = newline === -1;
                        durableAskUserScan = null;
                    } else {
                        durablePending = durablePending.length === 0
                            ? Buffer.from(segment)
                            : Buffer.concat(
                                [durablePending, segment],
                                durablePending.length + segment.length
                            );
                        if (newline !== -1) {
                            let text = durablePending.toString("utf8");
                            if (text.endsWith("\r")) text = text.slice(0, -1);
                            try {
                                const event = JSON.parse(text);
                                if (event && typeof event === "object") {
                                    changed = applyRequestEnds() || changed;
                                    lastDurableEventId = typeof event.id === "string" ? event.id : null;
                                    recordDurableSeenEvent(event);
                                    observeDurableLifecycleIdleEvent(event);
                                    applyDurableAskUserEvent(event);
                                    changed = replayHistoryEvent(
                                        event,
                                        true,
                                        false
                                    ) || changed;
                                }
                            } catch {
                                // The runtime may be appending the final line
                                // while the stream reaches EOF.
                            }
                            durablePending = Buffer.alloc(0);
                        }
                    }
                    if (newline === -1) break;
                    offset = newline + 1;
                }
            }
            const completedBaseline = !durableBaselineComplete;
            if (stale()) return;
            changed = applyRequestEnds() || changed;
            changed = applyPendingDurableLifecycleEvents() || changed;
            durableBaselineComplete = true;
            const questionChanged =
                durableAskUser?.requestId !== durableAskUserScan?.requestId;
            durableAskUser = durableAskUserScan;
            if (completedBaseline) {
                durableFallbackTurns = [...transcriptTurns];
                durableFallbackDroppedTurns =
                    recentlyDroppedTurns.map(({ turn }) => turn);
                durableFallbackModel = currentModel;
            }
            const startingPromptRecovered = syncStartingPromptFromTranscript();
            const pullRequestsRecovered = syncPullRequestKeysFromTranscript();
            if (changed
                    || completedBaseline
                    || questionChanged
                    || startingPromptRecovered
                    || pullRequestsRecovered) {
                publish();
                publishTranscript();
            }
        } finally {
            clearTimeout(timeout);
            input.destroy();
        }
    }

    // Returns a promise that resolves only once a replay has run for the
    // CALLER's conversation generation. When a replay for a conversation we
    // have since left is still streaming, queue another pass and hand back
    // the shared run promise: returning early instead would leave the
    // rotated drawer blank until the next 5s poll. The old stream's own
    // mutations stay fenced by `conversationGeneration`.
    function reconcileDurableHistory() {
        if (durableReconcileRun) {
            durableReconcileQueued = true;
            return durableReconcileRun;
        }
        // The loop body is inlined so the `while` re-check and the release
        // of `durableReconcileRun` happen in one synchronous step; a caller
        // can never observe a run that is about to end but still latched.
        durableReconcileRun = (async () => {
            try {
                do {
                    durableReconcileQueued = false;
                    const previousOffset = durableHistoryOffset;
                    const generation = conversationGeneration;
                    try {
                        await reconcileDurableHistoryOnce();
                        if (generation !== conversationGeneration) continue;
                        durableFailureStreak = 0;
                    } catch {
                        // A failure recorded against a conversation we have
                        // since left must not disable the new one's history.
                        if (generation !== conversationGeneration) continue;
                        if (durableHistoryOffset > previousOffset) {
                            durableFailureStreak = 0;
                        } else {
                            durableFailureStreak += 1;
                            if (durableFailureStreak >= 3) {
                                loseDurableAuthority(true);
                            }
                        }
                    }
                } while (durableReconcileQueued);
            } finally {
                durableReconcileRun = null;
            }
        })();
        return durableReconcileRun;
    }

    function scheduleDurableReconcile(
        delay = DURABLE_RECONCILE_DEBOUNCE_MS
    ) {
        if (durableReconcileTimer !== null) return;
        durableReconcileTimer = setTimeout(() => {
            durableReconcileTimer = null;
            reconcileDurableHistory();
        }, delay);
    }

    // Loads whichever conversation `copilotSessionId` currently names into
    // the (already cleared) live state, then publishes it. Startup and
    // `/new` / `/resume` rotation share this one path so the two can't
    // drift. Every await is fenced by `generation`: once the conversation
    // rotates again, an older bootstrap aborts instead of landing the
    // previous conversation's history in the new state.
    async function bootstrapConversation(generation, options = {}) {
        const stale = () => generation !== conversationGeneration;
        if (stale()) return;
        const preservedTurns = options.preservedTurns || [];
        const preservedDroppedTurns = options.preservedDroppedTurns || [];
        // Whatever model is already established survives a history fetch
        // that returns nothing: a brand-new conversation's `getEvents()` is
        // empty and would otherwise blank the model line the rotation event
        // just taught us.
        const preservedModel = currentModel;
        reconcileQuestionEvents();
        let history = [];

        durableTranscriptAuthoritative = durableHistoryAvailable();
        // Startup only: publish a deliberate empty snapshot so a snapshot
        // left by a DIFFERENT Copilot session cannot linger on screen while
        // history loads. Rotation must not repeat it — it has already
        // discarded the shared snapshot for quarantine safety, so the
        // drawer is briefly empty regardless, and a second empty frame
        // would just be redundant churn before history lands.
        if (options.publishEmptyPlaceholder && preservedTurns.length === 0) {
            publishTranscript(true);
        }
        const durableStartup = durableTranscriptAuthoritative
            ? reconcileDurableHistory()
            : null;
        let historyLoaded = false;
        let unappliedModelEvents = [];
        try {
            // With a journal the history's end is enough. All of it is read
            // where the newest page is not that end, and where the journal
            // was lost meanwhile: the transcript is then rebuilt from it below.
            let tail = null;
            try {
                if (durableTranscriptAuthoritative) {
                    tail = await sdkHistoryWithTimeout(sdkHistoryTail);
                }
            } catch (error) {
                if (durableTranscriptAuthoritative) throw error;
            }
            if (stale()) return;
            history = tail !== null && durableTranscriptAuthoritative
                ? tail : await sdkHistoryWithTimeout();
            if (stale()) return;
            if (durableTranscriptAuthoritative) {
                for (const event of history) {
                    if (!event || typeof event !== "object"
                            || typeof event.type !== "string") {
                        continue;
                    }
                    try {
                        applyPermissionEvent(event, false);
                    } catch {}
                }
                unappliedModelEvents = history;
                for (const event of trailingRootLifecycleEvents(history)) {
                    stagePendingDurableLifecycleEvent(event);
                }
            } else {
                resetTranscriptReplayState([], preservedModel);
                for (const event of history) {
                    replayHistoryEvent(event, true);
                }
            }
            historyLoaded = true;
        } catch {
            if (stale()) return;
        }
        if (historyLoaded) {
            const restoredTurnKind = latestRootTurnKind(history);
            if (restoredTurnKind !== null
                    && idleGeneration === closeActivityIdleBaseline
                    && currentTurnKind === null
                    && !foregroundTurnActive
                    && !scheduledTurnActive) {
                // History has no durable session.idle event, so it can prove
                // that a turn started but not that it is still live. Keep this
                // uncertainty local to close; don't relabel live activity.
                closeActivityState = "unknown";
            } else {
                closeActivityState = "ready";
            }
        } else if (closeActivityState === "pending") {
            closeActivityState = "unknown";
        }
        clearCloseActivityRetry();
        processCloseSessionRequest();
        if (!durableTranscriptAuthoritative && !historyLoaded) {
            resetTranscriptReplayState(
                preservedTurns,
                preservedModel,
                preservedDroppedTurns
            );
        }
        if (durableStartup) {
            try {
                await durableStartup;
            } catch {
                if (stale()) return;
                if (!durableBaselineComplete) {
                    loseDurableAuthority();
                }
            }
            if (stale()) return;
            if (!durableTranscriptAuthoritative && !historyLoaded) {
                resetTranscriptReplayState(
                    preservedTurns,
                    preservedModel,
                    preservedDroppedTurns
                );
            }
        }
        if (durableTranscriptAuthoritative && hasUnappliedDurableLifecycleEvents()) {
            try {
                await reconcileDurableHistory();
            } catch {}
            if (stale()) return;
        }
        // The journal's replay applies its own, older model events as it reads
        // them, so the history's go after the journal's first read.
        for (const event of unappliedModelEvents) {
            try {
                applyModelFromEvent(event);
            } catch {}
        }
        transcriptInitialized = true;
        for (const event of queuedTranscriptEvents) {
            // These were delivered live while history loaded, and history can
            // overlap them.
            applyPermissionEvent(event, true);
            if (durableTranscriptAuthoritative) {
                applyModelFromEvent(event);
            } else {
                replayHistoryEvent(event, false);
            }
        }
        queuedTranscriptEvents.length = 0;
        seedRestoredLifecycleIdle(
            restoredLifecycleIdleTimestamp(history, historyLoaded)
        );
        publish();
        if (durableTranscriptAuthoritative) {
            scheduleDurableReconcile(0);
        } else {
            publishTranscript();
        }
    }

    // Drop every scrap of the previous conversation. Per-process resources
    // (response watcher, poll timer, gated event-interest handles, paths)
    // are deliberately untouched: they belong to the extension process, not
    // to the conversation, and the SDK contract does not require
    // re-registering interest when the conversation rotates.
    function resetConversationState(transitionAt) {
        clearTimeout(transcriptDeltaPublishTimer);
        transcriptDeltaPublishTimer = null;
        conversationEpoch = `${trackerInstanceId}:${conversationGeneration}`;
        workflowObservation = null;
        restartRequested = false;
        nativeSendRevision = 0;
        workflowContext = null;
        pendingBudgetRequest = null;
        pendingBudgetIds.clear();
        workflowLiveTurnId = null;
        liveMessageStreams.clear();
        pendingMessagesSeq += 1;
        pendingMessages = [];
        foregroundSessionActive = false;
        foregroundObservationStartedAt = 0;
        operationReceipts.clear();
        activeOperationKeys.clear();
        activeSubagents.clear();
        subagentLabels.clear();
        taskNames.clear();
        pendingUserInputs.clear();
        pendingElicitations.clear();
        recoveredQuestionToolCallIds.clear();
        completedQuestionRequests.clear();
        pendingQuestionRequestIds.clear();
        questionEventStream = null;
        inFlightHandoffs.clear();
        pendingPermissionRequests.clear();
        completedPermissionRequests.clear();
        runtimeActivityUnsupported = false;
        runtimeMetadataSeq = 0;
        lastSettledMetadataSeq = 0;
        modeEventMetadataSeq = 0;
        runtimeMetadataError = null;
        workflowRefreshNeedsRetry = false;
        runtimeActivity = null;
        invalidateRuntimeActivity();

        foregroundTurnActive = false;
        currentIntent = null;
        scheduledTurnActive = false;
        currentTurnKind = null;
        liveRequestOpen = null;
        liveTranscriptErrorScopes.clear();
        liveRequestOpeners.clear();
        closeActivityIdleBaseline = idleGeneration;
        closeActivityState = "pending";
        closeActivityPendingSince = Date.now();
        clearCloseActivityRetry();
        lastIdleAborted = false;
        lastIdleTurnKind = null;
        foregroundTransitionAt = transitionAt;
        // `idleGeneration` stays monotonic on purpose: the host compares it
        // against a per-tab baseline with `>`, so rewinding it would make
        // the new conversation's first idle look like no idle at all.

        currentModel = null;
        currentMode = null;
        availableModels = null;
        schedules = [];
        lastLiveQuestionAt = null;
        terminalDisconnectError = null;

        clearTimeout(transcriptPublishTimer);
        transcriptPublishTimer = null;
        clearTimeout(durableReconcileTimer);
        durableReconcileTimer = null;
        durableReconcileQueued = false;
        transcriptInitialized = false;
        queuedTranscriptEvents.length = 0;
        startingPrompt = null;
        pullRequestKeys = [];
        prCreateToolCallIds.clear();
        resetTranscriptReplayState([], null);

        durableTranscriptAuthoritative = false;
        durableHistoryIdentity = null;
        durableDisabledIdentity = null;
        durableHistoryOffset = 0;
        durablePending = Buffer.alloc(0);
        durableDroppingOversizedLine = false;
        durableBaselineComplete = false;
        durableFailureStreak = 0;
        durableFallbackTurns = [];
        durableFallbackDroppedTurns = [];
        durableFallbackModel = null;
        durableAskUser = null;
        durableAskUserScan = null;
        durableLifecycleIdleState.idleTimestamp = null;
        durableLifecycleIdleState.activityTimestamp = null;
        durableSeenEventIds.clear();
        lastDurableEventId = null;
        pendingDurableLifecycleEvents.clear();
        stagedRequestEnds.clear();
        idleTurnSeal = null;
    }

    // The current Copilot conversation id according to a root
    // `session.start` / `session.resume` event. The SDK spells the id
    // differently across payload shapes, so read the event first and only
    // fall back to the (possibly already-rotated) live `session.sessionId`.
    function lifecycleSessionId(event) {
        if (!event || event.agentId) return null;
        if (event.type !== "session.start"
                && event.type !== "session.resume") {
            return null;
        }
        return [event.data?.sessionId, event.sessionId, session.sessionId]
            .find((candidate) => typeof candidate === "string"
                && sessionIdPattern.test(candidate)) ?? null;
    }

    // `/new` and `/resume` replace the CLI's conversation without restarting
    // this process. Adopt the new identity, drop everything that described
    // the old one, roll our owner marker forward, and reload the drawer from
    // the new conversation's history. `event` is the lifecycle event that
    // announced the change, or null when the rotation was recovered from the
    // live session object. Returns true when a rotation happened.
    function rotateCopilotSession(nextCopilotSessionId, transitionAt, event) {
        const previousCopilotSessionId = copilotSessionId;
        copilotSessionId = nextCopilotSessionId;
        validCopilotSessionId = true;
        ownedCopilotSessionIds.add(nextCopilotSessionId);
        conversationGeneration += 1;
        const generation = conversationGeneration;
        // Slash-command stop/clear discards the old conversation's queued
        // commands. Permanent tab close intent survives that queue/owner.
        closeSessionRequestInFlight = false;
        closeSessionExitQueued = false;
        rotationConsumedEventId = typeof event?.id === "string"
            ? event.id
            : null;

        resetConversationState(transitionAt);
        if (event) stagePendingDurableLifecycleEvent(event);
        rotateOwnerMarker(previousCopilotSessionId);
        if (ownsSharedFiles()) {
            // `rotateOwnerMarker` already discarded the snapshot under the
            // lock on the prior-self path. It bails when the marker was
            // absent or held by a dead/foreign owner we reclaimed here
            // instead — in that case the snapshot on disk still belongs to
            // the previous conversation while the marker now names the new
            // one, so discard it before anything can read the pair.
            discardRotatedTranscript();
            // Every handler re-validates `copilotSessionId` before acting,
            // so these files can never be applied to the wrong
            // conversation — but a remote client that answered the previous
            // conversation would otherwise see its response sit unresolved
            // for up to a full poll interval. Drop them now.
            removeFile(userInputResponsePath);
            removeFile(elicitationResponsePath);
            removeFile(setModelRequestPath);
            for (const path of workflowPaths.values()) removeFile(path);
        }
        if (event) applyModelFromEvent(event);
        // Republish the (now empty) per-conversation state immediately so
        // the host stops showing the previous conversation's subagents and
        // questions while history loads. Only the transcript waits for
        // history; this heartbeat must not.
        publish();
        bootstrapConversation(generation).catch(() => {});
        refreshSchedules();
        refreshModels();
        refreshWorkflow();
        return true;
    }

    function maybeRotateCopilotSession(event) {
        const resolved = lifecycleSessionId(event);
        if (!resolved || resolved === copilotSessionId) return false;
        return rotateCopilotSession(
            resolved,
            normalizedTimestamp(event.timestamp),
            event
        );
    }

    // Safety net for a lifecycle event we never saw (dropped, or delivered
    // before our listeners attached): the live session object still knows
    // which conversation the CLI is on. Adopt it ONLY when it is a valid id
    // this process has never held — a `session.sessionId` that lags behind
    // must never rotate us backward onto a conversation we already left.
    function reconcileSessionIdentityFromSdk() {
        const live = session.sessionId;
        if (typeof live !== "string"
                || !sessionIdPattern.test(live)
                || live === copilotSessionId
                || ownedCopilotSessionIds.has(live)) {
            return false;
        }
        return rotateCopilotSession(live, new Date().toISOString(), null);
    }

    // `rpc.model.list()` types its entries as `unknown[]` and returns the raw
    // CAPI model objects, which are snake_case (`model_picker_category`,
    // `capabilities.supports.reasoning_effort`, `billing.token_prices`) even
    // though the generated SDK `Model` interface documents camelCase. Read
    // both spellings so the catalog stays populated whichever shape arrives.
    function pickKey(source, snakeKey, camelKey) {
        if (!source || typeof source !== "object") return undefined;
        return source[snakeKey] !== undefined ? source[snakeKey] : source[camelKey];
    }

    // Reduce a raw `rpc.model.list()` entry to the compact, host-facing shape
    // the remote picker needs. Drops entries without a usable id/name; bounds
    // strings/count so a pathological catalog can't bloat the 0600 heartbeat.
    function normalizeAvailableModels(rawList) {
        if (!Array.isArray(rawList)) return null;
        const out = [];
        for (const entry of rawList) {
            if (!entry || typeof entry !== "object") continue;
            const id = typeof entry.id === "string" ? entry.id.slice(0, 200) : "";
            const rawName = typeof entry.name === "string" && entry.name.length > 0
                ? entry.name
                : id;
            const name = rawName.slice(0, 200);
            if (!id || !name) continue;
            const model = { id, name };
            const images = imageCapabilities(entry);
            if (images) model.imageAttachments = images;
            // Efforts live on the capability block at runtime; the top-level
            // `supportedReasoningEfforts` is the documented camelCase form.
            // `supports.reasoningEffort` is typed as a bool, so only arrays
            // are treated as an effort list.
            const supports = pickKey(entry.capabilities, "supports", "supports");
            const rawEfforts = [
                pickKey(supports, "reasoning_effort", "reasoningEffort"),
                pickKey(entry, "supported_reasoning_efforts", "supportedReasoningEfforts"),
            ].find(Array.isArray);
            if (rawEfforts) {
                const efforts = rawEfforts
                    .filter((value) => typeof value === "string" && value.length > 0)
                    .slice(0, 16);
                if (efforts.length > 0) model.supportedReasoningEfforts = efforts;
            }
            const defaultEffort = pickKey(
                entry, "default_reasoning_effort", "defaultReasoningEffort"
            );
            if (typeof defaultEffort === "string" && defaultEffort.length > 0) {
                model.defaultReasoningEffort = defaultEffort;
            }
            const tokenPrices = pickKey(entry.billing, "token_prices", "tokenPrices");
            model.longContextAvailable = !!pickKey(
                tokenPrices, "long_context", "longContext"
            );
            // A model is unselectable when policy gates it or the picker
            // excludes it (Auto may still route to picker-disabled models).
            const pickerEnabled = pickKey(
                entry, "model_picker_enabled", "modelPickerEnabled"
            );
            if ((entry.policy && entry.policy.state === "disabled")
                    || pickerEnabled === false) {
                model.disabled = true;
            }
            const category = pickKey(
                entry, "model_picker_category", "modelPickerCategory"
            );
            if (typeof category === "string" && category.length > 0) {
                model.category = category.slice(0, 60);
            }
            out.push(model);
            if (out.length >= 100) break;
        }
        return out.length > 0 ? out : null;
    }

    async function refreshModels() {
        const generation = conversationGeneration;
        if (modelsRefreshGeneration === generation) return;
        modelsRefreshGeneration = generation;
        try {
            const result = await session.rpc.model.list();
            if (generation !== conversationGeneration) return;
            const normalized = normalizeAvailableModels(
                result && Array.isArray(result.list) ? result.list : null
            );
            // Keep the last good catalog if a refresh returns nothing usable.
            if (normalized) {
                const changed = !isDeepStrictEqual(normalized, availableModels);
                availableModels = normalized;
                // Identical catalogs are the steady state; the poll's
                // heartbeat publishes this tick.
                if (changed) publish();
            }
        } catch {
        } finally {
            if (modelsRefreshGeneration === generation) {
                modelsRefreshGeneration = null;
            }
        }
    }

    function validatedModelSwitch(request) {
        if (restartRequested) return null;
        if (typeof request.modelId !== "string"
                || request.modelId.length === 0
                || request.modelId.length > 200
                || (request.reasoningEffort !== undefined
                    && (typeof request.reasoningEffort !== "string"
                        || request.reasoningEffort.length === 0
                        || request.reasoningEffort.length > 64))
                || (request.contextTier !== undefined
                    && request.contextTier !== "default"
                    && request.contextTier !== "long_context")) {
            return null;
        }
        const target = availableModels?.find(
            (model) => model.id === request.modelId
        );
        if (!target || target.disabled === true) return null;
        if (request.reasoningEffort !== undefined
                && (!Array.isArray(target.supportedReasoningEfforts)
                    || !target.supportedReasoningEfforts.includes(
                        request.reasoningEffort
                    ))) {
            return null;
        }
        if (request.contextTier === "long_context"
                && target.longContextAvailable !== true) {
            return null;
        }
        return {
            modelId: request.modelId,
            ...(request.reasoningEffort !== undefined
                ? { reasoningEffort: request.reasoningEffort }
                : {}),
            ...(request.contextTier !== undefined
                ? { contextTier: request.contextTier }
                : {}),
        };
    }

    // Consume a host-written model switch request: publish an accepted receipt
    // before the first RPC and a terminal receipt before refreshing the catalog.
    function processSetModelRequest() {
        return runHandoff(setModelRequestPath, "set-model", (request) => {
            const params = validatedModelSwitch(request);
            if (!params) {
                return { errorCode: restartRequested ? "target-unavailable" : "invalid-request" };
            }
            return {
                current: () => Boolean(validatedModelSwitch(request)),
                invoke: () => session.rpc.model.switchTo(params),
                complete: (result) => modelSwitchReceiptOutcome(result, params.modelId),
                afterPublish: (outcome) => {
                    if (outcome.state === "applied") refreshModels();
                },
            };
        });
    }

    session.on("user.message", (event) => {
        if (event.agentId) return;
        currentIntent = null;
        invalidateRuntimeActivity();
        closeActivityState = "ready";
        clearCloseActivityRetry();
        lastIdleTurnKind = null;
        currentTurnKind = event.data.source?.startsWith("schedule-")
            ? "scheduled"
            : "foreground";
        if (transcriptInitialized
                && classifyUserMessage(event) === "foreground"
                && startingPrompt === null) {
            const prompt = boundedText(event.data?.content);
            if (prompt.trim().length > 0) {
                startingPrompt = prompt;
            }
        }
        // The snapshot says a scheduled turn has begun as soon as its message
        // arrives. Waiting for the next turn start left it up to 45 s behind, 44
        // times on Nov 11, when a schedule's message landed in the middle of a turn.
        scheduledTurnActive = currentTurnKind === "scheduled";
        foregroundTurnActive = currentTurnKind !== "scheduled";
        foregroundTransitionAt = normalizedTimestamp(event.timestamp);
        publish();
        refreshRuntimeActivity(true);
        processCloseSessionRequest();
    });

    session.on("assistant.turn_start", (event) => {
        if (event.agentId) {
            sessionIdleAtMilliseconds = null;
            subagentsBetweenTurns.delete(event.agentId);
            if (!activeSubagents.has(event.agentId)) {
                activeSubagents.set(event.agentId, {
                    id: event.agentId,
                    ...(subagentLabels.get(event.agentId) ?? { name: "Background agent", description: "" }),
                });
            }
            publish();
            return;
        }
        if (event.data.turnId === "0") currentIntent = null;
        runtimeActivityRevision += 1;
        runtimeIdleAtMilliseconds = null;
        sessionIdleAtMilliseconds = null;
        const needsRefresh = runtimeActivity?.processing !== true;
        if (needsRefresh) invalidateRuntimeActivity();
        closeActivityState = "ready";
        clearCloseActivityRetry();
        lastIdleTurnKind = null;
        scheduledTurnActive = currentTurnKind === "scheduled";
        foregroundTurnActive = !scheduledTurnActive;
        foregroundTransitionAt = normalizedTimestamp(event.timestamp);
        publish();
        if (needsRefresh) refreshRuntimeActivity(true);
        processCloseSessionRequest();
    });

    session.on("assistant.turn_end", (event) => {
        if (activeSubagents.has(event.agentId)) subagentsBetweenTurns.set(event.agentId, event);
    });

    session.on("assistant.intent", (event) => {
        if (event.agentId || !isCoordinatorWorking()) return;
        currentIntent = boundedMetadataText(event.data.intent).replace(/\s+/g, " ").trim() || null;
        publish();
    });

    session.on("assistant.idle", (event) => {
        if (event.agentId) {
            activeSubagents.delete(event.agentId);
            publish();
            return;
        }
        const transition = normalizedTimestamp(event.timestamp);
        if (foregroundTransitionAt && transition < foregroundTransitionAt) return;
        runtimeActivityRevision += 1;
        foregroundTurnActive = false;
        currentIntent = null;
        foregroundTransitionAt = transition;
        runtimeIdleAtMilliseconds = Date.parse(transition);
        publish();
        refreshRuntimeActivity(true);
    });

    session.on("session.idle", (event) => {
        if (event.agentId) return;
        const transition = normalizedTimestamp(event.timestamp);
        if (foregroundTransitionAt && transition < foregroundTransitionAt) return;
        runtimeActivityRevision += 1;
        closeActivityState = "ready";
        clearCloseActivityRetry();
        idleGeneration += 1;
        lastIdleAborted = event.data.aborted === true;
        lastIdleTurnKind = currentTurnKind;
        currentTurnKind = null;
        foregroundTurnActive = false;
        // Set here too: the generic listener may run after this publish.
        liveRequestOpen = false;
        currentIntent = null;
        foregroundTransitionAt = transition;
        runtimeIdleAtMilliseconds = Date.parse(foregroundTransitionAt);
        sessionIdleAtMilliseconds = runtimeIdleAtMilliseconds;
        scheduledTurnActive = false;
        activeSubagents.clear();
        pendingPermissionRequests.clear();
        publish();
        refreshRuntimeActivity(true);
        processCloseSessionRequest();
    });

    // Track the effective model so remote clients can show it. Seeded from
    // start/resume (selectedModel) and kept current via model_change
    // (newModel). Root agent only; sub-agent model changes are ignored.
    function applyModelInfo(name, reasoningEffort, contextTier) {
        if (typeof name !== "string" || name.length === 0) return;
        const info = { name };
        if (typeof reasoningEffort === "string" && reasoningEffort.length > 0) {
            info.reasoningEffort = reasoningEffort;
        }
        if (typeof contextTier === "string" && contextTier.length > 0) {
            info.contextTier = contextTier;
        }
        currentModel = info;
        publish();
    }

    // Derive the model from a model-bearing event. Used for both live events
    // and the replayed history below, so a session whose model was set before
    // we joined (session.start already fired) is still captured.
    function applyModelFromEvent(event) {
        if (event.agentId) return;
        const data = event.data || {};
        if (event.type === "session.model_change") {
            // Copilot CLI 1.0.113 follows startup with a change that names the
            // same model and leaves out effort and tier. A default fills a field
            // left out, never a null, so null still clears it.
            const held = currentModel && currentModel.name === data.newModel ? currentModel : {};
            const { reasoningEffort = held.reasoningEffort, contextTier = held.contextTier } = data;
            applyModelInfo(data.newModel, reasoningEffort, contextTier);
        } else if (event.type === "session.start"
            || event.type === "session.resume") {
            applyModelInfo(data.selectedModel, data.reasoningEffort, data.contextTier);
        }
    }

    // The SDK's dispatch order between the generic listener and these named
    // ones is not contractual, so rotate from whichever fires first;
    // `maybeRotateCopilotSession` is a no-op once the id already matches.
    function handleSessionLifecycleEvent(event) {
        if (maybeRotateCopilotSession(event)) return;
        applyModelFromEvent(event);
    }

    session.on("session.start", handleSessionLifecycleEvent);
    session.on("session.resume", handleSessionLifecycleEvent);
    session.on("session.model_change", applyModelFromEvent);

    // Read from Copilot's metadata at each poll, and from its own event at once.
    // The mode of a read sent before the event is not applied.
    function applyMode(mode) {
        if (typeof mode !== "string" || mode === currentMode) return;
        currentMode = mode;
        publish();
    }
    session.on("session.mode_changed", (event) => {
        if (event.agentId) return;
        modeEventMetadataSeq = runtimeMetadataSeq;
        applyMode(event.data?.newMode);
    });

    session.on("tool.execution_start", (event) => {
        const name = event.data.toolName === "task" ? boundedMetadataText(event.data.arguments?.name) : "";
        if (name) taskNames.set(event.data.toolCallId, name);
    });

    session.on("subagent.started", (event) => {
        sessionIdleAtMilliseconds = null;
        const id = event.agentId || event.data.toolCallId;
        const label = {
            name: taskNames.get(event.data.toolCallId)
                || boundedMetadataText(event.data.agentDisplayName) || "Background agent",
            // MCP tasks put the full prompt in agentDescription, not the short task label.
            description: event.data.agentName === "mcp-task"
                ? "" : boundedMetadataText(event.data.agentDescription) || "",
        };
        taskNames.delete(event.data.toolCallId);
        subagentLabels.set(id, label);
        activeSubagents.set(id, { id, ...label, model: event.data.model });
        publish();
    });

    const finishSubagent = (event) => {
        activeSubagents.delete(event.agentId || event.data.toolCallId);
        publish();
    };
    session.on("subagent.completed", finishSubagent);
    session.on("subagent.failed", finishSubagent);

    // A multi-turn agent reports subagent.completed once, when its first run
    // goes idle. A message can wake it for more turns, and no event reliably
    // says when those stop: the task list does. On Nov 20 and 23 that left 20
    // woken agents listed until the root's next session.idle, one for three days.
    // The list carries every agent's prompt and result, so it is read only
    // while a listed agent is between turns.
    async function dropStoppedSubagents() {
        for (const id of subagentsBetweenTurns.keys()) {
            if (!activeSubagents.has(id)) subagentsBetweenTurns.delete(id);
        }
        const generation = conversationGeneration;
        if (subagentsBetweenTurns.size === 0 || subagentTasksReadGeneration === generation) return;
        subagentTasksReadGeneration = generation;
        const asked = new Map(subagentsBetweenTurns);
        try {
            const { tasks } = await session.connection.sendRequest(
                "session.tasks.list", { sessionId: copilotSessionId }
            );
            const status = new Map(tasks.map((task) => [task.id, task.status]));
            let dropped = false;
            for (const [id, turnEnd] of asked) {
                // An answer may be older than a turn that started or ended during the read.
                if (status.get(id) === "running" || subagentsBetweenTurns.get(id) !== turnEnd) continue;
                subagentsBetweenTurns.delete(id);
                // An agent outside this session's task tree is not in the list: it stays.
                if (status.has(id) && activeSubagents.delete(id)) dropped = true;
            }
            if (dropped && !shuttingDown) publish();
        } catch {
        } finally {
            if (subagentTasksReadGeneration === generation) subagentTasksReadGeneration = null;
        }
    }

    // Clear stale answer state before any new question can be published, and
    // establish the watcher before exposing questions so the first host answer
    // cannot be stranded during startup.
    if (ownsSharedFiles()) {
        removeFile(userInputResponsePath);
        removeFile(elicitationResponsePath);
        // A switch request from a previous session in this tab must never be
        // executed against the newly joined session.
        removeFile(setModelRequestPath);
        for (const path of workflowPaths.values()) removeFile(path);
    }
    let userInputWatcher = null;
    try {
        userInputWatcher = watch(sessionsDir, (_eventType, filename) => {
            if (!filename || filename === userInputResponseName) {
                processUserInputResponse();
            }
            if (!filename || filename === elicitationResponseName) {
                processElicitationResponse();
            }
            if (!filename || filename === setModelRequestName) {
                processSetModelRequest();
            }
            if (!filename || filename === closeSessionRequestName) {
                processCloseSessionRequest();
            }
            for (const kind of workflowKinds) {
                if (!filename || filename === `${appSessionId}.${kind}.json`) {
                    processWorkflowAction(kind);
                }
            }
        });
    } catch {}

    const eventInterestHandles = [];
    const inFlightEventInterestRegistrations = new Set();
    let timer = null;

    async function releaseEventInterests() {
        const handles = [...eventInterestHandles];
        for (const handle of handles) {
            let released = false;
            for (let attempt = 0; attempt < 2 && !released; attempt += 1) {
                try {
                    const result = await session.rpc.eventLog.releaseInterest({ handle });
                    if (result?.success === true) {
                        released = true;
                    } else {
                        throw new Error("releaseInterest returned unsuccessful result");
                    }
                } catch (error) {
                    if (attempt === 1) {
                        console.error(
                            "[copilot-projects] failed to release event interest:",
                            error
                        );
                    }
                }
            }
            if (released) {
                const index = eventInterestHandles.indexOf(handle);
                if (index !== -1) eventInterestHandles.splice(index, 1);
            }
        }
    }

    async function registerEventInterest(eventType) {
        let registration = null;
        try {
            registration = session.rpc.eventLog.registerInterest({ eventType });
            inFlightEventInterestRegistrations.add(registration);
            const interest = await registration;
            if (interest?.handle) eventInterestHandles.push(interest.handle);
        } catch (error) {
            console.error(
                "[copilot-projects] failed to register interest in " + eventType + ":",
                error
            );
        } finally {
            if (registration) inFlightEventInterestRegistrations.delete(registration);
        }
    }

    async function awaitEventInterestRegistrations() {
        const registrations = [...inFlightEventInterestRegistrations];
        if (registrations.length > 0) await Promise.allSettled(registrations);
    }

    function cleanupSharedFiles() {
        if (timer) clearInterval(timer);
        clearTimeout(transcriptPublishTimer);
        clearTimeout(transcriptDeltaPublishTimer);
        clearTimeout(durableReconcileTimer);
        clearTimeout(heartbeatTimer);
        if (userInputWatcher) {
            try { userInputWatcher.close(); } catch {}
            userInputWatcher = null;
        }
        // Use the read-only ownership check (never claim during cleanup) so an
        // exiting spawned helper can't wipe a live interactive session's
        // markers. The owner flushes any progress buffered behind the publish
        // throttle before releasing the shared files.
        if (isRecordedOwner()) {
            writeTranscriptSnapshot();
            removeFile(snapshotPath);
            // Deliberately keep transcriptOwnerPath: it records this process's
            // appSessionId/copilotSessionId provenance for the transcript that
            // was just flushed. If we deleted it here, a foreign reader that
            // arrives after this exit (but before any new owner claims the
            // file) would find no owner marker and default to allowing the
            // read, silently accepting a wrong-tab snapshot without ever
            // recording the quarantine. Leaving the marker in place lets
            // ownsSharedFiles()/reclaimDeadOwner() reclaim it safely once this
            // pid is confirmed dead, while still letting readers verify
            // provenance in the meantime.
            removeFile(userInputResponsePath);
            removeFile(elicitationResponsePath);
            removeFile(setModelRequestPath);
            for (const path of workflowPaths.values()) removeFile(path);
        }
    }
    async function shutdown(signal) {
        if (shuttingDown) return;
        shuttingDown = true;
        cleanupSharedFiles();
        await awaitEventInterestRegistrations();
        await releaseEventInterests();
        process.exit(signal === "SIGINT" ? 130 : 143);
    }
    process.once("SIGTERM", () => { shutdown("SIGTERM").catch(() => process.exit(143)); });
    process.once("SIGINT", () => { shutdown("SIGINT").catch(() => process.exit(130)); });
    process.once("exit", cleanupSharedFiles);

    function onQuestionEvent(event) {
        if (applyQuestionEvent(event)) publish();
    }
    session.on("user_input.requested", onQuestionEvent);
    session.on("user_input.completed", onQuestionEvent);
    session.on("elicitation.requested", onQuestionEvent);
    session.on("elicitation.completed", onQuestionEvent);

    // Both user_input.requested and elicitation.requested are gated events: the
    // runtime only delivers them to consumers that register interest, otherwise
    // it keeps its default terminal-only handling. Register AFTER attaching the
    // listeners so a question dispatched immediately can't slip past them.
    for (const eventType of ["user_input.requested", "elicitation.requested"]) {
        if (shuttingDown) break;
        await registerEventInterest(eventType);
    }

    // Keep this Copilot session's last good drawer visible while history
    // is fetched, but clear a snapshot left by a different Copilot session.
    const restoredTranscript = restoreMatchingTranscript();
    const preservedTranscriptTurns = restoredTranscript
        ? [...transcriptTurns]
        : [];
    const preservedDroppedTurns = restoredTranscript
        ? recentlyDroppedTurns.map(({ turn }) => turn)
        : [];
    await bootstrapConversation(conversationGeneration, {
        preservedTurns: preservedTranscriptTurns,
        preservedDroppedTurns,
        publishEmptyPlaceholder: true,
    });

    refreshSchedules();
    refreshModels();
    refreshRuntimeActivity(true);
    refreshWorkflow();

    processUserInputResponse();
    processElicitationResponse();
    processSetModelRequest();
    processCloseSessionRequest();
    for (const kind of workflowKinds) processWorkflowAction(kind);

    timer = setInterval(() => {
        refreshForegroundAuthoritySoon();
        // Cheap safety net first: if the identity moved without a lifecycle
        // event reaching us, everything below must run against the new
        // conversation, not the one we just left.
        if (reconcileSessionIdentityFromSdk()) return;
        // Heartbeat. The host reads `updatedAt` as proof this session is
        // still alive (its staleness thresholds are 10s/15s), so liveness
        // must not ride on an RPC: `schedule.list` can hang, and either
        // refresh can be suppressed outright by its single-flight guard
        // while a previous call is still outstanding. The runtime observation
        // this tick takes publishes when it succeeds, so the workflow it
        // certifies is current, and that write is the heartbeat. This timer
        // writes the heartbeat when nothing has published within a twentieth
        // of the poll. Publishing here as well wrote every idle session's
        // snapshot twice a tick: 21.7 writes a second across 56 sessions on
        // Nov 13, nine in ten of them changing nothing but timestamps.
        heartbeatTimer = setTimeout(publish, DURABLE_RECONCILE_POLL_MS / 20);
        const generation = conversationGeneration;
        const questionRecovery = recoverQuestionsBounded();
        refreshRuntimeActivity(false, { heartbeat: true });
        refreshSchedules();
        dropStoppedSubagents();
        refreshModels();
        refreshWorkflow();
        processUserInputResponse();
        processElicitationResponse();
        processSetModelRequest();
        processCloseSessionRequest();
        // Replay receipts immediately, but let recovery settle before a new restart,
        // MCP reload, park check or tracker reload.
        for (const kind of workflowKinds) processWorkflowAction(kind, !idleKinds.has(kind));
        questionRecovery.then(() => {
            if (shuttingDown || generation !== conversationGeneration) return;
            for (const kind of idleKinds) processWorkflowAction(kind);
            reloadNewerTracker();
            sealTurnOfIdleSession();
        });
        scheduleDurableReconcile(0);
    }, DURABLE_RECONCILE_POLL_MS);
    foregroundHandlingReady = true;
    activateForegroundSharedFiles();
}
