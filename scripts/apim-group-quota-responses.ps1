#requires -Version 7.4
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1')

function Get-ApimGroupQuotaResponseStatements {
    param($Package)
    $responses = $Package.monthlyGroupQuotaResponses
    if ($responses.version -ne 1 -or ($responses.thresholds -join ',') -cne '75,85,95' -or
        $responses.metricName -cne 'copilot_byok_group_monthly_warning') {
        throw 'A freshly rendered, complete monthly quota response package is required.'
    }
    $result = @{}
    foreach ($entry in @(
        @{name='warnings';id='byok-group-monthly-warning-response'},
        @{name='error';id='byok-group-monthly-error-response'}
    )) {
        $document = Read-ManualPolicyXmlDocument ('<fragment>' + $responses.($entry.name) + '</fragment>') fragment
        $nodes = @($document.DocumentElement.ChildNodes | Where-Object { $_ -is [Xml.XmlElement] })
        if ($nodes.Count -ne 1 -or $nodes[0].LocalName -cne 'choose' -or $nodes[0].GetAttribute('id') -cne $entry.id) {
            throw 'The response package does not contain exactly one expected source handler.'
        }
        $result[$entry.name] = $nodes[0]
    }
    $result
}

function New-ApimGroupQuotaResponseTarget {
    param(
        $ServiceTarget,
        [ValidateSet('Api','Product','Caller','ServicePolicy')][string]$Kind,
        [string]$Name = ''
    )
    $service = New-ManualPolicyServiceTarget $ServiceTarget.cloudName $ServiceTarget.subscriptionId $ServiceTarget.resourceGroup $ServiceTarget.apimName
    $target = [ordered]@{}
    foreach ($key in $service.Keys) { $target[$key] = $service[$key] }
    $target['kind'] = $Kind
    $target['name'] = $Name
    $target['resource'] = 'Policy'
    $target['rootName'] = 'policies'
    $suffix = switch -CaseSensitive ($Kind) {
        'Api' {
            if ($Name -cnotin @('copilot-byok-foundry','copilot-byok-aoai')) { throw 'Select an existing, explicitly supported OpenAI API.' }
            '/apis/' + $Name + '/policies/policy'
        }
        'Product' {
            if ($Name -cnotmatch '\Abyok-group-[a-z0-9-]{1,72}\z' -and $Name -cnotin @('byok-standard','byok-power')) { throw 'Only an exact supported monthly-pool product policy can be prepared.' }
            '/products/' + $Name + '/policies/policy'
        }
        'Caller' {
            if ($Name -cnotmatch '\A[A-Za-z0-9_.-]{0,32}byok-apply-caller-limits\z') { throw 'Only the exact caller-limits fragment can be prepared.' }
            $target['resource'] = 'Fragment'
            $target['rootName'] = 'fragment'
            '/policyFragments/' + $Name
        }
        'ServicePolicy' {
            if ($Name) { throw 'The read-only service policy has no resource-name override.' }
            '/policies/policy'
        }
    }
    $target['resourceId'] = ([uri]($service.serviceUrl + $suffix)).AbsolutePath
    $url = $service.serviceUrl + $suffix + '?api-version=2024-05-01'
    if ($Kind -ceq 'Caller') { $target['fragmentUrl'] = $url }
    else { $target['policyUrl'] = $url }
    $target
}

function New-ApimGroupQuotaResponseApiPolicy {
    param([string]$Xml, $Statements)
    $document = Read-ManualPolicyXmlDocument $Xml policies
    if ($document.SelectNodes('/policies/on-error//return-response').Count) {
        throw 'The existing API exits its error policy; obtain a separate composition review.'
    }
    foreach ($entry in @(@{section='outbound';handler='warnings';id='byok-group-monthly-warning-response'}, @{section='on-error';handler='error';id='byok-group-monthly-error-response'})) {
        $sections = $document.SelectNodes('/policies/' + $entry.section)
        if ($sections.Count -ne 1) { throw 'Exactly one existing outbound and on-error section is required.' }
        $existing = @($sections[0].SelectNodes('choose[@id="' + $entry.id + '"]'))
        if ($existing.Count -gt 1) { throw 'Duplicate quota response handlers require separate composition review.' }
        if ($existing.Count -eq 1) {
            $last = @($sections[0].ChildNodes | Where-Object { $_ -is [Xml.XmlElement] })[-1]
            if (-not [object]::ReferenceEquals($last, $existing[0])) { throw 'An existing quota handler must be the final statement in its section before replacement.' }
            $null = $sections[0].RemoveChild($existing[0])
        }
        $null = $sections[0].AppendChild($document.ImportNode($Statements[$entry.handler], $true))
    }
    $document.OuterXml
}

