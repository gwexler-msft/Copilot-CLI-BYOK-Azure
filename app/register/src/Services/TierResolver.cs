using Microsoft.Extensions.Options;

namespace Byok.Register.Services;

/// <summary>
/// Maps the caller's Entra group object IDs to a BYOK APIM product/tier. A deployment can opt
/// into explicit entitlement-only registration; otherwise it retains the least-privileged
/// default product for compatibility.
/// </summary>
public sealed class TierResolver
{
    private readonly ByokOptions _options;

    public TierResolver(IOptions<ByokOptions> options) => _options = options.Value;

    /// <summary>One distinct matching product wins; conflicting products reject registration.</summary>
    public string ResolveProductId(IReadOnlyList<string> groupIds)
    {
        string? productId = null;
        foreach (var mapping in _options.TierMap)
        {
            if (string.IsNullOrWhiteSpace(mapping.GroupId) || string.IsNullOrWhiteSpace(mapping.ProductId))
            {
                continue;
            }

            if (groupIds.Contains(mapping.GroupId, StringComparer.OrdinalIgnoreCase))
            {
                if (productId is not null
                    && !string.Equals(productId, mapping.ProductId, StringComparison.OrdinalIgnoreCase))
                {
                    throw new TierMembershipConflictException();
                }

                productId ??= mapping.ProductId;
            }
        }

        if (productId is not null)
        {
            return productId;
        }

        if (_options.RequireExplicitProductEntitlement)
        {
            throw new TierMembershipRequiredException();
        }

        return _options.DefaultProductId;
    }

    public bool RequiresExplicitEntitlement => _options.RequireExplicitProductEntitlement;

    /// <summary>True when an AdminGroupId is configured and the caller is a member.</summary>
    public bool IsAdmin(IReadOnlyList<string> groupIds) =>
        !string.IsNullOrWhiteSpace(_options.AdminGroupId)
        && groupIds.Contains(_options.AdminGroupId, StringComparer.OrdinalIgnoreCase);
}

public sealed class TierMembershipRequiredException : Exception
{
    public TierMembershipRequiredException()
        : base("You are signed in but do not have an assigned BYOK product-group entitlement. Contact an administrator; no key was created.")
    {
    }
}

public sealed class TierMembershipConflictException : Exception
{
    public TierMembershipConflictException()
        : base("Your group memberships map to multiple BYOK products. Contact an administrator to resolve the conflict.")
    {
    }
}
