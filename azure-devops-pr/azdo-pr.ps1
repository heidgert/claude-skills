[CmdletBinding()]
param(
    [string]$Title,
    [string]$Description,
    [string]$SourceBranch,
    [string]$TargetBranch,
    [string]$Repository,
    [int[]]$WorkItems = @(),
    [switch]$Draft,
    [string]$Org,
    [string]$Project,
    [string]$PatEnvVar,
    [string]$Remote = 'origin',
    [string]$ConfigPath,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# --- config -----------------------------------------------------------------

function Find-AzdoConfigFile {
    param([string]$StartDir)
    $dir = Get-Item -LiteralPath $StartDir
    while ($null -ne $dir) {
        $candidate = Join-Path $dir.FullName '.azuredevops.json'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
        $dir = $dir.Parent
    }
    return $null
}

function Resolve-AzdoConfig {
    param(
        [string]$ConfigPath,
        [string]$StartDir = (Get-Location).Path
    )
    if (-not $ConfigPath) {
        $ConfigPath = Find-AzdoConfigFile -StartDir $StartDir
    }
    if (-not $ConfigPath -or -not (Test-Path -LiteralPath $ConfigPath)) {
        throw "No .azuredevops.json found (searched from '$StartDir' upward). Create one (see .azuredevops.sample.json) or pass -ConfigPath / explicit -Org and -Project."
    }
    return Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
}

# StrictMode-safe read of an optional config property (returns $null when absent).
function Get-AzdoConfigProp {
    param($Config, [string]$Name)
    if ($Config -and $Config.PSObject.Properties[$Name]) { $Config.PSObject.Properties[$Name].Value } else { $null }
}

# --- auth -------------------------------------------------------------------

function Get-AzdoAuthHeader {
    param([Parameter(Mandatory)][string]$PatEnvVar)
    $pat = [Environment]::GetEnvironmentVariable($PatEnvVar)
    if ([string]::IsNullOrWhiteSpace($pat)) {
        throw "PAT environment variable '$PatEnvVar' is not set or is empty. Set it (e.g. `$env:$PatEnvVar = '<your PAT>') and retry."
    }
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes(":$pat"))
    return @{ Authorization = "Basic $b64" }
}

# --- git (mockable side-effect seams) ---------------------------------------

function Get-AzdoRemoteUrl {
    param([string]$Remote = 'origin')
    $u = (& git remote get-url $Remote 2>$null)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($u)) {
        throw "Could not read git remote '$Remote'. Are you inside the repository and is the remote configured?"
    }
    return ([string]$u).Trim()
}

function Get-AzdoCurrentBranch {
    $b = (& git rev-parse --abbrev-ref HEAD 2>$null)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($b)) {
        throw "Could not determine the current git branch. Are you inside a git repository?"
    }
    $b = ([string]$b).Trim()
    if ($b -eq 'HEAD') {
        throw "HEAD is detached; check out a branch before creating a PR, or pass -SourceBranch explicitly."
    }
    return $b
}

# Returns Pushed / UpToDate plus the remote and local SHAs for the branch.
function Test-AzdoBranchPushed {
    param([Parameter(Mandatory)][string]$Branch, [string]$Remote = 'origin')
    $lines = @(& git ls-remote --heads $Remote $Branch 2>$null)
    $remoteSha = ''
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $remoteSha = (($line -split '\s+')[0]).Trim()
        break
    }
    $localSha = (& git rev-parse $Branch 2>$null)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($localSha)) {
        $localSha = (& git rev-parse HEAD 2>$null)
    }
    $localSha = ([string]$localSha).Trim()
    $pushed = -not [string]::IsNullOrWhiteSpace($remoteSha)
    return [pscustomobject]@{
        Pushed    = $pushed
        UpToDate  = ($pushed -and $remoteSha -eq $localSha)
        RemoteSha = $remoteSha
        LocalSha  = $localSha
    }
}

# --- pure helpers -----------------------------------------------------------

