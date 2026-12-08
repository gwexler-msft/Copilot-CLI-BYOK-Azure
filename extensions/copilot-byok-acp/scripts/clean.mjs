import { rm } from "node:fs/promises";
import { artifactsDirectory, distDirectory } from "./paths.mjs";

await Promise.all([
  rm(distDirectory, { recursive: true, force: true }),
  rm(artifactsDirectory, { recursive: true, force: true })
]);
