"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const fsp = require("node:fs/promises");
const http = require("node:http");
const path = require("node:path");
const os = require("node:os");
const { once } = require("node:events");
const { randomUUID } = require("node:crypto");
const { pathToFileURL } = require("node:url");
const vscode = require("vscode");

async function waitFor(predicate, message, timeout = 15000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  assert.fail(message);
}

async function waitForAsync(predicate, message, timeout = 15000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  assert.fail(message);
}

exports.run = async () => {
  const resultPath = process.env.ACP_VSCODE_SMOKE_RESULT;
  const cliPath = process.env.ACP_TEST_CLI;
  const sdkPath = process.env.ACP_TEST_SDK;
  const extensionRoot = path.dirname(__dirname);
  let owner;
  let provider;
  const temporary = await fsp.mkdtemp(path.join(os.tmpdir(), "byok-acp-native-chat-"));
  try {
    const extension = vscode.extensions.getExtension("local-foundry.copilot-byok-acp");
    assert.ok(extension, "VS Code must discover the development extension.");
    await extension.activate();
    const manifest = extension.packageJSON;
    assert.equal(manifest.version, "0.1.0");
    assert.equal(manifest.contributes.chatParticipants[0].id, "copilot-byok-acp.cli");
    assert.equal(
      manifest.contributes.languageModelChatProviders[0].vendor,
      "copilot-cli-byok"
    );
    const commands = await vscode.commands.getCommands(true);
    for (const command of [
      "byokAcp.openNativeChat",
      "byokAcp.disconnect",
      "byokAcp.showLogs"
    ]) {
      assert.ok(commands.includes(command), `Missing command: ${command}`);
    }

    assert.ok(cliPath, "Set ACP_TEST_CLI to the qualified native CLI.");
    assert.ok(sdkPath, "Set ACP_TEST_SDK to the qualified Copilot SDK.");
    const workspace = vscode.workspace.workspaceFolders[0].uri.fsPath;
    const copilotHome = path.join(temporary, "copilot");
    const companionDirectory = path.join(copilotHome, "extensions", "foundry-acp-live");
    await fsp.mkdir(companionDirectory, { recursive: true });
    for (const file of ["extension.mjs", "bridge.cjs", "bridgeFiles.cjs"]) {
      await fsp.copyFile(
        path.join(extensionRoot, "cli-companion", file),
        path.join(companionDirectory, file)
      );
    }

    const requests = [];
    const credentials = [];
    provider = http.createServer((request, response) => {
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
            delta: { role: "assistant", content: `native Chat reply ${requests.length}` },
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

    const { approveAll, CopilotClient, RuntimeConnection } = await import(
      pathToFileURL(path.join(sdkPath, "dist", "index.js")).href
    );
    owner = new CopilotClient({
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
    await owner.start();
    const session = await owner.createSession({
      workingDirectory: workspace,
      streaming: true,
      model: "gpt-4.1",
      provider: {
        type: "openai",
        wireApi: "completions",
        baseUrl: `http://127.0.0.1:${provider.address().port}/v1`,
        bearerTokenProvider: async () => `mock-token-${randomUUID()}`
      },
      availableTools: [],
      requestExtensions: true,
      onPermissionRequest: approveAll
    });
    await session.sendAndWait({
      prompt: "Remember marker native-chat-jade. Reply only OK."
    }, 30000);

    const bridgeDirectory = path.join(temporary, ".foundry-acp", "bridges");
    const { discoverBridges } = require(path.join(
      extensionRoot,
      "cli-companion",
      "bridgeFiles.cjs"
    ));
    await waitForAsync(
      async () => (await discoverBridges(workspace, bridgeDirectory)).length === 1,
      "The running CLI companion did not publish a matching bridge descriptor."
    );
    await vscode.workspace
      .getConfiguration("byokAcp")
      .update(
        "bridgeDirectory",
        bridgeDirectory,
        vscode.ConfigurationTarget.Global
      );
    let models = [];
    await waitForAsync(async () => {
      models = await vscode.lm.selectChatModels({ vendor: "copilot-cli-byok" });
      return models.length === 1;
    }, "The live CLI model did not appear in the VS Code model provider.");
    await Promise.all([
      vscode.commands.executeCommand("byokAcp.openNativeChat"),
      vscode.commands.executeCommand("byokAcp.openNativeChat")
    ]);
    assert.equal(requests.length, 1, "Preparing Chat must not send inference.");
    assert.equal(models.length, 1, "The live CLI model must appear in VS Code.");

    for (const prompt of ["plain-first-message", "plain-follow-up-message"]) {
      const expected = requests.length + 1;
      await vscode.commands.executeCommand("workbench.action.chat.open");
      await vscode.commands.executeCommand("type", { text: prompt });
      await vscode.commands.executeCommand("workbench.action.chat.submit");
      await waitFor(
        () => requests.length === expected,
        `Native Chat did not route ${prompt}.`
      );
      assert.ok(
        JSON.stringify(requests.at(-1).messages).includes("native-chat-jade"),
        "The existing CLI history marker must remain in model context."
      );
      assert.ok(
        credentials.every((value) =>
          typeof value === "string" && value.startsWith("Bearer mock-token-")
        ),
        "Only rotating CLI-owned synthetic credentials may reach the fixture."
      );
    }
    await vscode.commands.executeCommand("byokAcp.disconnect");
    if (resultPath) fs.writeFileSync(resultPath, "passed\n");
  } catch (error) {
    if (resultPath) {
      fs.mkdirSync(path.dirname(resultPath), { recursive: true });
      fs.writeFileSync(resultPath, error.stack ?? String(error));
    }
    throw error;
  } finally {
    await owner?.stop();
    provider?.closeAllConnections();
    if (provider) {
      await new Promise((resolve) => provider.close(resolve));
    }
    await fsp.rm(temporary, { recursive: true, force: true });
  }
};
