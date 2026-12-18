using System.Net;
using Byok.Register.Services;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Xunit;
using RegisterPage = Byok.Register.Components.Pages.Register;

namespace Byok.Register.Tests;

public class RegisterPageTests
{
    private const string IntelliJProxyUrl = "https://proxy.example.invalid/openai/v1";

    [Theory]
    [InlineData(false, 2, 3, 4)]
    [InlineData(true, 3, 4, 5)]
    public async Task AuthenticatedPage_NumbersStepsForDownloadVisibility(
        bool showVsCodeDownloads, int keyStep, int intellijStep, int accessStep)
    {
        var html = await RenderPageAsync(authenticated: true, showVsCodeDownloads);
        var vscode = html.IndexOf($"{keyStep} · Set the key in VS", StringComparison.Ordinal);
        var intellij = html.IndexOf("<section id=\"intellij-instructions\"", StringComparison.Ordinal);
        var access = html.IndexOf($"{accessStep} · Manage your access", StringComparison.Ordinal);
        var downloadStart = html.IndexOf("<section id=\"vscode-downloads\"", StringComparison.Ordinal);
        Assert.True(downloadStart >= 0);
        var downloadTag = html[downloadStart..html.IndexOf('>', downloadStart)];

        Assert.True(vscode >= 0 && intellij > vscode && access > intellij);
        Assert.Equal(!showVsCodeDownloads, downloadTag.Contains("hidden", StringComparison.Ordinal));
        Assert.Contains($"{intellijStep} · Set up IntelliJ", html);
        Assert.Contains("href=\"#intellij-instructions\"", html);
        var decodedHtml = WebUtility.HtmlDecode(html).Replace('\u00a0', ' ');
        Assert.Contains($">step {intellijStep}</a>", decodedHtml);
        Assert.Contains("Download VS Code merge helper", html);
        Assert.Contains("Update API Key", html);
        Assert.Contains("Intune manages CLI setup separately", html);
        Assert.DoesNotContain("step 3a", decodedHtml);
    }

    [Fact]
    public async Task DefaultPage_RetainsHiddenDownloadsWithoutPromotingThem()
    {
        var html = await RenderPageAsync(authenticated: true);
        var downloadStart = html.IndexOf("<section id=\"vscode-downloads\"", StringComparison.Ordinal);
        Assert.True(downloadStart >= 0);
        var downloadTag = html[downloadStart..html.IndexOf('>', downloadStart)];
        var overviewStart = html.IndexOf("<h2>What you'll do</h2>", StringComparison.Ordinal);
        Assert.True(overviewStart >= 0);
        var overview = html[overviewStart..html.IndexOf("</section>", overviewStart, StringComparison.Ordinal)];

        Assert.Contains("hidden", downloadTag);
        Assert.Contains("2 · Set the key in VS", html);
        Assert.Contains("3 · Set up IntelliJ", html);
        Assert.Contains("4 · Manage your access", html);
        Assert.Contains("id=\"btn-config\"", html);
        Assert.Contains("id=\"btn-installer\"", html);
        Assert.DoesNotContain("Download your language-model JSON", overview);
        Assert.DoesNotContain("merge helper", overview);
    }

    [Fact]
    public async Task IntellijInstructions_IncludePrerequisitesAndOrderedSetup()
    {
        var html = await RenderPageAsync(authenticated: true);
        var start = html.IndexOf("<section id=\"intellij-instructions\"", StringComparison.Ordinal);
        Assert.True(start >= 0);
        var end = html.IndexOf("</section>", start, StringComparison.Ordinal);
        var section = WebUtility.HtmlDecode(html[start..end]);

        Assert.Contains("registered/licensed", section);
        Assert.Contains("plugin installed and enabled", section);
        Assert.Contains("approved network or VPN", section);
        Assert.Contains("same subscription key", section);
        Assert.Contains("not the direct gateway URL", section);
        Assert.Contains("complete proxy client URL", section);
        Assert.Contains(IntelliJProxyUrl, section);
        Assert.DoesNotContain("<proxy-base-url>", section);
        Assert.DoesNotContain("/proxy/v1", section);
        Assert.Contains("Use this URL unchanged", section);
        Assert.Contains("do not append it again", section);
        Assert.Contains("Verify proxy DNS connectivity", section);
        Assert.DoesNotContain("DNS connectivity pending", section);

        var position = 0;
        foreach (var instruction in new[]
        {
            "Start IntelliJ", "Settings", "Tools", "AI Assistant", "Providers & API Keys",
            "OpenAI-Compatible", IntelliJProxyUrl, "API Key", "Test Connection",
            "green", "Core Features", "Instant Helpers", "OK", "AI Assistant chat",
            "GPT 5.1", "gpt-5.1", "responsive answers",
        })
        {
            var next = section.IndexOf(instruction, position, StringComparison.Ordinal);
            Assert.True(next >= 0, $"Missing or out-of-order IntelliJ instruction: {instruction}");
            position = next + instruction.Length;
        }
    }

