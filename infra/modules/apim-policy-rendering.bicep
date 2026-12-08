@export()
type callerPolicySources = {
  subscriptionKey: string
  jwt: string
}

var nativeCallerIdentity = '''
<set-variable name="developerOid" value="@(context.Subscription?.Id ?? "unknown")" />
<set-variable name="developerUpn" value="@(context.Subscription?.Name ?? context.Subscription?.Id ?? "unknown")" />
'''

func sectionStart(section string) string => '<!-- __BYOK_${section}_START__ -->'
func sectionEnd(section string) string => '<!-- __BYOK_${section}_END__ -->'

// Explicit source boundaries keep authentication selection independent of routing and formatting.
func replaceSection(source string, section string, replacement string) string => '${substring(source, 0, indexOf(source, sectionStart(section)))}${replacement}${substring(source, indexOf(source, sectionEnd(section)) + length(sectionEnd(section)))}'

@export()
func renderNativePolicy(source string, includeIdentity bool) string => replaceSection(source, 'AUTH', includeIdentity ? nativeCallerIdentity : '')

@export()
func renderNativeInferencePolicy(source string) string => replaceSection(replaceSection(renderNativePolicy(source, true), 'LIMITS', ''), 'THROTTLE', '')
