using System.Text.Json;
using Azure;
using Byok.Register.Services;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Byok.Register.Tests;

public class ApiExceptionHandlerTests
{
    [Theory]
    [InlineData("/api/register")]
    [InlineData("/api/config")]
    [InlineData("/api/installer")]
    public async Task TierMembershipConflict_ReturnsExplicitForbiddenResponse(string path)
    {
        var http = new DefaultHttpContext();
        http.Request.Path = path;
        http.Response.Body = new MemoryStream();
        var handler = new ApiExceptionHandler(NullLogger<ApiExceptionHandler>.Instance);

        var handled = await handler.TryHandleAsync(
            http, new TierMembershipConflictException(), CancellationToken.None);

        Assert.True(handled);
        Assert.Equal(StatusCodes.Status403Forbidden, http.Response.StatusCode);
        http.Response.Body.Position = 0;
        using var body = await JsonDocument.ParseAsync(http.Response.Body);
        Assert.Equal(StatusCodes.Status403Forbidden, body.RootElement.GetProperty("status").GetInt32());
        Assert.Equal(
            new TierMembershipConflictException().Message,
            body.RootElement.GetProperty("title").GetString());
    }

    [Fact]
    public async Task MissingTierEntitlement_ReturnsExplicitForbiddenResponse()
    {
        var http = new DefaultHttpContext();
        http.Request.Path = "/api/register";
        http.Response.Body = new MemoryStream();
        var handler = new ApiExceptionHandler(NullLogger<ApiExceptionHandler>.Instance);
        var exception = new TierMembershipRequiredException();

        Assert.True(await handler.TryHandleAsync(http, exception, CancellationToken.None));
        Assert.Equal(StatusCodes.Status403Forbidden, http.Response.StatusCode);
        http.Response.Body.Position = 0;
        using var body = await JsonDocument.ParseAsync(http.Response.Body);
        Assert.Equal(exception.Message, body.RootElement.GetProperty("title").GetString());
    }

    [Theory]
    [InlineData(403, 403)]
    [InlineData(404, 404)]
    [InlineData(429, 503)]
    [InlineData(500, 503)]
    public async Task ExistingAzureErrors_PreserveTheirStatusMapping(int upstreamStatus, int expectedStatus)
    {
        var http = new DefaultHttpContext();
        http.Request.Path = "/api/register";
        http.Response.Body = new MemoryStream();
        var handler = new ApiExceptionHandler(NullLogger<ApiExceptionHandler>.Instance);

        Assert.True(await handler.TryHandleAsync(
            http, new RequestFailedException(upstreamStatus, "Private upstream detail"), CancellationToken.None));
        Assert.Equal(expectedStatus, http.Response.StatusCode);
        http.Response.Body.Position = 0;
        using var body = await JsonDocument.ParseAsync(http.Response.Body);
        Assert.DoesNotContain("Private upstream detail", body.RootElement.GetProperty("title").GetString()!);
    }

    [Fact]
    public async Task NonApiPaths_RemainUnhandled()
    {
        var http = new DefaultHttpContext();
        http.Request.Path = "/";
        var handler = new ApiExceptionHandler(NullLogger<ApiExceptionHandler>.Instance);

        Assert.False(await handler.TryHandleAsync(
            http, new TierMembershipConflictException(), CancellationToken.None));
    }
}