    [Fact]
    public async Task AnonymousPage_DoesNotShowAuthenticatedSetupSteps()
    {
        var html = await RenderPageAsync(authenticated: false);

        Assert.Contains("not signed in", html);
        Assert.DoesNotContain("id=\"intellij-instructions\"", html);
        Assert.DoesNotContain("id=\"btn-register\"", html);
    }

    [Fact]
    public async Task MissingProxyUrl_ShowsConfigurationWarningWithoutAnEndpoint()
    {
        var html = WebUtility.HtmlDecode(await RenderPageAsync(authenticated: true, intelliJProxyUrl: ""));

        Assert.Contains("proxy client URL has not been configured", html);
        Assert.Contains("role=\"alert\"", html);
        Assert.DoesNotContain(IntelliJProxyUrl, html);
        Assert.Contains("Do not substitute the direct gateway URL", html);
    }

    [Theory]
    [InlineData("")]
    [InlineData("https://proxy.example.invalid/openai/v1")]
    [InlineData("https://proxy.example.invalid/openai/v1/")]
    [InlineData("https://proxy.example.invalid/custom/openai/v1")]
    public void ProxyConfiguration_AcceptsEmptyOrCompleteHttpsEndpoints(string url)
    {
        Assert.True(new ByokOptions { IntelliJProxyUrl = url }.HasValidIntelliJProxyUrl);
    }

    [Theory]
    [InlineData("http://proxy.example.invalid/openai/v1")]
    [InlineData("https://proxy.example.invalid")]
    [InlineData("https://proxy.example.invalid/openai/v1?key=fixture")]
    [InlineData("https://fixture@proxy.example.invalid/openai/v1")]
    [InlineData("https://proxy.example.invalid/openai/v1#fragment")]
    [InlineData(" https://proxy.example.invalid/openai/v1")]
    public void ProxyConfiguration_RejectsInvalidOrCredentialBearingValues(string url)
    {
        Assert.False(new ByokOptions { IntelliJProxyUrl = url }.HasValidIntelliJProxyUrl);
    }

    private static async Task<string> RenderPageAsync(
        bool authenticated, bool? showVsCodeDownloads = null, string intelliJProxyUrl = IntelliJProxyUrl)
    {
        var context = new DefaultHttpContext();
        if (authenticated)
        {
            context.Request.Headers["X-MS-CLIENT-PRINCIPAL-NAME"] = "page-test@example.invalid";
        }
        var services = new ServiceCollection();
        services.AddLogging();
        services.AddOptions<ByokOptions>();
        services.Configure<ByokOptions>(options => options.IntelliJProxyUrl = intelliJProxyUrl);
        if (showVsCodeDownloads.HasValue)
        {
            services.Configure<ByokOptions>(options => options.ShowVsCodeDownloads = showVsCodeDownloads.Value);
        }
        services.AddSingleton<IHttpContextAccessor>(new HttpContextAccessor { HttpContext = context });
        services.AddScoped<IdentityContext>();
        services.AddScoped<GroupMembershipResolver>();
        services.AddSingleton<IGroupOverageResolver, UnexpectedGroupLookup>();
        services.AddSingleton<TierResolver>();
        await using var provider = services.BuildServiceProvider();
        await using var renderer = new HtmlRenderer(provider, provider.GetRequiredService<ILoggerFactory>());
        return await renderer.Dispatcher.InvokeAsync(async () =>
        {
            var output = await renderer.RenderComponentAsync<RegisterPage>();
            return output.ToHtmlString();
        });
    }

    private sealed class UnexpectedGroupLookup : IGroupOverageResolver
    {
        public Task<IReadOnlyList<string>> GetGroupIdsAsync(string objectId, CancellationToken ct = default) =>
            throw new InvalidOperationException("Rendering these instructions must not query Microsoft Graph.");
    }
}
