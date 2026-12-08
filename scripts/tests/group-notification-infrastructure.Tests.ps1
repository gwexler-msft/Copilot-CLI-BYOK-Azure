#requires -Version 7.6
[CmdletBinding()]
param([string]$BicepExecutable='bicep')

$ErrorActionPreference='Stop'
$root=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'notification-job-fixture-helpers.ps1')
. (Join-Path (Join-Path $root 'scripts') 'apim-group-notification-deployment.ps1')
$temporary=[IO.Directory]::CreateTempSubdirectory('group-notification-iac-').FullName
$script:checks=0
function Assert-Infrastructure([bool]$Condition,[string]$Message){$script:checks++;if(-not $Condition){throw $Message}}
function Assert-InfrastructureFailure([scriptblock]$Action,[string]$Message){
    $rejected=$false;try{$null=& $Action}catch{$rejected=$true}
    Assert-Infrastructure $rejected $Message
}
function Get-NotificationResources($Template){
    $resources=if($Template.resources -is [Collections.IDictionary]){@($Template.resources.Values)}else{@($Template.resources)}
    foreach($resource in $resources){
        $resource
        if($resource.type -ceq 'Microsoft.Resources/deployments' -and $resource.properties.template){Get-NotificationResources $resource.properties.template}
    }
}
$f=New-ApimNotificationJobFixture
try{
    $compiled=Join-Path $temporary 'notifications.json'
    & $BicepExecutable build (Join-Path $root 'infra\group-usage-notifications.bicep') --outfile $compiled
    if($LASTEXITCODE -ne 0){throw 'Single-job Bicep compile failed.'}
    $template=ConvertFrom-ApimNotificationJson ([IO.File]::ReadAllBytes($compiled))
    Assert-Infrastructure ($template.parameters.jobMode.defaultValue -ceq 'Disabled' -and ($template.parameters.jobMode.allowedValues -join ',') -ceq 'Disabled,Manual,Scheduled') 'Modes must encode real Disabled/Manual/Scheduled behavior.'
    foreach($name in @('mailSendingEnabled','healthMonitoringEnabled','grantRbacAccess')){
        Assert-Infrastructure ($template.parameters[$name].defaultValue -ceq $false) 'Mail, health, and RBAC grants must default off independently.'
    }
    $resources=@(Get-NotificationResources $template)
    $accessModules=@($resources | Where-Object {$_.type -CEQ 'Microsoft.Resources/deployments' -and ($_.name -match 'registry-access' -or $_.name -match 'query-access')})
    Assert-Infrastructure ($accessModules.Count -eq 3 -and @($accessModules | Where-Object condition -CNE "[parameters('grantRbacAccess')]").Count -eq 0) 'Registry and workspace query assignments must all require the independent RBAC approval gate.'
    foreach($name in @('configurationBase64','catalogBase64','pricingBase64')){
        Assert-Infrastructure ($template.parameters[$name].type -ieq 'securestring' -and -not $template.parameters[$name].ContainsKey('defaultValue')) 'Controlled input values must be required secure parameters.'
    }
    foreach($name in @('workerImage','controllerMode','privateEndpointSubnetId','privateDnsZoneIds','configurationBlobName','reportRetentionDays','keyVaultName','workflowIntegrationSubnetId','appInsightsConnectionString')){
        Assert-Infrastructure (-not $template.parameters.ContainsKey($name)) 'Retired controller/storage/host inputs must not remain.'
    }
    $resources=@(Get-NotificationResources $template)
    Assert-Infrastructure (@($resources | Where-Object {$_.type -match '\AMicrosoft\.(Storage|Web|Logic|KeyVault|Automation)/|Microsoft.Network/privateEndpoints'}).Count -eq 0) 'The target must not create reporting storage/private endpoints or workflow/Automation hosting.'
    $jobs=@($resources | Where-Object type -CEQ 'Microsoft.App/jobs')
    Assert-Infrastructure ($jobs.Count -eq 1) 'The exact target must contain one job, not a controller/reporter pair.'
    $job=$jobs[0];$container=$job.properties.template.containers[0]
    Assert-Infrastructure ($container.name -ceq 'notification' -and $job.properties.workloadProfileName -ceq 'Consumption' -and $job.properties.configuration.replicaRetryLimit -eq 0) 'One Consumption reporting/mail job must disable automatic retries.'
    Assert-Infrastructure ($container.resources.cpu -ceq "[json('0.5')]" -and $container.resources.memory -ceq '1Gi') 'The compiled 0.5 CPU/1GiB resource envelope changed.'
    Assert-Infrastructure ((ConvertTo-Json -InputObject (@($container.command)+@($container.args)) -Compress) -ceq (ConvertTo-Json -InputObject (Get-ApimNotificationJobEntryPoint) -Compress)) 'The job must bind the exact reviewed entry point.'
    Assert-Infrastructure ($job.properties.configuration.triggerType -ceq "[if(equals(parameters('jobMode'), 'Scheduled'), 'Schedule', 'Manual')]") 'Disabled and Manual must use a real Manual trigger.'
    Assert-Infrastructure ($job.properties.configuration.scheduleTriggerConfig.Contains("'0 12,13 * * *'") -and $job.properties.configuration.manualTriggerConfig.Contains("'parallelism', 1")) 'Only accepted Scheduled mode may install the candidate UTC cron.'
    Assert-Infrastructure ($template.variables.active -ceq "[not(equals(parameters('jobMode'), 'Disabled'))]" -and $template.variables.mailActive -ceq "[and(variables('active'), parameters('mailSendingEnabled'))]" ) 'Job and mail environment gates must require independent job-active and mail approvals.'
    foreach($candidate in @(
        @{now='2026-03-07T13:00:00Z';slot='2026-03-07T13:00:00Z'},
        @{now='2026-03-08T12:00:00Z';slot='2026-03-08T12:00:00Z'},
        @{now='2026-10-31T12:00:00Z';slot='2026-10-31T12:00:00Z'},
        @{now='2026-11-01T13:00:00Z';slot='2026-11-01T13:00:00Z'}
    )){
        $runtimeSchedule=Get-ApimNotificationJobSchedule $f.inputs $candidate.now
        Assert-Infrastructure ((ConvertTo-ApimUsageUtc $runtimeSchedule.scheduledSlotUtc) -eq (ConvertTo-ApimUsageUtc $candidate.slot)) 'The 12:00/13:00 UTC worker cron must converge to 08:00 Eastern across DST.'
    }
    Assert-Infrastructure ($job.properties.configuration.replicaRetryLimit -eq 0 -and -not $job.properties.configuration.ContainsKey('activeRevisionsMode')) 'The disabled/readiness job must not gain automatic retries or an unrelated activation control.'
    Assert-Infrastructure ($job.properties.configuration.secrets.Count -eq 3 -and @($container.env | Where-Object secretRef).Count -eq 3) 'Exactly three controlled input secrets/references are needed, not an external storage account.'
    $roles=@($resources | Where-Object type -CEQ 'Microsoft.Authorization/roleDefinitions')
    Assert-Infrastructure ($roles.Count -eq 2) 'Only AppMetrics and independent health query roles may be defined.'
    $permissions=@($roles | ForEach-Object {$_.properties.permissions} | ForEach-Object {@($_.actions)+@($_.dataActions)})
    Assert-Infrastructure (@($permissions | Where-Object {$_ -match 'delete|listkeys|listSecrets|start/action|Microsoft.Storage|\*'}).Count -eq 0) 'Query roles must not add job-control/secret/storage/delete/wildcard authority.'
    Assert-Infrastructure ($permissions -contains 'Microsoft.OperationalInsights/workspaces/query/AppMetrics/read' -and $permissions -contains 'Microsoft.OperationalInsights/workspaces/query/ContainerAppSystemLogs_CL/read') 'Workload and independent health query scopes must be explicit.'
    $health=@($resources | Where-Object type -CEQ 'Microsoft.Insights/scheduledQueryRules')[0]
    Assert-Infrastructure ($health.identity.type -ceq 'UserAssigned' -and $health.properties.windowSize -ceq 'P2D' -and $health.properties.evaluationFrequency -ceq 'PT5M') 'Independent health must use reviewed identity and recent-event window/cadence.'
    Assert-Infrastructure ($health.properties.enabled.Contains('greater(') -and $health.properties.enabled.Contains(').enabled')) 'Health must remain gated on an enabled nonempty existing receiver route.'
    Assert-Infrastructure (@($resources | Where-Object type -CEQ 'Microsoft.Insights/actionGroups').Count -eq 0) 'Never replace the existing action group/receivers.'
    $subscription='/subscriptions/'+$f.inputs.subscriptionId+'/resourceGroups/synthetic/providers/'
    $deployment=@{
        schemaVersion=3;cloudName='AzureUSGovernment';subscriptionId=$f.inputs.subscriptionId;resourceGroup='synthetic';location='usgovsynthetic'
        namePrefix='synthetic';jobImage=('synthetic.azurecr.us/report@'+$f.inputs.imageDigest)
        managedEnvironmentResourceId=$subscription+'Microsoft.App/managedEnvironments/synthetic'
        registryResourceId=$subscription+'Microsoft.ContainerRegistry/registries/synthetic'
        workspaceResourceId=$subscription+'Microsoft.OperationalInsights/workspaces/synthetic'
        jobLogSchema='ContainerAppConsoleLogs_CL';firstBusinessDate=[DateTimeOffset]::UtcNow.AddDays(2).ToString('yyyy-MM-dd')
    }
    $parameters=New-ApimNotificationDeploymentParameters $deployment $f.configurationBytes $f.catalogBytes $f.pricingBytes
    Assert-Infrastructure ($parameters.parameters.jobMode.value -ceq 'Disabled' -and -not $parameters.parameters.mailSendingEnabled.value -and -not $parameters.parameters.healthMonitoringEnabled.value) 'Preparation must force all live gates off.'
    foreach($item in @(@{name='configurationBase64';bytes=$f.configurationBytes},@{name='catalogBase64';bytes=$f.catalogBytes},@{name='pricingBase64';bytes=$f.pricingBytes})){
        Assert-Infrastructure ((Get-ManualPolicySha256 ([Convert]::FromBase64String($parameters.parameters[$item.name].value))) -ceq (Get-ManualPolicySha256 $item.bytes)) 'Input transport must preserve exact original UTF-8 bytes.'
    }
    foreach($field in @('workerImage','controllerMode','privateEndpointSubnetId','privateDnsZoneIds','configurationBlobName','reportRetentionDays','keyVaultName','workflowIntegrationSubnetId','appInsightsConnectionString')){
        $invalid=Copy-ApimNotificationFixtureValue $deployment;$invalid[$field]='retired'
        Assert-InfrastructureFailure {New-ApimNotificationDeploymentParameters $invalid $f.configurationBytes $f.catalogBytes $f.pricingBytes} 'All superseded fields must fail strict v3 preparation.'
    }
    foreach($version in @(1,2)){
        $invalid=Copy-ApimNotificationFixtureValue $deployment;$invalid.schemaVersion=$version
        Assert-InfrastructureFailure {New-ApimNotificationDeploymentParameters $invalid $f.configurationBytes $f.catalogBytes $f.pricingBytes} 'Old deployment versions must not adapt silently.'
    }
    $invalid=Copy-ApimNotificationFixtureValue $deployment;$invalid.jobImage='synthetic.azurecr.us/report:latest'
    Assert-InfrastructureFailure {New-ApimNotificationDeploymentParameters $invalid $f.configurationBytes $f.catalogBytes $f.pricingBytes} 'Mutable images must fail review.'
    $invalid=Copy-ApimNotificationFixtureValue $deployment;$invalid.registryResourceId=$invalid.registryResourceId.Replace('/registries/synthetic','/registries/other')
    Assert-InfrastructureFailure {New-ApimNotificationDeploymentParameters $invalid $f.configurationBytes $f.catalogBytes $f.pricingBytes} 'Image must belong to its reviewed registry.'
    Assert-InfrastructureFailure {New-ApimNotificationDeploymentParameters $deployment $f.configurationBytes ([byte[]]@(0)) $f.pricingBytes} 'Changed controlled inputs must fail before bundle creation.'
    foreach($item in @(@{name='configuration';bytes=$f.configurationBytes},@{name='catalog';bytes=$f.catalogBytes},@{name='pricing';bytes=$f.pricingBytes})){
        [IO.File]::WriteAllBytes((Join-Path $temporary ($item.name+'.json')),$item.bytes)
    }
    $deploymentPath=Join-Path $temporary 'deployment.json';Save-ManualPolicyJson $deploymentPath $deployment
    $buildResult=@{schemaVersion=1;kind='acr-agent-pool-lifecycle-result';mode='Execute';operation='Build';outcome='Succeeded';
        lifecycleSucceeded=$true;cleanupVerified=$true;submissionAcknowledged=$true;noPush=$false;runId='fixture-run';
        publishedImage=$deployment.jobImage;target=@{cloudName=$deployment.cloudName;subscriptionId=$deployment.subscriptionId;registryResourceId=$deployment.registryResourceId}}
    Assert-ApimNotificationBuildHandoff $buildResult $deployment
    Assert-Infrastructure ($true) 'Exact published-image handoff must be accepted without deployment.'
    foreach($field in @('mode','operation','outcome','lifecycleSucceeded','cleanupVerified','submissionAcknowledged','noPush','runId','publishedImage')){
        $invalid=Copy-ApimNotificationFixtureValue $buildResult
        $invalid[$field]=switch($field){'lifecycleSucceeded'{$false};'cleanupVerified'{$false};'submissionAcknowledged'{$false};'noPush'{$true};'runId'{'bad/run'};default{'invalid'}}
        Assert-InfrastructureFailure {Assert-ApimNotificationBuildHandoff $invalid $deployment} ('Invalid build handoff field must not become deployment proof: '+$field)
    }
    foreach($field in @('cloudName','subscriptionId','registryResourceId')){
        $invalid=Copy-ApimNotificationFixtureValue $buildResult;$invalid.target[$field]='different'
        Assert-InfrastructureFailure {Assert-ApimNotificationBuildHandoff $invalid $deployment} 'Image output from another target must not become deployment proof.'
    }
    $buildResultPath=Join-Path $temporary 'published-build.json';Save-ManualPolicyJson $buildResultPath $buildResult
    $preparer=Join-Path $root 'scripts\prepare-apim-group-notification-deployment.ps1'
    $reviewRoot=Join-Path $temporary 'review'
    $null=& $preparer -DeploymentFile $deploymentPath -ConfigurationFile (Join-Path $temporary 'configuration.json') -CatalogFile (Join-Path $temporary 'catalog.json') -PricingFile (Join-Path $temporary 'pricing.json') -OutputRoot $reviewRoot -BicepExecutable $BicepExecutable
    $bundles=@(Get-ChildItem -LiteralPath $reviewRoot -Directory)
    Assert-Infrastructure ($bundles.Count -eq 1) 'Preparation must create one private review directory.'
    $bundle=$bundles[0].FullName
    Assert-Infrastructure ((@(Get-ChildItem -LiteralPath $bundle -File | Sort-Object Name | ForEach-Object Name) -join ',') -ceq 'parameters.json,review.json,template.json') 'The bundle must contain exactly three JSON files.'
    $review=ConvertFrom-ApimNotificationJson ([IO.File]::ReadAllBytes((Join-Path $bundle 'review.json')))
    Assert-Infrastructure ($review.schemaVersion -eq 3 -and $review.jobMode -ceq 'Disabled' -and $review.bestEffortDelivery -and -not $review.durableSendRecord) 'Review must identify the single-job/no-ledger contract.'
    foreach($flag in @('schedulingEnabled','mailSendingEnabled','healthMonitoringEnabled','linuxImageAccepted','jobLogSchemaProven','triggerPauseProven','platformProvisioningAccepted','senderScopeProven','inlineAudienceProven','liveHealthRouteProven','inputSecretsAccepted','removesPreviouslyDeployedResources')){
        Assert-Infrastructure ($review[$flag] -ceq $false) 'Every live-proof gate must remain false.'
    }
    foreach($item in @(@{field='configurationSha256';path='configuration.json'},@{field='catalogSha256';path='catalog.json'},@{field='pricingSha256';path='pricing.json'},@{field='deploymentInputSha256';path='deployment.json'})){
        Assert-Infrastructure ($review[$item.field] -ceq (Get-ManualPolicySha256 ([IO.File]::ReadAllBytes((Join-Path $temporary $item.path))))) 'Review must pin original input bytes.'
    }
    foreach($name in @('template','parameters')){
        Assert-Infrastructure ($review[$name+'Sha256'] -ceq (Get-ManualPolicySha256 ([IO.File]::ReadAllBytes((Join-Path $bundle ($name+'.json')))))) 'Review must pin generated bytes.'
    }
    Assert-Infrastructure ((ConvertTo-Json -InputObject $review.entryPoint -Compress) -ceq (ConvertTo-Json -InputObject (Get-ApimNotificationJobEntryPoint) -Compress)) 'Review must have one exact entry point.'
    Assert-Infrastructure (-not $review.buildHandoffVerified -and $null -eq $review.buildResultSha256) 'Independent prebuilt-image preparation remains compatible without invented managed-pool build proof.'
    $boundRoot=Join-Path $temporary 'bound-review'
    $null=& $preparer -DeploymentFile $deploymentPath -ConfigurationFile (Join-Path $temporary 'configuration.json') -CatalogFile (Join-Path $temporary 'catalog.json') -PricingFile (Join-Path $temporary 'pricing.json') -OutputRoot $boundRoot -BicepExecutable $BicepExecutable -BuildResultFile $buildResultPath
    $boundBundle=@(Get-ChildItem -LiteralPath $boundRoot -Directory)[0].FullName
    $bound=ConvertFrom-ApimNotificationJson ([IO.File]::ReadAllBytes((Join-Path $boundBundle 'review.json')))
    Assert-Infrastructure ($bound.buildHandoffVerified -and $bound.buildRunId -ceq 'fixture-run' -and $bound.buildResultSha256 -ceq (Get-ManualPolicySha256 ([IO.File]::ReadAllBytes($buildResultPath)))) 'Prepared review must pin the exact successful build result and run.'
    Assert-Infrastructure ($bound.jobMode -ceq 'Disabled' -and -not $bound.linuxImageAccepted -and -not $bound.mailSendingEnabled -and -not $bound.schedulingEnabled) 'A digest handoff must never activate the job or substitute for Linux/mail/runtime acceptance.'
    $invalidBuild=Copy-ApimNotificationFixtureValue $buildResult;$invalidBuild.noPush=$true
    $invalidBuildPath=Join-Path $temporary 'unpublished-build.json';Save-ManualPolicyJson $invalidBuildPath $invalidBuild
    $invalidRoot=Join-Path $temporary 'invalid-handoff'
    Assert-InfrastructureFailure {& $preparer -DeploymentFile $deploymentPath -ConfigurationFile (Join-Path $temporary 'configuration.json') -CatalogFile (Join-Path $temporary 'catalog.json') -PricingFile (Join-Path $temporary 'pricing.json') -OutputRoot $invalidRoot -BicepExecutable $BicepExecutable -BuildResultFile $invalidBuildPath} 'Unpublished managed-pool build must fail before creating a disabled review.'
    Assert-Infrastructure (-not (Test-Path -LiteralPath $invalidRoot)) 'Rejected handoff must leave no success-shaped review bundle.'
    $deployment.firstBusinessDate='2000-01-01'
    $elapsedPath=Join-Path $temporary 'elapsed-deployment.json';Save-ManualPolicyJson $elapsedPath $deployment
    Assert-InfrastructureFailure {& $preparer -DeploymentFile $elapsedPath -ConfigurationFile (Join-Path $temporary 'configuration.json') -CatalogFile (Join-Path $temporary 'catalog.json') -PricingFile (Join-Path $temporary 'pricing.json') -OutputRoot (Join-Path $temporary 'elapsed') -BicepExecutable $BicepExecutable} 'Elapsed first slot must fail before review directory creation.'
    Assert-Infrastructure (-not (Test-Path -LiteralPath (Join-Path $temporary 'elapsed'))) 'Do not leave a success-shaped elapsed bundle.'
    $jobId=$f.inputs.jobResourceId;$identityId=$subscription+'Microsoft.ManagedIdentity/userAssignedIdentities/synthetic-report-mail'
    $image=$parameters.parameters.jobImage.value;$hash=$f.inputs.configurationSha256
    foreach($mode in @('Disabled','Manual','Scheduled')){
        $entry=Get-ApimNotificationJobEntryPoint
        $env=@(
            @{name='REPORT_CLOUD';value='AzureUSGovernment'},@{name='AZURE_SUBSCRIPTION_ID';value=$f.inputs.subscriptionId},
            @{name='AZURE_CLIENT_ID';value=$f.inputs.clientId},@{name='REPORT_SCOPE_ALIAS';value=$f.inputs.scopeAlias},
            @{name='REPORT_JOB_RESOURCE_ID';value=$jobId},@{name='REPORT_CONFIG_SHA256';value=$hash},
            @{name='REPORT_IMAGE_DIGEST';value=$f.inputs.imageDigest},@{name='REPORT_JOB_ENABLED';value=$(if($mode -ceq 'Disabled'){'false'}else{'true'})},
            @{name='REPORT_MAIL_ENABLED';value='false'},@{name='REPORT_LAG_MINUTES';value='30'},@{name='REPORT_DEADLINE_MINUTES';value='60'},
            @{name='REPORT_FIRST_BUSINESS_DATE';value='2026-01-01'},@{name='REPORT_CONFIGURATION_BASE64';secretRef='report-configuration'},
            @{name='REPORT_CATALOG_BASE64';secretRef='report-catalog'},@{name='REPORT_PRICING_BASE64';secretRef='report-pricing'}
        )
        $job=@{id=$jobId;identity=@{type='UserAssigned';userAssignedIdentities=@{$identityId=@{}}};properties=@{
            workloadProfileName='Consumption'
            configuration=@{triggerType=$(if($mode -ceq 'Scheduled'){'Schedule'}else{'Manual'});replicaRetryLimit=0;replicaTimeout=10800
                registries=@(@{server='synthetic.azurecr.us';identity=$identityId});secrets=@(@{name='report-configuration';value='DO_NOT_EXPORT'},@{name='report-catalog'},@{name='report-pricing'})
                manualTriggerConfig=$(if($mode -ceq 'Scheduled'){$null}else{@{parallelism=1;replicaCompletionCount=1}})
                scheduleTriggerConfig=$(if($mode -ceq 'Scheduled'){@{cronExpression='0 12,13 * * *';parallelism=1;replicaCompletionCount=1}}else{$null})}
            template=@{containers=@(@{name='notification';image=$image;command=@($entry[0]);args=@($entry|Select-Object -Skip 1);resources=@{cpu=0.5;memory='1Gi'};env=$env})}
        }}
        Assert-ApimNotificationJobReadback $job $mode $false $jobId $identityId $image $hash
        $original=ConvertTo-Json -InputObject $job -Depth 100 -Compress
        $patch=New-ApimNotificationJobPausePatch $job $jobId $identityId $image $hash
        Assert-Infrastructure ((ConvertTo-Json -InputObject $job -Depth 100 -Compress) -ceq $original) 'Pause must not mutate source readback.'
        Assert-Infrastructure (-not $patch.properties.configuration.ContainsKey('secrets') -and -not (ConvertTo-Json -InputObject $patch -Depth 100).Contains('DO_NOT_EXPORT')) 'Never replay redacted/returned secret collections in PATCH.'
        $paused=Copy-ApimNotificationFixtureValue $job
        foreach($item in $patch.properties.configuration.GetEnumerator()){$paused.properties.configuration[$item.Key]=$item.Value}
        $paused.properties.template=$patch.properties.template
        Assert-ApimNotificationJobReadback $paused Disabled $false $jobId $identityId $image $hash
        Assert-Infrastructure ($paused.properties.configuration.secrets.Count -eq 3 -and $paused.properties.template.containers[0].env.Count -eq 15) 'Pause must preserve controlled inputs, first date and secret references.'
        foreach($change in @(
            {param($j)$j.properties.template.containers[0].env+=@{name='REPORT_STORAGE_ACCOUNT';value='retired'}},
            {param($j)$j.properties.configuration.replicaRetryLimit=1},
            {param($j)$j.properties.template.containers[0].env[12].secretRef='wrong'},
            {param($j)$j.properties.template.containers[0].env[5].value=('b'*64)},
            {param($j)$j.properties.template.containers[0].name='controller'}
        )){
            $invalid=Copy-ApimNotificationFixtureValue $paused;& $change $invalid
            Assert-InfrastructureFailure {Assert-ApimNotificationJobReadback $invalid Disabled $false $jobId $identityId $image $hash} 'Drifted/legacy readback must fail, not look paused.'
        }
        Assert-InfrastructureFailure {New-ApimNotificationJobPausePatch $job ($jobId+'-other') $identityId $image $hash} 'Pause cannot target another job.'
    }
    foreach($path in @('scripts\apim-group-notification-controller.ps1','scripts\apim-group-notification-storage.ps1','scripts\run-apim-group-notification-controller.ps1','monitoring\schemas\group-notification-manifest.schema.json','monitoring\schemas\group-notification-controller.schema.json','infra\modules\group-notification-private-endpoint.bicep')){
        Assert-Infrastructure (-not (Test-Path -LiteralPath (Join-Path $root $path))) 'Retired task-owned orchestration/artifact entry points must not remain.'
    }
    $docker=Get-Content -LiteralPath (Join-Path $root 'containers\group-usage\Dockerfile') -Raw
    Assert-Infrastructure ($docker.Contains('apim-group-notification-job.ps1') -and $docker.Contains('group-notification-job.schema.json') -and -not $docker.Contains('apim-group-notification-controller.ps1') -and -not $docker.Contains('apim-group-notification-storage.ps1')) 'Image allowlist must package only the new runtime contracts.'
    $dockerIgnore=@(Get-Content -LiteralPath (Join-Path $root 'containers\group-usage\Dockerfile.dockerignore'))
    Assert-Infrastructure ($dockerIgnore[0] -ceq '**') 'The image context must begin with a deny-all rule.'
    $copySources=@(foreach($line in ($docker -split '\r?\n')){
        if($line -cmatch '^COPY\s+(.+)\s+\S+$'){$Matches[1] -split '\s+'}
    })
    Assert-Infrastructure ($copySources.Count -gt 0) 'The Dockerfile must declare runtime COPY inputs.'
    foreach($copySource in $copySources){
        Assert-Infrastructure (Test-Path -LiteralPath (Join-Path $root $copySource) -PathType Leaf) ('Docker COPY input must exist: '+$copySource)
        Assert-Infrastructure ($dockerIgnore -ccontains ('!'+$copySource)) ('Docker COPY input must be explicitly admitted: '+$copySource)
    }
    $allowedFiles=@(foreach($rule in $dockerIgnore){
        if($rule.StartsWith('!') -and -not $rule.EndsWith('/')){$rule.Substring(1)}
    })
    $expectedFiles=@(@('containers/group-usage/Dockerfile')+$copySources | Sort-Object -Unique -CaseSensitive)
    Assert-Infrastructure ($allowedFiles.Count -eq $expectedFiles.Count -and
        @(Compare-Object $expectedFiles $allowedFiles -CaseSensitive).Count -eq 0) 'The image allowlist must match the Dockerfile and exact COPY inputs, without obsolete or unrelated files.'
}finally{$f.client.Dispose();[IO.Directory]::Delete($temporary,$true)}
Write-Host "Single-job infrastructure/preparer/pause checks passed: $script:checks."
