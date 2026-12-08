#requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\acr-agent-pool.ps1')
$directory=[IO.Directory]::CreateTempSubdirectory('acr-lifecycle-tests-').FullName
$script:checks=0
function Assert-Pool([bool]$Condition,[string]$Message){$script:checks++;if(-not $Condition){throw $Message}}
function Assert-PoolFailure([scriptblock]$Action,[string]$Pattern){
    $script:checks++;$message=$null
    try{$null=& $Action}catch{$message=$_.Exception.Message}
    if(-not $message -or $message -notmatch $Pattern){throw "Expected '$Pattern'; actual '$message'."}
}
function New-PoolFixture([string]$Scenario='Success',[string]$Tier='S1'){
    $target=@{cloudName='AzureUSGovernment';subscriptionId='11111111-1111-1111-1111-111111111111';resourceGroup='rg-fixture';registryName='fixtureacr';poolName='fixturepool'}
    $target.registryResourceId='/subscriptions/'+$target.subscriptionId+'/resourceGroups/'+$target.resourceGroup+'/providers/Microsoft.ContainerRegistry/registries/'+$target.registryName
    $target.poolResourceId=$target.registryResourceId+'/agentPools/'+$target.poolName
    $target.subnetResourceId='/subscriptions/'+$target.subscriptionId+'/resourceGroups/rg-fixture/providers/Microsoft.Network/virtualNetworks/fixture/subnets/build'
    $folder=Join-Path $directory ([guid]::NewGuid().ToString('N'));$null=[IO.Directory]::CreateDirectory($folder)
    [IO.File]::WriteAllText((Join-Path $folder 'record.txt'),'synthetic')
    $reviewPath=Join-Path $folder 'review.json'
    if($Tier -ceq 'S1'){
        Save-ManualPolicyJson $reviewPath @{schemaVersion=1;kind='acr-private-agent-pool-deployment-cost-review';target=$target;proposed=@{os='Linux';tier='S1';maximumAgents=1};artifacts=@(@{name='record.txt';sha256=(Get-FileHash -LiteralPath (Join-Path $folder 'record.txt') -Algorithm SHA256).Hash})}
    }else{
        $settings=@{schemaVersion=2;cloudName=$target.cloudName;subscriptionId=$target.subscriptionId;resourceGroup=$target.resourceGroup;
            registryName=$target.registryName;poolName=$target.poolName;subnetResourceId=$target.subnetResourceId;tier=$Tier}
        $settingsPath=Join-Path $folder 'tier-settings.json';Save-ManualPolicyJson $settingsPath $settings
        $reviewPath=New-AcrAgentPoolTargetReview $settingsPath (Join-Path $folder 'reviewed-target')
    }
    [IO.File]::WriteAllText((Join-Path $folder 'Dockerfile'),"FROM scratch`nCOPY marker.txt /marker.txt`n")
    [IO.File]::WriteAllText((Join-Path $folder 'marker.txt'),'synthetic build content')
    $manifest=New-AcrBuildContextManifest $folder Dockerfile @('Dockerfile','marker.txt') ApprovedPrivateAzure
    Save-ManualPolicyJson (Join-Path $folder 'context.json') $manifest
    $reportedTier=if($Scenario -ceq 'WrongTier'){if($Tier -ceq 'S1'){'S2'}else{'S1'}}else{$Tier}
    $initialState=if($Scenario -ceq 'FailedBefore'){'Failed'}elseif($Scenario -ceq 'InitializingBefore'){'Updating'}else{'Succeeded'}
    $state=@{scenario=$Scenario;tier=$reportedTier;count=$(if($Scenario -ceq 'AllocatedBefore'){1}else{0});poolState=$initialState;runStatus='Running';buildSubmitted=$false;cancelCalled=$false;calls=[Collections.ArrayList]::new();checkpoints=[Collections.ArrayList]::new();now=[DateTimeOffset]'2026-01-01T00:00:00Z'}
    $invoke={
        param($a)
        $null=$state.calls.Add(@($a))
        $value=$null;$code=0
        if($a[0] -ceq 'account'){$value=@{id=$target.subscriptionId;environmentName=$(if($state.scenario -ceq 'WrongAccount'){'AzureCloud'}else{'AzureUSGovernment'});state='Enabled'}}
        elseif($a[1] -ceq 'show'){$value=@{id=$target.registryResourceId;publicNetworkAccess='Disabled';sku=@{name='Premium'};loginServer=$(if($state.scenario -ceq 'WrongRegistryHost'){'other.azurecr.us'}else{$target.registryName+'.azurecr.us'})}}
        elseif($a[1] -ceq 'agentpool'){
            if($a[2] -ceq 'update'){
                $wanted=[int]$a[[array]::IndexOf($a,'--count')+1]
                if(($wanted -eq 1 -and $state.scenario -ceq 'ScaleUpUnknown') -or ($wanted -eq 0 -and $state.scenario -ceq 'ScaleDownFailure')){$code=1;$value=@{error='synthetic'}}
                else{
                    $state.count=$wanted
                    $state.poolState=if($wanted -eq 1 -and $state.scenario -ceq 'QuotaFailure'){'Failed'}elseif($wanted -eq 1 -and $state.scenario -ceq 'ReadinessTimeout'){'Updating'}else{'Succeeded'}
                    if($wanted -eq 1 -and $state.scenario -ceq 'EmptyScaleUpAck' -and $a -contains '--no-wait'){return @{exitCode=0;output=''}}
                    if($wanted -eq 1 -and $state.scenario -ceq 'WrongScaleUpAck'){$value=@{id='/different/resource'}}
                }
            }
            if($null -eq $value){$value=@{id=$target.poolResourceId;properties=@{count=$state.count;provisioningState=$state.poolState;os='Linux';tier=$state.tier;virtualNetworkSubnetResourceId=$target.subnetResourceId}}}
        }
        elseif($a[1] -ceq 'build'){
            $state.buildSubmitted=$true
            if($state.scenario -ceq 'UnknownSubmission'){$value=@{}}
            elseif($state.scenario -ceq 'MalformedSubmission'){return @{exitCode=0;output='not-json'}}
            else{$value=@{properties=@{runId='fixture-run'}}}
        }
        elseif($a[2] -ceq 'list-runs'){
            $status=$a[[array]::IndexOf($a,'--run-status')+1]
            if($status -ceq 'Running' -and $state.scenario -ceq 'ActiveBeforeDifferentCase'){$value=@(@{runId='other-run';agentPoolName=$target.poolName.ToUpperInvariant();status='Running'})}
            elseif($status -ceq 'Running' -and ($state.scenario -ceq 'ActiveBefore' -or ($state.scenario -ceq 'ActiveAfter' -and $state.buildSubmitted))){$value=@(@{runId='other-run';agentPoolName=$target.poolName;status='Running'})}
            elseif($state.scenario -ceq 'TruncatedInventory'){$value=@(1..100|ForEach-Object{@{runId=('other'+$_);agentPoolName='different';status='Running'}})}
            elseif($state.scenario -ceq 'OtherPoolActive'){$value=@(@{runId='different-run';agentPoolName='different';status='Running'})}
            else{$value=@()}
        }
        elseif($a[2] -ceq 'show-run'){
            $status=if($state.scenario -ceq 'BuildFailed'){'Failed'}elseif($state.scenario -in @('Timeout','CancelFailure','CancelPending')){$state.runStatus}else{'Succeeded'}
            $value=@{runId='fixture-run';agentPoolName=$(if($state.scenario -ceq 'WrongRunPool'){'different'}else{$target.poolName});status=$status}
            if($state.scenario -cne 'MissingImageOutput'){
                $image=@{registry=$target.registryName+'.azurecr.us';repository='fixture-image';tag='test';digest='sha256:'+('a'*64)}
                if($state.scenario -ceq 'WrongImageOutput'){$image.registry='other.azurecr.us'}
                if($state.scenario -ceq 'InvalidImageDigest'){$image.digest='sha256:invalid'}
                $value.outputImages=@(if($state.scenario -ceq 'DuplicateImageOutput'){$image;$image}else{$image})
            }
        }
        elseif($a[2] -ceq 'cancel-run'){
            $state.cancelCalled=$true
            if($state.scenario -ceq 'CancelFailure'){$code=1}
            elseif($state.scenario -cne 'CancelPending'){$state.runStatus='Canceled'}
            $value=@{}
        }else{throw 'Unexpected fixture operation.'}
        @{exitCode=$code;output=(ConvertTo-Json -InputObject $value -Depth 30 -Compress)}
    }.GetNewClosure()
    $clock={ $state.now }.GetNewClosure()
    $sleep={param($seconds)$state.now=$state.now.AddSeconds(60)}.GetNewClosure()
    $checkpoint={param($phase,$record)$null=$state.checkpoints.Add(@{phase=$phase;runId=$record.result.runId;beforeShowRun=@($state.calls|Where-Object{$_[2] -ceq 'show-run'}).Count -eq 0})}.GetNewClosure()
    $context=New-AcrPoolLifecycleContext $reviewPath $invoke $clock $sleep $checkpoint
    @{context=$context;state=$state;folder=$folder;manifest=(Join-Path $folder 'context.json');reviewFile=$reviewPath}
}
function Invoke-PoolFixture($Fixture,[switch]$Publish){
    Invoke-AcrAgentPoolBuild $Fixture.context $Fixture.folder $Fixture.manifest 'fixture-image:test' `
        -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveBuild -ApprovePrivateInputs -ApproveScaleToZero -ExclusiveUse `
        -PublishImage:$Publish -ApproveImagePublication:$Publish -MaxAllocationSeconds 300 -BuildTimeoutSeconds 300
}
try{
    $f=New-PoolFixture
    $plan=Invoke-AcrAgentPoolBuild $f.context $f.folder $f.manifest 'fixture-image:test'
    Assert-Pool ($plan.outcome -ceq 'PlanOnly' -and $f.state.calls.Count -eq 0) 'Plan must make no Azure or allocation calls.'
    $f=New-PoolFixture
    $result=Invoke-PoolFixture $f
    Assert-Pool ($result.outcome -ceq 'Succeeded' -and $result.lifecycleSucceeded -and $result.cleanupVerified -and $f.state.count -eq 0) 'Successful build must confirm owned idle-zero cleanup.'
    Assert-Pool (@($f.state.calls|Where-Object{$_[1] -ceq 'build'}).Count -eq 1) 'There must be exactly one build submission.'
    $build=@($f.state.calls|Where-Object{$_[1] -ceq 'build'})[0]
    Assert-Pool ($build -contains '--agent-pool' -and $build -contains '--no-push') 'Named pool and no-push must be defaults.'
    Assert-Pool ($f.state.checkpoints.Count -eq 6 -and $f.state.checkpoints[3].phase -ceq 'acknowledged-run' -and $f.state.checkpoints[3].beforeShowRun) 'Allocation intent/readiness/run identity and cleanup must be checkpointed before polling.'
    Assert-Pool ($build[[array]::IndexOf($build,'--platform')+1] -ceq 'linux/amd64') 'Notification builds must explicitly select Linux amd64.'
    $f=New-PoolFixture
    $null=Invoke-PoolFixture $f -Publish
    Assert-Pool (-not (@($f.state.calls|Where-Object{$_[1] -ceq 'build'})[0] -contains '--no-push')) 'Explicit approved publication may remove no-push.'
    Assert-Pool ($f.context.result.publishedImage -ceq ('fixtureacr.azurecr.us/fixture-image@sha256:'+('a'*64))) 'Publication must return the exact immutable digest from the acknowledged run.'
    foreach($scenario in @('MissingImageOutput','WrongImageOutput','InvalidImageDigest','DuplicateImageOutput')){
        $f=New-PoolFixture $scenario
        Assert-PoolFailure {Invoke-PoolFixture $f -Publish} 'Published-image'
        Assert-Pool ($f.context.result.outcome -ceq 'ImageOutputUnverified' -and -not $f.context.result.lifecycleSucceeded -and $f.context.result.cleanupVerified -and $f.state.count -eq 0) 'Unverified published output must fail explicitly while safely idling its terminal build.'
    }
    foreach($scenario in @('BuildFailed','QuotaFailure','Timeout')){
        $f=New-PoolFixture $scenario
        Assert-PoolFailure {Invoke-PoolFixture $f} 'did not succeed|provisioning failed'
        Assert-Pool ($f.context.result.cleanupVerified -and $f.state.count -eq 0) 'Known terminal/scale failure must retain failure but confirm safe idle cleanup.'
        if($scenario -ceq 'Timeout'){Assert-Pool $f.state.cancelCalled 'Timed-out known run must be cancelled by its acknowledged identity.'}
    }
    foreach($scenario in @('UnknownSubmission','MalformedSubmission','WrongRunPool','CancelFailure','CancelPending','ActiveAfter')){
        $f=New-PoolFixture $scenario
        Assert-PoolFailure {Invoke-PoolFixture $f} 'unresolved|active'
        Assert-Pool (-not $f.context.result.cleanupVerified -and $f.state.count -eq 1) 'Unknown/other-active work must never be shut down blindly.'
        Assert-Pool (@($f.state.calls|Where-Object{$_[1] -ceq 'build'}).Count -eq 1) 'Unknown outcomes must not repeat submission.'
    }
    foreach($scenario in @('AllocatedBefore','ActiveBefore','WrongAccount','TruncatedInventory','ScaleUpUnknown')){
        $f=New-PoolFixture $scenario
        Assert-PoolFailure {Invoke-PoolFixture $f} 'zero-agent|account|truncated|unknown'
        Assert-Pool (-not $f.state.buildSubmitted -and -not $f.context.result.cleanupVerified) 'Unowned/invalid conditions must not submit or perform cleanup.'
    }
    $f=New-PoolFixture 'ScaleDownFailure'
    Assert-PoolFailure {Invoke-PoolFixture $f} 'unknown'
    Assert-Pool (-not $f.context.result.cleanupVerified -and -not $f.context.result.lifecycleSucceeded -and $f.context.result.cleanupBlockedReason -ceq 'ScaleDownUnconfirmed' -and $f.state.count -eq 1) 'Lost scale-down acknowledgement must remain explicitly unconfirmed.'
    $f=New-PoolFixture 'OtherPoolActive'
    $result=Invoke-PoolFixture $f
    Assert-Pool ($result.lifecycleSucceeded -and $f.state.count -eq 0) 'Other pools must not be cancelled or mistaken for this pool activity.'
    $f=New-PoolFixture
    Assert-PoolFailure {Invoke-AcrAgentPoolBuild $f.context $f.folder $f.manifest 'fixture-image:test' -Execute} 'approvals'
    Assert-Pool ($f.state.calls.Count -eq 0) 'Missing approvals must fail before Azure calls.'
    $f.context.checkpoint=$null
    Assert-PoolFailure {Invoke-PoolFixture $f} 'checkpoints'
    Assert-Pool ($f.state.calls.Count -eq 0) 'Missing persistent checkpoint writer must fail before mutation.'
    $f=New-PoolFixture
    [IO.File]::WriteAllText((Join-Path $f.folder 'marker.txt'),'changed')
    Assert-PoolFailure {Invoke-PoolFixture $f} 'changed'
    Assert-Pool ($f.state.calls.Count -eq 0) 'Changed source must fail before allocation/upload.'
    $f=New-PoolFixture
    [IO.File]::WriteAllText((Join-Path $f.folder 'Dockerfile'),'FROM ubuntu:24.04')
    $manifest=New-AcrBuildContextManifest $f.folder Dockerfile @('Dockerfile','marker.txt') ApprovedPrivateAzure
    [IO.File]::WriteAllText($f.manifest,(ConvertTo-Json -InputObject $manifest -Depth 30))
    Assert-PoolFailure {Invoke-PoolFixture $f} 'private Government image'
    Assert-Pool ($f.state.calls.Count -eq 0) 'Public base must never allocate a worker.'
    foreach($reply in @('fixture-run',@{runId='fixture-run'},@{run_id='fixture-run'},@{properties=@{runId='fixture-run'}})){
        Assert-Pool ((Get-AcrRunAcknowledgement $reply $f.context) -ceq 'fixture-run') 'Known exact acknowledgement shapes must resolve, never latest run.'
    }
    Assert-PoolFailure {Get-AcrRunAcknowledgement @{} $f.context} 'acknowledged'
    Assert-PoolFailure {New-AcrBuildContextManifest $f.folder Dockerfile @('Dockerfile','../secret')} 'unsafe'
    Assert-PoolFailure {New-AcrBuildContextManifest $f.folder Dockerfile @('Dockerfile','credentials.pem')} 'excluded'
    Assert-PoolFailure {Invoke-AcrAgentPoolBuild $f.context $f.folder $f.manifest 'fixture/../image:test'} 'repository/tag'
    Assert-PoolFailure {Invoke-AcrAgentPoolBuild $f.context $f.folder $f.manifest 'another.azurecr.us/image:test'} 'registry hostname'
    $f=New-PoolFixture
    [IO.File]::WriteAllText((Join-Path $f.folder 'Dockerfile'),"FROM scratch`nRUN echo https://feed.example.invalid.evil/private/file`n")
    $manifest=New-AcrBuildContextManifest $f.folder Dockerfile @('Dockerfile','marker.txt') ApprovedPrivateAzure @() @('https://feed.example.invalid/private')
    [IO.File]::WriteAllText($f.manifest,(ConvertTo-Json -InputObject $manifest -Depth 30))
    Assert-PoolFailure {Invoke-PoolFixture $f} 'exact approved'
    Assert-Pool ($f.state.calls.Count -eq 0) 'Feed host-prefix confusion must fail before allocation.'
    $f=New-PoolFixture 'AllocatedBefore'
    $result=Set-AcrAgentPoolIdle $f.context -Execute -ApproveScaleToZero -ExclusiveUse
    Assert-Pool ($result.outcome -ceq 'IdleVerified' -and $f.state.count -eq 0) 'Authorized setup idle procedure must confirm zero.'
    $f=New-PoolFixture 'ActiveBefore'
    Assert-PoolFailure {Set-AcrAgentPoolIdle $f.context -Execute -ApproveScaleToZero -ExclusiveUse} 'active'
    Assert-Pool ($f.state.count -eq 0) 'Idle helper must not mutate active work.'
    $f=New-PoolFixture
    $settings=@{schemaVersion=1;cloudName=$f.context.target.cloudName;subscriptionId=$f.context.target.subscriptionId;
        resourceGroup=$f.context.target.resourceGroup;registryName=$f.context.target.registryName;
        poolName=$f.context.target.poolName;subnetResourceId=$f.context.target.subnetResourceId}
    $settingsPath=Join-Path $f.folder 'settings-input.json';Save-ManualPolicyJson $settingsPath $settings
    $targetFolder=Join-Path $f.folder 'new-target'
    $newReview=New-AcrAgentPoolTargetReview $settingsPath $targetFolder
    $newContext=New-AcrPoolLifecycleContext $newReview $f.context.invoke $f.context.clock $f.context.sleep $f.context.checkpoint
    Assert-Pool ($newContext.target.poolResourceId -ceq $f.context.target.poolResourceId) 'New environment review must pin the exact target without Azure calls.'
    Assert-PoolFailure {New-AcrAgentPoolTargetReview $settingsPath $targetFolder} 'already exists'
    [IO.File]::WriteAllText((Join-Path $targetFolder 'settings.json'),'changed')
    Assert-PoolFailure {New-AcrPoolLifecycleContext $newReview} 'changed'
    $badTarget=$f.context.target.Clone();$badTarget.subnetResourceId=$null
    Assert-PoolFailure {Assert-AcrAgentPoolTarget $badTarget} 'identifiers'
    foreach($tier in @('S1','S2','S3')){
        $spec=Get-AcrAgentPoolTierConfiguration $tier
        $expectedCpu=@{S1=2;S2=4;S3=8};$expectedMemory=@{S1=3;S2=8;S3=16}
        Assert-Pool ($spec.vcpusPerAgent -eq $expectedCpu[$tier] -and $spec.memoryGbPerAgent -eq $expectedMemory[$tier]) 'Standard-tier resource budgets must be exact.'
        $f=New-PoolFixture Success $tier
        $plan=Invoke-AcrAgentPoolBuild $f.context $f.folder $f.manifest 'fixture-image:test'
        Assert-Pool ($plan.tier -ceq $tier -and $f.state.calls.Count -eq 0) 'Every tier must plan without Azure calls and retain its reviewed tier.'
        $result=Invoke-PoolFixture $f
        Assert-Pool ($result.tier -ceq $tier -and $result.lifecycleSucceeded -and $result.cleanupVerified -and $f.state.count -eq 0) 'Every reviewed standard tier must complete the same guarded lifecycle.'
        foreach($scenario in @('WrongTier','ActiveBefore','AllocatedBefore','WrongAccount')){
            $f=New-PoolFixture $scenario $tier
            Assert-PoolFailure {Invoke-PoolFixture $f} 'signature|zero-agent|account'
            Assert-Pool (-not $f.state.buildSubmitted -and @($f.state.calls|Where-Object {$_[2] -ceq 'update'}).Count -eq 0) 'Wrong-tier/unowned/active conditions must not allocate or submit.'
        }
        $f=New-PoolFixture QuotaFailure $tier
        Assert-PoolFailure {Invoke-PoolFixture $f} 'provisioning failed'
        Assert-Pool ($f.context.result.cleanupVerified -and $f.state.count -eq 0 -and -not $f.state.buildSubmitted) 'Known readiness failure on every tier must retain failure and safely idle.'
        $f=New-PoolFixture UnknownSubmission $tier
        Assert-PoolFailure {Invoke-PoolFixture $f} 'unresolved'
        Assert-Pool ($f.state.count -eq 1 -and -not $f.context.result.cleanupVerified) 'Every tier must preserve unresolved work instead of unsafe cleanup.'
        $f=New-PoolFixture AllocatedBefore $tier
        $result=Set-AcrAgentPoolIdle $f.context -Execute -ApproveScaleToZero -ExclusiveUse
        Assert-Pool ($result.outcome -ceq 'IdleVerified' -and $f.state.count -eq 0) 'Idle helper must honor every exact reviewed tier.'
    }
    foreach($tier in @('I6','Standard_D2ds_v7','s2','')){
        Assert-PoolFailure {Get-AcrAgentPoolTierConfiguration $tier} 'exactly S1, S2 or S3'
    }
    foreach($tier in @('S1','S2','S3')){
        $f=New-PoolFixture
        $settings=@{schemaVersion=2;cloudName=$f.context.target.cloudName;subscriptionId=$f.context.target.subscriptionId;
            resourceGroup=$f.context.target.resourceGroup;registryName=$f.context.target.registryName;
            poolName=$f.context.target.poolName;subnetResourceId=$f.context.target.subnetResourceId;tier=$tier}
        $settingsPath=Join-Path $f.folder 'explicit-tier.json';Save-ManualPolicyJson $settingsPath $settings
        $reviewPath=New-AcrAgentPoolTargetReview $settingsPath (Join-Path $f.folder 'explicit-tier-review')
        $f.context=New-AcrPoolLifecycleContext $reviewPath $f.context.invoke $f.context.clock $f.context.sleep $f.context.checkpoint
        $f.state.tier=$tier
        Assert-Pool ($f.context.tier -ceq $tier) 'Version-2 settings must pin every supported tier, including explicit S1.'
        $result=Invoke-PoolFixture $f
        Assert-Pool ($result.tier -ceq $tier -and $result.cleanupVerified) 'Every version-2 target must support the same exact-tier lifecycle.'
    }
    $f=New-PoolFixture Success S2
    $settingsPath=Join-Path (Split-Path -Parent $f.reviewFile) 'settings.json'
    $changedSettings=Read-AcrPoolJson ([IO.File]::ReadAllText($settingsPath));$changedSettings.tier='S3'
    [IO.File]::WriteAllText($settingsPath,(ConvertTo-Json -InputObject $changedSettings -Depth 30))
    Assert-PoolFailure {New-AcrPoolLifecycleContext $f.reviewFile} 'artifacts changed'
    $f=New-PoolFixture
    $legacy=Read-AcrPoolJson ([IO.File]::ReadAllText($f.reviewFile));$legacy.proposed.tier='S2'
    [IO.File]::WriteAllText($f.reviewFile,(ConvertTo-Json -InputObject $legacy -Depth 30))
    Assert-PoolFailure {New-AcrPoolLifecycleContext $f.reviewFile} 'legacy reviews remain S1-only'
    foreach($tamper in @('Tier','Target','Resources','Version')){
        $f=New-PoolFixture Success S2
        $review=Read-AcrPoolJson ([IO.File]::ReadAllText($f.reviewFile))
        switch($tamper){
            'Tier' {$review.proposed.tier='S3'}
            'Target' {$review.target.poolName='otherpool';$review.target.poolResourceId=$review.target.registryResourceId+'/agentPools/otherpool'}
            'Resources' {$review.proposed.vcpusPerAgent=2}
            'Version' {$review.schemaVersion=1;$review.proposed.tier='S1'}
        }
        [IO.File]::WriteAllText($f.reviewFile,(ConvertTo-Json -InputObject $review -Depth 30))
        Assert-PoolFailure {New-AcrPoolLifecycleContext $f.reviewFile} 'pinned versioned settings|tier resources'
    }
    foreach($invalid in @('MissingTier','UnknownTier','LegacyExtraTier','UnknownVersion')){
        $f=New-PoolFixture Success S2
        $settings=Read-AcrPoolJson ([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $f.reviewFile) 'settings.json')))
        switch($invalid){
            'MissingTier' {$settings.Remove('tier')}
            'UnknownTier' {$settings.tier='I6'}
            'LegacyExtraTier' {$settings.schemaVersion=1}
            'UnknownVersion' {$settings.schemaVersion=3}
        }
        $path=Join-Path $f.folder 'invalid-settings.json';Save-ManualPolicyJson $path $settings
        Assert-PoolFailure {New-AcrAgentPoolTargetReview $path (Join-Path $f.folder 'invalid-review')} 'exact versioned fields|exactly S1|schema version'
        Assert-Pool (-not (Test-Path -LiteralPath (Join-Path $f.folder 'invalid-review'))) 'Invalid tier/version inputs must fail before creating output.'
    }
    $f=New-PoolFixture
    Assert-PoolFailure {Invoke-AcrAgentPoolBuild $f.context $f.folder $f.manifest 'fixture-image:test' -Execute -ApproveAgentAllocation -ApproveBuild -ApprovePrivateInputs -ApproveScaleToZero -ExclusiveUse} 'capacity-owner clearance'
    Assert-Pool ($f.state.calls.Count -eq 0 -and -not $f.state.buildSubmitted) 'Pending capacity must fail before any Azure build or allocation call.'
    foreach($tier in @('S1','S2','S3')){
        $f=New-PoolFixture Success $tier
        $plan=Invoke-AcrAgentPoolReadiness $f.context
        Assert-Pool ($plan.operation -ceq 'Readiness' -and $plan.outcome -ceq 'PlanOnly' -and -not $plan.capacityClearanceAttested -and $f.state.calls.Count -eq 0) 'Readiness plans must be local-only while capacity is pending.'
        $result=Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse -MaxAllocationSeconds 300
        Assert-Pool ($result.outcome -ceq 'Ready' -and $result.readinessVerified -and $result.cleanupVerified -and $result.lifecycleSucceeded -and -not $result.buildSubmitted -and $f.state.count -eq 0) 'Each tier readiness probe must confirm ready then idle without any build/upload.'
        Assert-Pool (($f.state.checkpoints.phase -join ',') -ceq 'scale-up-requested,owned-scale-up,ready-confirmed,scale-down-requested,idle-confirmed') 'Readiness must retain exact allocation intent, readiness and shutdown checkpoints.'
        Assert-Pool (@($f.state.calls|Where-Object {$_[1] -ceq 'build'}).Count -eq 0 -and @($f.state.calls|Where-Object {$_[2] -ceq 'update'}).Count -eq 2) 'Readiness must submit only one scale-up and one scale-down.'
        foreach($scenario in @('WrongTier','WrongRegistryHost','ActiveBefore','ActiveBeforeDifferentCase','AllocatedBefore','FailedBefore','InitializingBefore','TruncatedInventory')){
            $f=New-PoolFixture $scenario $tier
            Assert-PoolFailure {Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse} 'signature|registry|zero-agent|truncated'
            Assert-Pool (@($f.state.calls|Where-Object {$_[2] -ceq 'update'}).Count -eq 0) 'Invalid/unowned readiness starts must never mutate.'
        }
        $f=New-PoolFixture QuotaFailure $tier
        Assert-PoolFailure {Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse} 'provisioning failed'
        Assert-Pool ($f.context.result.outcome -ceq 'ReadinessFailed' -and $f.context.result.cleanupVerified -and -not $f.context.result.lifecycleSucceeded -and $f.state.count -eq 0) 'Known readiness failure must retain failure and prove safe idle cleanup.'
        $f=New-PoolFixture FailedBefore $tier
        Assert-PoolFailure {Set-AcrAgentPoolIdle $f.context -Execute -ApproveScaleToZero -ExclusiveUse} 'explicit recovery'
        Assert-PoolFailure {Set-AcrAgentPoolIdle $f.context -Execute -ApproveScaleToZero -ExclusiveUse -RecoverFailedInitialization} 'own explicit'
        Assert-Pool (@($f.state.calls|Where-Object {$_[2] -ceq 'update'}).Count -eq 0) 'Recovery must not be inferred from a failed zero-agent resource.'
        $result=Set-AcrAgentPoolIdle $f.context -Execute -ApproveScaleToZero -ExclusiveUse -RecoverFailedInitialization -ApproveFailedInitializationRecovery
        Assert-Pool ($result.outcome -ceq 'IdleVerified' -and $result.cleanupVerified -and $result.resourceChanged -and $f.state.poolState -ceq 'Succeeded') 'Explicit approved failed-initialization recovery must verify zero and Succeeded.'
        Assert-Pool (@($f.state.calls|Where-Object {$_[2] -ceq 'update' -and $_[[array]::IndexOf($_,'--count')+1] -cne '0'}).Count -eq 0) 'Recovery must never request positive allocation.'
    }
    foreach($scenario in @('ScaleUpUnknown','WrongScaleUpAck','ReadinessTimeout','ScaleDownFailure')){
        $f=New-PoolFixture $scenario
        Assert-PoolFailure {Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse -MaxAllocationSeconds 300} 'unknown|acknowledgement|unresolved'
        Assert-Pool (-not $f.context.result.cleanupVerified -and -not $f.context.result.lifecycleSucceeded) 'Unknown requests/timeouts/failed cleanup must never be reported successful.'
        if($scenario -cne 'ScaleDownFailure'){Assert-Pool (@($f.state.calls|Where-Object {$_[2] -ceq 'update' -and $_[[array]::IndexOf($_,'--count')+1] -ceq '0'}).Count -eq 0) 'Unresolved allocation/readback must not be shut down or replayed.'}
    }
    $f=New-PoolFixture EmptyScaleUpAck
    $result=Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse
    Assert-Pool ($result.readinessVerified -and $result.cleanupVerified) 'Documented no-wait empty acknowledgement still requires real exact-state readback.'
    $f=New-PoolFixture
    Assert-PoolFailure {Invoke-AcrAgentPoolReadiness $f.context -Execute -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse} 'capacity-owner clearance'
    Assert-PoolFailure {Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable} 'approvals'
    Assert-Pool ($f.state.calls.Count -eq 0) 'Missing capacity/allocation approvals must fail before Azure reads or writes.'
    $f.context.checkpoint=$null
    Assert-PoolFailure {Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse} 'checkpoints'
    Assert-PoolFailure {Set-AcrAgentPoolIdle $f.context -Execute -ApproveScaleToZero -ExclusiveUse} 'checkpoints'
    $f=New-PoolFixture Success S2
    $resultPath=Join-Path $f.folder 'probe-result.json'
    $fileContext=New-AcrPoolFileLifecycleContext $f.reviewFile $resultPath -Execute
    $fileContext.invoke=$f.context.invoke;$fileContext.clock=$f.context.clock;$fileContext.sleep=$f.context.sleep
    Assert-Pool (-not (Test-Path -LiteralPath ($resultPath+'.cli'))) 'File context preparation must not create evidence directories or call Azure.'
    $result=Invoke-AcrAgentPoolReadiness $fileContext -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse
    Save-ManualPolicyJson $fileContext.resultFile $result
    Assert-Pool ((Test-Path -LiteralPath ($resultPath+'.ready-confirmed.json')) -and (Test-Path -LiteralPath ($resultPath+'.idle-confirmed.json'))) 'File-backed readiness must persist exact ready and idle checkpoints.'
    $records=@(Get-ChildItem -LiteralPath ($resultPath+'.cli') -File|ForEach-Object {Read-AcrPoolJson ([IO.File]::ReadAllText($_.FullName))})
    Assert-Pool ($records.Count -eq $f.state.calls.Count -and @($records|Where-Object {$_.arguments -contains '--count'}).Count -eq 2) 'Every CLI reply, including scale acknowledgements, must be retained only in controlled evidence.'
    Assert-PoolFailure {New-AcrPoolFileLifecycleContext $f.reviewFile $resultPath -Execute} 'already exists'
    $f=New-PoolFixture
    $f.context.cliEvidence={param($arguments,$reply)throw 'synthetic evidence write failure'}
    Assert-PoolFailure {Invoke-AcrAgentPoolReadiness $f.context -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveScaleToZero -ExclusiveUse} 'evidence write failure'
    Assert-Pool (@($f.state.calls|Where-Object {$_[2] -ceq 'update'}).Count -eq 0) 'Diagnostic persistence failure before allocation must stop execution, not silently continue.'
    foreach($entry in @('invoke-acr-agent-pool-readiness.ps1','invoke-acr-agent-pool-build.ps1','set-acr-agent-pool-idle.ps1')){
        $f=New-PoolFixture
        $scriptPath=Join-Path (Split-Path -Parent $PSScriptRoot) $entry
        $fakeBootstrap=Join-Path $f.folder 'forbidden-bootstrap.ps1'
        [IO.File]::WriteAllText($fakeBootstrap,"throw 'Unexpected local-tool invocation'`n")
        $arguments=@{ReviewFile=$f.reviewFile;LocalToolsScript=$fakeBootstrap}
        if($entry -ceq 'invoke-acr-agent-pool-build.ps1'){$arguments.ContextManifestFile=$f.manifest;$arguments.SourceRoot=$f.folder;$arguments.ImageTag='fixture-image:test'}
        $null=& $scriptPath @arguments
        Assert-Pool ($f.state.calls.Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $f.folder 'result.json.cli'))) 'Public entry points must plan without loading tools, allocating or writing CLI evidence.'
        if($entry -cne 'set-acr-agent-pool-idle.ps1'){
            Assert-PoolFailure {& $scriptPath @arguments -Execute -ResultFile (Join-Path $f.folder 'result.json')} 'capacity-owner clearance'
        }else{
            Assert-PoolFailure {& $scriptPath @arguments -Execute} 'fresh result path'
        }
    }
    $contextPreparer=Join-Path (Split-Path -Parent $PSScriptRoot) 'prepare-acr-agent-pool-build-context.ps1'
    $f=New-PoolFixture
    $output=Join-Path $f.folder 'context-draft.json'
    $null=& $contextPreparer -SourceRoot $f.folder -DockerfileRelativePath Dockerfile -Files @('Dockerfile','marker.txt') -OutputFile $output
    $draft=Read-AcrPoolJson ([IO.File]::ReadAllText($output))
    Assert-Pool ($draft.inputPolicy -ceq 'ReviewRequired' -and $draft.files.Count -eq 2 -and $f.state.calls.Count -eq 0) 'Context preparation must default to a local review-required exact allowlist.'
    Assert-PoolFailure {& $contextPreparer -SourceRoot $f.folder -DockerfileRelativePath Dockerfile -Files @('Dockerfile','marker.txt') -OutputFile $output} 'already exists'
    $output=Join-Path $f.folder 'context-approved.json'
    Assert-PoolFailure {& $contextPreparer -SourceRoot $f.folder -DockerfileRelativePath Dockerfile -Files @('Dockerfile','marker.txt') -OutputFile $output -InputPolicy ApprovedPrivateAzure} 'owner approval'
    Assert-Pool (-not (Test-Path -LiteralPath $output)) 'Missing input approval must not leave an approved-looking manifest.'
    $null=& $contextPreparer -SourceRoot $f.folder -DockerfileRelativePath Dockerfile -Files @('Dockerfile','marker.txt') -OutputFile $output -InputPolicy ApprovedPrivateAzure -ApprovePrivateInputs
    $approved=Read-AcrPoolJson ([IO.File]::ReadAllText($output))
    Assert-Pool ($approved.inputPolicy -ceq 'ApprovedPrivateAzure' -and $approved.files.Count -eq 2 -and $f.state.calls.Count -eq 0) 'Explicit private-context preparation must validate the exact local snapshot without Azure.'
    $f=New-PoolFixture
    [IO.File]::WriteAllText((Join-Path $f.folder 'Dockerfile'),'FROM ubuntu:24.04')
    $output=Join-Path $f.folder 'unsafe-approved.json'
    Assert-PoolFailure {& $contextPreparer -SourceRoot $f.folder -DockerfileRelativePath Dockerfile -Files @('Dockerfile','marker.txt') -OutputFile $output -InputPolicy ApprovedPrivateAzure -ApprovePrivateInputs} 'private Government image'
    Assert-Pool (-not (Test-Path -LiteralPath $output) -and $f.state.calls.Count -eq 0) 'Forbidden public inputs must not produce an approved-looking output or query Azure.'
    $f=New-PoolFixture
    $privateBase='fixtureacr.azurecr.us/runtime@sha256:'+('a'*64)
    [IO.File]::WriteAllText((Join-Path $f.folder 'Dockerfile'),("FROM "+$privateBase+"`nCOPY marker.txt /marker.txt`n"))
    $output=Join-Path $f.folder 'private-base-context.json'
    $null=& $contextPreparer -SourceRoot $f.folder -DockerfileRelativePath Dockerfile -Files @('Dockerfile','marker.txt') -OutputFile $output -InputPolicy ApprovedPrivateAzure -ApprovePrivateInputs -PrivateBaseImages @($privateBase)
    $approved=Read-AcrPoolJson ([IO.File]::ReadAllText($output))
    Assert-Pool ($approved.privateBaseImages.Count -eq 1 -and $approved.privateBaseImages[0] -ceq $privateBase) 'A reviewed digest-pinned Government base must be preserved exactly.'
}finally{[IO.Directory]::Delete($directory,$true)}
Write-Host "ACR lifecycle mocked checks passed: $script:checks. No real Azure, quota, agent or image operation."
