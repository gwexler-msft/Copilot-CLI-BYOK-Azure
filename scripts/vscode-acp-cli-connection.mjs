import { access } from "node:fs/promises";
import { constants } from "node:fs";
import path from "node:path";

export async function resolveCliEntry(cliPath, sdkRoot) {
  if (/\.(?:js|mjs|cjs|exe)$/i.test(cliPath)) return cliPath;
  if (process.platform !== "win32") {
    try {
      await access(cliPath, constants.R_OK | constants.X_OK);
      return cliPath;
    } catch (error) {
      if (error.code !== "ENOENT" && error.code !== "EACCES") throw error;
    }
  }
  const shimDirectory = path.dirname(cliPath);
  const candidates = [
    path.join(shimDirectory, "..", "@github", "copilot", "npm-loader.js"),
    path.join(shimDirectory, "node_modules", "@github", "copilot", "npm-loader.js"),
    path.join(path.dirname(sdkRoot), "npm-loader.js"),
  ];
  for (const candidate of candidates) {
    try {
      await access(candidate, constants.R_OK);
      return candidate;
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
  }
  throw new Error(
    `Copilot CLI command shim '${cliPath}' has no readable JavaScript entry next to the SDK or npm prefix.`
  );
}