# Parse the repository name from an Azure DevOps remote url. Handles:
#   https://[user@]dev.azure.com/<org>/<project>/_git/<repo>
#   https://<org>.visualstudio.com/<project>/_git/<repo>[.git]
#   git@ssh.dev.azure.com:v3/<org>/<project>/<repo>   (and ssh:// forms)
function Get-AzdoRepoNameFromUrl {
    param([Parameter(Mandatory)][string]$Url)
    $u = $Url.Trim() -replace '\.git$', ''
    $idx = $u.IndexOf('/_git/')
    if ($idx -ge 0) {
        $name = $u.Substring($idx + '/_git/'.Length)
        $name = ($name -split '[/?#]')[0]
    }
    elseif ($u -match 'dev\.azure\.com' -or $u -match 'visualstudio\.com') {
        $segments = ($u -split '[?#]')[0] -split '[/:]' | Where-Object { $_ -ne '' }
        $name = if ($segments.Count -gt 0) { $segments[-1] } else { '' }
    }
    else {
        throw "Unrecognized Azure DevOps remote url (no '/_git/' segment and not a dev.azure.com/visualstudio.com host): '$Url'."
    }
    $name = [uri]::UnescapeDataString($name)
    if ([string]::IsNullOrWhiteSpace($name)) {
        throw "Could not parse a repository name from remote url '$Url'."
    }
    return $name
}

function Build-AzdoPrBody {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][string]$SourceBranch,
        [Parameter(Mandatory)][string]$TargetBranch,
        [switch]$Draft
    )
    return [pscustomobject][ordered]@{
        sourceRefName = "refs/heads/$SourceBranch"
        targetRefName = "refs/heads/$TargetBranch"
        title         = $Title
        description   = $Description
        isDraft       = [bool]$Draft
    }
}

function New-AzdoPrRequestPlan {
    param(
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][object]$Body
    )
    $orgTrimmed = $Org.TrimEnd('/')
    $projEnc = [uri]::EscapeDataString($Project)
    $repoEnc = [uri]::EscapeDataString($Repository)
    $url = "$orgTrimmed/$projEnc/_apis/git/repositories/$repoEnc/pullrequests?api-version=7.1"

    $json = $Body | ConvertTo-Json -Depth 10
    # Raw UTF-8 bytes (no BOM) so Swedish characters survive end to end, matching the
    # work-item skill. A BOM would corrupt the JSON that Invoke-RestMethod sends raw.
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)

    return [pscustomobject]@{
        Method        = 'POST'
        Url           = $url
        ContentType   = 'application/json; charset=utf-8'
        Body          = $Body
        Json          = $json
        BodyBytes     = $bytes
        BodyByteCount = $bytes.Length
    }
}

function Get-AzdoPrWebUrl {
    param(
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][int]$PullRequestId
    )
    "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_git/$([uri]::EscapeDataString($Repository))/pullrequest/$PullRequestId"
}

# The artifact URI that links a work item to a PR. The three GUIDs are joined by %2F.
function Get-AzdoPrArtifactUri {
    param(
        [Parameter(Mandatory)][string]$ProjectId,
        [Parameter(Mandatory)][string]$RepositoryId,
        [Parameter(Mandatory)][int]$PullRequestId
    )
    "vstfs:///Git/PullRequestId/$ProjectId%2F$RepositoryId%2F$PullRequestId"
}

function Build-AzdoWorkItemLinkPatch {
    param([Parameter(Mandatory)][string]$ArtifactUri)
    $ops = @(
        [pscustomobject]@{
            op    = 'add'
            path  = '/relations/-'
            value = [pscustomobject]@{
                rel        = 'ArtifactLink'
                url        = $ArtifactUri
                attributes = [pscustomobject]@{ name = 'Pull Request' }
            }
        }
    )
    return , $ops
}

# --- repository resolution --------------------------------------------------

function Resolve-AzdoRepository {
    param([string]$Repository, $Config, [string]$Remote = 'origin')
    if ($Repository) { return $Repository }
    $url = $null
    try { $url = Get-AzdoRemoteUrl -Remote $Remote } catch { $url = $null }
    if ($url) {
        try { return Get-AzdoRepoNameFromUrl $url } catch { }
    }
    $cfgRepo = Get-AzdoConfigProp -Config $Config -Name 'repository'
    if ($cfgRepo) { return $cfgRepo }
    throw "Could not resolve a repository: not passed via -Repository, not parseable from remote '$Remote', and no 'repository' in config."
}

# --- REST -------------------------------------------------------------------

