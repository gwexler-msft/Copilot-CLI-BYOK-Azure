using System.Diagnostics;
using System.Text.Json.Nodes;
using Byok.Register.Services;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Options;
using Xunit;

namespace Byok.Register.Tests;

public class ConfigRendererTests
{
    private const string Host = "gw.example.us";
    private const string Key = "test-subscription-key";

    private static ConfigRenderer Renderer(string? commercialModels = null, string? autoModelId = null)
    {
        var opts = new ByokOptions();
        if (commercialModels is not null) { opts.CommercialModels = commercialModels; }
        if (autoModelId is not null) { opts.AutoModelId = autoModelId; }
        return new ConfigRenderer(new TestEnv(), Options.Create(opts));
    }

    private static JsonArray Render(ConfigRenderer r) =>
        JsonNode.Parse(r.RenderChatLanguageModels(Host, Key))!.AsArray();

    private static IEnumerable<string?> ChatModelIds(JsonArray providers) =>
        providers.FirstOrDefault(p => (string?)p!["apiType"] == "chat-completions")?["models"]?
            .AsArray().Select(m => (string?)m!["id"]) ?? [];

    private static IEnumerable<string?> ResponseModelIds(JsonArray providers) =>
        providers.First(p => (string?)p!["apiType"] == "responses")!["models"]!
            .AsArray().Select(m => (string?)m!["id"]);

    // Regression: serializing through JsonNode with the default encoder escaped '<' and '>' to
    // \u003C/\u003E, so the placeholder replacements silently matched nothing and every developer
    // downloaded an unfilled template.
    [Fact]
    public void RenderChatLanguageModels_SubstitutesEveryPlaceholder()
    {
        var json = Renderer().RenderChatLanguageModels(Host, Key);

        Assert.DoesNotContain("<APIM_HOSTNAME>", json);
        Assert.DoesNotContain("<APIM_SUBSCRIPTION_KEY>", json);
        Assert.DoesNotContain("\\u003C", json);
        Assert.Contains(Host, json);
        Assert.Contains(Key, json);
    }

    // #129: the key must be INLINE. VS Code's documented "apiKey": "${input:...}" form does not
    // resolve in chatLanguageModels.json - verified 2026-08-07 against gov-pilot: no prompt was
    // shown, VS Code sent the literal token and APIM rejected it as an invalid subscription key.
    // Anything that reintroduces an unresolved ${...} here ships a config that cannot authenticate.
    [Fact]
    public void RenderChatLanguageModels_InlinesTheKeyAndInterpolatesRequestHeaders()
    {
        var json = Renderer("gpt-5.6-luna").RenderChatLanguageModels(Host, Key);
        var providers = JsonNode.Parse(json)!.AsArray();

        Assert.NotEmpty(providers);
        foreach (var p in providers.Where(p => (string?)p!["vendor"] == "customendpoint"))
        {
            Assert.Equal(Key, (string?)p!["apiKey"]);
            foreach (var model in p!["models"]!.AsArray())
            {
                Assert.Equal("${apiKey}", (string?)model!["requestHeaders"]!["api-key"]);
                Assert.DoesNotContain("?", (string)model["url"]!);
            }
        }
        Assert.DoesNotContain("${input:", json);
    }

    [Fact]
    public void RenderChatLanguageModels_ProducesValidJson()
    {
        Assert.NotNull(JsonNode.Parse(Renderer().RenderChatLanguageModels(Host, Key)));
    }

    [Fact]
    public void RenderChatLanguageModels_UsesGatewayProviderNamesAndReferences()
    {
        var json = Renderer("gpt-5-mini").RenderChatLanguageModels(Host, Key);
        var providers = JsonNode.Parse(json)!.AsArray();

        Assert.Equal("BYOK Gateway",
            (string?)providers.First(p => (string?)p!["apiType"] == "responses")!["name"]);
        Assert.Equal("BYOK Gateway (chat/completions legacy)",
            (string?)providers.First(p => (string?)p!["apiType"] == "chat-completions")!["name"]);
        Assert.All(providers.Where(p => (string?)p!["vendor"] == "customendpoint"),
            p => Assert.StartsWith("BYOK Gateway", (string?)p!["name"]));
        Assert.DoesNotContain("customendpoint/BYOK Foundry", json);
        Assert.Contains("customendpoint/BYOK Gateway/gpt-5.6-luna", json);
    }

