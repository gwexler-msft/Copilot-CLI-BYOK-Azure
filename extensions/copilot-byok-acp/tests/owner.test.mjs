import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { copyFile, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import http from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

const extensionRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repository = path.resolve(extensionRoot, "..", "..");
const companionRoot = path.join(extensionRoot, "cli-companion");
const cliPath = process.env.ACP_TEST_CLI;
const sdkPath = process.env.ACP_TEST_SDK;
const { approveCompanionBootstrap } = await import(
  pathToFileURL(path.join(repository, "scripts", "vscode-acp-permissions.mjs")).href
);
const { resolveCliEntry } = await import(
  pathToFileURL(path.join(repository, "scripts", "vscode-acp-cli-connection.mjs")).href
);

test("owner approves only CLI companion bootstrap permissions", () => {
  assert.deepEqual(
    approveCompanionBootstrap({ kind: "extension-management" }),
    { kind: "approve-once", approvedInteractively: true }
  );
  assert.deepEqual(
    approveCompanionBootstrap({ kind: "extension-permission-access" }),
    { kind: "approve-once", approvedInteractively: true }
  );
  assert.deepEqual(approveCompanionBootstrap({ kind: "shell" }), { kind: "no-result" });
  assert.deepEqual(approveCompanionBootstrap({ kind: "write" }), { kind: "no-result" });
  assert.deepEqual(approveCompanionBootstrap({ kind: "mcp" }), { kind: "no-result" });
});

test("owner resolves Copilot command shims to the bundled JavaScript entry", async (t) => {
  const temporary = await mkdtemp(path.join(tmpdir(), "copilot-byok-shim-"));
  t.after(() => rm(temporary, { recursive: true, force: true }));
  const packageRoot = path.join(temporary, "copilot-package");
  const sdkRoot = path.join(packageRoot, "copilot-sdk");
  const npmPrefix = path.join(temporary, "node_modules");
  const cliShim = path.join(npmPrefix, ".bin", "copilot.ps1");
  const npmCliEntry = path.join(npmPrefix, "@github", "copilot", "npm-loader.js");
  const cliEntry = path.join(packageRoot, "npm-loader.js");
  await Promise.all([
    mkdir(sdkRoot, { recursive: true }),
    mkdir(path.dirname(cliShim), { recursive: true }),
    mkdir(path.dirname(npmCliEntry), { recursive: true })
  ]);
  await Promise.all([
    writeFile(cliShim, "# shim"),
    writeFile(npmCliEntry, "export {};"),
    writeFile(cliEntry, "export {};")
  ]);
  assert.equal(await resolveCliEntry(cliShim, sdkRoot), npmCliEntry);
  await rm(npmCliEntry);
  assert.equal(await resolveCliEntry(cliShim, sdkRoot), cliEntry);
  assert.equal(await resolveCliEntry(cliEntry, sdkRoot), cliEntry);
});

test("owner preserves extensionless native CLI executables", async (t) => {
  if (process.platform === "win32") {
    t.skip("POSIX executable permission fixture is not portable to Windows.");
    return;
  }
  const temporary = await mkdtemp(path.join(tmpdir(), "copilot-byok-native-"));
  t.after(() => rm(temporary, { recursive: true, force: true }));
  const cli = path.join(temporary, "copilot");
  await writeFile(cli, "#!/bin/sh\n", { mode: 0o700 });
  assert.equal(await resolveCliEntry(cli, path.join(temporary, "copilot-sdk")), cli);
});

test("SDK-owned CLI exposes a live ACP bridge without terminal extension opt-in", {
  skip: !cliPath || !sdkPath,
  timeout: 90_000
}, async (t) => {
  const temporary = await mkdtemp(path.join(tmpdir(), "copilot-byok-owner-"));
  const copilotHome = path.join(temporary, "copilot");
  const extensionDirectory = path.join(copilotHome, "extensions", "foundry-acp-live");
  const workspace = path.join(temporary, "workspace");
  await Promise.all([mkdir(extensionDirectory, { recursive: true }), mkdir(workspace, { recursive: true })]);
  for (const file of ["extension.mjs", "bridge.cjs", "bridgeFiles.cjs"]) {
    await copyFile(path.join(companionRoot, file), path.join(extensionDirectory, file));
  }

  const credentialHelper = path.join(
    temporary,
    process.platform === "win32" ? "credential.cmd" : "credential.sh"
  );
  await writeFile(
    credentialHelper,
    process.platform === "win32"
      ? "@echo owner-mock-token\r\n"
      : "#!/bin/sh\nprintf '%s\\n' owner-mock-token\n",
    process.platform === "win32" ? undefined : { mode: 0o700 }
  );
  const requests = [];
  const provider = http.createServer((request, response) => {
    let body = "";
    request.setEncoding("utf8");
    request.on("data", (chunk) => { body += chunk; });
    request.on("end", () => {
      if (request.method === "GET" && request.url === "/v1/models") {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({
          object: "list",
          data: [{ id: "gpt-4.1" }, { id: "gpt-4.1-mini" }]
        }));
        return;
      }
      requests.push({ authorization: request.headers.authorization, body: JSON.parse(body) });
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(`data: ${JSON.stringify({
        id: "owner-fixture", object: "chat.completion.chunk", created: 1, model: "gpt-4.1",
        choices: [{ index: 0, delta: { role: "assistant", content: "owner bridge response" }, finish_reason: null }]
      })}\n\n`);
      response.write(`data: ${JSON.stringify({
        id: "owner-fixture", object: "chat.completion.chunk", created: 1, model: "gpt-4.1",
        choices: [{ index: 0, delta: {}, finish_reason: "stop" }]
      })}\n\n`);
      response.end("data: [DONE]\n\n");
    });
  });
  provider.listen(0, "127.0.0.1");
  await once(provider, "listening");

  const owner = spawn(process.execPath, [
    path.join(repository, "scripts", "start-vscode-acp-owner.mjs"),
    "--cli", cliPath,
    "--sdk", sdkPath,
    "--home", copilotHome,
    "--cwd", workspace
  ], {
    cwd: repository,
    env: {
      ...process.env,
      HOME: temporary,
      USERPROFILE: temporary,
      COPILOT_HOME: copilotHome,
      COPILOT_MODEL: "gpt-4.1",
      COPILOT_PROVIDER_TYPE: "openai",
      COPILOT_PROVIDER_WIRE_API: "completions",
      COPILOT_PROVIDER_BASE_URL: `http://127.0.0.1:${provider.address().port}/v1`,
      COPILOT_PROVIDER_API_KEY_COMMAND: credentialHelper,
      COPILOT_PROVIDER_MAX_PROMPT_TOKENS: "272000",
      COPILOT_PROVIDER_MAX_OUTPUT_TOKENS: "32768",
      COPILOT_OFFLINE: "false"
    },
    stdio: ["ignore", "pipe", "pipe"]
  });
  let output = "";
  owner.stdout.on("data", (chunk) => { output += chunk; });
  owner.stderr.on("data", (chunk) => { output += chunk; });

  let descriptor;
  t.after(async () => {
    owner.kill("SIGTERM");
    await Promise.race([once(owner, "exit"), new Promise((resolve) => setTimeout(resolve, 10_000))]);
    provider.closeAllConnections();
    await new Promise((resolve) => provider.close(resolve));
    await rm(temporary, { recursive: true, force: true, maxRetries: 10, retryDelay: 500 });
  });

  const bridgeDirectory = path.join(temporary, ".foundry-acp", "bridges");
  for (let attempt = 0; attempt < 600; attempt += 1) {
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
      if (owner.exitCode !== null) break;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.ok(descriptor, `The owner must publish one bridge: ${output}`);

  const { AcpClient } = await import(
    `${pathToFileURL(path.join(extensionRoot, "src", "acpClient.ts")).href}?${randomUUID()}`
  );
  const updates = [];
  const client = new AcpClient(descriptor, 30_000, {
    onUpdate: (notification) => updates.push(notification.update),
    onPermission: async () => ({ outcome: { outcome: "cancelled" } }),
    onDisconnect() {}
  });
  await client.connect();
  const catalog = await client.modelCatalog(true);
  assert.equal(catalog.models.length, 2);
  for (const entry of catalog.models) {
    assert.equal(entry.maxInputTokens, 272000);
    assert.equal(entry.maxOutputTokens, 32768);
  }
  await client.attach(workspace);
  const alternate = catalog.models.find((entry) => entry.id !== catalog.currentModelId);
  assert.ok(alternate);
  await client.prompt("Reply with owner bridge response.", alternate.id);
  assert.equal(requests.length, 1);
  assert.equal(requests[0].authorization, "Bearer owner-mock-token");
  assert.equal(requests[0].body.model, "gpt-4.1-mini");
  assert.equal(
    updates
      .filter((update) => update.sessionUpdate === "agent_message_chunk")
      .map((update) => update.content.text)
      .join(""),
    "owner bridge response"
  );
  await client.disconnect();
});
