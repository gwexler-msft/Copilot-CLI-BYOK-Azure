# Okta administrator setup for the BYOK gateway

This procedure configures direct Okta user access tokens for the GitHub Copilot CLI BYOK gateway.
It is for the Okta administrator. Gateway deployment and client installation are separate steps.

Direct Okta authentication is opt-in and must first be accepted in an isolated development
environment. Do not enable it in a pilot or production environment merely because this setup is
complete.

## Security boundary

- Use a **custom authorization server**, not the Okta org authorization server.
- Use a **Native Application** with authorization code plus PKCE. It is a public client and must
  not have or distribute a client secret.
- Issue delegated user tokens only. Client credentials and service-account tokens are outside this
  contract.
- Never send passwords, access tokens, refresh tokens, client secrets, private keys, or session
  cookies to the gateway team.
- Prefer a dedicated authorization server. Changing the default `sub` claim on a shared server can
  change identity semantics for every application using that server and requires a separate impact
  review.

## Values to choose before starting

| Value | Required contract |
|---|---|
| Okta domain | Organization's HTTPS Okta domain |
| Authorization server | Dedicated custom authorization server |
| API audience | One stable value identifying only this gateway API |
| API scope | Exactly `cli.invoke` |
| Application type | Native/public OIDC application |
| Redirect URI | Exactly `http://127.0.0.1:8765/callback` |
| Test identity | Assigned interactive user whose immutable Okta user ID is available |

The audience must be a single string. It must not equal the application's client ID.

## 1. Verify API Access Management

1. Open the Okta Admin Console.
2. Go to **Security > API**.
3. Confirm that the **Authorization Servers** tab is available.
4. Confirm that API Access Management is licensed for the target environment.

Stop if custom authorization servers are unavailable.

## 2. Create or verify the custom authorization server

1. Go to **Security > API > Authorization Servers**.
2. Prefer **Add Authorization Server** for a gateway-dedicated server. If an existing server must
   be used, inventory its current clients and review the `sub` change in step 4 with their owners.
3. Set:
   - **Name:** an organization-approved gateway name.
   - **Audience:** the API audience selected above.
   - **Description:** identify the Copilot CLI BYOK gateway and its environment.
4. Save the server.
5. Record its authorization server ID and issuer. The issuer must have this exact form, with no
   trailing slash:

   `https://<OKTA_DOMAIN>/oauth2/<AUTHORIZATION_SERVER_ID>`

6. Under the server's **Settings**, keep automatic signing-key rotation unless organizational
   policy explicitly requires manual rotation.

## 3. Add the gateway scope

1. Open the authorization server's **Scopes** tab.
2. Select **Add Scope**.
3. Set **Name** to `cli.invoke`.
4. Add an operator-friendly display phrase and description.
5. Enable **Include in public metadata** so the gateway team can verify discovery.
6. Apply the organization's user-consent policy. Do not set the scope as a default merely to avoid
   requesting it; the client explicitly requests it.
7. Save.

After saving, `cli.invoke` must appear in the authorization server's supported scopes metadata.

## 4. Configure immutable user identity

The required access-token identity/client claims and optional Entra enrichment are:

| Claim | Required value |
|---|---|
| `sub` | Immutable Okta internal user ID |
| `uid` | The same immutable Okta internal user ID |
| `cid` | Native application's client ID |
| `scp` | An array containing `cli.invoke` |
| `entra_oid` | The user's immutable Microsoft Entra object ID, when mapped |

Okta supplies `uid`, `cid`, and `scp` as reserved access-token claims for a user-bound authorization
code flow. Do not try to recreate these as custom claims.

1. Open the authorization server's **Claims** tab.
2. Locate and edit the default access-token `sub` claim.
3. Set its Okta Expression Language value to:

   `user.getInternalProperty("id")`

4. Ensure the claim is included in access tokens and save it.
5. If the authorization server is shared, stop and complete the impact review before saving this
   change. A dedicated server avoids changing another application's subject identifier.
6. Optional identity enrichment: add a custom string attribute named `entra_oid` to the Okta user
   profile. Populate it from the
   authoritative Entra provisioning/profile source. For the bounded pilot only, an administrator
   may enter the verified value directly. It must be the user's immutable Entra **object ID** GUID,
   not an email address, UPN, tenant ID, application ID, or group ID.
7. If this enrichment is used, require a value for assigned gateway users and restrict profile write
   access to the
   approved provisioning process or identity administrators. Do not permit user self-service edits.
8. If this enrichment is used, add an authorization-server access-token claim:
   - **Name:** `entra_oid`
   - **Value type:** Expression
   - **Value:** `user.entra_oid`
   - **Include in token type:** Access Token
   - **Include:** only when `cli.invoke` is requested, if the UI supports scope-based inclusion;
     otherwise include it for this dedicated authorization server.
