[CmdletBinding()]
param(
    [string]$Action,
    [int]$Id,
    [string]$Type,
    [string]$Title,
    [string]$Body,
    [hashtable]$Fields = @{},
    [string]$AssignedTo,
    [string]$Org,
    [string]$Project,
    [string]$PatEnvVar,
    [string]$ConfigPath,
    [string]$Column,
    [string]$FromColumn = 'review',
    [string]$ToColumn = 'merged',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# --- functions are added in later tasks ---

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

function Resolve-AzdoBodyField {
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)] [string]$Type
    )
    $map = $Config.bodyFieldByType
    if ($null -ne $map -and ($map.PSObject.Properties.Name -contains $Type)) {
        return $map.$Type
    }
    return 'System.Description'
}

function Build-AzdoPatch {
    [CmdletBinding()]  # required so -WarningVariable (a common parameter) is honored
    param(
        [string]$Title,
        [string]$Body,
        [string]$BodyField,
        [string]$AssignedTo,
        [hashtable]$Fields = @{}
    )
    $ops = [System.Collections.Generic.List[object]]::new()
    $written = [System.Collections.Generic.HashSet[string]]::new()

    function Add-Op([string]$field, $value) {
        $ops.Add([pscustomobject]@{ op = 'add'; path = "/fields/$field"; value = $value }) | Out-Null
        [void]$written.Add($field)
    }

    if ($Title)      { Add-Op 'System.Title' $Title }
    if ($Body)       {
        if (-not $BodyField) { throw "Build-AzdoPatch: -Body given without -BodyField." }
        Add-Op $BodyField $Body
    }
    if ($AssignedTo) { Add-Op 'System.AssignedTo' $AssignedTo }

    foreach ($key in $Fields.Keys) {
        if ($written.Contains($key)) {
            Write-Warning "Field '$key' is set by both -Body/-Title/-AssignedTo and -Fields; the explicit value wins and the -Fields entry is ignored."
            continue
        }
        Add-Op $key $Fields[$key]
    }
    return $ops.ToArray()
}

function New-AzdoRequestPlan {
    param(
        [Parameter(Mandatory)][ValidateSet('create','update')][string]$Action,
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][string]$Project,
        [string]$Type,
        [int]$Id,
        [Parameter(Mandatory)][object[]]$Patch
    )
    $orgTrimmed = $Org.TrimEnd('/')
    $projEnc = [uri]::EscapeDataString($Project)
    if ($Action -eq 'create') {
        if (-not $Type) { throw "New-AzdoRequestPlan: -Type is required for create." }
        # Work-item create path is /_apis/wit/workitems/${Type}; the literal '$' must be encoded as %24.
        $typeEnc = '%24' + [uri]::EscapeDataString($Type)
        $url = "$orgTrimmed/$projEnc/_apis/wit/workitems/$typeEnc`?api-version=7.1"
        $method = 'POST'
    }
    else {
        if (-not $Id) { throw "New-AzdoRequestPlan: -Id is required for update." }
        $url = "$orgTrimmed/$projEnc/_apis/wit/workitems/$Id`?api-version=7.1"
        $method = 'PATCH'
    }

    # Pipe (don't use -InputObject): piping enumerates the ops so a multi-op patch
    # serializes as [{...},{...}]. -InputObject $array -AsArray would double-wrap to [[...]].
    # -AsArray keeps the single-op case as [{...}] rather than a bare object.
    $json = $Patch | ConvertTo-Json -Depth 10 -AsArray
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)

    return [pscustomobject]@{
        Method        = $method
        Url           = $url
        ContentType   = 'application/json-patch+json; charset=utf-8'
        Patch         = $Patch
        Json          = $json
        BodyBytes     = $bytes
        BodyByteCount = $bytes.Length
    }
}

function Get-AzdoAuthHeader {
    param([Parameter(Mandatory)][string]$PatEnvVar)
    $pat = [Environment]::GetEnvironmentVariable($PatEnvVar)
    if ([string]::IsNullOrWhiteSpace($pat)) {
        throw "PAT environment variable '$PatEnvVar' is not set or is empty. Set it (e.g. `$env:$PatEnvVar = '<your PAT>') and retry."
    }
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes(":$pat"))
    return @{ Authorization = "Basic $b64" }
}

function Get-AzdoWorkItemType {
    param([string]$Org,[string]$Project,[int]$Id,[string]$PatEnvVar)
    $headers = Get-AzdoAuthHeader -PatEnvVar $PatEnvVar
    $url = "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_apis/wit/workitems/$Id`?fields=System.WorkItemType&api-version=7.1"
    $item = Invoke-RestMethod -Uri $url -Method Get -Headers $headers
    return $item.fields.'System.WorkItemType'
}

