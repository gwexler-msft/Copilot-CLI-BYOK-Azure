@export()
var usageTierStatementXml = trim(replace(replace(loadTextContent('../../policies/fragments/byok-observe-token-tier.xml'), '<fragment>', ''), '</fragment>', ''))

// Raw policy templates and encoded ARM exports need different expression escaping.
var usageTierStatementRaw = replace(replace(usageTierStatementXml, '&quot;', '"'), '&amp;', '&')
var tokenMetricOpening = '<llm-emit-token-metric namespace="copilot.byok">'

@export()
func addGroupUsageTelemetry(policy string, encodedXml bool) string => replace(policy, tokenMetricOpening, '${encodedXml ? usageTierStatementXml : usageTierStatementRaw}\n${tokenMetricOpening}\n      <dimension name="tier" value="@((string)context.Variables[${encodedXml ? '&quot;' : '"'}byokUsageTier${encodedXml ? '&quot;' : '"'}])" />')
