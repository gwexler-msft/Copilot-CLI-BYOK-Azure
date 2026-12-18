#requires -Version 7.6
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'apim-group-notification-job.ps1')

function Assert-ApimNotificationJobBinding {
    param($Job,[string]$ExpectedJobResourceId,[string]$ExpectedIdentityId,[string]$ExpectedImage,[string]$ExpectedConfigurationSha256)
    if($ExpectedJobResourceId -cnotmatch '\A/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.App/jobs/[a-z][a-z0-9-]{0,31}\z' -or
        $ExpectedIdentityId -cnotmatch '\A/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.ManagedIdentity/userAssignedIdentities/[A-Za-z0-9_-]+\z' -or
        $ExpectedImage -cnotmatch '\A[a-z0-9][a-z0-9.-]*\.azurecr\.us/[a-z0-9][a-z0-9._/-]*@sha256:[0-9a-f]{64}\z' -or
        $ExpectedConfigurationSha256 -cnotmatch '\A[0-9a-fA-F]{64}\z' -or $Job.id -ine $ExpectedJobResourceId -or
        $Job.identity.type -cne 'UserAssigned' -or $Job.identity.userAssignedIdentities.Count -ne 1 -or
        @($Job.identity.userAssignedIdentities.Keys | Where-Object {$_ -ieq $ExpectedIdentityId}).Count -ne 1){
        throw 'Job readback must match the exact reviewed job, workload identity, pinned image and configuration hash.'
    }
    $template=$Job.properties.template
    if($template.containers -isnot [array] -or $template.containers.Count -ne 1 -or
        @($template.initContainers).Where({$null -ne $_}).Count -or @($template.volumes).Where({$null -ne $_}).Count){
        throw 'Job readback contains unreviewed containers or volumes.'
    }
    $container=$template.containers[0]
    $entry=@($container.command)+@($container.args)
    if($container.name -cne 'notification' -or $container.image -cne $ExpectedImage -or
        (ConvertTo-Json -InputObject $entry -Compress) -cne (ConvertTo-Json -InputObject (Get-ApimNotificationJobEntryPoint) -Compress) -or
        $container.resources.cpu -ne 0.5 -or $container.resources.memory -cne '1Gi' -or
        $Job.properties.workloadProfileName -cne 'Consumption'){
        throw 'Job readback differs from the reviewed single entry point/image/resources.'
    }
    $configuration=$Job.properties.configuration
    if($configuration.replicaTimeout -ne 10800){throw 'Job readback must retain the reviewed bounded execution timeout.'}
    $secrets=@('report-configuration','report-catalog','report-pricing')
    if($configuration.secrets.Count -ne 3 -or
        (@($configuration.secrets.name | Sort-Object) -join ',') -cne (@($secrets | Sort-Object) -join ',') -or
        @($configuration.secrets | Where-Object {$_.keyVaultUrl -or $_.identity}).Count -or
        $configuration.registries.Count -ne 1 -or $configuration.registries[0].server -cne $ExpectedImage.Split('/')[0] -or
        $configuration.registries[0].identity -ine $ExpectedIdentityId -or
        $configuration.registries[0].username -or $configuration.registries[0].passwordSecretRef){
        throw 'Job readback requires the reviewed input secret names and keyless registry binding.'
    }
    foreach($name in @('REPORT_JOB_ENABLED','REPORT_MAIL_ENABLED')){
        $values=@($container.env | Where-Object name -CEQ $name)
        if($values.Count -ne 1 -or $values[0].secretRef -or $values[0].value -cnotin @('true','false')){
            throw 'Job enablement readback must be exact unambiguous true/false.'
        }
    }
    $hash=@($container.env | Where-Object name -CEQ 'REPORT_CONFIG_SHA256')
    $jobId=@($container.env | Where-Object name -CEQ 'REPORT_JOB_RESOURCE_ID')
    if($hash.Count -ne 1 -or $hash[0].value -ine $ExpectedConfigurationSha256 -or $hash[0].secretRef -or
        $jobId.Count -ne 1 -or $jobId[0].value -ine $ExpectedJobResourceId -or $jobId[0].secretRef){
        throw 'Job readback must preserve reviewed configuration hash and native job binding.'
    }
    foreach($item in @(@{name='REPORT_CONFIGURATION_BASE64';secret='report-configuration'},@{name='REPORT_CATALOG_BASE64';secret='report-catalog'},@{name='REPORT_PRICING_BASE64';secret='report-pricing'})){
        $value=@($container.env | Where-Object name -CEQ $item.name)
        if($value.Count -ne 1 -or $value[0].secretRef -cne $item.secret -or $value[0].value){
            throw 'Job readback must retain the exact controlled input secret references.'
        }
    }
    $mapping=[ordered]@{
        cloudName='REPORT_CLOUD';subscriptionId='AZURE_SUBSCRIPTION_ID';clientId='AZURE_CLIENT_ID'
        scopeAlias='REPORT_SCOPE_ALIAS';configurationSha256='REPORT_CONFIG_SHA256';jobResourceId='REPORT_JOB_RESOURCE_ID'
        imageDigest='REPORT_IMAGE_DIGEST';firstBusinessDate='REPORT_FIRST_BUSINESS_DATE'
        jobEnabled='REPORT_JOB_ENABLED';mailEnabled='REPORT_MAIL_ENABLED'
        ingestionLagMinutes='REPORT_LAG_MINUTES';completionDeadlineMinutes='REPORT_DEADLINE_MINUTES'
    }
    $allowed=@($mapping.Values)+@('REPORT_CONFIGURATION_BASE64','REPORT_CATALOG_BASE64','REPORT_PRICING_BASE64')
    if($container.env.Count -ne $allowed.Count -or
        @($container.env | Where-Object {$_.name -cnotin $allowed}).Count -or
        (@($container.env.name | Sort-Object -Unique -CaseSensitive)).Count -ne $allowed.Count){
        throw 'Job readback contains duplicate, missing or superseded environment inputs.'
    }
    $inputs=@{schemaVersion=1;executionName=$ExpectedJobResourceId.Split('/')[-1]+'-readback'}
    foreach($entry in $mapping.GetEnumerator()){
        $item=@($container.env | Where-Object name -CEQ $entry.Value)[0]
        if($item.secretRef -or [string]::IsNullOrWhiteSpace($item.value)){throw 'Job metadata must be explicit reviewed values, not secret aliases.'}
        $inputs[$entry.Key]=if($entry.Key -cin @('jobEnabled','mailEnabled')){$item.value -ceq 'true'}elseif($entry.Key -cin @('ingestionLagMinutes','completionDeadlineMinutes')){
            if($item.value -cnotmatch '\A[0-9]{1,3}\z'){throw 'Job readback minute values must be reviewed integers.'}
            [int]$item.value
        }else{$item.value}
    }
    Assert-ApimNotificationJobInputs $inputs
    if($inputs.subscriptionId -ine $ExpectedJobResourceId.Split('/')[2] -or
        -not $ExpectedIdentityId.StartsWith('/subscriptions/'+$inputs.subscriptionId+'/',[StringComparison]::OrdinalIgnoreCase) -or
        $inputs.imageDigest -cne $ExpectedImage.Split('@')[1]){
        throw 'Job identity/subscription/image metadata does not match the reviewed deployment.'
    }
}

