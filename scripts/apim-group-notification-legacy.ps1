#requires -Version 7.4
Set-StrictMode -Version Latest

function New-ApimNotificationLegacyReview {
    param([Parameter(Mandatory)][array]$Resources)
    $candidates=[Collections.Generic.List[object]]::new()
    foreach($resource in $Resources){
        $id=[string]$resource.id
        $name=[string]$resource.name
        $type=[string]$resource.type
        if([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($type)){
            throw 'Legacy resource inventory entries require id, name and type.'
        }
        $isDefinite=$false
        $reason=$null
        if($type -ieq 'Microsoft.App/jobs' -and ($name -match '(?i)(^|[-_])(report[-_]?controller|controller|report[-_]?worker|worker)$')){
            $isDefinite=$true;$reason='Superseded controller/reporter job topology.'
        }elseif($type -ieq 'Microsoft.ManagedIdentity/userAssignedIdentities' -and ($name -match '(?i)(^|[-_])(report[-_]?controller|report[-_]?worker)([-_]|$)')){
            $isDefinite=$true;$reason='Identity bound to the superseded controller/reporter topology.'
        }elseif($type -ieq 'Microsoft.Web/sites' -and ($name -match '(?i)group[-_]?notification[-_]?(logic|workflow)')){
            $isDefinite=$true;$reason='Superseded workflow-hosted notification topology.'
        }elseif($type -ieq 'Microsoft.Storage/storageAccounts' -and ($name -match '(?i)(notification|report)(state|ledger|claim)')){
            $isDefinite=$true;$reason='Superseded notification storage/ledger account.'
        }elseif($type -ieq 'Microsoft.Network/privateEndpoints' -and ($name -match '(?i)(notification|report).*(blob|table|config|storage)')){
            $isDefinite=$true;$reason='Private endpoint for retired notification storage.'
        }
        if($isDefinite){
            $candidates.Add([ordered]@{resourceId=$id;name=$name;type=$type;classification='LegacyCandidate';reason=$reason;removalAuthorized=$false;recommendedAction='Preserve until exact identity, ownership, dependencies, and cleanup authorization are reviewed.'})
        }
    }
    [ordered]@{
        schemaVersion=1
        kind='group-notification-legacy-cleanup-review'
        reviewedResourceCount=$Resources.Count
        legacyCandidateCount=$candidates.Count
        deploymentBlocked=($candidates.Count -gt 0)
        deletesPerformed=$false
        candidates=@($candidates)
        rule='A candidate is never deleted by this review; obtain separate cleanup authorization and verify exact live resource IDs before any mutation.'
    }
}
