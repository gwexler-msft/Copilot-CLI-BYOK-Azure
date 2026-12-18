"use strict";

const fs = require("node:fs/promises");
const path = require("node:path");
const os = require("node:os");

function bridgeDirectory() {
  return path.join(os.homedir(), ".foundry-acp", "bridges");
}

function sameDirectory(left, right) {
  const normalize = (value) => process.platform === "win32" ? path.resolve(value).toLowerCase() : path.resolve(value);
  return normalize(left) === normalize(right);
}

function validateDescriptor(value) {
  if (!value || value.version !== 1 || !Number.isInteger(value.port) || value.port < 1 || value.port > 65535 ||
      !Number.isInteger(value.pid) || value.pid <= 0 ||
      typeof value.token !== "string" || !/^[a-f0-9]{64}$/.test(value.token) ||
      typeof value.instanceId !== "string" || !/^[a-f0-9-]{36}$/.test(value.instanceId) ||
      typeof value.sessionId !== "string" || !/^[a-zA-Z0-9_-]{1,128}$/.test(value.sessionId) ||
      typeof value.cwd !== "string" || !path.isAbsolute(value.cwd)) {
    throw new Error("Invalid live CLI bridge descriptor. Run /vscode stop, then /vscode start in the CLI.");
  }
  return value;
}

async function discoverBridges(cwd, directory = bridgeDirectory()) {
  if (!path.isAbsolute(directory)) throw new Error("The bridge directory must be an absolute local path.");
  let entries;
  try {
    if ((await fs.lstat(directory)).isSymbolicLink()) throw new Error("The bridge directory must not be a symbolic link.");
    entries = await fs.readdir(directory, { withFileTypes: true });
  } catch (error) {
    if (error.code === "ENOENT") return [];
    throw error;
  }
  const actualCwd = await fs.realpath(cwd);
  const matches = [];
  for (const entry of entries.filter((item) => item.isFile() && item.name.endsWith(".json")).slice(0, 100)) {
    try {
      const file = path.join(directory, entry.name);
      const info = await fs.lstat(file);
      if (!info.isFile() || info.isSymbolicLink() || info.size > 8192) continue;
      if (process.platform !== "win32" && (info.mode & 0o077)) continue;
      const descriptor = validateDescriptor(JSON.parse(await fs.readFile(file, "utf8")));
      process.kill(descriptor.pid, 0);
      if (sameDirectory(actualCwd, await fs.realpath(descriptor.cwd))) matches.push(descriptor);
    } catch {
      // Stale or partially removed registrations are not usable connections.
    }
  }
  return matches;
}

module.exports = { bridgeDirectory, sameDirectory, validateDescriptor, discoverBridges };
