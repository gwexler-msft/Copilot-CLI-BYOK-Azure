# Visual Studio with BYOK Proxy

This guide is for **Visual Studio IDE**, not VS Code. Use a provider or extension that
explicitly supports a **custom OpenAI-compatible base URL and API key**. Availability and
settings locations depend on the Visual Studio and provider versions; a built-in GitHub
Copilot connection is not assumed to support this configuration.

The shared [BYOK Proxy](../proxy/README.md) is client-independent:

```text
OpenAI-compatible provider -> private HTTPS proxy -> private APIM -> Foundry
```

## Connection settings

| Setting | Value |
| --- | --- |
| Provider type | OpenAI-compatible, with a configurable base URL |
| Base URL | The deployment's `clientBaseUrl`, normally `https://<proxy-host>/proxy/v1` |
| API key | Your own APIM subscription key, not a Foundry key |
| Model | An available model ID returned by the gateway |
| API format | A format supported by both the provider and the gateway, such as Chat Completions |

The provider should send the credential as `Authorization: Bearer <key>`. The proxy
translates it to APIM's `api-key` header. Do not configure competing credential headers
or append a second credential to the URL. Store the key in the provider's protected
credential storage, never a committed solution or project file.

Use the full base URL exactly once. Providers normally append `/models` or
`/chat/completions`; do not append those operation paths to the base URL yourself.
The proxy does not convert Chat Completions to Responses or enable unsupported model features.

## Acceptance checklist

1. Confirm that the deployed hostname resolves privately and is reachable from the
   developer network. Keep HTTPS certificate validation enabled.
2. Use the provider's connection/model-discovery action, if available, and confirm that
   the expected models appear. Otherwise verify discovery with the approved operator tooling.
3. Start a new chat with an explicit model and a short prompt. Test streaming separately.
4. Enable tool calling or agent features only after the provider/model combination is
   verified. One IDE action can create several inference calls.
5. Confirm per-developer attribution and the intended product limits in gateway telemetry.
6. Test representative context sizes, cancellation and long-running or idle streams.

The VM hosting alternative exposes a private HTTP URL rather than ACA HTTPS; use its actual
deployment output if that option is deliberately selected.

**Status:** configuration guidance only. No Visual Studio provider/version has been
accepted for this renamed package yet. Record the chosen IDE/provider versions, wire
format and acceptance results before claiming support.