function Get-ApimGroupQuotaResponsePriorPolicy {
    param(
        [string]$Xml,
        [ValidateSet('fragment','policies')][string]$RootName,
        [ValidateRange(0,40)][int]$MonthlyCount,
        [switch]$Handlers,
        $Statements
    )
    $document = Read-ManualPolicyXmlDocument $Xml $RootName
    if ($Handlers) {
        if ($RootName -cne 'policies') { throw 'Response handlers belong only to a full policy.' }
        foreach ($entry in @(
            @{section='outbound';handler='warnings';id='byok-group-monthly-warning-response'},
            @{section='on-error';handler='error';id='byok-group-monthly-error-response'}
        )) {
            $nodes = $document.SelectNodes('/policies/' + $entry.section + '/choose[@id="' + $entry.id + '"]')
            if ($nodes.Count -ne 1) { throw 'Each response handler must appear exactly once in its intended section.' }
            $last = @($nodes[0].ParentNode.ChildNodes | Where-Object { $_ -is [Xml.XmlElement] })[-1]
            if (-not [object]::ReferenceEquals($last, $nodes[0])) { throw 'Quota response handlers must follow all pre-existing statements.' }
            Assert-ManualPolicyXmlContent ('<fragment>' + $nodes[0].OuterXml + '</fragment>') ('<fragment>' + $Statements[$entry.handler].OuterXml + '</fragment>') fragment
            $null = $nodes[0].ParentNode.RemoveChild($nodes[0])
        }
    }
    if ($document.SelectNodes('//*[@id="byok-group-monthly-warning-response" or @id="byok-group-monthly-error-response"]').Count) {
        throw 'Unexpected or duplicated quota response handlers remain.'
    }
    $limiters = @($document.SelectNodes('//llm-token-limit[starts-with(@id, "byok-group-monthly-")]'))
    if ($limiters.Count -ne $MonthlyCount -or
        $document.SelectNodes('//llm-token-limit[@token-quota-period="Monthly"]').Count -ne $MonthlyCount) {
        throw 'Monthly limiter coverage differs from the explicitly reviewed scope.'
    }
    foreach ($name in @('byokGroupMonthlyCounterKey','byokGroupMonthlyTokenQuota','byokGroupMonthlyQuotaStartedUtc')) {
        if ($document.SelectNodes('//set-variable[@name="' + $name + '"]').Count -ne $MonthlyCount) {
            throw 'Trusted monthly metadata must occur exactly once per limiter.'
        }
    }
    foreach ($limiter in $limiters) {
        $quota = $limiter.GetAttribute('token-quota')
        if ($quota -cnotmatch '\A[1-9][0-9]{0,9}\z' -or [long]$quota -gt [int]::MaxValue -or
            $limiter.GetAttribute('retry-after-variable-name') -cne 'byokGroupMonthlyRetryAfter' -or
            $limiter.GetAttribute('remaining-quota-tokens-variable-name') -cne 'byokGroupMonthlyTokensRemaining') {
            throw 'Monthly response metadata must use the existing numeric quota and expected APIM output variables.'
        }
        $counterExpression = $limiter.GetAttribute('counter-key')
        $usesCounterMetadata = $counterExpression -ceq '@((string)context.Variables["byokGroupMonthlyCounterKey"])'
        if ($usesCounterMetadata) {
            $counterSetters = @($limiter.SelectNodes('preceding-sibling::set-variable[@name="byokGroupMonthlyCounterKey"]'))
            if ($counterSetters.Count -ne 1 -or $counterSetters[0].GetAttribute('value') -cnotmatch
                '\A@\(System\.Text\.Encoding\.UTF8\.GetString\(Convert\.FromBase64String\("[A-Za-z0-9+/=]{1,256}"\)\)\)\z') {
                throw 'A compact monthly limiter requires exactly one preceding canonical counter setter.'
            }
            $counterExpression = $counterSetters[0].GetAttribute('value')
        }
        $values = @{
            byokGroupMonthlyCounterKey = $counterExpression
            byokGroupMonthlyTokenQuota = '@(' + $quota + ')'
            byokGroupMonthlyQuotaStartedUtc = '@(DateTime.UtcNow)'
        }
        foreach ($name in @('byokGroupMonthlyQuotaStartedUtc','byokGroupMonthlyTokenQuota','byokGroupMonthlyCounterKey')) {
            $previous = $limiter.PreviousSibling
            while ($null -ne $previous -and $previous.NodeType -eq [Xml.XmlNodeType]::Whitespace) { $previous = $previous.PreviousSibling }
            if ($previous -isnot [Xml.XmlElement] -or $previous.LocalName -cne 'set-variable' -or
                $previous.GetAttribute('name') -cne $name -or $previous.GetAttribute('value') -cne $values[$name] -or
                $previous.Attributes.Count -ne 2 -or $previous.HasChildNodes) {
                throw 'Monthly setters must immediately precede their limiter and match its actual counter and allowance.'
            }
            $null = $previous.ParentNode.RemoveChild($previous)
        }
        foreach ($attribute in @('id','retry-after-variable-name','remaining-quota-tokens-variable-name')) {
            $limiter.RemoveAttribute($attribute)
        }
        if ($usesCounterMetadata) { $limiter.SetAttribute('counter-key', $counterExpression) }
    }
    $document.OuterXml
}

