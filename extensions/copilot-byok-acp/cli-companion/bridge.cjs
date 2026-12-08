"use strict";

const net = require("node:net");
const fs = require("node:fs/promises");
const path = require("node:path");
const { createHash, randomBytes, randomUUID, timingSafeEqual } = require("node:crypto");
const { bridgeDirectory, sameDirectory } = require("./bridgeFiles.cjs");

const SOURCE = "agent-foundry-vscode";
const MAX_FRAME = 512 * 1024;
const commands = [{ name: "session", description: "Show the attached live CLI session (/session info)." }];

class LiveBridge {
  constructor(session, options = {}) {
    this.session = session;
    this.directory = options.directory ?? bridgeDirectory();
    this.autoConnect = options.autoConnect === true;
    this.sockets = new Set();
    this.unsubscribe = session.on((event) => this.event(event));
  }

  guardPrompt(input) {
    const turn = this.turn;
    if (!turn) return;
    if (turn.admitting && input.prompt === turn.text && !turn.cancelled) {
      turn.admitting = false;
      return;
    }
    return { decision: "block", reason: "A VS Code ACP request owns this CLI turn. Wait or cancel it before submitting another prompt." };
  }

  async reviewFile(value) {
    const root = this.descriptor?.cwd;
    if (!root || typeof value !== "string" || value.length > 1024 || /[\u0000-\u001f\u007f]/.test(value)) return;
    const absolute = path.resolve(root, value);
    const relative = path.relative(root, absolute);
    const parts = relative.split(path.sep);
    if (!relative || path.isAbsolute(relative) || parts.some((part) => !part || part === ".." ||
        /^(?:\.git|\.copilot|\.foundry-acp|\.azure|\.aws|\.ssh|node_modules)$/i.test(part)) ||
        /:/.test(relative) || /(?:^|[\\/])(?:\.env[^\\/]*|\.npmrc|\.pypirc|credentials(?:\.[^\\/]*)?)$/i.test(relative) ||
        /\.(?:pem|key|pfx|p12|keystore)$/i.test(relative)) return;
    const policy = await this.session.rpc.contentExclusion?.checkPaths?.({ paths: [absolute] });
    if (policy?.available !== true || policy.checks?.length !== 1 ||
        policy.checks[0].excluded !== false || !sameDirectory(policy.checks[0].path, absolute)) return;
    let cursor = root;
    for (const part of parts) {
      cursor = path.join(cursor, part);
      try {
        if ((await fs.lstat(cursor)).isSymbolicLink()) return;
      } catch (error) {
        if (error.code === "ENOENT") return { path: relative, exists: false, text: "" };
        throw error;
      }
    }
    const file = await fs.open(absolute, "r");
    try {
      const stat = await file.stat();
      if (!stat.isFile() || stat.size > 32768) return;
      const buffer = Buffer.alloc(32769);
      const { bytesRead } = await file.read(buffer, 0, buffer.length, 0);
      if (bytesRead > 32768 || bytesRead !== (await file.stat()).size ||
          !sameDirectory(await fs.realpath(absolute), absolute)) return;
      const text = new TextDecoder("utf-8", { fatal: true }).decode(buffer.subarray(0, bytesRead));
      if (!text.includes("\0")) return { path: relative, exists: true, text };
    } finally { await file.close(); }
  }

  async beforeTool(input) {
    const turn = this.turn;
    if (!turn?.owns || turn.cancelled || input.sessionId !== this.session.sessionId ||
        !["edit", "create", "apply_patch"].includes(input.toolName)) return;
    const args = input.toolArgs;
    if (!args || typeof args !== "object") return;
    const paths = input.toolName === "apply_patch" ?
      [...String(args.patch ?? args.input ?? "").matchAll(/^\*\*\* (?:Add File|Update File|Delete File|Move to): (.+)$/gm)].map((match) => match[1]) :
      [args.path ?? args.file_path ?? args.filePath];
    turn.snapshots ??= new Map();
    turn.snapshotWork = (turn.snapshotWork ?? Promise.resolve()).then(async () => {
      for (const value of paths.slice(0, 12)) {
        if (this.turn !== turn || turn.cancelled || turn.snapshots.size >= 12) break;
        const key = typeof value === "string" ? path.resolve(this.descriptor.cwd, value) : "";
        if (!key || turn.snapshots.has(key)) continue;
        try {
          const before = await this.reviewFile(value);
          if (before) turn.snapshots.set(key, before);
          else turn.reviewSkipped = true;
        } catch { turn.reviewSkipped = true; }
      }
    }).catch(() => { turn.reviewSkipped = true; });
    await turn.snapshotWork;
    // Observation only: never return a tool permission override or modify its arguments.
  }