function Assert-ApimNotificationJobReadback {
    param($Job,[ValidateSet('Disabled','Manual','Scheduled')][string]$Mode,[bool]$MailEnabled,
        [string]$ExpectedJobResourceId,[string]$ExpectedIdentityId,[string]$ExpectedImage,[string]$ExpectedConfigurationSha256)
    Assert-ApimNotificationJobBinding $Job $ExpectedJobResourceId $ExpectedIdentityId $ExpectedImage $ExpectedConfigurationSha256
    $configuration=$Job.properties.configuration
    $trigger=if($Mode -ceq 'Scheduled'){'Schedule'}else{'Manual'}
    $enablement=if($Mode -ceq 'Disabled'){'false'}else{'true'}
    $mail=if($MailEnabled){'true'}else{'false'}
    $environment=$Job.properties.template.containers[0].env
    if(($Mode -ceq 'Disabled' -and $MailEnabled) -or $configuration.triggerType -cne $trigger -or
        $configuration.replicaRetryLimit -ne 0 -or
        @($environment | Where-Object name -CEQ 'REPORT_JOB_ENABLED')[0].value -cne $enablement -or
        @($environment | Where-Object name -CEQ 'REPORT_MAIL_ENABLED')[0].value -cne $mail){
        throw 'Job trigger/enablement readback differs from the accepted mode.'
    }
    $active=if($Mode -ceq 'Scheduled'){$configuration.scheduleTriggerConfig}else{$configuration.manualTriggerConfig}
    if($active.parallelism -ne 1 -or $active.replicaCompletionCount -ne 1 -or
        ($Mode -ceq 'Scheduled' -and ($active.cronExpression -cne '0 12,13 * * *' -or $null -ne $configuration.manualTriggerConfig)) -or
        ($Mode -cne 'Scheduled' -and $null -ne $configuration.scheduleTriggerConfig) -or $null -ne $configuration.eventTriggerConfig){
        throw 'Job readback must use the reviewed UTC cron or real Manual single-replica configuration.'
    }
}

function New-ApimNotificationJobPausePatch {
    param($Job,[string]$ExpectedJobResourceId,[string]$ExpectedIdentityId,[string]$ExpectedImage,[string]$ExpectedConfigurationSha256)
    Assert-ApimNotificationJobBinding $Job $ExpectedJobResourceId $ExpectedIdentityId $ExpectedImage $ExpectedConfigurationSha256
    $template=ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Job.properties.template -Depth 100)))
    foreach($variable in $template.containers[0].env){
        if($variable.name -cin @('REPORT_JOB_ENABLED','REPORT_MAIL_ENABLED')){$variable.value='false'}
    }
    # GET redacts secret values; never replay its secret collection in a PATCH.
    @{properties=@{configuration=@{triggerType='Manual';replicaRetryLimit=0;scheduleTriggerConfig=$null;eventTriggerConfig=$null;manualTriggerConfig=@{parallelism=1;replicaCompletionCount=1}};template=$template}}
}

