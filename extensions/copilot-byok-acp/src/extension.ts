import * as vscode from "vscode";
import {
  disconnectCommand,
  openNativeChatCommand,
  participantId,
  showLogsCommand
} from "./contracts.ts";
import { NativeChatController, type NativeChatSettings } from "./nativeChat.ts";
import { CliModelProvider, modelVendor } from "./modelProvider.ts";

function readSettings(): NativeChatSettings {
  const configuration = vscode.workspace.getConfiguration("byokAcp");
  const bridgeDirectory = configuration.get<string>("bridgeDirectory", "");
  const requestTimeoutMs = configuration.get<number>("requestTimeoutMs", 30000);
  if (requestTimeoutMs < 1000 || requestTimeoutMs > 300000) {
    throw new Error("byokAcp.requestTimeoutMs must be between 1000 and 300000.");
  }
  return { bridgeDirectory, requestTimeoutMs };
}

export function activate(context: vscode.ExtensionContext): void {
  const output = vscode.window.createOutputChannel("Copilot BYOK ACP");
  const controller = new NativeChatController(output, readSettings);
  const models = new CliModelProvider(controller, readSettings);
  controller.setModelSelection((model) => models.selection(model));
  controller.setCurrentModel(() => models.currentModel());
  const participant = vscode.chat.createChatParticipant(participantId, controller.requestHandler);
  const register = (command: string, action: () => Promise<void>): void => {
    context.subscriptions.push(vscode.commands.registerCommand(command, async () => {
      try {
        await action();
      } catch (error) {
        const message = error instanceof Error ? error.message : "The ACP operation failed.";
        output.appendLine(`[command] ${message}`);
        await vscode.window.showErrorMessage(message);
      }
    }));
  };

  register(openNativeChatCommand, () => controller.openChat());
  register(disconnectCommand, () => controller.disconnect());
  register(showLogsCommand, async () => output.show(true));
  context.subscriptions.push(
    output,
    controller,
    models,
    vscode.lm.registerLanguageModelChatProvider(modelVendor, models),
    participant
  );
}

export function deactivate(): void {}