  async publishPlan(turn) {
    if (this.turn !== turn || !turn.owns || turn.cancelled || !this.session.rpc.plan?.readSqlTodosWithDependencies) return;
    try {
      const { rows } = await this.session.rpc.plan.readSqlTodosWithDependencies();
      if (this.turn !== turn || turn.cancelled || !Array.isArray(rows) || !rows.length) return;
      const entries = rows.slice(0, 64).filter((row) => typeof row.title === "string").map((row) => ({
        content: `${row.status === "blocked" ? "[blocked] " : ""}${row.title}`.replace(/[\u0000-\u001f\u007f]/g, " ").slice(0, 512),
        status: row.status === "done" ? "completed" : row.status === "in_progress" ? "in_progress" : "pending",
        priority: "medium"
      }));
      if (entries.length) this.notify(turn.client, { sessionUpdate: "plan", entries });
    } catch { /* Missing/failed plan metadata must not change CLI execution. */ }
  }

  async finishExperience(turn) {
    if (turn.experienceFinished) return;
    turn.experienceFinished = true;
    await turn.snapshotWork;
    await turn.planWork;
    await this.publishPlan(turn);
    let bytes = 0;
    for (const [file, before] of turn.snapshots ?? []) {
      try {
        const after = await this.reviewFile(file);
        if (this.turn !== turn) return;
        if (!after) { turn.reviewSkipped = true; continue; }
        if (before.text === after.text && before.exists === after.exists) continue;
        bytes += Buffer.byteLength(before.text + after.text, "utf8");
        if (bytes > 196608) { turn.reviewSkipped = true; break; }
        this.notify(turn.client, { sessionUpdate: "tool_call_update", toolCallId: `review-${randomUUID()}`,
          status: "completed", content: [{
            type: "diff", path: before.path, oldText: before.exists ? before.text : null, newText: after.text,
            _meta: { foundryReview: { beforeExists: before.exists, afterExists: after.exists } }
          }] });
      } catch { turn.reviewSkipped = true; }
    }
    if (turn.reviewSkipped) this.notify(turn.client, { sessionUpdate: "agent_message_chunk", content: { type: "text",
      text: "\n\nSome CLI file previews were unavailable or excluded. Use your normal Source Control workflow to inspect permitted changes." } });
  }

  async models(skipCache = false) {
    const catalog = await this.session.rpc.model.list({ skipCache });
    const current = await this.session.rpc.model.getCurrent();
    if (!Array.isArray(catalog.list) || catalog.list.length > 256) {
      throw new Error("The CLI model catalog is invalid or too large.");
    }
    const models = [];
    const keys = new Set();
    for (const row of catalog.list) {
      if (!row || typeof row.id !== "string" || !row.id.length || row.id.length > 256 ||
          /[\u0000-\u001f\u007f]/.test(row.id) ||
          row.policy && !["enabled", "unconfigured"].includes(row.policy.state)) continue;
      const name = typeof row.name === "string" ? row.name : row.id;
      if (!name.trim() || name.length > 256 || /[\u0000-\u001f\u007f]/.test(name)) continue;
      const providerId = row.provider?.id;
      if (providerId !== undefined && (typeof providerId !== "string" || providerId.length > 256 ||
          /[\u0000-\u001f\u007f]/.test(providerId))) continue;
      const id = createHash("sha256").update(JSON.stringify([providerId ?? null, row.id])).digest("hex");
      if (keys.has(id)) continue;
      keys.add(id);
      const limits = row.capabilities?.limits;
      const positive = (value, fallback) => Number.isSafeInteger(value) && value > 0 && value <= 10000000 ? value : fallback;
      models.push({ id, name, maxInputTokens: positive(limits?.max_prompt_tokens, 32768),
        maxOutputTokens: positive(limits?.max_output_tokens, 8192),
        selection: { modelId: row.id, ...(providerId !== undefined ? { providerId } : {}) } });
    }
    const selected = models.find((model) => model.selection.modelId === current.modelId &&
      (model.selection.providerId ?? undefined) === (current.providerId ?? undefined));
    return { models, currentModelId: selected?.id };
  }