function Assert-ApimGroupQuotaResponseUpgrade {
    param(
        [string]$Before, [string]$After,
        [ValidateSet('fragment','policies')][string]$RootName,
        [ValidateRange(0,40)][int]$MonthlyCount,
        [switch]$Handlers,
        $Statements
    )
    $prior = Get-ApimGroupQuotaResponsePriorPolicy -Xml $After -RootName $RootName -MonthlyCount $MonthlyCount -Handlers:$Handlers -Statements $Statements
    $beforeDocument = Read-ManualPolicyXmlDocument $Before $RootName
    $existingHandlers = $beforeDocument.SelectNodes('//*[@id="byok-group-monthly-warning-response" or @id="byok-group-monthly-error-response"]').Count
    if ($existingHandlers) {
        if (-not $Handlers -or $existingHandlers -ne 2) { throw 'Existing response replacement requires both expected handlers in a response-bearing policy.' }
        foreach ($entry in @(
            @{section='outbound';id='byok-group-monthly-warning-response'},
            @{section='on-error';id='byok-group-monthly-error-response'}
        )) {
            $nodes = $beforeDocument.SelectNodes('/policies/' + $entry.section + '/choose[@id="' + $entry.id + '"]')
            if ($nodes.Count -ne 1) { throw 'Existing response replacement requires exactly one handler in each intended section.' }
            $last = @($nodes[0].ParentNode.ChildNodes | Where-Object { $_ -is [Xml.XmlElement] })[-1]
            if (-not [object]::ReferenceEquals($last, $nodes[0])) { throw 'Existing response handlers must be final statements before replacement.' }
            $null = $nodes[0].ParentNode.RemoveChild($nodes[0])
        }
    }
    $beforeLimiters = $beforeDocument.SelectNodes('//llm-token-limit[starts-with(@id, "byok-group-monthly-")]').Count
    if ($beforeLimiters -eq $MonthlyCount -and $MonthlyCount -gt 0) {
        $Before = Get-ApimGroupQuotaResponsePriorPolicy -Xml $beforeDocument.OuterXml -RootName $RootName `
            -MonthlyCount $MonthlyCount -Statements $Statements
    } elseif ($beforeLimiters -ne 0) {
        throw 'Existing monthly limiter coverage differs from the explicitly reviewed replacement scope.'
    } else { $Before = $beforeDocument.OuterXml }
    Assert-ManualPolicyXmlContent $prior $Before $RootName
}
