@export()
var groupMonthlyTokenSizing = loadJsonContent('../apim-monthly-token-sizing.example.json')

var groupMonthlyTokenQuotaComment = join([
  '<!-- Pool __BYOK_GROUP_NAME__; ref ${groupMonthlyTokenSizing.referenceId} (USD/M; not EA or a USD cap).'
  'Seed: ${groupMonthlyTokenSizing.assumptions.baselineDevelopers} devs x USD${groupMonthlyTokenSizing.assumptions.usdPerDeveloperPerMonth} = USD${groupMonthlyTokenSizing.calculation.baselineGroupBudgetUsd}/mo.'
  '${groupMonthlyTokenSizing.assumptions.inputPercentOfTotalTokens}% input@${groupMonthlyTokenSizing.quote.meters.uncachedInput.usdPerMillion} + ${groupMonthlyTokenSizing.assumptions.outputPercentOfTotalTokens}% output@${groupMonthlyTokenSizing.quote.meters.output.usdPerMillion} = USD${groupMonthlyTokenSizing.calculation.blendedUsdPerMillion}/M; cached@${groupMonthlyTokenSizing.quote.meters.cachedInput.usdPerMillion}, assumed ${groupMonthlyTokenSizing.assumptions.cachedPercentOfInputTokens}% of input.'
  '${groupMonthlyTokenSizing.calculation.baselineGroupBudgetUsd}/${groupMonthlyTokenSizing.calculation.blendedUsdPerMillion} x1M = ${groupMonthlyTokenSizing.calculation.theoreticalBaselineMillionsDisplay}M; seed ${groupMonthlyTokenSizing.calculation.baselineGroupTokenQuota} (~USD${groupMonthlyTokenSizing.calculation.baselineEstimatedGroupCostUsd}).'
  'Resize at same assumptions: N>0 devs x${groupMonthlyTokenSizing.calculation.conservativeTokensPerDeveloper} shared tokens/mo; headcount is manual.'
  'Edit monthlyGroupTokenQuota in catalog; deploy native+JWT together.'
  '-->'
], '\n')

var groupMonthlyCounterExpression = '@(System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(&quot;__BYOK_GROUP_COUNTER_KEY__&quot;)))'

@export()
var groupMonthlyCallerSizingComment = replace(groupMonthlyTokenQuotaComment, 'Pool __BYOK_GROUP_NAME__;', 'Shared group monthly sizing;')

@export()
var groupMonthlyTokenQuotaTemplate = join([
  groupMonthlyTokenQuotaComment
  '<set-variable name="byokGroupMonthlyCounterKey" value="${groupMonthlyCounterExpression}" />'
  '<set-variable name="byokGroupMonthlyTokenQuota" value="@(__BYOK_GROUP_TOKEN_QUOTA__)" />'
  '<set-variable name="byokGroupMonthlyQuotaStartedUtc" value="@(DateTime.UtcNow)" />'
  '<llm-token-limit id="byok-group-monthly-__BYOK_GROUP_NAME__" counter-key="${groupMonthlyCounterExpression}" token-quota="__BYOK_GROUP_TOKEN_QUOTA__" token-quota-period="Monthly" estimate-prompt-tokens="true" retry-after-variable-name="byokGroupMonthlyRetryAfter" remaining-quota-tokens-variable-name="byokGroupMonthlyTokensRemaining" remaining-quota-tokens-header-name="x-byok-group-monthly-tokens-remaining" />'
], '\n')

@export()
var groupMonthlyCallerTokenQuotaTemplate = replace(replace(groupMonthlyTokenQuotaTemplate, groupMonthlyTokenQuotaComment, '<!-- Pool __BYOK_GROUP_NAME__; ref ${groupMonthlyTokenSizing.referenceId}. -->'), 'counter-key="${groupMonthlyCounterExpression}"', 'counter-key="@((string)context.Variables[&quot;byokGroupMonthlyCounterKey&quot;])"')

@export()
func groupCommentLabel(groupName string) string => contains(groupName, '--') || contains(replace(uriComponent(groupName), '%3A', ':'), '%') ? 'base64:${base64(groupName)}' : groupName

@export()
func monthlyGroupCommentLabel(groupName string) string => groupCommentLabel(toLower(groupName))

@export()
@description('Returns entity-encoded policy XML; deploy using the xml content format, not rawxml.')
func renderGroupMonthlyTokenQuota(groupName string, monthlyTokens int) string => renderMonthlyTokenQuotaTemplate(groupMonthlyTokenQuotaTemplate, groupName, monthlyTokens)

@export()
@description('Uses the shared caller sizing comment and the immediately preceding canonical counter setter.')
func renderCallerGroupMonthlyTokenQuota(groupName string, monthlyTokens int) string => renderMonthlyTokenQuotaTemplate(groupMonthlyCallerTokenQuotaTemplate, groupName, monthlyTokens)

func renderMonthlyTokenQuotaTemplate(template string, groupName string, monthlyTokens int) string => replace(replace(replace(template, '__BYOK_GROUP_NAME__', monthlyGroupCommentLabel(groupName)), '__BYOK_GROUP_COUNTER_KEY__', base64('byok:group-monthly-tokens:${toLower(groupName)}')), '__BYOK_GROUP_TOKEN_QUOTA__', string(monthlyTokens))
