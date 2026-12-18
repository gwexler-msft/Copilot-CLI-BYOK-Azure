import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const manifest = JSON.parse(
  await readFile(path.join(root, "package.json"), "utf8")
);

test("package declares the native Chat attachment surface", () => {
  assert.equal(manifest.private, true);
  assert.equal(manifest.main, "./dist/extension.cjs");
  assert.deepEqual(manifest.activationEvents, [
    "onChatParticipant:copilot-byok-acp.cli",
    "onCommand:byokAcp.openNativeChat"
  ]);
  assert.deepEqual(
    manifest.contributes.commands.map(({ command }) => command),
    [
      "byokAcp.openNativeChat",
      "byokAcp.disconnect",
      "byokAcp.showLogs"
    ]
  );
  assert.equal(manifest.contributes.chatParticipants[0].id, "copilot-byok-acp.cli");
  assert.equal(
    manifest.contributes.languageModelChatProviders[0].vendor,
    "copilot-cli-byok"
  );
});

test("foundation cannot publish provider or authentication settings", async () => {
  const source = await readFile(path.join(root, "src", "extension.ts"), "utf8");
  assert.doesNotMatch(source, /COPILOT_PROVIDER_|accessToken|refreshToken|apiKey/);
  const configuration = manifest.contributes.configuration?.properties ?? {};
  for (const key of Object.keys(configuration)) {
    assert.doesNotMatch(key, /endpoint|credential|token|key/i);
  }
});

test("production dependencies are limited to the ACP protocol implementation", () => {
  assert.deepEqual(Object.keys(manifest.dependencies ?? {}).sort(), [
    "@agentclientprotocol/sdk",
    "zod"
  ]);
});
