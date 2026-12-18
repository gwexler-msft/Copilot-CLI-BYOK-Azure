import { joinSession } from "@github/copilot-sdk/extension";
import { LiveBridge } from "./bridge.cjs";

let bridge;
const session = await joinSession({
  streaming: true,
  commands: [{
    name: "vscode",
    description: "Connect this live CLI conversation to native VS Code Chat: /vscode start|stop|status",
    handler: async ({ args }) => {
      const action = args.trim() || "status";
      if (action === "start") {
        await bridge.start();
        await session.log("VS Code ACP bridge is ready for this workspace. Open Foundry ACP Chat in VS Code. This CLI retains its model, credentials and refresh.");
      } else if (action === "stop") {
        await bridge.stop();
        await session.log("VS Code ACP bridge stopped. The CLI conversation remains available.");
      } else if (action === "status") {
        await session.log(bridge.descriptor ? `VS Code ACP bridge is running (${bridge.client ? "IDE connected" : "waiting for IDE"}).` : "VS Code ACP bridge is stopped. Run /vscode start.");
      } else {
        throw new Error("Use /vscode start, /vscode stop, or /vscode status.");
      }
    }
  }],
  hooks: {
    onUserPromptSubmitted: (input) => bridge?.guardPrompt(input),
    onPreToolUse: async (input) => { await bridge?.beforeTool(input); }
  }
});
bridge = new LiveBridge(session, { autoConnect: true });
await bridge.start();
await session.log("VS Code ACP bridge started for this live BYOK session. Authentication and renewal remain in the CLI.");

for (const signal of ["SIGTERM", "SIGINT"]) {
  process.once(signal, () => { void bridge.stop().finally(() => process.exit(0)); });
}