  async start() {
    if (this.starting) return this.starting;
    if (this.server) return this.descriptor;
    this.starting = this.open();
    try { return await this.starting; } finally { this.starting = undefined; }
  }

  async open() {
    for (const [object, method] of [[this.session.rpc.metadata, "snapshot"], [this.session.rpc.metadata, "isProcessing"],
      [this.session.rpc.permissions, "setRequired"], [this.session.rpc.permissions, "handlePendingPermissionRequest"],
      [this.session.rpc.queue, "withdrawMessage"], [this.session.rpc.model, "list"],
      [this.session.rpc.model, "getCurrent"], [this.session.rpc.model, "switchTo"]]) {
      if (typeof object?.[method] !== "function") throw new Error("Update Copilot CLI: its extension SDK must support live-session metadata, model discovery/switching, permissions, and queue withdrawal.");
    }
    const metadata = await this.session.rpc.metadata.snapshot();
    if (metadata.isRemote) throw new Error("Only a local CLI session can expose this bridge.");
    const cwd = await fs.realpath(metadata.workingDirectory);
    await fs.mkdir(this.directory, { recursive: true, mode: 0o700 });
    if ((await fs.lstat(this.directory)).isSymbolicLink()) throw new Error("The bridge directory must not be a symbolic link.");
    const instanceId = randomUUID();
    const server = net.createServer((socket) => this.accept(socket));
    this.server = server;
    try {
      await new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(0, "127.0.0.1", resolve);
      });
      server.on("error", () => { void this.stop().catch(() => {}); });
      this.descriptor = {
        version: 1, instanceId, sessionId: this.session.sessionId, cwd,
        port: server.address().port, pid: process.pid, token: randomBytes(32).toString("hex")
      };
      if (this.autoConnect) this.descriptor.autoConnectUntil = Date.now() + 120000;
      this.file = path.join(this.directory, `${instanceId}.json`);
      await this.session.rpc.permissions.setRequired({ required: true });
      await fs.writeFile(this.file, JSON.stringify(this.descriptor), { flag: "wx", mode: 0o600 });
      return this.descriptor;
    } catch (error) {
      await this.close();
      throw error;
    }
  }

  accept(socket) {
    if (this.sockets.size >= 16) return socket.destroy();
    this.sockets.add(socket);
    socket.setNoDelay(true);
    const state = { socket, authenticated: false, initialized: false, attached: false, permissions: new Map() };
    const timer = setTimeout(() => socket.destroy(), 5000);
    let input = Buffer.alloc(0);
    socket.on("error", () => {});
    socket.on("close", () => {
      clearTimeout(timer);
      this.sockets.delete(socket);
      if (this.client === state) this.client = undefined;
      if (this.turn?.client === state) void this.cancel(this.turn).catch(() => {});
      state.permissions.clear();
    });
    socket.on("data", (chunk) => {
      input = Buffer.concat([input, chunk]);
      if (input.length > MAX_FRAME) return socket.destroy();
      let end;
      while ((end = input.indexOf(10)) !== -1) {
        const frame = input.subarray(0, end);
        input = input.subarray(end + 1);
        let message;
        try { message = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(frame)); }
        catch { socket.destroy(); return; }
        if (!state.authenticated) {
          const expected = this.descriptor;
          const token = typeof message?.token === "string" ? message.token : "";
          const catalog = message?.mode === "catalog";
          if (!expected || this.client && !catalog || !message || message.method !== "foundry/acp-auth" ||
              message.mode !== undefined && !catalog ||
              message.instanceId !== expected.instanceId || !/^[a-f0-9]{64}$/.test(token) ||
              !timingSafeEqual(Buffer.from(token), Buffer.from(expected.token))) {
            socket.destroy();
            return;
          }
          clearTimeout(timer);
          state.authenticated = true;
          state.catalog = catalog;
          if (!catalog) this.client = state;
          this.write(state, { ok: true, instanceId: expected.instanceId });
        } else {
          void this.handle(state, message).catch(() => socket.destroy());
        }
      }
    });
  }

  write(client, message) {
    if (client.socket.destroyed) return;
    const frame = JSON.stringify(message) + "\n";
    if (client.socket.writableLength + Buffer.byteLength(frame) > 2 * MAX_FRAME) {
      client.socket.destroy();
      return;
    }
    client.socket.write(frame);
  }

  notify(client, update) {
    this.write(client, { jsonrpc: "2.0", method: "session/update", params: { sessionId: this.session.sessionId, update } });
  }

  async handle(client, message) {
    if (!message || message.jsonrpc !== "2.0") return client.socket.destroy();
    if (!message.method) {
      const permission = client.permissions.get(message.id);
      client.permissions.delete(message.id);
      if (permission && this.turn === permission.turn) {
        const option = message.result?.outcome;
        const allowed = option?.outcome === "selected" && option.optionId === "allow-once";
        await this.session.rpc.permissions.handlePendingPermissionRequest({
          requestId: permission.requestId,
          result: allowed ? { kind: "approve-once", approvedInteractively: true } : { kind: "reject" }
        });
      }
      return;
    }
    const reply = (result) => {
      if (message.id !== undefined) this.write(client, { jsonrpc: "2.0", id: message.id, result });
    };
    const reject = (text, code = -32602) => {
      if (message.id !== undefined) this.write(client, { jsonrpc: "2.0", id: message.id,
        error: { code, message: text } });
    };
    try {
      if (message.method === "initialize") {
        if (client.initialized || message.params?.protocolVersion !== 1) return reject("ACP protocol version 1 is required.");
        client.initialized = true;
        return reply({ protocolVersion: 1, agentCapabilities: { loadSession: false }, _meta: { foundryModels: 1 },
          agentInfo: { name: "foundry-live-session", version: "0.4.1" } });
      }
      if (!client.initialized) return reject("Initialize ACP before attaching.");
      const params = message.params ?? {};
      if (client.catalog && message.method !== "foundry/models/list") return reject("Catalog connections cannot prompt, attach, cancel, or change a model.");
      if (message.method === "foundry/models/list") {
        if (params.sessionId !== this.session.sessionId) return reject("Read models for the exact live CLI session.");
        const catalog = await this.models(params.skipCache === true);
        return reply({ models: catalog.models.map(({ selection, ...model }) => model), currentModelId: catalog.currentModelId });
      }
      if (message.method === "session/new") {
        const metadata = await this.session.rpc.metadata.snapshot();
        if (typeof params.cwd !== "string" || !sameDirectory(await fs.realpath(params.cwd), await fs.realpath(metadata.workingDirectory)) ||
            !sameDirectory(await fs.realpath(metadata.workingDirectory), this.descriptor.cwd) ||
            !Array.isArray(params.mcpServers) || params.mcpServers.length) {
          return reject("The IDE must use the live CLI's workspace. The bridge cannot change its directory or MCP servers.", -32002);
        }
        client.attached = true;
        reply({ sessionId: this.session.sessionId });
        this.notify(client, { sessionUpdate: "available_commands_update", availableCommands: commands });
        return;
      }
      if (!client.attached || params.sessionId !== this.session.sessionId) return reject("Attach to the live CLI session first.");
      if (message.method === "session/cancel") {
        if (this.turn?.client === client) await this.cancel(this.turn);
        return;
      }
      if (message.method !== "session/prompt") return reject("This bridge only attaches, prompts, and cancels the existing conversation.");
      if (!Array.isArray(params.prompt) || params.prompt.some((part) => part.type !== "text" || typeof part.text !== "string")) {
        return reject("Send text content only.");
      }
      const text = params.prompt.map((part) => part.text).join("\n");
      if (!text.trim() || text.length > 32768 || text.includes("\0")) return reject("Send 1-32768 prompt characters without NUL.");
      if (/^\/session(?:\s+info)?\s*$/.test(text)) {
        const metadata = await this.session.rpc.metadata.snapshot();
        this.notify(client, { sessionUpdate: "agent_message_chunk", content: { type: "text",
          text: `Shared CLI session: ${this.session.sessionId}\nWorkspace: ${metadata.workingDirectory}\nModel: ${metadata.selectedModel ?? "CLI-selected"}` } });
        return reply({ stopReason: "end_turn" });
      }
      if (text.trimStart().startsWith("/")) return reject("Run CLI slash commands in the terminal. /new cannot reset this shared conversation.");
      if ((await this.session.rpc.metadata.isProcessing()).processing || this.turn) {
        return reject("The CLI is busy. Wait for its current work before sending from VS Code.", -32001);
      }
      // Reserve before awaiting another RPC so two IDE requests cannot share a turn.
      if (this.turn) return reject("An ACP prompt is already active.");
      const turn = { client, text, admitting: false, events: [], streamed: new Set(), owns: false, cancelled: false };
      this.turn = turn;
      try {
        const done = new Promise((resolve, fail) => { turn.resolve = resolve; turn.reject = fail; });
        // A prompt failure can arrive before send acknowledges admission.
        void done.catch(() => {});
        const modelId = params._meta?.foundryModelId;
        if (modelId !== undefined) {
          if (typeof modelId !== "string" || !/^[a-f0-9]{64}$/.test(modelId)) return reject("Select an advertised CLI model.");
          const catalog = await this.models(true);
          const model = catalog.models.find((candidate) => candidate.id === modelId);
          if (!model) return reject("The selected CLI model is no longer available. Refresh the model picker; no prompt was sent.", -32003);
          if (turn.cancelled || client.socket.destroyed) return reply({ stopReason: "cancelled" });
          if ((await this.session.rpc.metadata.isProcessing()).processing) return reject("The CLI became busy; no model was changed or prompt sent.", -32001);
          if (model.id !== catalog.currentModelId) {
            const result = await this.session.rpc.model.switchTo(model.selection);
            if (result.status !== "applied") return reject("The CLI did not apply the selected model. No prompt was sent.");
          }
        }
        if (turn.cancelled || client.socket.destroyed) return reply({ stopReason: "cancelled" });
        turn.admitting = true;
        turn.send = this.session.send({ prompt: text, source: SOURCE, mode: "enqueue" });
        turn.messageId = await turn.send;
        for (const event of turn.events) this.processEvent(turn, event);
        turn.events = undefined;
        if (turn.cancelled) await this.cancel(turn);
        const outcome = await done;
        await this.finishExperience(turn);
        reply(outcome);
      } finally {
        await this.finishExperience(turn).catch(() => {});
        if (this.turn === turn) this.turn = undefined;
        client.permissions.clear();
      }
    } catch {
      reject("The live CLI request failed. Check the terminal, provider authorization and JWT refresh before retrying; no prompt was replayed.");
    }
  }

  event(event) {
    if (event.type === "session.shutdown" || event.type === "session.context_changed") {
      if (event.type === "session.shutdown" || event.data.cwd && this.descriptor && !sameDirectory(event.data.cwd, this.descriptor.cwd)) {
        void this.stop().catch(() => {});
      }
    }
    const turn = this.turn;
    if (!turn) return;
    if (turn.events) turn.events.push(event);
    else this.processEvent(turn, event);
  }

  processEvent(turn, event) {
    if (this.turn !== turn) return;
    const data = event.data ?? {};
    if (event.type === "user.message" && data.messageId === turn.messageId) turn.owns = true;
    if ((event.type === "session.error" || event.type === "session.warning" && data.warningType === "policy_blocked") &&
        data.originatingMessageId === turn.messageId) turn.reject(new Error("CLI request failed."));
    if (!turn.owns) return;
    if (event.type === "permission.requested" && !turn.cancelled) {
      const id = `permission-${randomUUID()}`;
      turn.client.permissions.set(id, { requestId: data.requestId, turn });
      this.write(turn.client, { jsonrpc: "2.0", id, method: "session/request_permission", params: {
        sessionId: this.session.sessionId,
        toolCall: { toolCallId: data.permissionRequest?.toolCallId ?? data.requestId,
          title: `CLI permission: ${data.permissionRequest?.kind ?? "tool"}`, status: "pending",
          rawInput: data.permissionRequest },
        options: [{ optionId: "allow-once", name: "Allow once", kind: "allow_once" },
          { optionId: "deny-once", name: "Deny", kind: "reject_once" }]
      } });
    }
    if (event.type === "permission.completed") {
      for (const [id, pending] of turn.client.permissions) {
        if (pending.requestId === data.requestId) turn.client.permissions.delete(id);
      }
    }
    if (event.agentId || data.parentToolCallId) return;
    if (event.type === "session.todos_changed" || event.type === "session.plan_changed") {
      turn.planWork = (turn.planWork ?? Promise.resolve()).then(() => this.publishPlan(turn));
    }
    if (event.type === "assistant.message_delta" && !turn.cancelled) {
      turn.streamed.add(data.messageId);
      this.notify(turn.client, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: data.deltaContent } });
    } else if (event.type === "assistant.message" && data.originatingMessageId === turn.messageId && !turn.cancelled) {
      if (!turn.streamed.has(data.messageId) && data.content) {
        this.notify(turn.client, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: data.content } });
      }
    } else if (event.type === "tool.execution_start") {
      this.notify(turn.client, { sessionUpdate: "tool_call", toolCallId: data.toolCallId,
        title: data.toolTitle ?? data.toolName ?? "CLI tool", status: "in_progress" });
    } else if (event.type === "tool.execution_complete") {
      this.notify(turn.client, { sessionUpdate: "tool_call_update", toolCallId: data.toolCallId,
        status: data.success ? "completed" : "failed" });
    } else if (event.type === "session.idle") {
      turn.finished = true;
      turn.resolve({ stopReason: turn.cancelled || data.aborted ? "cancelled" : "end_turn" });
    }
  }

  async cancel(turn) {
    if (turn.cancellation) return turn.cancellation;
    turn.cancellation = this.cancelOwnedTurn(turn);
    return turn.cancellation;
  }

  async cancelOwnedTurn(turn) {
    if (this.turn !== turn || turn.finished) return;
    turn.cancelled = true;
    await turn.send?.catch(() => {});
    if (this.turn !== turn || turn.finished || !turn.messageId) return;
    if (turn.owns) await this.session.abort();
    else {
      const result = await this.session.rpc.queue.withdrawMessage({ messageId: turn.messageId, expectedPrompt: turn.text });
      if (!result.removed && !result.interrupted) throw new Error("The CLI could not withdraw the queued request.");
      turn.resolve({ stopReason: "cancelled" });
    }
  }

  async stop() {
    await this.starting?.catch(() => {});
    if (this.stopping) return this.stopping;
    this.stopping = this.close();
    try { await this.stopping; } finally { this.stopping = undefined; }
  }

  async close() {
    try {
      if (this.turn) await this.cancel(this.turn);
    } finally {
      for (const socket of this.sockets) socket.destroy();
      if (this.server) {
        const server = this.server;
        this.server = undefined;
        await new Promise((resolve) => server.close(resolve));
      }
      if (this.file) {
        await fs.unlink(this.file).catch((error) => { if (error.code !== "ENOENT") throw error; });
        await fs.unlink(path.join(this.directory, `.${this.descriptor.instanceId}.auto-open`)).catch((error) => {
          if (error.code !== "ENOENT") throw error;
        });
        this.file = undefined;
      }
      this.descriptor = undefined;
      await this.session.rpc.permissions.setRequired({ required: false });
    }
  }
}

module.exports = { LiveBridge };
