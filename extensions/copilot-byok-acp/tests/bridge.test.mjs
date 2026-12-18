import assert from "node:assert/strict";
import { once } from "node:events";
import { randomUUID } from "node:crypto";
import { mkdir, mkdtemp, rm } from "node:fs/promises";
import net from "node:net";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import path from "node:path";
import { createInterface } from "node:readline";
import test from "node:test";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const companionRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
  "cli-companion"
);
const { LiveBridge } = require(path.join(companionRoot, "bridge.cjs"));

async function sessionFixture(t, options = {}) {
  const temporary = await mkdtemp(path.join(tmpdir(), "copilot-byok-live-"));
  const workspace = path.join(temporary, "workspace");
  const directory = path.join(temporary, "bridges");
  await Promise.all([mkdir(workspace), mkdir(directory)]);
  const listeners = new Set();
  const sent = [];
  let processing = false;
  let required = false;
  let aborts = 0;
  let currentModel = "fixture/model";
  const emit = (type, data = {}) => {
    if (type === "session.idle") processing = false;
    for (const listener of listeners) listener({ type, data });
  };
  const session = {
    sessionId: `session_${randomUUID().replaceAll("-", "")}`,
    on(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    rpc: {
      metadata: {
        snapshot: async () => ({
          workingDirectory: workspace,
          selectedModel: currentModel,
          isRemote: false
        }),
        isProcessing: async () => ({ processing })
      },
      permissions: {
        setRequired: async ({ required: value }) => {
          required = value;
        },
        handlePendingPermissionRequest: async () => ({ handled: true })
      },
      queue: {
        withdrawMessage: async () => ({ removed: true, interrupted: false })
      },
      contentExclusion: {
        checkPaths: async ({ paths }) => ({
          available: true,
          checks: paths.map((file) => ({ path: file, excluded: false }))
        })
      },
      plan: {
        readSqlTodosWithDependencies: async () => ({ rows: [], dependencies: [] })
      },
      model: {
        list: async () => ({
          list: [{ id: currentModel, name: "Fixture model", capabilities: {} }]
        }),
        getCurrent: async () => ({ modelId: currentModel }),
        switchTo: async ({ modelId }) => {
          currentModel = modelId;
          return { status: "applied", modelId };
        }
      }
    },
    async send(message) {
      const messageId = randomUUID();
      sent.push(message);
      processing = true;
      setImmediate(() => {
        emit("user.message", {
          messageId,
          content: message.prompt,
          source: message.source
        });
        if (options.wait) return;
        emit("assistant.message_delta", {
          messageId: "assistant",
          deltaContent: "shared response"
        });
        emit("assistant.message", {
          messageId: "assistant",
          content: "shared response",
          originatingMessageId: messageId
        });
        emit("session.idle");
      });
      return messageId;
    },
    abort: async () => {
      aborts++;
      emit("session.idle", { aborted: true });
    }
  };
  const bridge = new LiveBridge(session, { directory });
  const descriptor = await bridge.start();
  t.after(async () => {
    await bridge.stop();
    await rm(temporary, { recursive: true, force: true });
  });
  return {
    bridge,
    descriptor,
    directory,
    sent,
    workspace,
    session,
    permissionRequired: () => required,
    abortCount: () => aborts
  };
}

async function connectClient(descriptor, { catalog = false } = {}) {
  const socket = net.createConnection({ host: "127.0.0.1", port: descriptor.port });
  await once(socket, "connect");
  const reader = createInterface({ input: socket });
  const listeners = new Set();
  const pending = new Map();
  let nextId = 1;
  reader.on("line", (line) => {
    const message = JSON.parse(line);
    if (message.id !== undefined && pending.has(message.id)) {
      const request = pending.get(message.id);
      pending.delete(message.id);
      request(message);
      return;
    }
    for (const listener of listeners) listener(message);
  });
  socket.write(`${JSON.stringify({
    method: "foundry/acp-auth",
    instanceId: descriptor.instanceId,
    token: descriptor.token,
    ...(catalog ? { mode: "catalog" } : {})
  })}\n`);
  const authenticated = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("Bridge authentication timed out")), 1000);
    const listener = (message) => {
      if (message.ok === true) {
        clearTimeout(timer);
        listeners.delete(listener);
        resolve(message);
      }
    };
    listeners.add(listener);
    socket.once("error", reject);
    socket.once("close", () => reject(new Error("Bridge rejected authentication")));
  });
  assert.equal(authenticated.instanceId, descriptor.instanceId);
  const rpc = (method, params) => new Promise((resolve, reject) => {
    const id = nextId++;
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`${method} timed out`));
    }, 2000);
    pending.set(id, (message) => {
      clearTimeout(timer);
      if (message.error) reject(new Error(message.error.message));
      else resolve(message.result);
    });
    socket.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
  });
  return {
    rpc,
    socket,
    updates: listeners
  };
}