function Find-AzdoActivePr {
    param(
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$SourceBranch,
        [Parameter(Mandatory)][string]$TargetBranch,
        [Parameter(Mandatory)][string]$PatEnvVar
    )
    $headers = Get-AzdoAuthHeader -PatEnvVar $PatEnvVar
    $base = "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_apis/git/repositories/$([uri]::EscapeDataString($Repository))/pullrequests"
    $q = "searchCriteria.status=active" +
         "&searchCriteria.sourceRefName=$([uri]::EscapeDataString("refs/heads/$SourceBranch"))" +
         "&searchCriteria.targetRefName=$([uri]::EscapeDataString("refs/heads/$TargetBranch"))" +
         "&api-version=7.1"
    $resp = Invoke-RestMethod -Uri "$base`?$q" -Method Get -Headers $headers
    $val = if ($resp -and $resp.PSObject.Properties['value']) { $resp.value } else { $null }
    if ($val -and @($val).Count -gt 0) { return @($val)[0] }
    return $null
}

function Invoke-AzdoPrAndVerify {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$PatEnvVar,
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Repository,
        [int[]]$WorkItems = @()
    )
    $getField = {
        param($obj, $name)
        if ($obj -and $obj.PSObject.Properties[$name]) { $obj.PSObject.Properties[$name].Value } else { $null }
    }

    $headers = Get-AzdoAuthHeader -PatEnvVar $PatEnvVar

    try {
        $resp = Invoke-RestMethod -Uri $Plan.Url -Method $Plan.Method -Body $Plan.BodyBytes -ContentType $Plan.ContentType -Headers $headers
    }
    catch {
        $detail = $_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = $_.ErrorDetails.Message }
        throw "Azure DevOps PR create failed ($($Plan.Method) $($Plan.Url)): $detail"
    }

    $id = & $getField $resp 'pullRequestId'
    if (-not $id) {
        throw "PR create succeeded but the response contained no pullRequestId. Inspect manually."
    }
    $webUrl = Get-AzdoPrWebUrl -Org $Org -Project $Project -Repository $Repository -PullRequestId $id

    # Link work items as ArtifactLink relations on each work item (best-effort: a failed link
    # must NOT fail an already-created PR — it only warns).
    if ($WorkItems -and $WorkItems.Count -gt 0) {
        $repoObj = & $getField $resp 'repository'
        $repoId = & $getField $repoObj 'id'
        $projObj = & $getField $repoObj 'project'
        $projId = & $getField $projObj 'id'
        if (-not $repoId -or -not $projId) {
            Write-Warning "Created PR $id but the create response lacked repository/project ids; cannot link work items $($WorkItems -join ', '). Link them manually."
        }
        else {
            $artifact = Get-AzdoPrArtifactUri -ProjectId $projId -RepositoryId $repoId -PullRequestId $id
            $patch = Build-AzdoWorkItemLinkPatch -ArtifactUri $artifact
            $patchJson = $patch | ConvertTo-Json -Depth 10 -AsArray
            $patchBytes = [System.Text.Encoding]::UTF8.GetBytes($patchJson)
            foreach ($wid in $WorkItems) {
                try {
                    $wiUrl = "$($Org.TrimEnd('/'))/_apis/wit/workitems/$wid`?api-version=7.1"
                    Invoke-RestMethod -Uri $wiUrl -Method Patch -Body $patchBytes -ContentType 'application/json-patch+json; charset=utf-8' -Headers $headers | Out-Null
                }
                catch {
                    Write-Warning "Created PR $id but failed to link work item $wid ($($_.Exception.Message)). Link it manually."
                }
            }
        }
    }

    # Re-fetch to verify the PR landed (cheap insurance; a failed re-fetch only warns).
    $check = $null
    try {
        $verifyUrl = "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_apis/git/repositories/$([uri]::EscapeDataString($Repository))/pullrequests/$id`?api-version=7.1"
        $check = Invoke-RestMethod -Uri $verifyUrl -Method Get -Headers $headers
    }
    catch {
        Write-Warning "PR $id was created, but the verification re-fetch failed ($($_.Exception.Message)). The PR itself succeeded."
    }

    $result = [pscustomobject]@{
        id      = $id
        url     = $webUrl
        title   = & $getField $check 'title'
        source  = & $getField $check 'sourceRefName'
        target  = & $getField $check 'targetRefName'
        isDraft = & $getField $check 'isDraft'
        status  = & $getField $check 'status'
    }
    Write-Host "PR $id : $webUrl" -ForegroundColor Green
    return $result
}

# --- orchestration ----------------------------------------------------------

