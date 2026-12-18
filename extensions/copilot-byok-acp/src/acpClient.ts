import net from "node:net";
import { Readable, Writable } from "node:stream";
import {
  ClientSideConnection,
  PROTOCOL_VERSION,
  ndJsonStream,
  type Client,
  type RequestPermissionResponse,
  type SessionNotification
} from "@agentclientprotocol/sdk";
import { connectBridge, type BridgeDescriptor } from "./bridgeTransport.ts";

export interface AcpClientCallbacks {
  onUpdate(notification: SessionNotification): void | Promise<void>;
  onPermission(params: Parameters<Client["requestPermission"]>[0]): Promise<RequestPermissionResponse>;
  onDisconnect(): void;
}

export interface CliModel {
  id: string;
  name: string;
  maxInputTokens: number;
  maxOutputTokens: number;
}

export interface CliModelCatalog {
  models: CliModel[];
  currentModelId?: string;
}

export class AcpClient {
  private readonly descriptor: BridgeDescriptor;
  private readonly timeoutMs: number;
  private readonly callbacks: AcpClientCallbacks;
  private connection: ClientSideConnection | undefined;
  private socket: net.Socket | undefined;
  private sessionId: string | undefined;
  private prompting = false;
  private readonly catalogOnly: boolean;

  constructor(
    descriptor: BridgeDescriptor,
    timeoutMs: number,
    callbacks: AcpClientCallbacks,
    catalogOnly = false
  ) {
    this.descriptor = descriptor;
    this.timeoutMs = timeoutMs;
    this.callbacks = callbacks;
    this.catalogOnly = catalogOnly;
  }

  get isConnected(): boolean {
    return this.connection !== undefined && this.connection.signal.aborted === false;
  }

  get isPrompting(): boolean {
    return this.prompting;
  }

  async connect(): Promise<void> {
    if (this.connection) throw new Error("The ACP client is already connected.");
    const socket = await connectBridge(
      this.descriptor,
      this.timeoutMs,
      undefined,
      this.catalogOnly
    );
    this.socket = socket;
    const client: Client = {
      requestPermission: (params) => this.callbacks.onPermission(params),
      sessionUpdate: (notification) => this.callbacks.onUpdate(notification)
    };
    const connection = new ClientSideConnection(
      () => client,
      ndJsonStream(Writable.toWeb(socket), Readable.toWeb(socket))
    );
    this.connection = connection;
    void connection.closed.then(() => {
      if (this.connection === connection) {
        this.connection = undefined;
        this.callbacks.onDisconnect();
      }
    });
    const initialized = await connection.initialize({
      protocolVersion: PROTOCOL_VERSION,
      clientCapabilities: {}
    });
    if (initialized.protocolVersion !== PROTOCOL_VERSION) {
      await this.disconnect();
      throw new Error("The live CLI returned an unsupported ACP protocol version.");
    }
  }

  async attach(cwd: string): Promise<string> {
    const connection = this.requireConnection();
    const response = await connection.newSession({ cwd, mcpServers: [] });
    if (response.sessionId !== this.descriptor.sessionId) {
      await this.disconnect();
      throw new Error("The bridge attached to a different CLI conversation.");
    }
    this.sessionId = response.sessionId;
    return response.sessionId;
  }

  async modelCatalog(skipCache = false): Promise<CliModelCatalog> {
    const connection = this.requireConnection();
    return connection.request<CliModelCatalog>(
      "foundry/models/list",
      {
        sessionId: this.descriptor.sessionId,
        skipCache
      }
    );
  }

  async prompt(text: string, modelId?: string): Promise<void> {
    const connection = this.requireConnection();
    const sessionId = this.sessionId;
    if (!sessionId) throw new Error("Attach to the live CLI session before prompting.");
    if (this.prompting) throw new Error("Another CLI Chat request is active.");
    if (!text.trim() || text.length > 32768 || text.includes("\0")) {
      throw new Error("Send a nonempty prompt of at most 32,768 characters without NUL.");
    }
    this.prompting = true;
    try {
      const result = await connection.prompt({
        sessionId,
        prompt: [{ type: "text", text }],
        ...(modelId ? { _meta: { foundryModelId: modelId } } : {})
      });
      if (result.stopReason !== "end_turn" && result.stopReason !== "cancelled") {
        throw new Error(`The CLI stopped with ${result.stopReason}.`);
      }
    } finally {
      this.prompting = false;
    }
  }

  async cancel(): Promise<void> {
    if (!this.sessionId || !this.connection) return;
    await this.connection.cancel({ sessionId: this.sessionId });
  }

  async disconnect(): Promise<void> {
    const connection = this.connection;
    this.connection = undefined;
    this.sessionId = undefined;
    this.socket?.destroy();
    this.socket = undefined;
    await connection?.closed.catch(() => undefined);
  }

  private requireConnection(): ClientSideConnection {
    if (!this.connection || this.connection.signal.aborted) {
      throw new Error("The local CLI ACP connection is unavailable. Reconnect first.");
    }
    return this.connection;
  }
}
