import { exec } from "node:child_process";
import { access, readFile } from "node:fs/promises";
import { constants } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { promisify } from "node:util";
import { approveCompanionBootstrap } from "./vscode-acp-permissions.mjs";
import { resolveCliEntry } from "./vscode-acp-cli-connection.mjs";

const execute = promisify(exec);

function parseArguments(values) {
  const result = {};
  for (let index = 0; index < values.length; index += 2) {
    const name = values[index];
    const value = values[index + 1];
    if (!name?.startsWith("--") || value === undefined) throw new Error(`Invalid owner argument near ${name}.`);
    result[name.slice(2)] = value;
  }
  return result;
}

function required(values, name) {
  const value = values[name];
  if (!value) throw new Error(`Missing --${name}.`);
  return value;
}

async function readCredential() {
  const command = process.env.COPILOT_PROVIDER_API_KEY_COMMAND;
  if (!command) throw new Error("COPILOT_PROVIDER_API_KEY_COMMAND is required for VS Code ACP.");
  const { stdout } = await execute(command, {
    env: process.env,
    windowsHide: true,
    timeout: 30_000,
    maxBuffer: 64 * 1024
  });
  const credential = stdout.trim();
  if (!credential || credential.includes("\n") || credential.includes("\r")) {
    throw new Error("The renewable credential command returned an invalid value.");
  }
  return credential;
}

function optionalPositiveInteger(name, fallback) {
  const raw = process.env[name];
  if (!raw) return fallback;
  if (!/^[1-9]\d*$/.test(raw)) throw new Error(`${name} must be a positive integer.`);
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value > 10_000_000) {
    throw new Error(`${name} exceeds the supported token-limit range.`);
  }
  return value;
}

async function discoverModels(baseUrl, configuredModel) {
  const normalizedBaseUrl = baseUrl.replace(/\/+$/, "");
  const endpoint = normalizedBaseUrl.endsWith("/v1")
    ? `${normalizedBaseUrl}/models`
    : `${normalizedBaseUrl}/v1/models`;
  const credential = await readCredential();
  const response = await fetch(endpoint, {
    headers: { Authorization: `Bearer ${credential}` },
    signal: AbortSignal.timeout(30_000)
  });
  if (!response.ok) {
    throw new Error(`The configured provider model discovery failed with HTTP ${response.status}.`);
  }
  const payload = await response.json();
  if (!payload || !Array.isArray(payload.data) || payload.data.length > 256) {
    throw new Error("The configured provider returned an invalid model catalog.");
  }
  const models = [];
  const seen = new Set();
  for (const item of payload.data) {
    const id = typeof item?.id === "string" ? item.id : "";
    if (!id || id.length > 256 || /[\u0000-\u001f\u007f]/.test(id) || seen.has(id)) {
      throw new Error("The configured provider returned an invalid or duplicate model id.");
    }
    seen.add(id);
    models.push(id);
  }
  if (!seen.has(configuredModel)) {
    throw new Error("The configured provider model is absent from its live model catalog.");
  }
  return models;
}

const args = parseArguments(process.argv.slice(2));
const cliPath = required(args, "cli");
const sdkRoot = required(args, "sdk");
const copilotHome = required(args, "home");
const workingDirectory = required(args, "cwd");
let sdkPath;
for (const candidate of [path.join(sdkRoot, "dist"), sdkRoot]) {
  try {
    await access(path.join(candidate, "extension.js"), constants.R_OK);
    sdkPath = candidate;
    break;
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
}
if (!sdkPath) throw new Error("Copilot SDK package does not contain extension.js at its root or dist directory.");
await readFile(path.join(sdkPath, "extension.js"));
const resolvedCliPath = await resolveCliEntry(cliPath, sdkPath);
const { CopilotClient, RuntimeConnection } = await import(
  pathToFileURL(path.join(sdkPath, "index.js")).href
);

const baseUrl = process.env.COPILOT_PROVIDER_BASE_URL;
const model = process.env.COPILOT_MODEL;
if (!baseUrl || !model) throw new Error("The Copilot provider URL and model must be configured by the BYOK launcher.");
const providerName = "byok-gateway";
const maxPromptTokens = optionalPositiveInteger("COPILOT_PROVIDER_MAX_PROMPT_TOKENS");
const maxOutputTokens = optionalPositiveInteger("COPILOT_PROVIDER_MAX_OUTPUT_TOKENS");
const modelIds = await discoverModels(baseUrl, model);

const client = new CopilotClient({
  connection: RuntimeConnection.forStdio({
    path: resolvedCliPath,
    args: ["--no-auto-update", "--extension-sdk-path", sdkPath]
  }),
  workingDirectory,
  baseDirectory: copilotHome,
  env: process.env,
  useLoggedInUser: false,
  logLevel: process.env.COPILOT_ACP_OWNER_LOG_LEVEL ?? "info"
});

let stopping = false;
let rejectStop;
const stopped = new Promise((resolve, reject) => {
  process.once("SIGINT", resolve);
  process.once("SIGTERM", resolve);
  rejectStop = reject;
});

try {
  await client.start();
  await client.createSession({
    workingDirectory,
    streaming: true,
    model: `${providerName}/${model}`,
    providers: [{
      name: providerName,
      type: process.env.COPILOT_PROVIDER_TYPE ?? "openai",
      wireApi: process.env.COPILOT_PROVIDER_WIRE_API ?? "responses",
      baseUrl,
      bearerTokenProvider: readCredential
    }],
    models: modelIds.map((id) => ({
      id,
      provider: providerName,
      modelId: id,
      wireModel: id,
      name: id,
      maxPromptTokens,
      maxOutputTokens
    })),
    availableTools: [],
    requestExtensions: true,
    onPermissionRequest: approveCompanionBootstrap
  });
  process.stdout.write("VS Code ACP CLI owner is ready.\n");
  await stopped;
} catch (error) {
  rejectStop?.(error);
  throw error;
} finally {
  if (!stopping) {
    stopping = true;
    await client.stop();
  }
}