    [Fact]
    public void Models_AreOfferedInRequestedOrderWithAutoLast()
    {
        Assert.Equal(
            ["gpt-5.6-luna", "gpt-5.6-terra", "gpt-5.6-sol", "gpt-5.1", "auto"],
            ResponseModelIds(Render(Renderer())));
    }

    [Fact]
    public void AutoModel_OmittedWhenNotConfigured()
    {
        Assert.DoesNotContain("auto", ResponseModelIds(Render(Renderer(autoModelId: ""))));
    }

    // GPT-5.6 rejects reasoning plus function tools on Chat Completions. VS Code agent requests
    // always carry tools, so these models must use the Responses provider.
    [Fact]
    public void Gpt56Models_UseResponsesProvider()
    {
        var providers = Render(Renderer("gpt-5.6-luna,gpt-5-mini"));
        var responseModels = providers.First(p => (string?)p!["apiType"] == "responses")!["models"]!.AsArray();
        var gpt56 = responseModels.First(m => (string?)m!["id"] == "gpt-5.6-luna")!;

        Assert.Contains("gpt-5.6-luna", ResponseModelIds(providers));
        Assert.DoesNotContain("gpt-5.6-luna", ChatModelIds(providers));
        Assert.Contains("gpt-5-mini", ChatModelIds(providers));
        Assert.Single(ResponseModelIds(providers), id =>
            string.Equals(id, "gpt-5.6-luna", StringComparison.OrdinalIgnoreCase));
        Assert.Contains("/v1/responses", (string?)gpt56["url"]);
        Assert.True((bool?)gpt56["thinking"]);
        Assert.Equal("responses", (string?)gpt56["reasoningEffortFormat"]);
        Assert.Equal(
            ["none", "low", "medium", "high", "xhigh", "max"],
            gpt56["supportsReasoningEffort"]!.AsArray().Select(effort => (string?)effort));
    }

    [Fact]
    public void CommercialModels_AreTrimmedAndDeduped()
    {
        var ids = ResponseModelIds(Render(Renderer(" gpt-5.6-luna , , GPT-5.6-LUNA "))).ToList();

        Assert.Contains("gpt-5.6-luna", ids);
        Assert.Equal(ids.Count, ids.Distinct(StringComparer.OrdinalIgnoreCase).Count());
        Assert.DoesNotContain("", ids);
    }

