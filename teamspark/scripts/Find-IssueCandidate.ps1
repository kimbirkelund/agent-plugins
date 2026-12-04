<#
.SYNOPSIS
    SessionStart and UserPromptSubmit hook: find gitlab.com/tmsdk issues and merge requests the
    session may be working on, and hint them to the model once.

.DESCRIPTION
    Creates or updates the per-session store `<StateRoot>/sessions/<session-id>.json` with the
    session id, transcript path and working directory. `startedAt` is set when the store is
    created and never changed. Each UserPromptSubmit appends the current time to `prompts`.

    Candidates come from the prompt (issue URLs, merge request URLs, `#<digits>` and
    `!<digits>`, optionally with a project path) and from the branch name (`<digits>-...`). A
    bare short reference is read against the `origin` remote of the working directory, and is
    ignored when that is not a gitlab.com/tmsdk project. A candidate already in `hinted` or in
    the current assignment is dropped; the rest are added to `hinted` and printed as
    `additionalContext`. On SessionStart with a tracked primary issue, one line restates it.

    The hook does nothing in a working directory whose `origin` remote is not a gitlab.com/tmsdk
    project, unless the session already has a store: no store is created and nothing is printed.

    No network calls. Always exits 0; any error, a malformed payload or a missing state root
    produces no output.

.PARAMETER InputJson
    Hook payload as a JSON string. Read from stdin when omitted.

.PARAMETER StateRoot
    Directory under which sessions/ is kept. Defaults to $env:CLAUDE_PLUGIN_DATA. There is no
    fallback: without a state root the script does nothing.

.OUTPUTS
    One `hookSpecificOutput` JSON object when there is text; nothing otherwise.
#>
[CmdletBinding()]
param(
    [string] $InputJson,
    [string] $StateRoot
)

$ErrorActionPreference = 'Stop';

$resolveIssueUrl = Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1';

