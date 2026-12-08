import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { createRequire } from "node:module";
import test from "node:test";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const companionRoot = path.join(root, "cli-companion");
const { bridgeDirectory, discoverBridges, validateDescriptor } =
  require(path.join(companionRoot, "bridgeFiles.cjs"));

test("companion files are readable source and do not contain provider credentials", async () => {
  for (const name of ["extension.mjs", "bridge.cjs", "bridgeFiles.cjs"]) {
    const source = await readFile(path.join(companionRoot, name), "utf8");
    assert.doesNotMatch(source, /COPILOT_PROVIDER_(?:API_KEY|BEARER_TOKEN|API_KEY_COMMAND)/);
    assert.doesNotMatch(source, /accessToken|refreshToken|clientSecret/);
  }
});

test("bridge descriptors require one local capability and exact structural types", () => {
  const descriptor = {
    version: 1,
    instanceId: randomUUID(),
    sessionId: "session_123",
    cwd: path.resolve(root),
    pid: process.pid,
    port: 49152,
    token: "a".repeat(64)
  };
  assert.equal(validateDescriptor(descriptor), descriptor);
  assert.throws(() => validateDescriptor({ ...descriptor, token: "short" }), /descriptor/);
  assert.throws(() => validateDescriptor({ ...descriptor, port: 0 }), /descriptor/);
  assert.throws(() => validateDescriptor({ ...descriptor, cwd: "relative" }), /descriptor/);
});

test("discovery ignores wrong-workspace, corrupt and stale records", async (t) => {
  const temporary = await mkdtemp(path.join(tmpdir(), "copilot-byok-bridge-"));
  t.after(() => rm(temporary, { recursive: true, force: true }));
  const workspace = path.join(temporary, "workspace");
  const other = path.join(temporary, "other");
  const directory = path.join(temporary, "bridges");
  await Promise.all([mkdir(workspace), mkdir(other), mkdir(directory)]);
  const matching = {
    version: 1,
    instanceId: randomUUID(),
    sessionId: "session_matching",
    cwd: workspace,
    pid: process.pid,
    port: 49153,
    token: "b".repeat(64)
  };
  await writeFile(
    path.join(directory, `${matching.instanceId}.json`),
    JSON.stringify(matching),
    { mode: 0o600 }
  );
  await writeFile(path.join(directory, "corrupt.json"), "{");
  await writeFile(
    path.join(directory, "wrong.json"),
    JSON.stringify({ ...matching, instanceId: randomUUID(), cwd: other }),
    { mode: 0o600 }
  );
  await writeFile(
    path.join(directory, "stale.json"),
    JSON.stringify({ ...matching, instanceId: randomUUID(), pid: 2147483647 }),
    { mode: 0o600 }
  );

  assert.deepEqual(
    (await discoverBridges(workspace, directory)).map(({ instanceId }) => instanceId),
    [matching.instanceId]
  );
  assert.deepEqual(await discoverBridges(other, directory), [
    JSON.parse(await readFile(path.join(directory, "wrong.json"), "utf8"))
  ]);
  assert.equal(path.isAbsolute(bridgeDirectory()), true);
});