    [Fact]
    public void CommercialModels_AreDedupedAcrossProvidersAndAutoStaysLast()
    {
        var providers = Render(Renderer("gpt-5.1,GPT-5.1,gpt-5.7-test,gpt-5-mini"));
        var ids = ChatModelIds(providers).Concat(ResponseModelIds(providers)).ToList();

        Assert.Single(ids, id => string.Equals(id, "gpt-5.1", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain("gpt-5.1", ChatModelIds(providers));
        Assert.Equal("auto", ResponseModelIds(providers).Last());
    }

    [Fact]
    public void AutoModel_DoesNotDuplicateAnExistingModel()
    {
        Assert.Single(ResponseModelIds(Render(Renderer(autoModelId: "gpt-5.6-luna"))),
            id => id == "gpt-5.6-luna");
    }

    [Fact]
    public void AllModels_Advertise272KInputAnd32KOutputIncludingGeneratedModels()
    {
        var providers = Render(Renderer("gpt-5-mini,gpt-5.7-test"));
        foreach (var provider in providers.Where(p => (string?)p!["vendor"] == "customendpoint"))
        {
            foreach (var model in provider!["models"]!.AsArray())
            {
                Assert.Equal(272000, (int)model!["maxInputTokens"]!);
                Assert.Equal(32768, (int)model["maxOutputTokens"]!);
            }
        }
    }

    [Fact]
    public void ThinkingDefaults_AreMediumForNativeAndAgentHostModels()
    {
        var providers = Render(Renderer("gpt-5.7-test"));
        var responses = providers.First(p => (string?)p!["apiType"] == "responses")!;
        var cli = providers.First(p => (string?)p!["vendor"] == "agent-host-copilotcli")!;

        foreach (var model in responses["models"]!.AsArray())
        {
            var id = (string)model!["id"]!;
            Assert.Equal("medium", (string?)responses["settings"]![id]!["reasoningEffort"]);
            Assert.Equal("medium",
                (string?)cli["settings"]![$"customendpoint/{(string)responses["name"]!}/{id}"]!["thinkingLevel"]);
        }
    }

    [Fact]
    public void Gpt51_OnlyOffersSupportedThinkingLevels()
    {
        var model = Render(Renderer()).First(p => (string?)p!["apiType"] == "responses")!["models"]!
            .AsArray().First(m => (string?)m!["id"] == "gpt-5.1")!;

        Assert.Equal(["none", "low", "medium", "high"],
            model["supportsReasoningEffort"]!.AsArray().Select(e => (string?)e));
    }

    [Fact]
    public void NonReasoningModels_DoNotGetThinkingDefaults()
    {
        var providers = Render(Renderer("gpt-5-mini"));
        var cliSettings = providers.First(p => (string?)p!["vendor"] == "agent-host-copilotcli")!["settings"]!.AsObject();

        Assert.DoesNotContain(cliSettings, entry => entry.Key.EndsWith("/gpt-5-mini", StringComparison.Ordinal));
    }

    [Fact]
    public void RenderInstaller_SubstitutesEveryToken()
    {
        foreach (var os in new[] { "win", "linux" })
        {
            var script = Renderer("gpt-5.6-luna").RenderInstaller(os, Host, Key);

            Assert.DoesNotMatch("@@[A-Z_]+@@", script);
            Assert.Contains(Host, script);
            Assert.Contains(Key, script);
        }
    }

    [Theory]
    [InlineData("win")]
    [InlineData("mac")]
    [InlineData("linux")]
    public void RenderInstaller_OnlyConfiguresVsCode(string os)
    {
        var script = Renderer().RenderInstaller(os, Host, Key);
        Assert.Contains("chatLanguageModels.json", script);
        Assert.Contains("settings.json", script);
        Assert.DoesNotContain("COPILOT_PROVIDER_", script);
        Assert.DoesNotContain("COPILOT_MODEL", script);
        Assert.DoesNotContain("COPILOT_OFFLINE", script);
        Assert.DoesNotContain("SetEnvironmentVariable", script);
        Assert.DoesNotContain("Node.js", script);
        Assert.DoesNotContain("npm install", script);
        Assert.DoesNotContain("Open a NEW terminal", script);
    }

    [Theory]
    [InlineData("win")]
    [InlineData("mac")]
    [InlineData("linux")]
    public void RenderInstaller_ExplainsProviderHeaderApiKeyUpdate(string os)
    {
        var script = Renderer().RenderInstaller(os, Host, Key);
        Assert.Contains("Ctrl+Shift+P", script);
        Assert.Contains("Cmd+Shift+P", script);
        Assert.Contains("Chat: Manage Language Models", script);
        Assert.Contains("Right-click the 'BYOK Gateway' provider section header", script);
        Assert.Contains("BYOK-named provider sections", script);
        Assert.Contains("Update API Key", script);
        Assert.Contains("private secret storage", script);
        Assert.DoesNotContain("gear icon", script);
    }

    [Theory]
    [InlineData("win", false)]
    [InlineData("win", true)]
    [InlineData("linux", false)]
    [InlineData("linux", true)]
    public void Installer_MergesDefaultsAndPreservesExistingChoicesOnRerun(string os, bool withExisting)
    {
        var root = Path.Combine(Path.GetTempPath(), $"byok-installer-tests-{Guid.NewGuid():N}");
        var userDir = Path.Combine(root, "Code", "User");
        var modelsPath = Path.Combine(userDir, "chatLanguageModels.json");
        var settingsPath = Path.Combine(userDir, "settings.json");
        const string unrelatedSettings = "{\"editor.fontSize\":15}";
        const string existingJson = """
            [
              {"name":"Copilot","vendor":"copilot","settings":{"gpt-6.1-sol":{"reasoningEffort":"max"}}},
              {"name":"Copilot","vendor":"agent-host-copilotcli","customProperty":true,"settings":{
                "auto":{"tier":"intelligence"},
                "gpt-6.1-sol":{"thinkingLevel":"max"},
                "customendpoint/BYOK Foundry (responses)/gpt-5.6-luna":{"thinkingLevel":"high","contextTier":"long"}}},
              {"name":"Personal Gateway","vendor":"customendpoint","apiKey":"personal-key","models":[{"id":"personal-model"}]},
              {"name":"BYOK Foundry (responses)","vendor":"customendpoint","apiKey":"old-key",
                "models":[{"id":"old-model"}],"settings":{"gpt-5.6-luna":{"reasoningEffort":"high","contextSize":100000}}},
              {"name":"BYOK retired","vendor":"customendpoint","models":[]}
            ]
            """;

        try
        {
            Directory.CreateDirectory(userDir);
            File.WriteAllText(settingsPath, unrelatedSettings);
            if (withExisting) { File.WriteAllText(modelsPath, existingJson); }
            var scriptPath = Path.Combine(root, ConfigRenderer.InstallerFileName(os));
            File.WriteAllText(scriptPath, Renderer().RenderInstaller(os, Host, Key));
            var profilePaths = new[] { ".bashrc", ".zshrc", ".profile" }
                .Select(name => Path.Combine(root, name)).ToArray();
            foreach (var path in profilePaths) { File.WriteAllText(path, "existing-cli-profile"); }
            JsonArray? firstInstall = null;

            for (var run = 0; run < 2; run++)
            {
                RunInstaller(os, scriptPath, root, legacySkipCliEnv: run > 0);
                foreach (var path in profilePaths) { Assert.Equal("existing-cli-profile", File.ReadAllText(path)); }
                Assert.False(Directory.Exists(Path.Combine(root, "copilot-byok")));
                var providers = JsonNode.Parse(File.ReadAllText(modelsPath))!.AsArray();
                Assert.Equal(withExisting ? 5 : 3, providers.Count);
                Assert.Equal(providers.Count,
                    providers.Select(p => $"{(string?)p!["vendor"]}/{(string?)p!["name"]}").Distinct().Count());
                Assert.Equal(
                    ["gpt-5.6-luna", "gpt-5.6-terra", "gpt-5.6-sol", "gpt-5.1", "auto"],
                    ResponseModelIds(providers));
                Assert.Equal(unrelatedSettings, File.ReadAllText(settingsPath));

                var responses = providers.First(p => (string?)p!["apiType"] == "responses")!;
                var cli = providers.First(p => (string?)p!["vendor"] == "agent-host-copilotcli")!;
                Assert.Equal("BYOK Gateway", (string?)responses["name"]);
                Assert.DoesNotContain(providers, p => ((string?)p!["name"])?.StartsWith("BYOK Foundry", StringComparison.Ordinal) == true);
                Assert.DoesNotContain(cli["settings"]!.AsObject(),
                    entry => entry.Key.StartsWith("customendpoint/BYOK Foundry", StringComparison.Ordinal));
                foreach (var model in responses["models"]!.AsArray())
                {
                    var id = (string)model!["id"]!;
                    var expected = withExisting && id == "gpt-5.6-luna" ? "high" : "medium";
                    Assert.Equal(expected, (string?)responses["settings"]![id]!["reasoningEffort"]);
                    Assert.Equal(expected,
                        (string?)cli["settings"]![$"customendpoint/{(string)responses["name"]!}/{id}"]!["thinkingLevel"]);
                    Assert.Equal(272000, (int)model["maxInputTokens"]!);
                }

                if (withExisting)
                {
                    var original = JsonNode.Parse(existingJson)!.AsArray();
                    Assert.True(JsonNode.DeepEquals(original[0], providers.First(p => (string?)p!["vendor"] == "copilot")));
                    Assert.True(JsonNode.DeepEquals(original[2], providers.First(p => (string?)p!["name"] == "Personal Gateway")));
                    Assert.True((bool?)cli["customProperty"]);
                    Assert.Equal("intelligence", (string?)cli["settings"]!["auto"]!["tier"]);
                    Assert.Equal("max", (string?)cli["settings"]!["gpt-6.1-sol"]!["thinkingLevel"]);
                    Assert.Equal(100000, (int)responses["settings"]!["gpt-5.6-luna"]!["contextSize"]!);
                    Assert.Equal("long",
                        (string?)cli["settings"]!["customendpoint/BYOK Gateway/gpt-5.6-luna"]!["contextTier"]);
                }
                if (firstInstall is not null) { Assert.True(JsonNode.DeepEquals(firstInstall, providers)); }
                firstInstall = providers;
            }
        }
        finally
        {
            if (Directory.Exists(root)) { Directory.Delete(root, recursive: true); }
        }
    }

    [Theory]
    [InlineData("win", false)]
    [InlineData("win", true)]
    [InlineData("linux", false)]
    [InlineData("linux", true)]
    public void Installer_MigratesLegacyProvidersAndPreservesCurrentGateway(string os, bool currentFirst)
    {
        var root = Path.Combine(Path.GetTempPath(), $"byok-installer-tests-{Guid.NewGuid():N}");
        var userDir = Path.Combine(root, "Code", "User");
        var modelsPath = Path.Combine(userDir, "chatLanguageModels.json");
        var existing = JsonNode.Parse("""
            [
              {"name":"BYOK Foundry (responses)","vendor":"customendpoint","apiType":"responses",
                "models":[{"id":"retired-model"}],"settings":{
                  "gpt-5.6-luna":{"reasoningEffort":"high","contextSize":100000}}},
              {"name":"BYOK Gateway","vendor":"customendpoint","apiType":"responses",
                "apiKey":"old-key","customProperty":true,"models":[
                  {"id":"gpt-5.6-luna","name":"Old Luna","maxInputTokens":1024},
                  {"id":"custom-model","name":"Custom model","url":"https://gw.example.us/openai/v1/responses"}],
                "settings":{"gpt-5.6-luna":{"reasoningEffort":"low"}}},
              {"name":"Copilot","vendor":"agent-host-copilotcli","customProperty":true,"settings":{
                "customendpoint/BYOK Foundry (responses)/gpt-5.6-luna":{"thinkingLevel":"high","contextTier":"long"},
                "customendpoint/BYOK Gateway/gpt-5.6-luna":{"thinkingLevel":"max"},
                "customendpoint/BYOK Foundry (chat/completions legacy)/gpt-5-mini":{"thinkingLevel":"low"}}},
              {"name":"Personal Gateway","vendor":"customendpoint","apiKey":"personal-key","models":[{"id":"personal-model"}]},
              {"name":"BYOK Foundry (chat/completions legacy)","vendor":"customendpoint","apiType":"chat-completions",
                "models":[],"settings":{"gpt-5-mini":{"temperature":0.4}}},
              {"name":"BYOK Gateway","vendor":"another-vendor","customProperty":"unrelated"}
            ]
            """)!.AsArray();
        var customModel = existing[1]!["models"]![1]!.DeepClone();
        var unrelated = existing[3]!.DeepClone();
        var otherVendor = existing[5]!.DeepClone();
        if (currentFirst)
        {
            var current = existing[1];
            existing.RemoveAt(1);
            existing.Insert(0, current);
        }

        try
        {
            Directory.CreateDirectory(userDir);
            File.WriteAllText(modelsPath, existing.ToJsonString());
            var scriptPath = Path.Combine(root, ConfigRenderer.InstallerFileName(os));
            File.WriteAllText(scriptPath, Renderer("gpt-5-mini").RenderInstaller(os, Host, Key));
            JsonArray? firstInstall = null;
            for (var run = 0; run < 2; run++)
            {
                RunInstaller(os, scriptPath, root, legacySkipCliEnv: false);
                var providers = JsonNode.Parse(File.ReadAllText(modelsPath))!.AsArray();
                Assert.Equal(5, providers.Count);
                var current = Assert.Single(providers, p =>
                    (string?)p!["vendor"] == "customendpoint" &&
                    (string?)p["name"] == "BYOK Gateway")!;
                Assert.Equal(Key, (string?)current["apiKey"]);
                Assert.True((bool?)current["customProperty"]);
                Assert.Equal("low", (string?)current["settings"]!["gpt-5.6-luna"]!["reasoningEffort"]);
                Assert.Equal(100000, (int)current["settings"]!["gpt-5.6-luna"]!["contextSize"]!);
                Assert.Equal(272000, (int)current["models"]!.AsArray().First(m => (string?)m!["id"] == "gpt-5.6-luna")!["maxInputTokens"]!);
                Assert.True(JsonNode.DeepEquals(customModel,
                    Assert.Single(current["models"]!.AsArray(), m => (string?)m!["id"] == "custom-model")));
                Assert.DoesNotContain("retired-model", ResponseModelIds(providers));
                Assert.True(JsonNode.DeepEquals(unrelated, providers.First(p => (string?)p!["name"] == "Personal Gateway")));
                Assert.True(JsonNode.DeepEquals(otherVendor, providers.First(p => (string?)p!["vendor"] == "another-vendor")));
                var cli = providers.First(p => (string?)p!["vendor"] == "agent-host-copilotcli")!;
                Assert.True((bool?)cli["customProperty"]);
                Assert.Equal("max",
                    (string?)cli["settings"]!["customendpoint/BYOK Gateway/gpt-5.6-luna"]!["thinkingLevel"]);
                Assert.Equal("long",
                    (string?)cli["settings"]!["customendpoint/BYOK Gateway/gpt-5.6-luna"]!["contextTier"]);
                Assert.Equal("low",
                    (string?)cli["settings"]!["customendpoint/BYOK Gateway (chat/completions legacy)/gpt-5-mini"]!["thinkingLevel"]);
                Assert.DoesNotContain(cli["settings"]!.AsObject(),
                    entry => entry.Key.StartsWith("customendpoint/BYOK Foundry", StringComparison.Ordinal));
                if (firstInstall is not null) { Assert.True(JsonNode.DeepEquals(firstInstall, providers)); }
                firstInstall = providers;
            }
        }
        finally
        {
            if (Directory.Exists(root)) { Directory.Delete(root, recursive: true); }
        }
    }

    [Theory]
    [InlineData("win")]
    [InlineData("linux")]
    public void Installer_RejectsConflictingCurrentProviderApiTypeWithoutOverwriting(string os)
    {
        var root = Path.Combine(Path.GetTempPath(), $"byok-installer-tests-{Guid.NewGuid():N}");
        var userDir = Path.Combine(root, "Code", "User");
        var modelsPath = Path.Combine(userDir, "chatLanguageModels.json");
        const string existing = """
            [{"name":"BYOK Gateway","vendor":"customendpoint","apiType":"chat-completions","models":[]}]
            """;
        try
        {
            Directory.CreateDirectory(userDir);
            File.WriteAllText(modelsPath, existing);
            var scriptPath = Path.Combine(root, ConfigRenderer.InstallerFileName(os));
            File.WriteAllText(scriptPath, Renderer().RenderInstaller(os, Host, Key));
            RunInstaller(os, scriptPath, root, legacySkipCliEnv: false, expectedError: "different API type");
            Assert.Equal(existing, File.ReadAllText(modelsPath));
            Assert.Equal(existing, File.ReadAllText(modelsPath + ".byok.bak"));
        }
        finally
        {
            if (Directory.Exists(root)) { Directory.Delete(root, recursive: true); }
        }
    }

    private static void RunInstaller(string os, string scriptPath, string root, bool legacySkipCliEnv, string? expectedError = null)
    {
        var windows = os == "win";
        var start = new ProcessStartInfo(windows ? "pwsh" : "bash")
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        start.Environment["APPDATA"] = root;
        start.Environment["HOME"] = root.Replace('\\', '/');
        start.Environment["XDG_CONFIG_HOME"] = root.Replace('\\', '/');
        if (windows)
        {
            foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-File", scriptPath,
                "-SkipUtilityModels", "-SkipPrivacyLockdown" })
            {
                start.ArgumentList.Add(arg);
            }
        }
        else
        {
            foreach (var arg in new[] { scriptPath.Replace('\\', '/'),
                "--skip-utility-models", "--skip-privacy-lockdown" })
            {
                start.ArgumentList.Add(arg);
            }
        }

        if (legacySkipCliEnv) { start.ArgumentList.Add(windows ? "-SkipCliEnv" : "--skip-cli-env"); }

        using var process = Process.Start(start) ?? throw new InvalidOperationException("Installer process did not start.");
        var output = process.StandardOutput.ReadToEndAsync();
        var error = process.StandardError.ReadToEndAsync();
        if (!process.WaitForExit(60000))
        {
            process.Kill(entireProcessTree: true);
            process.WaitForExit();
            throw new TimeoutException("Installer test exceeded 60 seconds.");
        }
        var combined = output.GetAwaiter().GetResult() + error.GetAwaiter().GetResult();
        if (expectedError is null)
        {
            Assert.True(process.ExitCode == 0, combined);
        }
        else
        {
            Assert.NotEqual(0, process.ExitCode);
            Assert.Contains(expectedError, combined);
        }
    }

    // A non-ASCII byte that survives the download but not the decode is how these scripts broke on a
    // stock Windows VM.
    [Fact]
    public void RenderInstaller_IsAscii()
    {
        foreach (var os in new[] { "win", "linux" })
        {
            var script = Renderer().RenderInstaller(os, Host, Key);
            Assert.DoesNotContain(script, c => c > 127);
        }
    }

    private sealed class TestEnv : IHostEnvironment
    {
        public string EnvironmentName { get; set; } = "Test";
        public string ApplicationName { get; set; } = "register.Tests";
        public string ContentRootPath { get; set; } = AppContext.BaseDirectory;
        public Microsoft.Extensions.FileProviders.IFileProvider ContentRootFileProvider { get; set; } =
            new Microsoft.Extensions.FileProviders.NullFileProvider();
    }
}
