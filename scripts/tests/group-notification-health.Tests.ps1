#requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'notification-health-fixture-helpers.ps1')
$query=New-ApimNotificationHealthFixtureQuery
if($query -notmatch 'datetime_local_to_utc' -or $query -notmatch 'print ScopeAlias=' -or $query -notmatch 'NoTerminalEvent' -or
    $query -notmatch 'join kind=inner VerifiedExecutions on NativeExecution' -or
    $query -match '(?m)^\s*ContainerApp(?:Console|System)Logs_CL\s*;' -or $query -match '__[A-Z_]+__'){
    throw 'Synthetic query must run the real job-health expression, without live data or unresolved inputs.'
}
$fixture=(Get-ApimNotificationHealthFixtureInputs).fixtures
$console=[regex]::Matches($query,'(?m)^let ConsoleEvents = datatable\([^\r\n]*\)\[(?<values>[^\r\n]*)\];\r?$')
$system=[regex]::Matches($query,'(?m)^let SystemEvents = datatable\([^\r\n]*\)\[(?<values>[^\r\n]*)\];\r?$')
if($console.Count -ne $fixture.cases.Count -or $system.Count -ne $fixture.cases.Count){
    throw 'Every synthetic case must retain both typed console and system sources.'
}
for($index=0;$index -lt $console.Count;$index++){
    $values=[regex]::Replace($console[$index].Groups['values'].Value,'datetime\(([^)]+)\)','"$1"')
    $cells=ConvertFrom-Json -InputObject ('['+$values+']') -NoEnumerate -DateKind String -ErrorAction Stop
    $case=$fixture.cases[$index]
    if($cells.Count -ne 7*$case.events.Count){throw 'Each console row must have exactly seven comma-delimited values.'}
    for($row=0;$row -lt $case.events.Count;$row++){
        $event=$case.events[$row];$offset=7*$row
        $resource=if($event.ContainsKey('resourceId')){$event.resourceId}else{$fixture.managedEnvironmentResourceId}
        $stream=if($event.ContainsKey('stream')){$event.stream}else{'stdout'}
        $container=if($event.ContainsKey('containerName')){$event.containerName}else{'notification'}
        $image=if($event.ContainsKey('image')){$event.image}else{$fixture.jobImage}
        $replica=if($event.ContainsKey('replicaName')){$event.replicaName}else{$fixture.jobResourceId.Split('/')[-1]+'-fixture-execution-replica'}
        if((ConvertTo-ApimUsageUtc $cells[$offset]) -ne (ConvertTo-ApimUsageUtc $event.timeUtc) -or
            $cells[$offset+1] -cne $resource -or $cells[$offset+2] -cne $replica -or
            $cells[$offset+3] -cne $container -or $cells[$offset+4] -cne $image -or $cells[$offset+5] -cne $stream){
            throw 'Synthetic console rows must preserve the exact native resource/replica/container/image/stream bindings.'
        }
        $tracked=ConvertFrom-Json -InputObject $cells[$offset+6] -AsHashtable -DateKind String -ErrorAction Stop
        if($tracked.scopeAlias -cne $fixture.scopeAlias -or $tracked.outcome -cne $event.outcome -or
            $tracked.kind -cne 'group-report-health' -or
            $tracked.schemaVersion -ne $(if($event.ContainsKey('schemaVersion')){$event.schemaVersion}else{2})){
            throw 'Synthetic console rows must preserve the event envelope, scope and outcome.'
        }
    }
    $values=[regex]::Replace($system[$index].Groups['values'].Value,'datetime\(([^)]+)\)','"$1"')
    $cells=ConvertFrom-Json -InputObject ('['+$values+']') -NoEnumerate -DateKind String -ErrorAction Stop
    $proof=@($case.events | Where-Object {-not $_.noSystemProof})
    if($cells.Count -ne 4*$proof.Count){throw 'Each platform system row must retain exactly four metadata values.'}
    for($row=0;$row -lt $proof.Count;$row++){
        $event=$proof[$row];$offset=4*$row
        $resource=if($event.ContainsKey('systemResourceId')){$event.systemResourceId}else{$fixture.managedEnvironmentResourceId}
        $job=if($event.ContainsKey('systemJobName')){$event.systemJobName}else{$fixture.jobResourceId.Split('/')[-1]}
        $execution=if($event.ContainsKey('systemExecutionName')){$event.systemExecutionName}else{$fixture.jobResourceId.Split('/')[-1]+'-fixture-execution'}
        if((ConvertTo-ApimUsageUtc $cells[$offset]) -ne (ConvertTo-ApimUsageUtc $event.timeUtc) -or
            $cells[$offset+1] -cne $resource -or $cells[$offset+2] -cne $job -or $cells[$offset+3] -cne $execution){
            throw 'Synthetic system rows must preserve the exact authoritative job/execution correlation.'
        }
    }
}
$metadata=@{tables=@(foreach($contract in (Get-ApimNotificationJobLogColumnContract).GetEnumerator()){
    @{name=$contract.Key;columns=@($contract.Value.GetEnumerator() | ForEach-Object {@{name=$_.Key;type=$_.Value}})}
})}
Assert-ApimNotificationJobLogMetadata $metadata
$metadata.tables[1].columns=@($metadata.tables[1].columns | Where-Object name -CNE 'ExecutionName_s')
$rejected=$false;try{Assert-ApimNotificationJobLogMetadata $metadata}catch{$rejected=$true}
if(-not $rejected){throw 'Job-log validation must reject missing authoritative execution metadata.'}
$result=@{tables=@(@{
    columns=@(@{name='FixtureName';type='string'},@{name='ActualRows';type='long'},@{name='Reasons';type='dynamic'},@{name='BusinessDates';type='dynamic'},@{name='Deadlines';type='dynamic'})
    rows=@(foreach($case in $fixture.cases){
        ,@($case.name,$case.expectedRows,
            (ConvertTo-Json -InputObject @($(if($case.expectedRows){$case.expectedReason})) -Compress),
            (ConvertTo-Json -InputObject @($(if($case.expectedRows){([DateTimeOffset]$case.expectedDeadlineUtc).ToString('yyyy-MM-dd')})) -Compress),
            (ConvertTo-Json -InputObject @($(if($case.expectedRows){$case.expectedDeadlineUtc})) -Compress))
    })
})}
$count=Assert-ApimNotificationHealthFixtureResult $result
$result.tables[0].rows[0][1]=1
$rejected=$false;try{$null=Assert-ApimNotificationHealthFixtureResult $result}catch{$rejected=$true}
if(-not $rejected){throw 'Health-fixture validation must reject changed result counts.'}
Write-Host "Job-health generation/metadata/result-shape checks passed for $count cases; KQL engine execution is a separate approved read-only check."
