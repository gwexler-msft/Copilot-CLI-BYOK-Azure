import net from "node:net";
import { lstat, readFile, readdir, realpath } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

export interface BridgeDescriptor {
  version: number;
  instanceId: string;
  sessionId: string;
  cwd: string;
  port: number;
  pid: number;
  token: string;
  autoConnectUntil?: number;
}

export function defaultBridgeDirectory(): string {
  return path.join(os.homedir(), ".foundry-acp", "bridges");
}

function sameDirectory(left: string, right: string): boolean {
  const normalize = (value: string): string =>
    process.platform === "win32" ? path.resolve(value).toLowerCase() : path.resolve(value);
  return normalize(left) === normalize(right);
}

export function validateDescriptor(value: unknown): BridgeDescriptor {
  if (!value || typeof value !== "object") {
    throw new Error("Invalid live CLI bridge descriptor.");
  }
  const descriptor = value as Partial<BridgeDescriptor>;
  if (
    descriptor.version !== 1 ||
    !Number.isInteger(descriptor.port) ||
    (descriptor.port ?? 0) < 1 ||
    (descriptor.port ?? 0) > 65535 ||
    !Number.isInteger(descriptor.pid) ||
    (descriptor.pid ?? 0) <= 0 ||
    typeof descriptor.token !== "string" ||
    !/^[a-f0-9]{64}$/.test(descriptor.token) ||
    typeof descriptor.instanceId !== "string" ||
    !/^[a-f0-9-]{36}$/.test(descriptor.instanceId) ||
    typeof descriptor.sessionId !== "string" ||
    !/^[a-zA-Z0-9_-]{1,128}$/.test(descriptor.sessionId) ||
    typeof descriptor.cwd !== "string" ||
    !path.isAbsolute(descriptor.cwd)
  ) {
    throw new Error("Invalid live CLI bridge descriptor. Restart /vscode in the CLI.");
  }
  return descriptor as BridgeDescriptor;
}

export async function discoverBridges(
  cwd: string,
  directory = defaultBridgeDirectory()
): Promise<BridgeDescriptor[]> {
  if (!path.isAbsolute(directory)) {
    throw new Error("The bridge discovery directory must be absolute.");
  }
  let entries;
  try {
    if ((await lstat(directory)).isSymbolicLink()) {
      throw new Error("The bridge discovery directory must not be a symbolic link.");
    }
    entries = await readdir(directory, { withFileTypes: true });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw error;
  }

  const actualCwd = await realpath(cwd);
  const matches: BridgeDescriptor[] = [];
  for (const entry of entries.filter((item) => item.isFile() && item.name.endsWith(".json")).slice(0, 100)) {
    try {
      const file = path.join(directory, entry.name);
      const info = await lstat(file);
      if (!info.isFile() || info.isSymbolicLink() || info.size > 8192) continue;
      if (process.platform !== "win32" && (info.mode & 0o077) !== 0) continue;
      const descriptor = validateDescriptor(JSON.parse(await readFile(file, "utf8")));
      process.kill(descriptor.pid, 0);
      if (sameDirectory(actualCwd, await realpath(descriptor.cwd))) matches.push(descriptor);
    } catch {
      // Invalid, stale, or partially removed records are never usable.
    }
  }
  return matches;
}

export async function connectBridge(
  descriptor: BridgeDescriptor,
  timeoutMs: number,
  signal?: AbortSignal,
  catalog = false
): Promise<net.Socket> {
  validateDescriptor(descriptor);
  const socket = net.createConnection({ host: "127.0.0.1", port: descriptor.port });
  socket.setNoDelay(true);

  await new Promise<void>((resolve, reject) => {
    let input = "";
    let settled = false;
    const cleanup = (): void => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", abort);
      socket.removeListener("data", receive);
      socket.removeListener("error", fail);
      socket.removeListener("close", fail);
    };
    const fail = (): void => {
      if (settled) return;
      settled = true;
      cleanup();
      socket.destroy();
      reject(new Error("The live CLI bridge rejected the connection. Run /vscode stop, then /vscode start."));
    };
    const abort = (): void => fail();
    const receive = (chunk: Buffer): void => {
      input += chunk.toString("utf8");
      if (input.length > 8192) {
        fail();
        return;
      }
      const newline = input.indexOf("\n");
      if (newline < 0) return;
      try {
        const response = JSON.parse(input.slice(0, newline).trim()) as {
          ok?: boolean;
          instanceId?: string;
        };
        if (response.ok !== true || response.instanceId !== descriptor.instanceId) {
          fail();
          return;
        }
        settled = true;
        cleanup();
        resolve();
      } catch {
        fail();
      }
    };
    const timer = setTimeout(fail, Math.min(timeoutMs, 5000));
    socket.on("data", receive);
    socket.once("error", fail);
    socket.once("close", fail);
    signal?.addEventListener("abort", abort, { once: true });
    socket.once("connect", () => {
      if (signal?.aborted) {
        fail();
        return;
      }
      socket.write(`${JSON.stringify({
        method: "foundry/acp-auth",
        instanceId: descriptor.instanceId,
        token: descriptor.token,
        ...(catalog ? { mode: "catalog" } : {})
      })}\n`);
    });
  });
  return socket;
}
