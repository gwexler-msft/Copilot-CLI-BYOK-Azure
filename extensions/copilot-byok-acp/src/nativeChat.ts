import * as vscode from "vscode";
import type {
  RequestPermissionRequest,
  RequestPermissionResponse,
  SessionNotification
} from "@agentclientprotocol/sdk";
import { AcpClient } from "./acpClient.ts";
import {
  discoverBridges,
  type BridgeDescriptor
} from "./bridgeTransport.ts";
import type { BoundModel } from "./modelProvider.ts";

const promptLimit = 32768;

function markdown(value: string): vscode.MarkdownString {
  const result = new vscode.MarkdownString(value);
  result.isTrusted = { enabledCommands: [] };
  result.supportHtml = false;
  return result;
}

export interface NativeChatSettings {
  bridgeDirectory: string;
  requestTimeoutMs: number;
}

export class NativeChatController implements vscode.Disposable {
  private readonly output: vscode.OutputChannel;
  private readonly settings: () => NativeChatSettings;
  private client: AcpClient | undefined;
  private connecting: Promise<void> | undefined;
  private bridge: BridgeDescriptor | undefined;
  private cwd: string | undefined;
  private turn: {
    token: vscode.CancellationToken;
    stream: Pick<vscode.ChatResponseStream, "markdown" | "progress" | "button">;
  } | undefined;
  private disconnected = false;
  private modelSelection: (
    model: vscode.LanguageModelChat | undefined
  ) => BoundModel | undefined = () => undefined;
  private currentModel: () => Promise<BoundModel | undefined> = async () => undefined;

  constructor(output: vscode.OutputChannel, settings: () => NativeChatSettings) {
    this.output = output;
    this.settings = settings;
  }

  readonly requestHandler: vscode.ChatRequestHandler = async (request, _context, stream, token) => {
    if (!vscode.workspace.isTrusted) {
      throw new Error("Trust a local workspace before connecting VS Code Chat to the CLI.");
    }
    if (request.toolReferences.length > 0) {
      throw new Error("Native VS Code tool attachments are not CLI ACP tools. Ask the CLI to use its own tools.");
    }
    try {
      const selected = request.model
        ? this.modelSelection(request.model)
        : undefined;
      await this.sendPrompt(request.prompt, selected, stream, token);
      return {
        metadata: {
          byokAcp: {
            sessionId: this.bridge?.sessionId,
            cwd: this.cwd
          }
        }
      };
    } catch (error) {
      return {
        errorDetails: { message: errorMessage(error) }
      };
    }
  };

  setModelSelection(selection: (model: vscode.LanguageModelChat | undefined) => BoundModel | undefined): void {
    this.modelSelection = selection;
  }

  setCurrentModel(selection: () => Promise<BoundModel | undefined>): void {
    this.currentModel = selection;
  }

  async sendPrompt(
    prompt: string,
    selected: BoundModel | undefined,
    stream: Pick<vscode.ChatResponseStream, "markdown" | "progress" | "button">,
    token: vscode.CancellationToken
  ): Promise<void> {
    if (this.turn) throw new Error("Another CLI Chat request is active. Wait or cancel it.");
    if (!prompt.trim() || prompt.length > promptLimit || prompt.includes("\0")) {
      throw new Error(`Send a nonempty prompt of at most ${promptLimit.toLocaleString()} characters.`);
    }
    this.turn = { token, stream };
    const subscription = token.onCancellationRequested(() => void this.cancel().catch(() => undefined));
    try {
      await this.connect(selected?.bridge);
      const client = this.client;
      if (!client) throw new Error("The local CLI connection is unavailable.");
      await client.prompt(prompt, selected?.cliModelId);
    } finally {
      subscription.dispose();
      if (this.turn?.stream === stream) this.turn = undefined;
    }
  }

  async openChat(): Promise<void> {
    const selected = await this.currentModel();
    if (!selected) {
      throw new Error("No matching live CLI model is available. Start /vscode in the running CLI.");
    }
    await this.connect(selected.bridge);
    await vscode.commands.executeCommand("workbench.action.chat.open", {
      query: "@byok ",
      mode: "ask",
      modelSelector: { vendor: "copilot-cli-byok", id: selected.id },
      isPartialQuery: true
    });
  }

  async disconnect(): Promise<void> {
    this.disconnected = true;
    await this.cancel();
    await this.connecting?.catch(() => undefined);
    this.connecting = undefined;
    await this.client?.disconnect();
    this.client = undefined;
    this.bridge = undefined;
    this.cwd = undefined;
  }

  async shutdown(): Promise<void> {
    await this.disconnect();
  }

  dispose(): void {
    void this.shutdown().catch((error: unknown) => {
      this.output.appendLine(`[shutdown] ${errorMessage(error)}`);
    });
  }

