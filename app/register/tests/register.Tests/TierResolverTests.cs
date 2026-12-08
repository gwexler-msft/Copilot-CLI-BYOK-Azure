using Byok.Register.Services;
using Microsoft.Extensions.Options;
using Xunit;

namespace Byok.Register.Tests;

public class TierResolverTests
{
    private const string PowerGroup = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
    private const string AdminGroup = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";

    private static TierResolver Resolver() => new(Options.Create(new ByokOptions
    {
        AdminGroupId = AdminGroup,
        TierMap = [new TierMapping { GroupId = PowerGroup, ProductId = "byok-power" }],
    }));

    [Theory]
    [InlineData(null)]
    [InlineData("cccccccc-cccc-cccc-cccc-cccccccccccc")]
    [InlineData(AdminGroup)]
    public void ResolveProductId_UsesStandardWithoutPowerMembership(string? groupId)
    {
        IReadOnlyList<string> groups = groupId is null ? [] : [groupId];
        Assert.Equal("byok-standard", Resolver().ResolveProductId(groups));
    }

    [Fact]
    public void ResolveProductId_ExplicitModeRequiresMappedEntitlement()
    {
        var resolver = new TierResolver(Options.Create(new ByokOptions
        {
            RequireExplicitProductEntitlement = true,
            TierMap = [new TierMapping { GroupId = PowerGroup, ProductId = "byok-power" }],
        }));

        Assert.Throws<TierMembershipRequiredException>(() => resolver.ResolveProductId([AdminGroup]));
        Assert.Equal("byok-power", resolver.ResolveProductId([PowerGroup]));
    }

    [Theory]
    [InlineData(PowerGroup)]
    [InlineData("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")]
    public void ResolveProductId_PowerMembershipOverridesStandard(string groupId)
    {
        Assert.Equal("byok-power", Resolver().ResolveProductId([groupId]));
    }

    [Fact]
    public void AdminAndProductEntitlementsAreIndependent()
    {
        var resolver = Resolver();
        Assert.True(resolver.IsAdmin([AdminGroup]));
        Assert.Equal("byok-standard", resolver.ResolveProductId([AdminGroup]));
        Assert.False(resolver.IsAdmin([PowerGroup]));
        Assert.Equal("byok-power", resolver.ResolveProductId([PowerGroup]));
    }

    [Fact]
    public void AdditionalMappings_SelectEachIndependentGroupProduct()
    {
        var mappings = Enumerable.Range(1, 38)
            .Select(index => new TierMapping
            {
                GroupId = $"00000000-0000-4000-8000-{index:D12}",
                ProductId = $"byok-group-fixture-{index}",
            })
            .ToList();
        var resolver = new TierResolver(Options.Create(new ByokOptions
        {
            TierMap = [new TierMapping { GroupId = PowerGroup, ProductId = "byok-power" }, .. mappings],
        }));

        foreach (var mapping in mappings)
        {
            Assert.Equal(mapping.ProductId, resolver.ResolveProductId([mapping.GroupId]));
        }

        Assert.Equal("byok-power", resolver.ResolveProductId([PowerGroup]));
        Assert.Equal("byok-standard", resolver.ResolveProductId([]));
    }

    [Theory]
    [InlineData("byok-group-one-std", "byok-group-one-pw")]
    [InlineData("byok-group-one-std", "byok-group-two-std")]
    [InlineData("byok-power", "byok-group-one-pw")]
    public void ConflictingMemberships_RejectRegardlessOfMappingOrder(string firstProduct, string secondProduct)
    {
        var first = new TierMapping { GroupId = PowerGroup, ProductId = firstProduct };
        var second = new TierMapping { GroupId = AdminGroup, ProductId = secondProduct };
        foreach (var mappings in new[] { new List<TierMapping> { first, second }, [second, first] })
        {
            var resolver = new TierResolver(Options.Create(new ByokOptions { TierMap = mappings }));
            Assert.Throws<TierMembershipConflictException>(
                () => resolver.ResolveProductId([PowerGroup, AdminGroup]));
        }
    }

    [Fact]
    public void MultipleMembershipsForTheSameProduct_DoNotStackOrConflict()
    {
        var resolver = new TierResolver(Options.Create(new ByokOptions
        {
            TierMap =
            [
                new TierMapping { GroupId = PowerGroup, ProductId = "byok-group-one-std" },
                new TierMapping { GroupId = AdminGroup, ProductId = "byok-group-one-std" },
            ],
        }));

        Assert.Equal("byok-group-one-std", resolver.ResolveProductId([PowerGroup, AdminGroup]));
    }

    [Fact]
    public void UnconfiguredMappingsAndUnrelatedGroups_PreserveTheFallback()
    {
        var resolver = new TierResolver(Options.Create(new ByokOptions
        {
            TierMap =
            [
                new TierMapping { GroupId = "", ProductId = "byok-power" },
                new TierMapping { GroupId = PowerGroup, ProductId = "byok-group-one-std" },
            ],
        }));

        Assert.Equal("byok-standard", resolver.ResolveProductId([AdminGroup]));
        Assert.Equal("byok-group-one-std", resolver.ResolveProductId([PowerGroup, AdminGroup]));
    }
}