function Invoke-AzdoAndVerify {
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$PatEnvVar,
        [Parameter(Mandatory)][string]$Org,
        [Parameter(Mandatory)][string]$Project,
        [string]$BodyField
    )
    $headers = Get-AzdoAuthHeader -PatEnvVar $PatEnvVar

    # Read a property StrictMode-safely: API responses routinely omit empty/unset fields,
    # and dot-access of a missing property under Set-StrictMode -Version Latest throws
    # PropertyNotFoundException. This helper returns $null for absent properties instead.
    $getField = {
        param($obj, $name)
        if ($obj -and $obj.PSObject.Properties[$name]) { $obj.PSObject.Properties[$name].Value } else { $null }
    }

    try {
        $resp = Invoke-RestMethod -Uri $Plan.Url -Method $Plan.Method -Body $Plan.BodyBytes -ContentType $Plan.ContentType -Headers $headers
    }
    catch {
        $detail = $_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = $_.ErrorDetails.Message }
        throw "Azure DevOps request failed ($($Plan.Method) $($Plan.Url)): $detail"
    }

    # The write has succeeded by this point. From here, failures are verification-only and
    # must NOT mask the successful write — guard reads and re-fetch so we still return id/url.
    $id = & $getField $resp 'id'
    if (-not $id) {
        throw "Azure DevOps $($Plan.Method) succeeded but the response contained no work-item id. Inspect manually."
    }
    $webUrl = "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_workitems/edit/$id"

    # Re-fetch to verify the write landed (cheap insurance against silent loss).
    $check = $null
    try {
        $verifyUrl = "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_apis/wit/workitems/$id`?api-version=7.1"
        $check = Invoke-RestMethod -Uri $verifyUrl -Method Get -Headers $headers
    }
    catch {
        Write-Warning "Work item $id was written, but the verification re-fetch failed ($($_.Exception.Message)). The write itself succeeded; skipping body/field verification."
    }

    # Pull the fields bag StrictMode-safely; $checkFields is $null when the re-fetch failed.
    $checkFields = & $getField $check 'fields'

    if ($checkFields -and $BodyField) {
        # Compare what we sent to what landed. Match the body op; guard against an empty/absent
        # Patch under StrictMode. Note: Azure DevOps normalizes/re-renders HTML on store (strips
        # tags, expands entities), so landed length legitimately differs from sent. Only warn on
        # GROSS loss (< 50%), which catches "field didn't land / was truncated" without crying
        # wolf over normal normalization.
        $bodyOp = @($Plan.Patch | Where-Object { $_.path -eq "/fields/$BodyField" })
        $sent = if ($bodyOp.Count -gt 0) { $bodyOp[0].value } else { $null }
        $got  = & $getField $checkFields $BodyField
        if ($sent) {
            $gotLen = ([string]$got).Length
            if ($gotLen -lt ([math]::Floor($sent.Length * 0.5))) {
                Write-Warning "Body verification: sent $($sent.Length) chars to '$BodyField' but only $gotLen landed. Possible truncation — inspect the work item."
            }
        }
    }

    $result = [pscustomobject]@{
        id    = $id
        url   = $webUrl
        type  = & $getField $checkFields 'System.WorkItemType'
        title = & $getField $checkFields 'System.Title'
        state = & $getField $checkFields 'System.State'
    }
    Write-Host "Work item $id : $webUrl" -ForegroundColor Green
    return $result
}

function Get-AzdoCurrentIterationPath {
    param([string]$Org,[string]$Project,[string]$PatEnvVar)
    $headers = Get-AzdoAuthHeader -PatEnvVar $PatEnvVar
    $url = "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_apis/work/teamsettings/iterations?`$timeframe=current&api-version=7.1"
    $current = @((Invoke-RestMethod -Uri $url -Method Get -Headers $headers).value)
    if ($current.Count -eq 0) {
        throw "The default team of '$Project' has no current sprint. Pass -Fields @{ 'System.IterationPath' = '...' } or remove defaultIteration from the config."
    }
    return $current[0].path
}

function Add-AzdoDefaultIteration {
    param([Parameter(Mandatory)] $Config, [hashtable]$Fields, [string]$Org, [string]$Project, [string]$PatEnvVar)
    $setting = $Config.PSObject.Properties['defaultIteration']
    if ($null -eq $setting -or -not $setting.Value -or $Fields.ContainsKey('System.IterationPath')) { return $Fields }
    if ($setting.Value -ne 'current') { throw "Config defaultIteration must be 'current' (got '$($setting.Value)')." }
    $withIteration = $Fields.Clone()
    $withIteration['System.IterationPath'] = Get-AzdoCurrentIterationPath -Org $Org -Project $Project -PatEnvVar $PatEnvVar
    return $withIteration
}