  private async cancel(): Promise<void> {
    if (this.client?.isPrompting) await this.client.cancel();
  }

  private async connect(requested?: BridgeDescriptor): Promise<void> {
    if (this.client?.isConnected) {
      if (requested && requested.instanceId !== this.bridge?.instanceId) {
        throw new Error(
          "Disconnect the current CLI conversation before opening a different live session."
        );
      }
      return;
    }
    if (this.connecting) {
      await this.connecting;
      if (requested && requested.instanceId !== this.bridge?.instanceId) {
        throw new Error(
          "Disconnect the current CLI conversation before opening a different live session."
        );
      }
      return;
    }
    this.connecting = this.openConnection(requested);
    try {
      await this.connecting;
    } finally {
      this.connecting = undefined;
    }
  }

  private async openConnection(requested?: BridgeDescriptor): Promise<void> {
    this.disconnected = false;
    const cwd = await this.selectWorkspace();
    const settings = this.settings();
    const bridges = requested ? [requested] : await discoverBridges(
      cwd,
      settings.bridgeDirectory || undefined
    );
    if (bridges.length === 0) {
      throw new Error(
        "No live CLI bridge matches this workspace. Install the companion, start the configured interactive CLI, and run /vscode start."
      );
    }
    const selected = bridges.length === 1
      ? bridges[0]
      : await vscode.window.showQuickPick(
          bridges.map((bridge) => ({
            label: `CLI session ${bridge.sessionId}`,
            description: bridge.cwd,
            bridge
          })),
          {
            title: "Choose the live CLI conversation to share with VS Code",
            ignoreFocusOut: true
          }
        ).then((choice) => choice?.bridge);
    if (!selected) throw new Error("CLI selection cancelled. No connection was opened.");

    const epochBridge = selected;
    const client = new AcpClient(epochBridge, settings.requestTimeoutMs, {
      onUpdate: (notification) => this.update(notification),
      onPermission: (request) => this.permission(request),
      onDisconnect: () => {
        this.output.appendLine(
          "[connection] The existing CLI session disconnected. No request was replayed."
        );
        if (!this.disconnected) void this.disconnect();
      }
    });
    try {
      await client.connect();
      await client.attach(cwd);
      this.client = client;
      this.bridge = epochBridge;
      this.cwd = cwd;
    } catch (error) {
      await client.disconnect();
      throw error;
    }
  }

  private async selectWorkspace(): Promise<string> {
    const folders = vscode.workspace.workspaceFolders?.filter(
      (folder) => folder.uri.scheme === "file"
    ) ?? [];
    if (folders.length === 1) return folders[0]!.uri.fsPath;
    if (folders.length === 0) {
      throw new Error("Open a trusted local folder matching the running CLI workspace.");
    }

    const selected = await vscode.window.showQuickPick(
      folders.map((folder) => ({
        label: folder.name,
        description: folder.uri.fsPath,
        folder
      })),
      {
        title: "Choose the local workspace owned by the running CLI",
        ignoreFocusOut: true
      }
    );
    if (!selected) throw new Error("Workspace selection cancelled.");
    return selected.folder.uri.fsPath;
  }

  private update(notification: SessionNotification): void {
    const turn = this.turn;
    if (!turn || turn.token.isCancellationRequested ||
        notification.sessionId !== this.bridge?.sessionId) return;
    const update = notification.update;
    if (update.sessionUpdate === "agent_message_chunk" && update.content.type === "text") {
      turn.stream.markdown(markdown(update.content.text));
    } else if (update.sessionUpdate === "tool_call" ||
               update.sessionUpdate === "tool_call_update") {
      const title = update.title ?? "CLI tool";
      turn.stream.progress(`${title}: ${update.status ?? "pending"}`);
    } else if (update.sessionUpdate === "plan") {
      turn.stream.progress(
        `CLI plan: ${update.entries.filter((entry) => entry.status === "completed").length}/${update.entries.length} complete`
      );
    }
  }

  private async permission(
    request: RequestPermissionRequest
  ): Promise<RequestPermissionResponse> {
    if (!this.turn || this.turn.token.isCancellationRequested) {
      return { outcome: { outcome: "cancelled" } };
    }
    const selected = await vscode.window.showQuickPick(
      request.options.map((option) => ({
        label: option.name,
        description: option.kind,
        option
      })),
      {
        title: request.toolCall.title ?? "CLI tool permission",
        ignoreFocusOut: true
      },
      this.turn.token
    );
    if (!selected) return { outcome: { outcome: "cancelled" } };
    return {
      outcome: {
        outcome: "selected",
        optionId: selected.option.optionId
      }
    };
  }
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : "Unknown VS Code ACP error.";
}
