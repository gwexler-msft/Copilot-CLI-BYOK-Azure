import path from "node:path";
import { fileURLToPath } from "node:url";

export const extensionRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
export const distDirectory = path.join(extensionRoot, "dist");
export const artifactsDirectory = path.join(extensionRoot, "artifacts");
