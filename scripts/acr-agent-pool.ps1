#requires -Version 7.6
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'manual-policy-rollout-helpers.ps1')

function Read-AcrPoolJson {
    param([string]$Text)
    if([string]::IsNullOrWhiteSpace($Text) -or [Text.Encoding]::UTF8.GetByteCount($Text) -gt 8388608){throw 'ACR control JSON must be nonempty and at most 8 MiB; contents suppressed.'}
    try{
        $document=[Text.Json.JsonDocument]::Parse($Text)
        try{if($document.RootElement.ValueKind -notin @([Text.Json.JsonValueKind]::Object,[Text.Json.JsonValueKind]::Array,[Text.Json.JsonValueKind]::String)){throw 'ACR response must contain an acknowledged object, array or run string.'}}
        finally{$document.Dispose()}
    }catch [Text.Json.JsonException]{throw 'ACR response JSON is malformed; contents suppressed.'}
    ConvertFrom-Json -InputObject $Text -AsHashtable -Depth 100 -NoEnumerate -DateKind String
}

function Assert-AcrControlledOutputPath {
    param([string]$Path)
    $full=[IO.Path]::GetFullPath($Path)
    $ancestor=Split-Path -Parent $full
    while($ancestor){
        if(Test-Path -LiteralPath $ancestor){
            if((Get-Item -LiteralPath $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Controlled output must not traverse reparse points.'}
        }
        $next=Split-Path -Parent $ancestor
        if($next -ceq $ancestor){break}
        $ancestor=$next
    }
    $repo=Split-Path -Parent $PSScriptRoot
    if((Test-Path -LiteralPath (Join-Path $repo '.git')) -and $full.StartsWith($repo+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){
        & git --no-pager -C $repo check-ignore -q -- $full
        if($LASTEXITCODE -ne 0){throw 'Populated controlled output inside the checkout must be Git-ignored before writing.'}
    }
}

function Assert-AcrAgentPoolTarget {
    param($Target)
    if($Target -isnot [Collections.IDictionary] -or $Target.cloudName -cne 'AzureUSGovernment' -or
        $Target.subnetResourceId -isnot [string] -or
        [guid]$Target.subscriptionId -eq [guid]::Empty -or $Target.registryName -cnotmatch '\A[a-zA-Z0-9]{5,50}\z' -or
        $Target.poolName -cnotmatch '\A[a-zA-Z0-9]{5,20}\z' -or $Target.resourceGroup -cnotmatch '\A[A-Za-z0-9._()-]{1,90}\z' -or
        $Target.registryResourceId -ine ('/subscriptions/'+$Target.subscriptionId+'/resourceGroups/'+$Target.resourceGroup+'/providers/Microsoft.ContainerRegistry/registries/'+$Target.registryName) -or
        $Target.poolResourceId -ine ($Target.registryResourceId+'/agentPools/'+$Target.poolName) -or
        -not $Target.subnetResourceId.StartsWith('/subscriptions/'+$Target.subscriptionId+'/',[StringComparison]::OrdinalIgnoreCase)){
        throw 'ACR lifecycle target identifiers do not match the exact reviewed Government subscription/registry/pool.'
    }
}

function Get-AcrAgentPoolTierConfiguration {
    param([string]$Tier)
    switch -CaseSensitive ($Tier) {
        'S1' { @{tier='S1';vcpusPerAgent=2;memoryGbPerAgent=3};return }
        'S2' { @{tier='S2';vcpusPerAgent=4;memoryGbPerAgent=8};return }
        'S3' { @{tier='S3';vcpusPerAgent=8;memoryGbPerAgent=16};return }
        default { throw 'Reviewed pool tier must be exactly S1, S2 or S3; no VM-family or automatic tier fallback is supported.' }
    }
}

function ConvertFrom-AcrAgentPoolTargetSettings {
    param($Settings)
    $keys=@('schemaVersion','cloudName','subscriptionId','resourceGroup','registryName','poolName','subnetResourceId')
    if($Settings -isnot [Collections.IDictionary] -or $Settings.schemaVersion -notin @(1,2)){
        throw 'Pool target settings require a supported schema version.'
    }
    if($Settings.schemaVersion -eq 2){$keys+=@('tier')}
    if($Settings.Count -ne $keys.Count -or @($Settings.Keys|Where-Object {$_ -cnotin $keys}).Count){
        throw 'Pool target settings require the exact versioned fields, without unreviewed extras.'
    }
    $tier=Get-AcrAgentPoolTierConfiguration $(if($Settings.schemaVersion -eq 2){$Settings.tier}else{'S1'})
    $target=@{cloudName=$Settings.cloudName;subscriptionId=$Settings.subscriptionId;resourceGroup=$Settings.resourceGroup;
        registryName=$Settings.registryName;poolName=$Settings.poolName;subnetResourceId=$Settings.subnetResourceId}
    $target.registryResourceId='/subscriptions/'+$target.subscriptionId+'/resourceGroups/'+$target.resourceGroup+'/providers/Microsoft.ContainerRegistry/registries/'+$target.registryName
    $target.poolResourceId=$target.registryResourceId+'/agentPools/'+$target.poolName
    Assert-AcrAgentPoolTarget $target
    @{schemaVersion=$Settings.schemaVersion;target=$target;tier=$tier}
}

function New-AcrAgentPoolTargetReview {
    param([string]$SettingsFile,[string]$OutputDirectory)
    $bytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $SettingsFile).Path)
    $settings=ConvertFrom-AcrAgentPoolTargetSettings (Read-AcrPoolJson ([Text.UTF8Encoding]::new($false,$true).GetString($bytes)))
    if(Test-Path -LiteralPath $OutputDirectory){throw 'Controlled target-review output directory already exists; never overwrite a prior review.'}
    foreach($name in @('settings.json','review.json')){Assert-AcrControlledOutputPath (Join-Path $OutputDirectory $name)}
    $null=New-Item -ItemType Directory -Path $OutputDirectory -ErrorAction Stop
    $stream=[IO.File]::Open((Join-Path $OutputDirectory 'settings.json'),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try{$stream.Write($bytes)}finally{$stream.Dispose()}
    $proposed=@{os='Linux';tier=$settings.tier.tier;maximumAgents=1;initialCreationCount=1;idleCount=0}
    if($settings.schemaVersion -eq 2){
        $proposed.vcpusPerAgent=$settings.tier.vcpusPerAgent
        $proposed.memoryGbPerAgent=$settings.tier.memoryGbPerAgent
    }
    $review=@{schemaVersion=$settings.schemaVersion;kind='acr-reviewed-agent-pool-target';target=$settings.target;proposed=$proposed;
        approvalGranted=$false;actualRuntimeVerified=$false;artifacts=@(@{name='settings.json';sha256=(Get-ManualPolicySha256 $bytes)})}
    $path=Join-Path $OutputDirectory 'review.json'
    Save-ManualPolicyJson $path $review
    $path
}

function New-AcrPoolLifecycleContext {
    param([string]$ReviewFile,[scriptblock]$CliInvoker,[scriptblock]$Clock={ [DateTimeOffset]::UtcNow },
        [scriptblock]$Sleep={param($Seconds) Start-Sleep -Seconds $Seconds},[scriptblock]$Checkpoint,[scriptblock]$CliEvidenceWriter)
    $path=(Resolve-Path -LiteralPath $ReviewFile -ErrorAction Stop).Path
    $review=Read-AcrPoolJson ([IO.File]::ReadAllText($path))
    if($review.schemaVersion -notin @(1,2) -or $review.kind -cnotin @('acr-private-agent-pool-deployment-cost-review','acr-reviewed-agent-pool-target') -or
        ($review.schemaVersion -eq 1 -and $review.proposed.tier -cne 'S1') -or
        ($review.kind -ceq 'acr-private-agent-pool-deployment-cost-review' -and $review.schemaVersion -ne 1) -or
        $review.target.cloudName -cne 'AzureUSGovernment' -or
        $review.proposed.os -cne 'Linux' -or $review.proposed.maximumAgents -ne 1){
        throw 'ACR lifecycle requires a reviewed private Government single-agent standard-tier pool; legacy reviews remain S1-only.'
    }
    $tier=Get-AcrAgentPoolTierConfiguration $review.proposed.tier
    $target=$review.target
    Assert-AcrAgentPoolTarget $target
    if($review.artifacts -isnot [array] -or -not $review.artifacts.Count){throw 'Pool review must pin at least its controlled target/source artifact.'}
    foreach($artifact in $review.artifacts){
        if($artifact.name -cnotmatch '\A[A-Za-z0-9._-]+\z'){throw 'Review artifact path must be a local simple file name.'}
        $file=Join-Path (Split-Path -Parent $path) $artifact.name
        if((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -cne $artifact.sha256){throw 'ACR review artifacts changed; rebuild the review before execution.'}
    }
    if($review.kind -ceq 'acr-reviewed-agent-pool-target'){
        if(@($review.artifacts|Where-Object {$_.name -ceq 'settings.json'}).Count -ne 1){throw 'Target review must pin exactly one settings.json artifact.'}
        $settings=ConvertFrom-AcrAgentPoolTargetSettings (Read-AcrPoolJson ([IO.File]::ReadAllText((Join-Path (Split-Path -Parent $path) 'settings.json'))))
        if($settings.schemaVersion -ne $review.schemaVersion -or $settings.tier.tier -cne $tier.tier -or
            $target.Count -ne $settings.target.Count -or @($settings.target.Keys|Where-Object {$target[$_] -cne $settings.target[$_]}).Count){
            throw 'Reviewed target/tier differs from the pinned versioned settings; prepare and approve a new review.'
        }
        if($review.schemaVersion -eq 2 -and ($review.proposed.vcpusPerAgent -ne $tier.vcpusPerAgent -or
            $review.proposed.memoryGbPerAgent -ne $tier.memoryGbPerAgent -or $review.proposed.initialCreationCount -ne 1 -or $review.proposed.idleCount -ne 0)){
            throw 'Reviewed tier resources or one-agent/idle limits differ from the supported standard-tier contract.'
        }
    }
    if(-not $CliInvoker){
        $CliInvoker={param($arguments)$output=& az @arguments 2>&1;@{exitCode=$LASTEXITCODE;output=($output -join "`n")}}
    }
    @{
        target=$target;tier=$tier.tier;invoke=$CliInvoker;clock=$Clock;sleep=$Sleep;checkpoint=$Checkpoint;cliEvidence=$CliEvidenceWriter;lastNow=$null
        result=[ordered]@{schemaVersion=1;kind='acr-agent-pool-lifecycle-result';mode='Plan';operation='NotExecuted';tier=$tier.tier;
            target=$target;reviewSha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash;capacityClearanceAttested=$false;
            outcome='NotExecuted';lifecycleSucceeded=$false;readinessVerified=$false;buildSubmitted=$false;imageTag=$null;publishedImage=$null;
            runId=$null;submissionAcknowledged=$false;ownedScaleUp=$false;cleanupVerified=$false;cleanupBlockedReason=$null;noPush=$true}
    }
}

function New-AcrPoolFileLifecycleContext {
    param([string]$ReviewFile,[string]$ResultFile,[switch]$Execute)
    if($Execute -and [string]::IsNullOrWhiteSpace($ResultFile)){throw 'Execute requires a fresh result path in the approved controlled output folder.'}
    $context=New-AcrPoolLifecycleContext $ReviewFile
    if(-not $ResultFile){return $context}
    $full=[IO.Path]::GetFullPath($ResultFile)
    if(-not (Test-Path -LiteralPath (Split-Path -Parent $full) -PathType Container)){throw 'Controlled output directory must already exist and be approved.'}
    foreach($suffix in @('','.scale-up-requested.json','.owned-scale-up.json','.ready-confirmed.json',
        '.acknowledged-run.json','.scale-down-requested.json','.idle-confirmed.json','.cli')){
        if(Test-Path -LiteralPath ($full+$suffix)){throw 'Controlled output/checkpoint/evidence already exists; never replay an unresolved lifecycle.'}
        Assert-AcrControlledOutputPath ($full+$suffix)
    }
    $context.resultFile=$full
    $saveJson=${function:Save-ManualPolicyJson}
    $context.checkpoint={param($phase,$record)& $saveJson ($full+'.'+$phase+'.json') $record}.GetNewClosure()
    $evidenceState=@{created=$false;sequence=0}
    $evidenceDirectory=$full+'.cli'
    $context.cliEvidence={
        param($arguments,$reply)
        if(-not $evidenceState.created){
            $null=New-Item -ItemType Directory -Path $evidenceDirectory -ErrorAction Stop
            $evidenceState.created=$true
        }
        $evidenceState.sequence++
        & $saveJson (Join-Path $evidenceDirectory ('{0:D4}.json' -f $evidenceState.sequence)) @{
            schemaVersion=1;kind='controlled-acr-cli-evidence';recordedUtc=[DateTimeOffset]::UtcNow.ToString('o')
            arguments=$arguments;exitCode=$reply.exitCode;output=$reply.output
        }
    }.GetNewClosure()
    $context
}

function Write-AcrPoolCheckpoint {
    param($Context,[ValidateSet('scale-up-requested','owned-scale-up','ready-confirmed','acknowledged-run','scale-down-requested','idle-confirmed')][string]$Phase)
    if(-not $Context.checkpoint){throw 'Execution requires a controlled checkpoint writer before mutation.'}
    $null=& $Context.checkpoint $Phase @{
        schemaVersion=1;kind='acr-agent-pool-lifecycle-checkpoint';phase=$Phase
        target=$Context.target;result=$Context.result;recordedUtc=(Get-AcrPoolNow $Context).ToString('o')
    }
}

function Get-AcrPoolNow {
    param($Context)
    $now=[DateTimeOffset](& $Context.clock)
    if($null -ne $Context.lastNow -and $now -lt $Context.lastNow){throw 'ACR lifecycle clock moved backwards; reconcile instead of replaying.'}
    $Context.lastNow=$now
    $now
}

function Invoke-AcrPoolCli {
    param($Context,[string[]]$Arguments,[switch]$AllowFailure)
    $reply=& $Context.invoke $Arguments
    if($reply -isnot [Collections.IDictionary] -or $reply.exitCode -isnot [int] -or $reply.output -isnot [string]){
        throw 'ACR CLI invoker returned an invalid acknowledgement shape.'
    }
    if($Context.cliEvidence){$null=& $Context.cliEvidence $Arguments $reply}
    if($reply.exitCode -ne 0 -and -not $AllowFailure){throw 'ACR CLI operation failed; target/response contents suppressed, no mutation replayed.'}
    $reply
}

function Read-AcrPoolCliJson {
    param($Context,[string[]]$Arguments)
    $reply=Invoke-AcrPoolCli $Context $Arguments
    Read-AcrPoolJson $reply.output
}

function Assert-AcrPoolAccount {
    param($Context)
    $t=$Context.target
    $account=Read-AcrPoolCliJson $Context @('account','show','--subscription',$t.subscriptionId,'-o','json','--only-show-errors')
    if($account.id -ine $t.subscriptionId -or $account.environmentName -cne 'AzureUSGovernment' -or $account.state -cne 'Enabled'){
        throw 'ACR lifecycle current account does not match the reviewed Government subscription.'
    }
    $registry=Read-AcrPoolCliJson $Context @('acr','show','--name',$t.registryName,'--resource-group',$t.resourceGroup,'--subscription',$t.subscriptionId,'-o','json','--only-show-errors')
    if($registry.id -ine $t.registryResourceId -or $registry.publicNetworkAccess -cne 'Disabled' -or $registry.sku.name -cne 'Premium'){
        throw 'ACR lifecycle requires the exact reviewed private Premium registry, without changing its policy.'
    }
    if($registry.loginServer -notmatch ('\A'+[regex]::Escape($t.registryName)+'(?:-[a-z0-9]+)?\.azurecr\.us\z')){
        throw 'Registry login server does not match the reviewed Government registry.'
    }
    $Context.registryLoginServer=$registry.loginServer.ToLowerInvariant()
}

function Get-AcrPoolReadback {
    param($Context)
    $t=$Context.target
    $pool=Read-AcrPoolCliJson $Context @('acr','agentpool','show','--registry',$t.registryName,'--name',$t.poolName,'--subscription',$t.subscriptionId,'-o','json','--only-show-errors')
    $p=if($pool.ContainsKey('properties')){$pool.properties}else{$pool}
    if($pool.id -ine $t.poolResourceId -or -not $p.ContainsKey('count') -or $p['count'] -notin @(0,1) -or
        $p.os -cne 'Linux' -or $p.tier -cne $Context.tier -or $p.virtualNetworkSubnetResourceId -ine $t.subnetResourceId){
        throw 'ACR pool readback differs from the reviewed private single-agent target/tier signature.'
    }
    @{resource=$pool;properties=$p}
}

function Get-AcrPoolActiveRuns {
    param($Context)
    $t=$Context.target
    foreach($status in @('Queued','Started','Running')){
        $runs=Read-AcrPoolCliJson $Context @('acr','task','list-runs','--registry',$t.registryName,'--subscription',$t.subscriptionId,'--run-status',$status,'--top','100','-o','json','--only-show-errors')
        if($runs -isnot [array] -or $runs.Count -ge 100){throw 'Active-run inventory is malformed or potentially truncated; quiescence is not proven.'}
        foreach($run in $runs){if($run.agentPoolName -ieq $t.poolName){$run}}
    }
}

function Set-AcrPoolCount {
    param($Context,[ValidateSet(0,1)][int]$Count,[switch]$NoWait)
    $t=$Context.target
    $arguments=@('acr','agentpool','update','--registry',$t.registryName,'--name',$t.poolName,
        '--resource-group',$t.resourceGroup,'--subscription',$t.subscriptionId,'--count',([string]$Count),'-o','json','--only-show-errors')
    if($NoWait){$arguments+=@('--no-wait')}
    $reply=Invoke-AcrPoolCli $Context $arguments -AllowFailure
    if($reply.exitCode -ne 0){throw 'ACR pool update acknowledgement failed or is unknown; do not replay or assume ownership.'}
    # No-wait can acknowledge queuing without a body; exact ready-state readback is still mandatory.
    if($NoWait -and [string]::IsNullOrWhiteSpace($reply.output)){return}
    $record=Read-AcrPoolJson $reply.output
    if($record.id -ine $t.poolResourceId){throw 'ACR pool update returned no exact resource acknowledgement.'}
}

function Wait-AcrPoolCount {
    param($Context,[ValidateSet(0,1)][int]$Count,$Deadline)
    while((Get-AcrPoolNow $Context) -lt $Deadline){
        $read=Get-AcrPoolReadback $Context
        if($read.properties['count'] -eq $Count -and $read.properties.provisioningState -ceq 'Succeeded'){return}
        if($read.properties.provisioningState -cin @('Failed','Canceled','Cancelled')){throw 'ACR pool provisioning failed; capacity/network/identity requires reconciliation, not a tier/quota retry.'}
        $null=& $Context.sleep 5
    }
    throw 'ACR pool readiness/scale timeout; count and terminal state are not confirmed.'
}

function Get-AcrRunAcknowledgement {
    param($Reply,$Context)
    $id=$null
    if($Reply -is [string]){$id=$Reply}
    elseif($Reply -is [Collections.IDictionary]){
        if($Reply.runId){$id=$Reply.runId}
        elseif($Reply.run_id){$id=$Reply.run_id}
        elseif($Reply.properties.runId){$id=$Reply.properties.runId}
        elseif($Reply.id -and $Reply.name -and $Reply.id -ieq ($Context.target.registryResourceId+'/runs/'+$Reply.name)){$id=$Reply.name}
    }
    if($id -isnot [string] -or $id -cnotmatch '\A[A-Za-z0-9-]{1,64}\z'){throw 'ACR build response has no acknowledged run identity; never infer latest run or replay.'}
    $id
}

function Get-AcrPoolRun {
    param($Context,[string]$RunId)
    if($RunId -cnotmatch '\A[A-Za-z0-9-]{1,64}\z'){throw 'ACR run read requires the exact acknowledged identity.'}
    $t=$Context.target
    $run=Read-AcrPoolCliJson $Context @('acr','task','show-run','--registry',$t.registryName,'--subscription',$t.subscriptionId,'--run-id',$RunId,'-o','json','--only-show-errors')
    if($run.runId -cne $RunId -or $run.agentPoolName -ine $t.poolName -or
        $run.status -cnotin @('Queued','Started','Running','Succeeded','Failed','Canceled','Cancelled','Error','Timeout')){
        throw 'ACR run metadata does not match the acknowledged pool/status contract.'
    }
    $run
}

function Get-AcrRunPublishedImage {
    param($Context,$Run,[string]$ImageTag)
    if($Run.status -cne 'Succeeded' -or $Run.runId -cne $Context.result.runId -or
        $Run.outputImages -isnot [array] -or [string]::IsNullOrWhiteSpace($Context.registryLoginServer)){
        throw 'Published-image handoff requires the acknowledged successful run and verified registry output metadata.'
    }
    $parts=$ImageTag.Split(':')
    $images=@($Run.outputImages|Where-Object {$_.registry -ieq $Context.registryLoginServer -and $_.repository -ceq $parts[0] -and $_.tag -ceq $parts[1]})
    if($images.Count -ne 1 -or $images[0].digest -cnotmatch '\Asha256:[0-9a-f]{64}\z'){
        throw 'Published-image digest is missing, ambiguous or mismatched; do not infer it from latest/tag selection.'
    }
    $Context.registryLoginServer+'/'+$parts[0]+'@'+$images[0].digest
}

function New-AcrBuildContextManifest {
    param([string]$SourceRoot,[string]$DockerfileRelativePath,[string[]]$Files,
        [ValidateSet('ReviewRequired','ApprovedPrivateAzure')][string]$InputPolicy='ReviewRequired',
        [string[]]$PrivateBaseImages=@(),[string[]]$PrivateFeedOrigins=@())
    $root=(Resolve-Path -LiteralPath $SourceRoot).Path
    $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $entries=@(foreach($relative in $Files){
        if($relative -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._/-]*\z' -or @($relative.Split('/')|Where-Object {$_ -cin @('','.','..')}).Count -or
            $relative -match '(?i)(?:^|/)(?:\.git|\.tools|backups|reports|secrets)(?:/|$)|\.(?:pem|pfx|key|csv|log)$' -or
            -not $names.Add($relative)){throw 'Build manifest contains unsafe, duplicate or excluded paths.'}
        $file=Join-Path $root $relative.Replace('/','\')
        $item=Get-Item -LiteralPath $file -Force -ErrorAction Stop
        if($item.PSIsContainer){throw 'Build inputs must be ordinary files, not directories.'}
        $ancestor=$file
        while($ancestor.Length -ge $root.Length){
            if((Get-Item -LiteralPath $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Build inputs/root/ancestors must not traverse reparse points.'}
            if($ancestor -ieq $root){break}
            $ancestor=Split-Path -Parent $ancestor
        }
        @{path=$relative;sha256=(Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash}
    })
    if($DockerfileRelativePath -cnotin @($entries.path)){throw 'Build manifest must include the exact reviewed Dockerfile.'}
    @{schemaVersion=1;kind='acr-reviewed-build-context';inputPolicy=$InputPolicy;dockerfile=$DockerfileRelativePath;privateBaseImages=$PrivateBaseImages;privateFeedOrigins=$PrivateFeedOrigins;files=$entries}
}

function Copy-AcrReviewedBuildContext {
    param([string]$SourceRoot,[string]$ManifestFile)
    $manifestBytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $ManifestFile).Path)
    $manifest=Read-AcrPoolJson ([Text.UTF8Encoding]::new($false,$true).GetString($manifestBytes))
    if($manifest.schemaVersion -ne 1 -or $manifest.kind -cne 'acr-reviewed-build-context' -or $manifest.inputPolicy -cne 'ApprovedPrivateAzure' -or
        $manifest.files -isnot [array] -or -not $manifest.files.Count){throw 'Build requires a reviewed private-input context manifest; metadata is not source-policy approval.'}
    $check=New-AcrBuildContextManifest $SourceRoot $manifest.dockerfile @($manifest.files.path) ApprovedPrivateAzure @($manifest.privateBaseImages) @($manifest.privateFeedOrigins)
    foreach($entry in $manifest.files){if($entry.sha256 -cnotmatch '\A[0-9a-fA-F]{64}\z' -or @($check.files|Where-Object {$_.path -ceq $entry.path -and $_.sha256 -ieq $entry.sha256}).Count -ne 1){throw 'Build context changed after review; no upload or allocation is allowed.'}}
    $root=(Resolve-Path -LiteralPath $SourceRoot).Path
    $dockerfile=Get-Content -LiteralPath (Join-Path $root $manifest.dockerfile.Replace('/','\')) -Raw
    $from=[regex]::Matches($dockerfile,'(?im)^\s*FROM\s+(?:--platform=\S+\s+)?(\S+)')
    if(-not $from.Count){throw 'Reviewed Dockerfile must have an explicit approved FROM stage.'}
    if($dockerfile -match '(?im)^\s*#\s*syntax='){throw 'Dockerfile frontend downloads are not accepted by this private-input wrapper; review a supported private build path first.'}
    foreach($match in $from){
        $image=$match.Groups[1].Value
        if($image -cne 'scratch' -and ($image -cnotin @($manifest.privateBaseImages) -or $image -cnotmatch '\A[a-z0-9][a-z0-9.-]*\.azurecr\.us/[a-z0-9][a-z0-9._/-]*@sha256:[0-9a-f]{64}\z')){throw 'Dockerfile base must be an approved pinned private Government image, not a public/dynamic base.'}
    }
    if($dockerfile -match '(?i)github\.com|githubusercontent\.com|docker\.io|ghcr\.io|gcr\.io|quay\.io|pypi\.org|pythonhosted\.org|archive\.ubuntu\.com|aka\.ms|dot\.net|packages\.microsoft\.com|mcr\.microsoft\.com'){
        throw 'Known public image/package/release sources are forbidden; approve private mirrors before building.'
    }
    $origins=@(foreach($origin in $manifest.privateFeedOrigins){
        [uri]$address=$null
        if(-not [uri]::TryCreate($origin,[UriKind]::Absolute,[ref]$address) -or $address.Scheme -cne 'https' -or
            $address.UserInfo -or $address.Query -or $address.Fragment){throw 'Approved private feed origin must be an explicit HTTPS authority/path without credentials or query.'}
        $address
    })
    foreach($url in [regex]::Matches($dockerfile,'https?://[^\s''"\\]+')){
        [uri]$address=$null
        if(-not [uri]::TryCreate($url.Value,[UriKind]::Absolute,[ref]$address) -or $address.Scheme -cne 'https' -or
            $address.UserInfo -or $address.Fragment -or $address.Query -match '(?i)(?:sig|token|access_token)='){
            throw 'Build feed URL must not embed credentials, bearer/SAS sharing or unreviewed URI components.'
        }
        if(-not @($origins|Where-Object {
            $path=$_.AbsolutePath.TrimEnd('/')
            $address.GetLeftPart([UriPartial]::Authority) -ceq $_.GetLeftPart([UriPartial]::Authority) -and
            ($address.AbsolutePath -ceq $path -or $address.AbsolutePath.StartsWith($path+'/',[StringComparison]::Ordinal))
        }).Count){throw 'Dockerfile URL is outside the exact approved private feed authority/path.'}
    }
    $directory=[IO.Directory]::CreateTempSubdirectory('acr-reviewed-context-').FullName
    $complete=$false
    try{
        foreach($entry in $manifest.files){$source=Join-Path $root $entry.path.Replace('/','\');$destination=Join-Path $directory $entry.path.Replace('/','\');$null=[IO.Directory]::CreateDirectory((Split-Path -Parent $destination));[IO.File]::Copy($source,$destination,$false);if((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ine $entry.sha256){throw 'Build snapshot changed while copying; no upload permitted.'}}
        $complete=$true
        @{directory=$directory;dockerfile=$manifest.dockerfile;manifestSha256=(Get-ManualPolicySha256 $manifestBytes)}
    }finally{if(-not $complete){[IO.Directory]::Delete($directory,$true)}}
}

function Invoke-AcrAgentPoolBuild {
    param($Context,[string]$SourceRoot,[string]$ContextManifestFile,[string]$ImageTag,
        [switch]$Execute,[switch]$ApproveAgentAllocation,[switch]$ApproveBuild,[switch]$ApprovePrivateInputs,[switch]$ApproveScaleToZero,
        [switch]$ExclusiveUse,[switch]$PublishImage,[switch]$ApproveImagePublication,[switch]$ConfirmCapacityAvailable,
        [ValidateRange(300,3600)][int]$MaxAllocationSeconds=1800,[ValidateRange(300,1800)][int]$BuildTimeoutSeconds=300)
    if($ImageTag -cnotmatch '\A[a-z0-9]+(?:[._-][a-z0-9]+)*(?:/[a-z0-9]+(?:[._-][a-z0-9]+)*)*:[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z'){throw 'Build destination must be a reviewed repository/tag within the target registry.'}
    $repository=$ImageTag.Split(':')[0]
    if($repository.Contains('/') -and ($repository.Split('/')[0].Contains('.') -or $repository.Split('/')[0] -ceq 'localhost')){
        throw 'Do not supply another registry hostname; image destinations are repositories in the exact reviewed registry only.'
    }
    if($PublishImage -and -not $ApproveImagePublication){throw 'Image push requires separate explicit publication approval.'}
    if($Execute -and (-not $ApproveAgentAllocation -or -not $ApproveBuild -or -not $ApprovePrivateInputs -or -not $ApproveScaleToZero -or -not $ExclusiveUse)){
        throw 'Execution requires explicit allocation/build/private-input/cleanup approvals and exclusive pool use; no Boolean is customer authorization.'
    }
    if($Execute -and -not $ConfirmCapacityAvailable){throw 'Execution requires explicit capacity-owner clearance for this target; a pending review or customer quota is not capacity confirmation.'}
    if($Execute -and -not $Context.checkpoint){throw 'Execute mode requires controlled persistent checkpoints; no mutation or upload permitted.'}
    $snapshot=Copy-AcrReviewedBuildContext $SourceRoot $ContextManifestFile
    $Context.result.operation='Build'
    $Context.result.imageTag=$ImageTag
    $Context.result.capacityClearanceAttested=[bool]$ConfirmCapacityAvailable
    $Context.result.noPush=-not $PublishImage
    $Context.result.contextManifestSha256=$snapshot.manifestSha256
    try{
        if(-not $Execute){$Context.result.mode='Plan';$Context.result.outcome='PlanOnly';return $Context.result}
        $Context.result.mode='Execute'
        Assert-AcrPoolAccount $Context
        $pool=Get-AcrPoolReadback $Context
        if($pool.properties['count'] -ne 0 -or $pool.properties.provisioningState -cne 'Succeeded' -or @(Get-AcrPoolActiveRuns $Context).Count){
            throw 'Build must start from the exact ready zero-agent pool with no active work; never take over an allocated/failed pool.'
        }
        $deadline=(Get-AcrPoolNow $Context).AddSeconds($MaxAllocationSeconds)
        $Context.result.outcome='ScalingUp'
        $Context.result.cleanupBlockedReason='ScaleUpAcknowledgementUnverified'
        Write-AcrPoolCheckpoint $Context scale-up-requested
        Set-AcrPoolCount $Context 1 -NoWait
        $Context.result.ownedScaleUp=$true
        $Context.result.cleanupBlockedReason=$null
        Write-AcrPoolCheckpoint $Context owned-scale-up
        Wait-AcrPoolCount $Context 1 $deadline
        $Context.result.readinessVerified=$true
        Write-AcrPoolCheckpoint $Context ready-confirmed
        if((Get-AcrPoolNow $Context) -ge $deadline){throw 'Allocation budget exhausted before build submission.'}
        $t=$Context.target
        $arguments=@('acr','build','--registry',$t.registryName,'--subscription',$t.subscriptionId,'--agent-pool',$t.poolName,
            '--file',$snapshot.dockerfile,'--image',$ImageTag,'--platform','linux/amd64','--timeout',([string]$BuildTimeoutSeconds),
            '--no-wait','--no-logs','-o','json','--only-show-errors')
        if(-not $PublishImage){$arguments+=@('--no-push')}
        $arguments+=@($snapshot.directory)
        $Context.result.outcome='SubmissionUnknown'
        $Context.result.buildSubmitted=$true
        $reply=Invoke-AcrPoolCli $Context $arguments -AllowFailure
        if($reply.exitCode -ne 0){throw 'Build submission failed or is unknown; no replay and no unsafe scale-down.'}
        $runId=Get-AcrRunAcknowledgement (Read-AcrPoolJson $reply.output) $Context
        $Context.result.runId=$runId;$Context.result.submissionAcknowledged=$true
        Write-AcrPoolCheckpoint $Context acknowledged-run
        while((Get-AcrPoolNow $Context) -lt $deadline){
            $run=Get-AcrPoolRun $Context $runId
            if($run.status -cin @('Succeeded','Failed','Canceled','Cancelled','Error','Timeout')){$Context.result.outcome=$run.status;break}
            $null=& $Context.sleep 5
        }
        if($Context.result.outcome -ceq 'SubmissionUnknown'){
            $cancel=Invoke-AcrPoolCli $Context @('acr','task','cancel-run','--registry',$t.registryName,'--subscription',$t.subscriptionId,'--run-id',$runId,'-o','json','--only-show-errors') -AllowFailure
            if($cancel.exitCode -ne 0){throw 'Acknowledged run cancellation failed/unknown; do not shut down uncertain work.'}
            $run=Get-AcrPoolRun $Context $runId
            if($run.status -cnotin @('Succeeded','Failed','Canceled','Cancelled','Error','Timeout')){throw 'Cancellation is not terminal; refuse unsafe pool shutdown.'}
            $Context.result.outcome=$run.status
        }
        if($Context.result.outcome -cne 'Succeeded'){throw 'Acknowledged ACR build did not succeed; terminal failure retained and safe cleanup follows.'}
        if($PublishImage){
            $Context.result.outcome='ImageOutputUnverified'
            $Context.result.publishedImage=Get-AcrRunPublishedImage $Context $run $ImageTag
            $Context.result.outcome='Succeeded'
        }
        $Context.result
    }finally{
        try{
            if($Context.result.ownedScaleUp){
                if($Context.result.outcome -ceq 'SubmissionUnknown'){$Context.result.cleanupBlockedReason='UnknownSubmissionOrRun';throw 'Submission/run is unresolved; pool remains allocated for explicit owner reconciliation.'}
                Complete-AcrPoolOwnedCleanup $Context
                $Context.result.lifecycleSucceeded=$Context.result.outcome -ceq 'Succeeded'
            }
        }finally{[IO.Directory]::Delete($snapshot.directory,$true)}
    }
}

function Complete-AcrPoolOwnedCleanup {
    param($Context)
    $Context.result.cleanupBlockedReason='PoolStateUnverified'
    $pool=Get-AcrPoolReadback $Context
    if($pool.properties.provisioningState -cnotin @('Succeeded','Failed','Canceled','Cancelled')){
        throw 'Pool provisioning is unresolved; reconcile the owned request before another mutation.'
    }
    $Context.result.cleanupBlockedReason='QuiescenceUnverified'
    if(@(Get-AcrPoolActiveRuns $Context).Count){$Context.result.cleanupBlockedReason='ActivePoolWork';throw 'Other pool work is active; refuse unsafe cleanup and alert the owner of billed allocation.'}
    $Context.result.cleanupBlockedReason='ScaleDownUnconfirmed'
    Write-AcrPoolCheckpoint $Context scale-down-requested
    Set-AcrPoolCount $Context 0
    Wait-AcrPoolCount $Context 0 ((Get-AcrPoolNow $Context).AddMinutes(10))
    $idle=Get-AcrPoolReadback $Context
    if($idle.properties['count'] -ne 0 -or $idle.properties.provisioningState -cne 'Succeeded'){throw 'Final idle readback is not confirmed; do not claim cleanup.'}
    $Context.result.cleanupVerified=$true
    $Context.result.cleanupBlockedReason=$null
    Write-AcrPoolCheckpoint $Context idle-confirmed
}

function Invoke-AcrAgentPoolReadiness {
    param($Context,[switch]$Execute,[switch]$ConfirmCapacityAvailable,[switch]$ApproveAgentAllocation,
        [switch]$ApproveScaleToZero,[switch]$ExclusiveUse,[ValidateRange(300,3600)][int]$MaxAllocationSeconds=600)
    if($Execute -and (-not $ApproveAgentAllocation -or -not $ApproveScaleToZero -or -not $ExclusiveUse)){
        throw 'Readiness execution requires explicit allocation/cleanup approvals and exclusive pool use.'
    }
    if($Execute -and -not $ConfirmCapacityAvailable){throw 'Readiness execution requires capacity-owner clearance; a pending review or customer quota is not capacity confirmation.'}
    if($Execute -and -not $Context.checkpoint){throw 'Readiness execution requires controlled persistent checkpoints before mutation.'}
    $Context.result.operation='Readiness'
    $Context.result.capacityClearanceAttested=[bool]$ConfirmCapacityAvailable
    if(-not $Execute){$Context.result.outcome='PlanOnly';return $Context.result}
    $Context.result.mode='Execute'
    Assert-AcrPoolAccount $Context
    $pool=Get-AcrPoolReadback $Context
    if($pool.properties['count'] -ne 0 -or $pool.properties.provisioningState -cne 'Succeeded' -or @(Get-AcrPoolActiveRuns $Context).Count){
        throw 'Readiness must start from the exact ready zero-agent pool with no active work; never take over an allocated/failed pool.'
    }
    try{
        $deadline=(Get-AcrPoolNow $Context).AddSeconds($MaxAllocationSeconds)
        $Context.result.outcome='ScalingUp'
        $Context.result.cleanupBlockedReason='ScaleUpAcknowledgementUnverified'
        Write-AcrPoolCheckpoint $Context scale-up-requested
        Set-AcrPoolCount $Context 1 -NoWait
        $Context.result.ownedScaleUp=$true
        $Context.result.cleanupBlockedReason=$null
        Write-AcrPoolCheckpoint $Context owned-scale-up
        Wait-AcrPoolCount $Context 1 $deadline
        $Context.result.readinessVerified=$true
        $Context.result.outcome='Ready'
        Write-AcrPoolCheckpoint $Context ready-confirmed
    }finally{
        if($Context.result.ownedScaleUp){
            if(-not $Context.result.readinessVerified){$Context.result.outcome='ReadinessFailed'}
            Complete-AcrPoolOwnedCleanup $Context
            $Context.result.lifecycleSucceeded=$Context.result.readinessVerified -and $Context.result.cleanupVerified
        }else{$Context.result.outcome='ScaleUpUnconfirmed'}
    }
    $Context.result
}

function Set-AcrAgentPoolIdle {
    param($Context,[switch]$Execute,[switch]$ApproveScaleToZero,[switch]$ExclusiveUse,
        [switch]$RecoverFailedInitialization,[switch]$ApproveFailedInitializationRecovery)
    if($Execute -and (-not $ApproveScaleToZero -or -not $ExclusiveUse)){throw 'Idle update requires separate cleanup approval and exclusive use.'}
    if($Execute -and $RecoverFailedInitialization -and -not $ApproveFailedInitializationRecovery){throw 'Failed initialization recovery requires its own explicit zero-only recovery approval.'}
    if($Execute -and -not $Context.checkpoint){throw 'Idle execution requires controlled persistent checkpoints before mutation.'}
    $Context.result.operation=if($RecoverFailedInitialization){'FailedInitializationRecovery'}else{'Idle'}
    $Context.result.requestedCount=0
    $Context.result.resourceChanged=$false
    if(-not $Execute){$Context.result.outcome='PlanOnly';return $Context.result}
    $Context.result.mode='Execute'
    Assert-AcrPoolAccount $Context
    $pool=Get-AcrPoolReadback $Context
    $failedRecovery=$RecoverFailedInitialization -and $pool.properties.provisioningState -ceq 'Failed'
    if($pool.properties.provisioningState -cne 'Succeeded' -and -not $failedRecovery){throw 'Failed/unknown pool initialization needs explicit recovery, not automatic idle-success interpretation.'}
    if(@(Get-AcrPoolActiveRuns $Context).Count){throw 'Pool has active work; no idle update allowed.'}
    if($pool.properties['count'] -eq 1 -or $failedRecovery){
        Complete-AcrPoolOwnedCleanup $Context
        $Context.result.resourceChanged=$true
    }else{
        $Context.result.cleanupVerified=$true
        Write-AcrPoolCheckpoint $Context idle-confirmed
    }
    $Context.result.outcome='IdleVerified'
    $Context.result.lifecycleSucceeded=$true
    $Context.result
}