function Assert-ApimNotificationBuildHandoff {
    param($BuildResult,$Deployment)
    if($BuildResult -isnot [Collections.IDictionary] -or $BuildResult.schemaVersion -ne 1 -or
        $BuildResult.kind -cne 'acr-agent-pool-lifecycle-result' -or $BuildResult.mode -cne 'Execute' -or
        $BuildResult.operation -cne 'Build' -or $BuildResult.outcome -cne 'Succeeded' -or
        $BuildResult.lifecycleSucceeded -ne $true -or $BuildResult.cleanupVerified -ne $true -or
        $BuildResult.submissionAcknowledged -ne $true -or $BuildResult.noPush -ne $false -or
        $BuildResult.runId -cnotmatch '\A[A-Za-z0-9-]{1,64}\z' -or
        $BuildResult.publishedImage -cnotmatch '\A[a-z0-9][a-z0-9.-]*\.azurecr\.us/[a-z0-9][a-z0-9._/-]*@sha256:[0-9a-f]{64}\z' -or
        $BuildResult.target.cloudName -cne $Deployment.cloudName -or
        $BuildResult.target.subscriptionId -ine $Deployment.subscriptionId -or
        $BuildResult.target.registryResourceId -ine $Deployment.registryResourceId -or
        $BuildResult.publishedImage -cne $Deployment.jobImage){
        throw 'Build handoff must be the exact successfully published immutable image from the reviewed registry, with acknowledged run and confirmed idle cleanup.'
    }
}

function New-ApimNotificationDeploymentParameters {
    param($Deployment,[byte[]]$ConfigurationBytes,[byte[]]$CatalogBytes,[byte[]]$PricingBytes)
    Assert-ApimNotificationSchema (ConvertTo-Json -InputObject $Deployment -Depth 100) deployment
    $hash=Get-ManualPolicySha256 $ConfigurationBytes
    $configuration=Read-ApimNotificationConfiguration $ConfigurationBytes $hash
    $subscription=[guid]$Deployment.subscriptionId
    if($subscription -eq [guid]::Empty -or $subscription -ne [guid]$configuration.subscriptionId){
        throw 'Deployment and reporting configuration must use the same nonempty subscription.'
    }
    foreach($name in @('managedEnvironmentResourceId','registryResourceId','workspaceResourceId')){
        if(-not $Deployment[$name].StartsWith('/subscriptions/'+$subscription.ToString()+'/',[StringComparison]::OrdinalIgnoreCase)){
            throw 'Runtime foundations must belong to the reviewed subscription.'
        }
    }
    Assert-ApimNotificationReportInputs $configuration $CatalogBytes $PricingBytes
    $registryName=$Deployment.registryResourceId.Split('/')[-1]
    if($Deployment.jobImage.Split('/')[0] -notmatch ('\A'+[regex]::Escape($registryName)+'(?:-[a-z0-9]+)?\.azurecr\.us\z')){
        throw 'The pinned image host must belong to the approved government registry.'
    }
    $null=[datetime]::ParseExact($Deployment.firstBusinessDate,'yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
    $values=[ordered]@{
        namePrefix=$Deployment.namePrefix;location=$Deployment.location;jobImage=$Deployment.jobImage
        managedEnvironmentResourceId=$Deployment.managedEnvironmentResourceId;registryResourceId=$Deployment.registryResourceId
        workspaceResourceId=$Deployment.workspaceResourceId;jobLogSchema=$Deployment.jobLogSchema
        scopeAlias=$configuration.scopeAlias;configurationSha256=$hash
        configurationBase64=[Convert]::ToBase64String($ConfigurationBytes);catalogBase64=[Convert]::ToBase64String($CatalogBytes);pricingBase64=[Convert]::ToBase64String($PricingBytes)
        ingestionLagMinutes=$configuration.schedule.ingestionLagMinutes;completionDeadlineMinutes=$configuration.schedule.completionDeadlineMinutes
        firstBusinessDate=$Deployment.firstBusinessDate;jobMode='Disabled';mailSendingEnabled=$false;healthMonitoringEnabled=$false
        healthActionGroupName=$(if($Deployment.ContainsKey('healthActionGroupName')){$Deployment.healthActionGroupName}else{''})
        healthActionGroupResourceGroup=$(if($Deployment.ContainsKey('healthActionGroupResourceGroup')){$Deployment.healthActionGroupResourceGroup}else{$Deployment.resourceGroup})
    }
    $parameters=[ordered]@{};foreach($entry in $values.GetEnumerator()){$parameters[$entry.Key]=@{value=$entry.Value}}
    [ordered]@{'$schema'='https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#';contentVersion='1.0.0.0';parameters=$parameters}
}