function Get-AzdoOptional {
    param($Object, [string]$Name)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return $Object.PSObject.Properties[$Name].Value }
    return $null
}

function Get-AzdoBoardSetting {
    param([Parameter(Mandatory)] $Config)
    $board = Get-AzdoOptional $Config 'board'
    if (-not $board) { throw "Config has no 'board' section (team, name, columns); it is needed to move cards." }
    foreach ($key in 'team', 'name') {
        if (-not (Get-AzdoOptional $board $key)) { throw "Config board.$key is missing." }
    }
    return $board
}

function Resolve-AzdoColumnName {
    param([Parameter(Mandatory)] $Board, [Parameter(Mandatory)][string]$Column)
    $alias = Get-AzdoOptional (Get-AzdoOptional $Board 'columns') $Column
    if ($alias) { return $alias }
    return $Column
}

function Invoke-AzdoGet {
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$PatEnvVar)
    return Invoke-RestMethod -Uri $Url -Method Get -Headers (Get-AzdoAuthHeader -PatEnvVar $PatEnvVar)
}

function Get-AzdoBoardLayout {
    param([string]$Org, [string]$Project, [Parameter(Mandatory)] $Board, [string]$PatEnvVar)
    $base = "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/$([uri]::EscapeDataString($Board.team))/_apis/work"
    $layout = Invoke-AzdoGet -Url "$base/boards/$([uri]::EscapeDataString($Board.name))?api-version=7.1" -PatEnvVar $PatEnvVar
    $areas = Invoke-AzdoGet -Url "$base/teamsettings/teamfieldvalues?api-version=7.1" -PatEnvVar $PatEnvVar
    return [pscustomobject]@{
        columnField = $layout.fields.columnField.referenceName
        columns     = @($layout.columns)
        areas       = @($areas.values)
    }
}

function Get-AzdoColumnTarget {
    param([Parameter(Mandatory)] $Layout, [Parameter(Mandatory)][string]$ColumnName, [Parameter(Mandatory)][string]$Type)
    $match = @($Layout.columns | Where-Object { $_.name -eq $ColumnName })
    if ($match.Count -eq 0) { throw "The board has no column '$ColumnName'. Columns: $(@($Layout.columns | ForEach-Object { $_.name }) -join ', ')." }
    $state = Get-AzdoOptional $match[0].stateMappings $Type
    if (-not $state) { throw "Column '$ColumnName' takes no '$Type' items." }
    return [pscustomobject]@{ column = $match[0].name; state = $state }
}

function Build-AzdoMovePatch {
    param([Parameter(Mandatory)] $Target, [Parameter(Mandatory)][string]$ColumnField, [string]$CurrentState, [string]$CurrentColumn)
    $ops = [System.Collections.Generic.List[object]]::new()
    if ($CurrentState -ne $Target.state) { $ops.Add([pscustomobject]@{ op = 'add'; path = '/fields/System.State'; value = $Target.state }) }
    if ($CurrentColumn -ne $Target.column) { $ops.Add([pscustomobject]@{ op = 'add'; path = "/fields/$ColumnField"; value = $Target.column }) }
    return $ops.ToArray()
}

function Invoke-AzdoMove {
    param([string]$Org, [string]$Project, [string]$PatEnvVar, [Parameter(Mandatory)] $Layout, [int]$Id, [string]$ColumnName, [switch]$DryRun)
    $item = Invoke-AzdoGet -Url "$($Org.TrimEnd('/'))/$([uri]::EscapeDataString($Project))/_apis/wit/workitems/$Id`?api-version=7.1" -PatEnvVar $PatEnvVar
    $state = $item.fields.'System.State'
    $current = Get-AzdoOptional $item.fields $Layout.columnField
    $target = Get-AzdoColumnTarget -Layout $Layout -ColumnName $ColumnName -Type $item.fields.'System.WorkItemType'
    $patch = @(Build-AzdoMovePatch -Target $target -ColumnField $Layout.columnField -CurrentState $state -CurrentColumn $current)
    $result = [pscustomobject]@{ id = $Id; from = $current; to = $target.column; state = $target.state; changed = ($patch.Count -gt 0) }
    if ($patch.Count -eq 0) { return $result }

    $plan = New-AzdoRequestPlan -Action update -Org $Org -Project $Project -Id $Id -Patch $patch
    if ($DryRun) {
        Write-Host "DRY RUN — would move $Id from '$current' to '$($target.column)' (state $state -> $($target.state)): $($plan.Json -replace '\s+', ' ')" -ForegroundColor Yellow
        return $result
    }
    try {
        Invoke-RestMethod -Uri $plan.Url -Method $plan.Method -Body $plan.BodyBytes -ContentType $plan.ContentType -Headers (Get-AzdoAuthHeader -PatEnvVar $PatEnvVar) | Out-Null
    }
    catch {
        $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "Moving work item $Id to '$($target.column)' failed: $detail"
    }
    Write-Host "Work item $Id : '$current' -> '$($target.column)'" -ForegroundColor Green
    return $result
}