9. Use **Token Preview** with the intended user, native client, authorization-code grant, and
   `openid offline_access cli.invoke` scopes.
10. Confirm that `sub` and `uid` are both present, nonempty, and exactly equal to the user's Okta
    internal ID. If `entra_oid` is emitted, confirm it is one nonempty canonical GUID matching that
    user's Entra object ID.

`entra_oid` is informational in the current gateway. Emitting a signed identifier does not prove
current Entra group membership, and the gateway must not authorize access from this claim alone.
Any future Entra-group authorization requires a separately reviewed design for authoritative
mapping, tenant binding, Microsoft Graph permissions and server-side membership checks, including
nested groups, caching, revocation, failure behavior and audit evidence.

Do not send the previewed token to the gateway team. Provide only the non-secret claim checklist,
the test user's internal Okta ID, and, if emitted, confirmation that `entra_oid` matched the
authoritative Entra object ID.

### Optional: configure gateway tier entitlements

Okta-backed tiers use the signed access-token `byok_tier` claim, not `entra_oid` or an Entra group
lookup. Complete this section before the gateway team enables Okta tier enforcement. Tiering is
disabled by default and is enabled independently of Entra tiers and native subscription-key products.

## 5. Create or verify the native OIDC application

1. Go to **Applications and Resources > Applications**.
2. Select **Create App Integration**.
3. Choose **OIDC - OpenID Connect**.
4. Choose **Native Application** and continue.
5. Give the application an organization-approved gateway name.
6. Enable these grant types:
   - **Authorization Code**
   - **Refresh Token**
7. Set the sign-in redirect URI to exactly:

   `http://127.0.0.1:8765/callback`

8. Remove unused redirect URIs unless another approved client requires them.
9. Configure controlled assignment to the approved test users or groups.
10. Save and record the generated client ID.
11. Confirm the client uses PKCE with `S256` and token endpoint authentication method `none`.
12. Confirm there is no client secret and that implicit, password, client-credentials, device-code,
    and CIBA grants are not enabled for this application.

The authorization request and code exchange must both use the registered redirect URI exactly.

## 6. Assign test users

1. Open the application's **Assignments** tab.
2. Assign only the approved test users or an approved test group.
3. Confirm each test user can satisfy the application's sign-on policy.
4. Record any network-location, device, MFA, or session restrictions that affect interactive login.
5. Do not weaken those controls for testing. The client test must run from an approved environment.

## 7. Create the access policy and rule

1. Return to **Security > API > Authorization Servers** and open the gateway server.
2. Open **Access Policies** and select **Add Policy**.
3. Apply the policy only to the gateway native client when the UI permits client selection.
4. Add a rule that permits:
   - Authorization code requests from users assigned to the application.
   - The requested scopes `openid`, `offline_access`, and `cli.invoke`.
   - Refresh-token issuance for this native client.
5. Do not permit client-credentials or password grants through this rule.
6. Choose an access-token lifetime allowed by organizational policy. Record the value for the
   expiry-renewal acceptance test.
7. Choose approved absolute and idle refresh-token lifetimes. Record both values.
8. Place the rule above broader rules that could match first. Okta evaluates policies and rules in
   priority order.
9. Save.

An unmatched request must fail; do not add a catch-all rule solely to make the test pass.

## 8. Enable refresh-token rotation

1. Open the native application's **General** settings.
2. Locate its refresh-token behavior.
3. Select **Rotate token after every use**.
4. Set the organization's approved grace period for network retries and record it. Okta permits a
   bounded grace period; avoid increasing it merely for testing.
5. Confirm refresh-token reuse detection remains enabled.

The client serializes refresh operations and persists tokens only in an OS-backed encrypted cache.

## 9. Verify discovery and signing

Verify these exact endpoints without authenticating:

| Purpose | URL |
|---|---|
| OIDC discovery used by the gateway and client | `<ISSUER>/.well-known/openid-configuration` |
| OAuth metadata, informational | `https://<OKTA_DOMAIN>/.well-known/oauth-authorization-server/oauth2/<AUTHORIZATION_SERVER_ID>` |
| Authorization | `<ISSUER>/v1/authorize` |
| Token | `<ISSUER>/v1/token` |
| JWKS | `<ISSUER>/v1/keys` |
| Revocation | `<ISSUER>/v1/revoke` |

Confirm that OIDC discovery reports the exact issuer and endpoint URLs above, advertises PKCE
`S256`, and includes `cli.invoke` in `scopes_supported`. Confirm JWKS publishes the current signing
key. Access tokens must use `alg: RS256`; clients resolve keys through JWKS and must not pin a
public-key value.

