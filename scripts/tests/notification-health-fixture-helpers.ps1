#requires -Version 7.6

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'apim-group-notifications.ps1')

function Get-ApimNotificationHealthFixtureInputs {
    $root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    @{
        fixtures=(Get-Content -LiteralPath (Join-Path (Join-Path $PSScriptRoot 'fixtures') 'group-notification-health.synthetic.json') -Raw|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String)
        query=(Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path $root 'monitoring') 'kql') 'group-notification-health.kql') -Raw)
    }
}
function Get-ApimNotificationJobLogColumnContract {
    [ordered]@{
        ContainerAppConsoleLogs_CL=[ordered]@{
            TimeGenerated='datetime';_ResourceId='string';ContainerGroupName_s='string'
            ContainerName_s='string';ContainerImage_s='string';Stream_s='string';Log_s='string'
        }
        ContainerAppSystemLogs_CL=[ordered]@{
            TimeGenerated='datetime';_ResourceId='string';JobName_s='string';ExecutionName_s='string'
        }
    }
}
function Assert-ApimNotificationJobLogMetadata {
    param($Metadata)
    foreach($contract in (Get-ApimNotificationJobLogColumnContract).GetEnumerator()){
        $table=@($Metadata.tables | Where-Object name -CEQ $contract.Key)
        if($table.Count -ne 1){throw 'Approved government job-log metadata must expose each reviewed console/system table exactly once.'}
        foreach($column in $contract.Value.GetEnumerator()){
            $actual=@($table[0].columns | Where-Object name -CEQ $column.Key)
            if($actual.Count -ne 1 -or $actual[0].type -cne $column.Value){
                throw 'Approved government job-log metadata does not match the reviewed column names/types; no health fallback was selected.'
            }
        }
    }
}
function New-ApimNotificationHealthFixtureQuery {
    $inputData=Get-ApimNotificationHealthFixtureInputs
    $fixture=$inputData.fixtures
    $definitions=[Collections.Generic.List[string]]::new()
    $summaries=[Collections.Generic.List[string]]::new()
    $index=0
    foreach($case in $fixture.cases){
        $now=ConvertTo-ApimUsageUtc $case.nowUtc
        $local=[TimeZoneInfo]::ConvertTime($now,[TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time'))
        $rows=[Collections.Generic.List[string]]::new()
        $systemRows=[Collections.Generic.List[string]]::new()
        $jobName=$fixture.jobResourceId.Split('/')[-1]
        foreach($event in $case.events){
            $businessDate=if($event.ContainsKey('businessDate')){$event.businessDate}else{$local.ToString('yyyy-MM-dd')}
            $schedule=New-ApimNotificationSchedule @{
                scopeAlias=$fixture.scopeAlias
                schedule=@{timeZone='Eastern Standard Time';hour=8;minute=0;ingestionLagMinutes=30;completionDeadlineMinutes=60}
            } ($businessDate+'T16:00:00Z')
            $execution=$jobName+'-fixture-execution'
            $tracked=ConvertTo-Json -InputObject @{
                schemaVersion=$(if($event.ContainsKey('schemaVersion')){$event.schemaVersion}else{2});kind='group-report-health'
                scopeAlias=$fixture.scopeAlias
                businessDate=$businessDate;jobExecutionName=$execution
                runId=$(if($event.ContainsKey('runId')){$event.runId}else{$schedule.runId})
                scheduledSlotUtc=$(if($event.ContainsKey('scheduledSlotUtc')){$event.scheduledSlotUtc}else{$schedule.scheduledSlotUtc})
                deadlineUtc=$(if($event.ContainsKey('deadlineUtc')){$event.deadlineUtc}else{$schedule.deadlineUtc})
                recordedUtc=$(if($event.ContainsKey('recordedUtc')){$event.recordedUtc}else{$event.timeUtc})
                outcome=$event.outcome;coverage=$(if($event.ContainsKey('coverage')){$event.coverage}else{'Observed'})
            } -Compress
            $values=@(
                ('datetime('+((ConvertTo-ApimUsageUtc $event.timeUtc).ToString('o'))+')'),
                (ConvertTo-Json -InputObject $(if($event.ContainsKey('resourceId')){$event.resourceId}else{$fixture.managedEnvironmentResourceId}) -Compress),
                (ConvertTo-Json -InputObject $(if($event.ContainsKey('replicaName')){$event.replicaName}else{$execution+'-replica'}) -Compress),
                (ConvertTo-Json -InputObject $(if($event.ContainsKey('containerName')){$event.containerName}else{'notification'}) -Compress),
                (ConvertTo-Json -InputObject $(if($event.ContainsKey('image')){$event.image}else{$fixture.jobImage}) -Compress),
                (ConvertTo-Json -InputObject $(if($event.ContainsKey('stream')){$event.stream}else{'stdout'}) -Compress),
                (ConvertTo-Json -InputObject $tracked -Compress)
            )
            $rows.Add(($values -join ','))
            if(-not $event.noSystemProof){
                $values=@(
                    ('datetime('+((ConvertTo-ApimUsageUtc $event.timeUtc).ToString('o'))+')'),
                    (ConvertTo-Json -InputObject $(if($event.ContainsKey('systemResourceId')){$event.systemResourceId}else{$fixture.managedEnvironmentResourceId}) -Compress),
                    (ConvertTo-Json -InputObject $(if($event.ContainsKey('systemJobName')){$event.systemJobName}else{$jobName}) -Compress),
                    (ConvertTo-Json -InputObject $(if($event.ContainsKey('systemExecutionName')){$event.systemExecutionName}else{$execution}) -Compress)
                )
                $systemRows.Add(($values -join ','))
            }
        }
        $query=$inputData.query
        $sources=[ordered]@{
            ConsoleEvents=('datatable(TimeGenerated:datetime,_ResourceId:string,ContainerGroupName_s:string,ContainerName_s:string,ContainerImage_s:string,Stream_s:string,Log_s:string)['+($rows -join ',')+']')
            SystemEvents=('datatable(TimeGenerated:datetime,_ResourceId:string,JobName_s:string,ExecutionName_s:string)['+($systemRows -join ',')+']')
        }
        foreach($source in $sources.GetEnumerator()){
            $declaration='let '+$source.Key+' = '
            $start=$query.IndexOf($declaration,[StringComparison]::Ordinal)
            $end=$query.IndexOf(';',$start)
            if($start -lt 0 -or $end -lt $start){throw 'Health fixtures require the exact reviewed console/system source declarations.'}
            $query=$query.Substring(0,$start)+$declaration+$source.Value+';'+$query.Substring($end+1)
        }
        $query=$query.Replace('let ProbeNow = now();','let ProbeNow = datetime('+($now.ToString('o'))+');').Replace('TimeGenerated >= ago(2d)','TimeGenerated >= ProbeNow - 2d')
        $query=$query.Replace('__DEADLINE_MINUTES__','60').Replace('__SCOPE_ALIAS_JSON__',(ConvertTo-Json -InputObject @($fixture.scopeAlias) -Compress))
        $query=$query.Replace('__JOB_RESOURCE_JSON__',(ConvertTo-Json -InputObject @($fixture.jobResourceId) -Compress))
        $query=$query.Replace('__ENVIRONMENT_RESOURCE_JSON__',(ConvertTo-Json -InputObject @($fixture.managedEnvironmentResourceId) -Compress))
        $query=$query.Replace('__JOB_IMAGE_JSON__',(ConvertTo-Json -InputObject @($fixture.jobImage) -Compress))
        $query=$query.Replace('__LOG_SCHEMA_JSON__','["ContainerAppConsoleLogs_CL"]')
        $expected=if($case.ContainsKey('mailSendingEnabled') -and -not $case.mailSendingEnabled){'ReportReadyMailDisabled'}else{'MailAccepted'}
        $query=$query.Replace('__EXPECTED_OUTCOME_JSON__',(ConvertTo-Json -InputObject @($expected) -Compress))
        $first=if($case.ContainsKey('firstBusinessDate')){$case.firstBusinessDate}else{$fixture.firstBusinessDate}
        $query=$query.Replace('__FIRST_DATE_JSON__',(ConvertTo-Json -InputObject @($first) -Compress))
        if($query -match '__[A-Z_]+__' -or $query -match '(?m)^\s*ContainerApp(?:Console|System)Logs_CL\s*;'){throw 'Synthetic health query must not reference live telemetry or unresolved inputs.'}
        $definitions.Add("let Fixture$index = () {`n$query`n};")
        $summaries.Add("(Fixture$index() | summarize ActualRows=count(), Reasons=make_list(Reason), BusinessDates=make_list(BusinessDate), Deadlines=make_list(DeadlineUtc) | extend FixtureName="+(ConvertTo-Json -InputObject $case.name -Compress)+')')
        $index++
    }
    ($definitions -join "`n")+"`nunion "+($summaries -join ",`n")+"`n| project FixtureName,ActualRows,Reasons,BusinessDates,Deadlines"
}
function Assert-ApimNotificationHealthFixtureResult {
    param($Result)
    $fixture=(Get-ApimNotificationHealthFixtureInputs).fixtures
    $names=@('FixtureName','ActualRows','Reasons','BusinessDates','Deadlines')
    $types=@('string','long','dynamic','dynamic','dynamic')
    if($Result.error -or $Result.tables -isnot [array] -or $Result.tables.Count -ne 1 -or
        (ConvertTo-Json -InputObject @($Result.tables[0].columns.name) -Compress) -cne (ConvertTo-Json -InputObject $names -Compress) -or
        (ConvertTo-Json -InputObject @($Result.tables[0].columns.type) -Compress) -cne (ConvertTo-Json -InputObject $types -Compress) -or
        $Result.tables[0].rows.Count -ne $fixture.cases.Count){throw 'Synthetic health query returned partial, missing or unexpected result columns/cases.'}
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($row in $Result.tables[0].rows){
        if($row -isnot [array] -or $row.Count -ne 5 -or -not $seen.Add([string]$row[0])){throw 'Synthetic health query returned malformed/duplicate rows.'}
        $case=@($fixture.cases|Where-Object name -CEQ $row[0])
        if($case.Count -ne 1 -or (Get-ApimUsageCount $row[1]) -ne $case[0].expectedRows){throw 'Synthetic health row-count expectation failed.'}
        $arrays=@{}
        foreach($index in @(2,3,4)){
            $value=$row[$index]
            if($value -is [string]){$value=ConvertFrom-Json -InputObject $value -NoEnumerate -ErrorAction Stop}
            if($value -isnot [array] -or $value.Count -ne $case[0].expectedRows){throw 'Synthetic health result arrays must preserve the exact expected shape.'}
            $arrays[$index]=$value
        }
        if($case[0].expectedRows -eq 1 -and ($arrays[2][0] -cne $case[0].expectedReason -or
            (ConvertTo-ApimUsageUtc $arrays[4][0]) -ne (ConvertTo-ApimUsageUtc $case[0].expectedDeadlineUtc) -or
            $arrays[3][0] -cne (ConvertTo-ApimUsageUtc $case[0].expectedDeadlineUtc).ToString('yyyy-MM-dd'))){
            throw 'Synthetic health reason/deadline expectation failed.'
        }
    }
    $fixture.cases.Count
}