function Get-AzdoPullRequestIds {
    param($Relations)
    return @(@($Relations) | Where-Object { $_ -and $_.url -like 'vstfs:///Git/PullRequestId/*' } |
        ForEach-Object { [int](([uri]::UnescapeDataString($_.url) -split '/')[-1]) } | Sort-Object -Unique)
}

function Get-AzdoMergeVerdict {
    param([string[]]$Statuses = @())
    $live = @($Statuses | Where-Object { $_ -ne 'abandoned' })
    if (@($Statuses).Count -eq 0) { return 'no-pr' }
    if ($live.Count -eq 0) { return 'abandoned' }
    if (@($live | Where-Object { $_ -ne 'completed' }).Count -gt 0) { return 'waiting' }
    return 'merged'
}

function Format-AzdoAreaClause {
    param([Parameter(Mandatory)][object[]]$Areas)
    $parts = foreach ($a in $Areas) {
        $path = $a.value.Replace("'", "''")
        if ($a.includeChildren) { "[System.AreaPath] UNDER '$path'" } else { "[System.AreaPath] = '$path'" }
    }
    return '(' + ($parts -join ' OR ') + ')'
}

function Invoke-AzdoAdvanceMerged {
    param([string]$Org, [string]$Project, [string]$PatEnvVar, [Parameter(Mandatory)] $Layout, [string]$From, [string]$To, [switch]$DryRun)
    $orgTrimmed = $Org.TrimEnd('/')
    $projEnc = [uri]::EscapeDataString($Project)
    $wiql = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = '$($Project.Replace("'", "''"))' AND [$($Layout.columnField)] = '$($From.Replace("'", "''"))' AND $(Format-AzdoAreaClause -Areas $Layout.areas) ORDER BY [System.Id]"
    $body = [Text.Encoding]::UTF8.GetBytes((@{ query = $wiql } | ConvertTo-Json))
    $ids = @((Invoke-RestMethod -Uri "$orgTrimmed/$projEnc/_apis/wit/wiql?api-version=7.1" -Method Post -Body $body -ContentType 'application/json; charset=utf-8' -Headers (Get-AzdoAuthHeader -PatEnvVar $PatEnvVar)).workItems | ForEach-Object { $_.id })

    foreach ($id in $ids) {
        $item = Invoke-AzdoGet -Url "$orgTrimmed/$projEnc/_apis/wit/workitems/$id`?`$expand=relations&api-version=7.1" -PatEnvVar $PatEnvVar
        $prs = @(Get-AzdoPullRequestIds -Relations (Get-AzdoOptional $item 'relations'))
        $statuses = @(foreach ($pr in $prs) { (Invoke-AzdoGet -Url "$orgTrimmed/_apis/git/pullrequests/$pr`?api-version=7.1" -PatEnvVar $PatEnvVar).status })
        $verdict = Get-AzdoMergeVerdict -Statuses $statuses
        $moved = $false
        if ($verdict -eq 'merged') {
            $moved = (Invoke-AzdoMove -Org $Org -Project $Project -PatEnvVar $PatEnvVar -Layout $Layout -Id $id -ColumnName $To -DryRun:$DryRun).changed
        }
        [pscustomobject]@{
            id      = $id
            title   = $item.fields.'System.Title'
            verdict = $verdict
            prs     = (@(for ($i = 0; $i -lt $prs.Count; $i++) { "$($prs[$i])=$($statuses[$i])" }) -join ' ')
            moved   = $moved -and -not $DryRun
        }
    }
}