## 10. Perform Okta-side acceptance

From a workstation satisfying the application's sign-on policy:

1. Use **Token Preview** to verify the claim contract without sharing the token.
2. Complete a real authorization-code-plus-PKCE sign-in requesting
   `openid offline_access cli.invoke`.
3. Decode the access token locally and verify:
   - `alg` is `RS256`.
   - `iss` exactly equals the recorded issuer.
   - `aud` is one string exactly equal to the recorded gateway audience.
   - `cid` exactly equals the native client ID.
   - `scp` is an array containing `cli.invoke`.
   - `sub` and `uid` exactly equal the immutable Okta user ID.
   - `entra_oid` is one canonical GUID matching the user's authoritative Entra object ID.
   - `exp` is present and reflects the configured access-token lifetime.
4. Use the refresh token once and confirm a new valid access token and rotated refresh token are
   returned.
5. Repeat refresh from the intended client network. If interactive login requires a corporate
   network, separately establish whether refresh is subject to the same restriction.
6. Revoke the current refresh token and confirm subsequent refresh returns `invalid_grant`.
7. Review the Okta System Log for the login, token, refresh, rotation, and revocation events.

Do not email, paste, upload, or attach any token as evidence.

## 11. Return this non-secret worksheet

Return the following values to the gateway team through the approved channel:

```json
{
  "issuer": "https://<OKTA_DOMAIN>/oauth2/<AUTHORIZATION_SERVER_ID>",
  "openIdConfigUrl": "https://<OKTA_DOMAIN>/oauth2/<AUTHORIZATION_SERVER_ID>/.well-known/openid-configuration",
  "clientId": "<OKTA_PUBLIC_CLIENT_ID>",
  "audience": "<GATEWAY_API_AUDIENCE>",
  "requiredScope": "cli.invoke",
  "subject": "<TEST_USER_IMMUTABLE_OKTA_ID>",
  "redirectUri": "http://127.0.0.1:8765/callback"
}
```

Also provide confirmation—not secrets or tokens—of:

- Native/public application type and no client secret.
- Authorization code, PKCE `S256`, refresh token, and rotation settings.
- Application assignment and applicable sign-on/network restrictions.
- Access-token, refresh-token, idle, and rotation-grace lifetimes.
- RS256, exact claim-contract, live refresh, revocation, and System Log checks.
- If emitted, `entra_oid` is administrator/provisioning-managed and matched the authoritative Entra
  object ID.
- If tiering is requested, the `byok_tier` claim contains the approved, case-sensitive entitlement
  and the user belongs to exactly one mapped tier group.
- Automatic signing-key rotation mode and an operational contact for a controlled rotation test.

The worksheet's subject is the test user's identity, not a value to copy to every workstation.
For additional users, distribute a configuration with an empty subject and the
[one-script starter](../scripts/okta/README.md#one-script-startup-and-user-enrollment).
After dependency setup, it derives their UID from a verified sign-in and updates only their
local `subject`; no administrator API token is required. A previously pinned configuration
requires an explicit starter `-Enroll` to rebind it. Ordinary login and refresh remain pinned.

## 12. Change and rollback expectations

- Keep the application and authorization server disabled from production use until the gateway
  team completes live development acceptance.
- Do not rotate identifiers or change audience, subject mapping, scope, redirect URI, assignments,
  policies, or lifetimes during gateway testing without coordination.
- To stop new sessions, unassign or disable the application according to the incident procedure.
- Revoke active refresh grants as required. Already-issued access tokens can remain valid until
  expiry.
- Reverting the `sub` mapping on a shared authorization server is a breaking identity change and
  requires the same impact review as enabling it.

## Official Okta references

- [Authorization servers](https://developer.okta.com/docs/concepts/auth-servers/)
- [Create a custom authorization server, scopes, claims, policies, and rules](https://developer.okta.com/docs/guides/customize-authz-server/main/)
- [Authorization Code with PKCE](https://developer.okta.com/docs/guides/implement-grant-type/authcodepkce/main/)
- [Refresh tokens and rotation](https://developer.okta.com/docs/guides/refresh-tokens/main/)
- [OAuth 2.0 and OIDC claims](https://developer.okta.com/docs/api/openapi/okta-oauth/guides/overview/)
- [Okta Expression Language](https://developer.okta.com/docs/reference/okta-expression-language/)
- [Signing-key rotation](https://developer.okta.com/docs/concepts/key-rotation/)
- [Validate access tokens](https://developer.okta.com/docs/guides/validate-access-tokens/main/)
