import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { copyFile, mkdir, mkdtemp, rm } from "node:fs/promises";
import http from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { pathToFileURL, fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repository = path.resolve(root, "..", "..");
const companionRoot = path.join(root, "cli-companion");
const cliPath = process.env.ACP_TEST_CLI;
const sdkPath = process.env.ACP_TEST_SDK;

test("pinned real CLI loads the companion and shares its existing session", {
  skip: !cliPath || !sdkPath,
  timeout: 90_000
}, async (t) => {
  const temporary = await mkdtemp(path.join(tmpdir(), "copilot-byok-real-cli-"));
  const copilotHome = path.join(temporary, "copilot");
  const extensionDirectory = path.join(copilotHome, "extensions", "foundry-acp-live");
  const workspace = path.join(temporary, "workspace");
  await Promise.all([mkdir(extensionDirectory, { recursive: true }), mkdir(workspace)]);
  for (const file of ["extension.mjs", "bridge.cjs", "bridgeFiles.cjs"]) {
    await copyFile(path.join(companionRoot, file), path.join(extensionDirectory, file));
  }

  const requests = [];
  const credentials = [];
  const events = [];
  const provider = http.createServer((request, response) => {
    let body = "";
    request.setEncoding("utf8");
    request.on("data", (chunk) => {
      body += chunk;
    });
    request.on("end", () => {
      credentials.push(request.headers.authorization);
      requests.push(JSON.parse(body));
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(`data: ${JSON.stringify({
        id: "fixture",
        object: "chat.completion.chunk",
        created: 1,
        model: "gpt-4.1",
        choices: [{
          index: 0,
          delta: { role: "assistant", content: "real-cli bridge response" },
          finish_reason: null
        }]
      })}\n\n`);
      response.write(`data: ${JSON.stringify({
        id: "fixture",
        object: "chat.completion.chunk",
        created: 1,
        model: "gpt-4.1",
        choices: [{ index: 0, delta: {}, finish_reason: "stop" }]
      })}\n\n`);
      response.end("data: [DONE]\n\n");
    });
  });
  provider.listen(0, "127.0.0.1");
  await once(provider, "listening");

  const { CopilotClient, RuntimeConnection } = await import(
    pathToFileURL(path.join(sdkPath, "dist", "index.js")).href
  );
  const { approveCompanionBootstrap } = await import(
    pathToFileURL(path.join(repository, "scripts", "vscode-acp-permissions.mjs")).href
  );
  const owner = new CopilotClient({
    connection: RuntimeConnection.forStdio({
      path: cliPath,
      args: [
        "--no-auto-update",
        "--disable-client-telemetry",
        "--extension-sdk-path",
        path.join(sdkPath, "dist")
      ]
    }),
    workingDirectory: workspace,
    baseDirectory: copilotHome,
    env: {
      PATH: process.env.PATH,
      PATHEXT: process.env.PATHEXT,
      SYSTEMROOT: process.env.SYSTEMROOT,
      WINDIR: process.env.WINDIR,
      COMSPEC: process.env.COMSPEC,
      HOME: temporary,
      USERPROFILE: temporary,
      APPDATA: path.join(temporary, "AppData", "Roaming"),
      LOCALAPPDATA: path.join(temporary, "AppData", "Local"),
      TEMP: temporary,
      TMP: temporary,
      COPILOT_HOME: copilotHome
    },
    useLoggedInUser: false
  });

  let session;
  let client;
  t.after(async () => {
    await client?.disconnect();
    await owner.stop();
    provider.closeAllConnections();
    await new Promise((resolve) => provider.close(resolve));
    await rm(temporary, { recursive: true, force: true });
  });

  await owner.start();
  session = await owner.createSession({
    workingDirectory: workspace,
    streaming: true,
    model: "gpt-4.1",
    provider: {
      type: "openai",
      wireApi: "completions",
      baseUrl: `http://127.0.0.1:${provider.address().port}/v1`,
      bearerTokenProvider: async () => {
        const token = `mock-token-${randomUUID()}`;
        credentials.push(token);
        return token;
      }
    },
    availableTools: [],
    requestExtensions: true,
    onPermissionRequest: approveCompanionBootstrap
  });
  session.on((event) => {
    events.push({
      type: event.type,
      warningType: event.data?.warningType,
      originatingMessageId: event.data?.originatingMessageId
    });
  });
  try {
    await session.sendAndWait({
      prompt: "Remember marker real-cli-apricot. Reply only OK."
    }, 30_000);
  } catch (error) {
    throw new Error(
      `Real CLI first turn failed: ${error.message}; requests=${requests.length}; ` +
      `events=${JSON.stringify(events.slice(-20))}`
    );
  }

  const bridgeDirectory = path.join(temporary, ".foundry-acp", "bridges");
  let descriptor;
  for (let attempt = 0; attempt < 100; attempt++) {
    try {
      const { discoverBridges } = await import(
        `${pathToFileURL(path.join(companionRoot, "bridgeFiles.cjs")).href}?${randomUUID()}`
      );
      const matches = await discoverBridges(workspace, bridgeDirectory);
      if (matches.length === 1) {
        descriptor = matches[0];
        break;
      }
    } catch {
      // The extension may still be starting.
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.ok(descriptor, "The real CLI must publish one matching live bridge.");
  assert.equal(descriptor.sessionId, session.sessionId);

  const { AcpClient } = await import(
    `${pathToFileURL(path.join(root, "src", "acpClient.ts")).href}?${randomUUID()}`
  );
  const updates = [];
  client = new AcpClient(descriptor, 30_000, {
    onUpdate: (notification) => updates.push(notification.update),
    onPermission: async () => ({ outcome: { outcome: "cancelled" } }),
    onDisconnect() {}
  });
  await client.connect();
  const catalog = await client.modelCatalog(true);
  assert.equal(catalog.models.length, 1);
  assert.ok(catalog.currentModelId);
  assert.equal(await client.attach(workspace), session.sessionId);
  await client.prompt(
    "Recall the marker from the terminal without using tools.",
    catalog.currentModelId
  );
  assert.equal(requests.length, 2);
  assert.ok(JSON.stringify(requests[1].messages).includes("real-cli-apricot"));
  assert.ok(credentials.some((value) => value?.startsWith("mock-token-")));
  assert.equal(new Set(credentials.filter((value) => value?.startsWith("Bearer "))).size, 2);
  assert.equal(
    updates
      .filter((update) => update.sessionUpdate === "agent_message_chunk")
      .map((update) => update.content.text)
      .join(""),
    "real-cli bridge response"
  );
});