function Invoke-Main {
    [CmdletBinding()]
    param(
        [string]$Title, [string]$Description, [string]$SourceBranch, [string]$TargetBranch,
        [string]$Repository, [int[]]$WorkItems = @(), [switch]$Draft,
        [string]$Org, [string]$Project, [string]$PatEnvVar, [string]$Remote = 'origin',
        [string]$ConfigPath, [switch]$DryRun
    )
    $cfg = Resolve-AzdoConfig -ConfigPath $ConfigPath

    if (-not $Org)       { $Org = $cfg.org }
    if (-not $Project)   { $Project = $cfg.project }
    if (-not $PatEnvVar) { $PatEnvVar = $cfg.patEnvVar }
    if (-not $Org)       { throw "Org not provided and not in config." }
    if (-not $Project)   { throw "Project not provided and not in config." }
    if (-not $PatEnvVar) { throw "patEnvVar not provided and not in config." }

    if (-not $Title)       { throw "-Title is required." }
    if (-not $Description) { throw "-Description is required." }

    if (-not $SourceBranch) { $SourceBranch = Get-AzdoCurrentBranch }
    if (-not $TargetBranch) { $TargetBranch = Get-AzdoConfigProp -Config $cfg -Name 'defaultTargetBranch' }
    if (-not $TargetBranch) { throw "-TargetBranch not provided and no defaultTargetBranch in config." }
    if ($SourceBranch -eq $TargetBranch) {
        throw "Source and target branch are the same ('$SourceBranch'); there is nothing to merge."
    }

    if (-not $Repository) { $Repository = Resolve-AzdoRepository -Repository $Repository -Config $cfg -Remote $Remote }

    $body = Build-AzdoPrBody -Title $Title -Description $Description -SourceBranch $SourceBranch -TargetBranch $TargetBranch -Draft:$Draft
    $plan = New-AzdoPrRequestPlan -Org $Org -Project $Project -Repository $Repository -Body $body

    if ($DryRun) {
        # DryRun is offline: it resolves locally and prints the plan, but performs no remote
        # reads (push check / existing-PR lookup) and sends nothing. Force UTF-8 for the
        # preview so Swedish å/ä/ö don't render as mojibake on a non-UTF8 codepage.
        $prevEnc = $null
        try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
        try {
            Write-Host "DRY RUN — no request sent (remote push/existing-PR checks skipped)." -ForegroundColor Yellow
            Write-Host "$($plan.Method) $($plan.Url)"
            Write-Host "Content-Type: $($plan.ContentType)"
            Write-Host "Authorization: Basic <redacted>"
            Write-Host "Source -> Target: $SourceBranch -> $TargetBranch"
            if ($WorkItems -and $WorkItems.Count -gt 0) { Write-Host "Work items to link: $($WorkItems -join ', ')" }
            Write-Host "Body ($($plan.BodyByteCount) bytes):"
            Write-Host $plan.Json
        }
        finally {
            if ($null -ne $prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } }
        }
        return $plan
    }

    # Pre-flight: the source branch must be on the remote and not behind local — the PR would
    # otherwise miss commits. Hard-error and tell the user to push (we do not push for them).
    $push = Test-AzdoBranchPushed -Branch $SourceBranch -Remote $Remote
    if (-not $push.Pushed) {
        throw "Source branch '$SourceBranch' is not on remote '$Remote'. Push it first: git push -u $Remote $SourceBranch"
    }
    if (-not $push.UpToDate) {
        throw "Source branch '$SourceBranch' on '$Remote' is behind your local commits (remote $($push.RemoteSha), local $($push.LocalSha)). Push first: git push"
    }

    # Idempotency: if an active PR already exists for this source -> target, return it.
    $existing = Find-AzdoActivePr -Org $Org -Project $Project -Repository $Repository -SourceBranch $SourceBranch -TargetBranch $TargetBranch -PatEnvVar $PatEnvVar
    if ($existing) {
        $exId = $existing.pullRequestId
        $exUrl = Get-AzdoPrWebUrl -Org $Org -Project $Project -Repository $Repository -PullRequestId $exId
        Write-Warning "An active PR already exists for $SourceBranch -> $TargetBranch (PR $exId). Returning it; not creating a new one."
        Write-Host "PR $exId : $exUrl" -ForegroundColor Green
        return [pscustomobject]@{ id = $exId; url = $exUrl; title = (Get-AzdoConfigProp $existing 'title'); existing = $true }
    }

    return Invoke-AzdoPrAndVerify -Plan $plan -PatEnvVar $PatEnvVar -Org $Org -Project $Project -Repository $Repository -WorkItems $WorkItems
}

# Guard: when dot-sourced for tests, InvocationName is '.', so Main does not run.
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-Main @PSBoundParameters
}