function Invoke-Main {
    param(
        [string]$Action, [int]$Id, [string]$Type, [string]$Title, [string]$Body,
        [hashtable]$Fields = @{}, [string]$AssignedTo, [string]$Org, [string]$Project,
        [string]$PatEnvVar, [string]$ConfigPath, [string]$Column,
        [string]$FromColumn = 'review', [string]$ToColumn = 'merged', [switch]$DryRun
    )
    if ($Action -notin @('create', 'update', 'move', 'advance-merged')) {
        throw "-Action must be 'create', 'update', 'move' or 'advance-merged' (got '$Action')."
    }

    $cfg = Resolve-AzdoConfig -ConfigPath $ConfigPath

    if (-not $Org)        { $Org = $cfg.org }
    if (-not $Project)    { $Project = $cfg.project }
    if (-not $PatEnvVar)  { $PatEnvVar = $cfg.patEnvVar }
    if (-not $AssignedTo) { $AssignedTo = $cfg.defaultAssignee }
    if (-not $Org)     { throw "Org not provided and not in config." }
    if (-not $Project) { throw "Project not provided and not in config." }

    if ($Action -in 'move', 'advance-merged') {
        $board = Get-AzdoBoardSetting -Config $cfg
        $layout = Get-AzdoBoardLayout -Org $Org -Project $Project -Board $board -PatEnvVar $PatEnvVar
        if ($Action -eq 'move') {
            if (-not $Id) { throw "-Id is required for move." }
            if (-not $Column) { throw "-Column is required for move (a column name or a key of board.columns)." }
            return Invoke-AzdoMove -Org $Org -Project $Project -PatEnvVar $PatEnvVar -Layout $layout -Id $Id -ColumnName (Resolve-AzdoColumnName -Board $board -Column $Column) -DryRun:$DryRun
        }
        return @(Invoke-AzdoAdvanceMerged -Org $Org -Project $Project -PatEnvVar $PatEnvVar -Layout $layout `
                -From (Resolve-AzdoColumnName -Board $board -Column $FromColumn) -To (Resolve-AzdoColumnName -Board $board -Column $ToColumn) -DryRun:$DryRun)
    }

    if ($Action -eq 'create') {
        if (-not $Title) { throw "-Title is required for create." }
        if (-not $Type)  { $Type = $cfg.defaultType }
        if (-not $Type)  { throw "-Type not provided and no defaultType in config." }
        $Fields = Add-AzdoDefaultIteration -Config $cfg -Fields $Fields -Org $Org -Project $Project -PatEnvVar $PatEnvVar
    }
    # Fail fast with a clear message rather than a confusing 404 from .../workitems/0 when
    # an update later needs the id (type lookup, the request URL, the verify re-fetch).
    if ($Action -eq 'update' -and -not $Id) { throw "-Id is required for update." }

    # Body field needs a type. On update without -Type, fetch the item to learn its type.
    $bodyField = $null
    if ($Body) {
        $effectiveType = $Type
        if (-not $effectiveType -and $Action -eq 'update') {
            $effectiveType = Get-AzdoWorkItemType -Org $Org -Project $Project -Id $Id -PatEnvVar $PatEnvVar
        }
        if (-not $effectiveType) { throw "Cannot resolve body field without a work-item type." }
        $bodyField = Resolve-AzdoBodyField -Config $cfg -Type $effectiveType
    }

    $patch = Build-AzdoPatch -Title $Title -Body $Body -BodyField $bodyField -AssignedTo $AssignedTo -Fields $Fields
    if ($patch.Count -eq 0) { throw "Nothing to do: no Title, Body, AssignedTo, or Fields supplied." }

    $plan = New-AzdoRequestPlan -Action $Action -Org $Org -Project $Project -Type $Type -Id $Id -Patch $patch
    $plan | Add-Member -NotePropertyName BodyField -NotePropertyValue $bodyField -PassThru | Out-Null

    if ($DryRun) {
        # The whole point of DryRun is to eyeball the body (often Swedish å/ä/ö) before sending.
        # Force the console to UTF-8 for the preview so it doesn't render as mojibake on a non-UTF8
        # codepage, then restore the previous encoding. (The bytes on the wire are already correct;
        # this only affects what the human sees.)
        $prevEnc = $null
        try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
        try {
            Write-Host "DRY RUN — no request sent." -ForegroundColor Yellow
            Write-Host "$($plan.Method) $($plan.Url)"
            Write-Host "Content-Type: $($plan.ContentType)"
            Write-Host "Authorization: Basic <redacted>"
            Write-Host "Body ($($plan.BodyByteCount) bytes):"
            Write-Host $plan.Json
        }
        finally {
            if ($null -ne $prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } }
        }
        return $plan
    }

    return Invoke-AzdoAndVerify -Plan $plan -PatEnvVar $PatEnvVar -Org $Org -Project $Project -BodyField $bodyField
}

# Guard: when dot-sourced for tests, InvocationName is '.', so Main does not run.
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-Main @PSBoundParameters
}