function Get-UtcNow
{
    return [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
}

# ConvertFrom-Json turns ISO timestamps into DateTime; the store keeps them as text.
function ConvertTo-TimeText
{
    param($Value)

    if ($Value -is [datetime])
    {
        return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
    }
    return [string] $Value;
}

# Reads a payload property that may be absent, which throws under strict mode.
function Get-Field
{
    param($Object, [string] $Name)

    $property = $Object.PSObject.Properties[$Name];
    if ($property)
    {
        return $property.Value;
    }
    return $null;
}

function Invoke-Git
{
    param([string] $WorkingDirectory, [string[]] $Arguments)

    if (-not $WorkingDirectory -or -not (Test-Path -LiteralPath $WorkingDirectory -PathType Container))
    {
        return $null;
    }
    $output = & git -C $WorkingDirectory @Arguments 2>$null;
    if ($LASTEXITCODE -ne 0)
    {
        return $null;
    }
    return (@($output) -join "`n").Trim();
}

# The tmsdk project path of a gitlab.com remote URL (SSH or HTTPS), or $null.
function ConvertTo-ProjectPath
{
    param([string] $Remote)

    if (-not $Remote)
    {
        return $null;
    }
    $pattern = '^(?i:(?:https?://(?:[^@/]+@)?|ssh://(?:[^@/]+@)?)gitlab\.com(?::[0-9]+)?/|[^@/:]+@gitlab\.com:)(?<path>tmsdk/.+?)(?:\.git)?/?$';
    $match = [regex]::Match($Remote.Trim(), $pattern);
    if (-not $match.Success)
    {
        return $null;
    }
    return $match.Groups['path'].Value.ToLowerInvariant();
}

function Add-Candidate
{
    param([System.Collections.Generic.List[object]] $List, [string] $Kind, [string] $Url, [string] $Source)

    foreach ($item in $List)
    {
        if ($item.Url -eq $Url)
        {
            return;
        }
    }
    $List.Add([pscustomobject]@{ Kind = $Kind; Url = $Url; Source = $Source });
}

try
{
    if (-not $PSBoundParameters.ContainsKey('InputJson'))
    {
        $InputJson = [Console]::In.ReadToEnd();
    }
    if ([string]::IsNullOrWhiteSpace($InputJson))
    {
        exit 0;
    }
    if (-not $StateRoot)
    {
        $StateRoot = $env:CLAUDE_PLUGIN_DATA;
    }
    if (-not $StateRoot)
    {
        exit 0;
    }

    $payload = $InputJson | ConvertFrom-Json;
    $sessionId = [string] (Get-Field $payload 'session_id');
    if (-not $sessionId)
    {
        exit 0;
    }
    $cwd = [string] (Get-Field $payload 'cwd');
    $prompt = [string] (Get-Field $payload 'prompt');
    $eventName = [string] (Get-Field $payload 'hook_event_name');
    if (-not $eventName)
    {
        $eventName = if ($null -ne (Get-Field $payload 'prompt')) { 'UserPromptSubmit' } else { 'SessionStart' };
    }

    $safeSession = $sessionId -replace '[^A-Za-z0-9_-]', '_';
    $storeFile = Join-Path (Join-Path $StateRoot 'sessions') "$safeSession.json";
    $now = Get-UtcNow;

    # The session's project, from the origin remote. The configured URL is read, not
    # `remote get-url`, which applies url.<base>.insteadOf rewrites such as SSH host aliases.
    $project = ConvertTo-ProjectPath (Invoke-Git $cwd @('config', '--get', 'remote.origin.url'));
    if (-not $project -and -not (Test-Path -LiteralPath $storeFile))
    {
        exit 0;
    }

    # A store that exists but cannot be read throws, so it is never overwritten.
    $store = @{};
    if (Test-Path -LiteralPath $storeFile)
    {
        $store = Get-Content -LiteralPath $storeFile -Raw | ConvertFrom-Json -AsHashtable;
    }
    if (-not $store.ContainsKey('schemaVersion'))
    {
        $store['schemaVersion'] = 1;
    }
    $store['sessionId'] = $sessionId;
    $store['transcriptPath'] = [string] (Get-Field $payload 'transcript_path');
    $store['cwd'] = $cwd;
    if (-not $store.ContainsKey('startedAt'))
    {
        $store['startedAt'] = $now;
    }
    $store['startedAt'] = ConvertTo-TimeText $store['startedAt'];
    $prompts = @(@($store['prompts']) | Where-Object { $null -ne $_ } | ForEach-Object { ConvertTo-TimeText $_ });
    if ($eventName -eq 'UserPromptSubmit')
    {
        $prompts += $now;
    }
    $store['prompts'] = $prompts;
    $hinted = @(@($store['hinted']) | Where-Object { $_ });
    $assignments = @(@($store['assignments']) | Where-Object { $null -ne $_ });
    if (-not $store.ContainsKey('assignments'))
    {
        $store['assignments'] = @();
    }

    $current = if ($assignments.Count -gt 0) { $assignments[-1] } else { $null };
    $tracked = @();
    if ($current)
    {
        $tracked = @(@($current['primary']) + @($current['secondary']) | Where-Object { $_ });
    }

    $candidates = [System.Collections.Generic.List[object]]::new();

    if ($prompt)
    {
        # URLs: issues through the resolver, merge requests by the same rules.
        $mrPattern = '^https://gitlab\.com/(?<path>tmsdk(?:/(?!-(?:/|$))[^/?#]+)+)/-/merge_requests/(?<iid>[0-9]+)\b';
        foreach ($urlMatch in [regex]::Matches($prompt, '(?i)https://gitlab\.com/[^\s<>"''`()\[\]]+'))
        {
            $token = $urlMatch.Value.TrimEnd('.', ',', ';', ':', '!', '?');
            $issue = & $resolveIssueUrl -Url $token;
            if ($issue)
            {
                Add-Candidate $candidates 'issue' $issue.Url 'the prompt';
                continue;
            }
            $mr = [regex]::Match($token, $mrPattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase);
            $mrIid = 0;
            if ($mr.Success -and [int]::TryParse($mr.Groups['iid'].Value, [ref]$mrIid))
            {
                Add-Candidate $candidates 'mr' "https://gitlab.com/$($mr.Groups['path'].Value.ToLowerInvariant())/-/merge_requests/$mrIid" 'the prompt';
            }
        }

        # Short references, only at text start or after whitespace or an opening bracket.
        $shortPattern = '(?<=^|[\s(\[{])(?<path>(?i:tmsdk)(?:/[^/\s#!()\[\]{}]+)+)?(?<kind>[#!])(?<iid>[0-9]+)(?!\w)';
        foreach ($ref in [regex]::Matches($prompt, $shortPattern))
        {
            $path = if ($ref.Groups['path'].Success) { $ref.Groups['path'].Value.ToLowerInvariant() } else { $project };
            if (-not $path)
            {
                continue;
            }
            $iid = 0;
            if (-not [int]::TryParse($ref.Groups['iid'].Value, [ref]$iid))
            {
                continue;
            }
            if ($ref.Groups['kind'].Value -eq '#')
            {
                Add-Candidate $candidates 'issue' "https://gitlab.com/$path/-/issues/$iid" 'the prompt';
            }
            else
            {
                Add-Candidate $candidates 'mr' "https://gitlab.com/$path/-/merge_requests/$iid" 'the prompt';
            }
        }
    }

    if ($project)
    {
        $branch = Invoke-Git $cwd @('branch', '--show-current');
        $branchMatch = [regex]::Match([string] $branch, '^([0-9]+)-');
        $branchIid = 0;
        if ($branchMatch.Success -and [int]::TryParse($branchMatch.Groups[1].Value, [ref]$branchIid))
        {
            Add-Candidate $candidates 'issue' "https://gitlab.com/$project/-/issues/$branchIid" 'the branch name';
        }
    }

    $fresh = @($candidates | Where-Object { $hinted -notcontains $_.Url -and $tracked -notcontains $_.Url });
    $hinted += @($fresh | ForEach-Object { $_.Url });
    $store['hinted'] = $hinted;

    $parts = @();
    $issues = @($fresh | Where-Object { $_.Kind -eq 'issue' });
    $requests = @($fresh | Where-Object { $_.Kind -eq 'mr' });
    if ($issues.Count -gt 0)
    {
        $lines = @($issues | ForEach-Object { "- $($_.Url) (from $($_.Source))" });
        $parts += (@('Teamspark: this session may be working on these gitlab.com/tmsdk issues:') + $lines + @(
                "If this session's work will progress one of them, use the teamspark:track-issue skill. Otherwise ignore it.")) -join "`n";
    }
    if ($requests.Count -gt 0)
    {
        $lines = @($requests | ForEach-Object { "- $($_.Url)" });
        $parts += (@('Teamspark: these gitlab.com/tmsdk merge requests were mentioned:') + $lines + @(
                "If this session's work will progress one of them, use the teamspark:track-issue skill, which resolves a merge request to its issues.")) -join "`n";
    }
    if ($eventName -eq 'SessionStart' -and $current -and $current['primary'])
    {
        $line = "Teamspark is tracking $($current['primary']) as the primary issue";
        $secondary = @(@($current['secondary']) | Where-Object { $_ });
        if ($secondary.Count -gt 0)
        {
            $line += " and $($secondary -join ', ') as secondary";
        }
        $parts += "$line.";
    }

    New-Item -ItemType Directory -Force -Path (Split-Path $storeFile) | Out-Null;
    $tempFile = "$storeFile.$PID.tmp";
    try
    {
        Set-Content -LiteralPath $tempFile -Value ($store | ConvertTo-Json -Depth 10);
        Move-Item -LiteralPath $tempFile -Destination $storeFile -Force;
    }
    finally
    {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue;
    }

    if ($parts.Count -gt 0)
    {
        [ordered]@{
            hookSpecificOutput = [ordered]@{
                hookEventName     = $eventName
                additionalContext = $parts -join "`n`n"
            }
        } | ConvertTo-Json -Depth 5 -Compress;
    }
    exit 0;
}
catch
{
    exit 0;
}