test("live bridge attaches to the existing session and forwards one ACP turn", async (t) => {
  const fixture = await sessionFixture(t);
  const client = await connectClient(fixture.descriptor);
  t.after(() => client.socket.destroy());
  await client.rpc("initialize", { protocolVersion: 1 });
  const attached = await client.rpc("session/new", {
    cwd: fixture.workspace,
    mcpServers: []
  });
  assert.equal(attached.sessionId, fixture.session.sessionId);
  const updates = [];
  const listener = (message) => {
    if (message.method === "session/update") updates.push(message.params.update);
  };
  client.updates.add(listener);
  const result = await client.rpc("session/prompt", {
    sessionId: fixture.session.sessionId,
    prompt: [{ type: "text", text: "same-session prompt" }]
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(fixture.sent.length, 1);
  assert.equal(fixture.sent[0].prompt, "same-session prompt");
  assert.equal(fixture.sent[0].source, "agent-foundry-vscode");
  assert.equal(
    updates
      .filter(({ sessionUpdate }) => sessionUpdate === "agent_message_chunk")
      .map(({ content }) => content.text)
      .join(""),
    "shared response"
  );
  assert.equal(fixture.permissionRequired(), true);
});

test("catalog connection cannot attach or prompt while Chat owns the bridge", async (t) => {
  const fixture = await sessionFixture(t);
  const chat = await connectClient(fixture.descriptor);
  const catalog = await connectClient(fixture.descriptor, { catalog: true });
  t.after(() => {
    chat.socket.destroy();
    catalog.socket.destroy();
  });
  await catalog.rpc("initialize", { protocolVersion: 1 });
  const models = await catalog.rpc("foundry/models/list", {
    sessionId: fixture.session.sessionId
  });
  assert.equal(models.models.length, 1);
  await assert.rejects(
    catalog.rpc("session/new", { cwd: fixture.workspace, mcpServers: [] }),
    /Catalog connections/
  );
  assert.equal(fixture.sent.length, 0);
});

test("model catalog preserves valid CLI context limits and bounds invalid values", async (t) => {
  const fixture = await sessionFixture(t);
  const catalog = await connectClient(fixture.descriptor, { catalog: true });
  t.after(() => catalog.socket.destroy());
  await catalog.rpc("initialize", { protocolVersion: 1 });

  fixture.session.rpc.model.list = async () => ({
    list: [{
      id: "fixture/model",
      name: "Fixture model",
      capabilities: { limits: { max_prompt_tokens: 272000, max_output_tokens: 32768 } }
    }]
  });
  let result = await catalog.rpc("foundry/models/list", {
    sessionId: fixture.session.sessionId,
    skipCache: true
  });
  assert.equal(result.models[0].maxInputTokens, 272000);
  assert.equal(result.models[0].maxOutputTokens, 32768);

  fixture.session.rpc.model.list = async () => ({
    list: [{
      id: "fixture/model",
      name: "Fixture model",
      capabilities: { limits: { max_prompt_tokens: 10000001, max_output_tokens: -1 } }
    }]
  });
  result = await catalog.rpc("foundry/models/list", {
    sessionId: fixture.session.sessionId,
    skipCache: true
  });
  assert.equal(result.models[0].maxInputTokens, 32768);
  assert.equal(result.models[0].maxOutputTokens, 8192);
});

test("bridge rejects malformed Unicode and wrong capabilities without sharing the session", async (t) => {
  const fixture = await sessionFixture(t);
  for (const token of ["short", "é".repeat(64), "c".repeat(64)]) {
    const socket = net.createConnection({
      host: "127.0.0.1",
      port: fixture.descriptor.port
    });
    await once(socket, "connect");
    const closed = once(socket, "close");
    socket.write(`${JSON.stringify({
      method: "foundry/acp-auth",
      instanceId: fixture.descriptor.instanceId,
      token
    })}\n`);
    await closed;
  }
  const client = await connectClient(fixture.descriptor);
  t.after(() => client.socket.destroy());
  assert.equal(fixture.bridge.client.authenticated, true);
});

test("busy CLI work rejects an ACP prompt without aborting terminal work", async (t) => {
  const fixture = await sessionFixture(t);
  fixture.session.rpc.metadata.isProcessing = async () => ({ processing: true });
  fixture.session.send = async () => {
    throw new Error("Must not send a prompt to a busy CLI.");
  };
  const client = await connectClient(fixture.descriptor);
  t.after(() => client.socket.destroy());
  await client.rpc("initialize", { protocolVersion: 1 });
  await client.rpc("session/new", { cwd: fixture.workspace, mcpServers: [] });
  await assert.rejects(client.rpc("session/prompt", {
    sessionId: fixture.session.sessionId,
    prompt: [{ type: "text", text: "busy" }]
  }), /busy/);
  assert.equal(fixture.abortCount(), 0);
  assert.equal(fixture.sent.length, 0);
});

test("disconnect cancels only IDE-owned work and leaves the bridge available", async (t) => {
  const fixture = await sessionFixture(t, { wait: true });
  const client = await connectClient(fixture.descriptor);
  await client.rpc("initialize", { protocolVersion: 1 });
  await client.rpc("session/new", { cwd: fixture.workspace, mcpServers: [] });
  const waiting = client.rpc("session/prompt", {
    sessionId: fixture.session.sessionId,
    prompt: [{ type: "text", text: "waiting" }]
  });
  await waitFor(() => fixture.bridge.turn !== undefined);
  client.socket.destroy();
  await assert.rejects(waiting);
  await waitFor(() => fixture.bridge.client === undefined);
  assert.equal(fixture.bridge.server.listening, true);
  assert.equal(fixture.abortCount(), 1);
  assert.equal(fixture.sent.length, 1, "Socket loss must not replay the prompt.");
});

test("bridge restart removes registration and rotates capability", async (t) => {
  const fixture = await sessionFixture(t);
  const first = fixture.descriptor;
  await fixture.bridge.stop();
  const { discoverBridges } = require(path.join(companionRoot, "bridgeFiles.cjs"));
  assert.deepEqual(await discoverBridges(fixture.workspace, fixture.directory), []);
  const second = await fixture.bridge.start();
  assert.equal(second.sessionId, first.sessionId);
  assert.notEqual(second.token, first.token);
  assert.notEqual(second.instanceId, first.instanceId);
});

test("100 bridge reconnect cycles leave one registration and no stale client", async (t) => {
  const fixture = await sessionFixture(t);
  const { discoverBridges } = require(path.join(companionRoot, "bridgeFiles.cjs"));
  let previousToken = fixture.descriptor.token;
  for (let cycle = 0; cycle < 100; cycle++) {
    await fixture.bridge.stop();
    assert.deepEqual(await discoverBridges(fixture.workspace, fixture.directory), []);
    const descriptor = await fixture.bridge.start();
    assert.notEqual(descriptor.token, previousToken);
    previousToken = descriptor.token;
    assert.equal(
      (await discoverBridges(fixture.workspace, fixture.directory)).length,
      1
    );
    assert.equal(fixture.bridge.client, undefined);
  }
});

async function waitFor(predicate, timeout = 2000) {
  const deadline = Date.now() + timeout;
  while (!predicate() && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.equal(predicate(), true, "Timed out waiting for bridge state.");
}
