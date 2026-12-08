@export()
var groupMonthlyWarningThresholds = [75, 85, 95]

@export()
var groupMonthlyWarningMetricName = 'copilot_byok_group_monthly_warning'

var stateSource = trim(replace(replace(loadTextContent('../../policies/fragments/byok-group-monthly-state.xml'), '<fragment>', ''), '</fragment>', ''))
var stateXml = replace(replace(replace(stateSource, '__BYOK_GROUP_WARNING_LOW__', string(groupMonthlyWarningThresholds[0])), '__BYOK_GROUP_WARNING_MIDDLE__', string(groupMonthlyWarningThresholds[1])), '__BYOK_GROUP_WARNING_HIGH__', string(groupMonthlyWarningThresholds[2]))
var headersXml = trim(replace(replace(loadTextContent('../../policies/fragments/byok-group-monthly-headers.xml'), '<fragment>', ''), '</fragment>', ''))

@export()
var groupMonthlyWarningStatementsXml = replace(replace(replace(trim(replace(replace(loadTextContent('../../policies/fragments/byok-group-monthly-warnings.xml'), '<fragment>', ''), '</fragment>', '')), '__BYOK_GROUP_MONTHLY_STATE__', stateXml), '__BYOK_GROUP_MONTHLY_HEADERS__', headersXml), '__BYOK_GROUP_MONTHLY_WARNING_METRIC__', groupMonthlyWarningMetricName)

@export()
var groupMonthlyErrorStatementsXml = replace(replace(trim(replace(replace(loadTextContent('../../policies/fragments/byok-group-monthly-error.xml'), '<fragment>', ''), '</fragment>', '')), '__BYOK_GROUP_MONTHLY_STATE__', stateXml), '__BYOK_GROUP_MONTHLY_HEADERS__', headersXml)

var warningStatementsRaw = replace(replace(groupMonthlyWarningStatementsXml, '&quot;', '"'), '&amp;', '&')
var errorStatementsRaw = replace(replace(groupMonthlyErrorStatementsXml, '&quot;', '"'), '&amp;', '&')

@export()
func addGroupMonthlyQuotaResponses(policy string, encodedXml bool) string => replace(replace(policy, '</outbound>', '${encodedXml ? groupMonthlyWarningStatementsXml : warningStatementsRaw}\n</outbound>'), '</on-error>', '${encodedXml ? groupMonthlyErrorStatementsXml : errorStatementsRaw}\n</on-error>')
