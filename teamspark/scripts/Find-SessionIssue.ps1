<#
.SYNOPSIS
    Discover the gitlab.com/tmsdk issue a session works on, from sources the model did not name.

.DESCRIPTION
    Gathers issue references in ranked tiers and records the single SPARK-labelled issue of the
    best tier that has any. Tiers, best first:
      1 branch-mr         the merge request of the checked-out branch, looked up by source
                          branch in any state, at most once per -MergeRequestLookupMinutes
      2 earlier-session   the last primary of the latest earlier session on the same project and
                          branch
      3 plan-file         `*plan*.md` in the repository root, and plan files outside it that the
                          transcript names
      4 commit-message    commit messages of the branch since the default branch
      5 transcript        URLs in prompts, assistant text, tool input and tool output
    Tiers 1, 2 and 4 are skipped on the default branch and on a detached HEAD. Bare `#n`/`!n`
    count only in commit messages. Merge request references resolve through
    Resolve-MergeRequestIssue.ps1 (cached, at most 5 new resolutions per run); labels come from
    Test-SparkLabel.ps1 (cached, at most 10 new checks per run). A glab failure is logged. A tier that is incomplete, because a
    merge request is unresolved (glab failed or the budget is spent) or a label is unknown (glab
    failed or the budget of label checks is spent), records
    its candidates only and stops discovery for this run, so no lower tier decides past it.

    Writes `<session id>.discovery.json` beside the store, through a temp file and a rename. One
    SPARK issue in the deciding tier sets `assignment` (from the store's `startedAt`); several
    leave `candidates` only. Returns without writing when the store has any assignment or the
    discovery file already has an `assignment`. Never writes the store. Never throws. An unreadable discovery file is logged and replaced.

.PARAMETER StorePath
    The session store `<StateRoot>/sessions/<session id>.json`.

.PARAMETER TranscriptPath
    The session transcript (JSONL).

.PARAMETER Cwd
    The session's working directory.

.PARAMETER LogPath
    File that failures are appended to.

.PARAMETER MergeRequestLookupMinutes
    How long the lookup of the branch's merge request is reused for the same branch.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $StorePath,

    [string] $TranscriptPath,

    [string] $Cwd,

    [string] $LogPath,

    [int] $MergeRequestLookupMinutes = 5
)

$ErrorActionPreference = 'Stop';

$findIssueReference = Join-Path $PSScriptRoot 'Find-IssueReference.ps1';
$testSparkLabel = Join-Path $PSScriptRoot 'Test-SparkLabel.ps1';
$resolveMergeRequestIssue = Join-Path $PSScriptRoot 'Resolve-MergeRequestIssue.ps1';

$script:MaxNewMergeRequestResolutions = 5;
$script:MaxNewLabelChecks = 10;
$script:MaxPlanFiles = 10;
$script:MaxPlanBytes = 1MB;
$script:MaxCommits = 200;

function Write-Log
{
    param([string] $Message)

    if (-not $LogPath)
    {
        return;
    }
    try
    {
        $stamp = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
        Add-Content -LiteralPath $LogPath -Value "$stamp Find-SessionIssue: $Message";
    }
    catch
    {
        # Logging must never fail discovery.
    }
}

function ConvertTo-TimeText
{
    param($Value)

    if ($Value -is [datetime])
    {
        return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
    }
    return [string] $Value;
}

function Invoke-Git
{
    param([string[]] $Arguments)

    if (-not $Cwd -or -not (Test-Path -LiteralPath $Cwd -PathType Container))
    {
        return $null;
    }
    $output = & git -C $Cwd @Arguments 2>$null;
    if ($LASTEXITCODE -ne 0)
    {
        return $null;
    }
    return (@($output) -join "`n").Trim();
}

function New-Refs
{
    return @{
        Issues        = [System.Collections.Generic.List[string]]::new()
        MergeRequests = [System.Collections.Generic.List[string]]::new()
        Incomplete    = $false
    };
}

# Adds the references found in decoded text; a short reference needs -AllowBare and a project.
function Add-Refs
{
    param($Refs, [string] $Text, [switch] $AllowBare)

    if (-not $Text)
    {
        return;
    }
    if ($AllowBare)
    {
        $found = & $findIssueReference -Text $Text -ProjectPath $script:Project -AllowBareRef;
    }
    else
    {
        $found = & $findIssueReference -Text $Text;
    }
    foreach ($url in $found.Issues)
    {
        if (-not $Refs.Issues.Contains($url))
        {
            $Refs.Issues.Add($url);
        }
    }
    foreach ($url in $found.MergeRequests)
    {
        if (-not $Refs.MergeRequests.Contains($url))
        {
            $Refs.MergeRequests.Add($url);
        }
    }
}

# Every string value inside a decoded JSON node.
function Get-Strings
{
    param($Node, [int] $Depth = 0)

    if ($null -eq $Node -or $Depth -gt 12)
    {
        return;
    }
    if ($Node -is [string])
    {
        $Node;
    }
    elseif ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [System.Collections.IDictionary])
    {
        foreach ($item in $Node)
        {
            Get-Strings $item ($Depth + 1);
        }
    }
    elseif ($Node -is [pscustomobject])
    {
        foreach ($property in $Node.PSObject.Properties)
        {
            Get-Strings $property.Value ($Depth + 1);
        }
    }
}

# The decoded texts of one transcript entry. Prose is what the user and the assistant wrote;
# Other is tool input and tool output.
function Get-EntryTexts
{
    param($Entry)

    $prose = [System.Collections.Generic.List[string]]::new();
    $other = [System.Collections.Generic.List[string]]::new();
    $message = $Entry.PSObject.Properties['message'];
    if (-not $message -or $null -eq $message.Value)
    {
        return @{ Prose = $prose; Other = $other };
    }
    $content = $message.Value.PSObject.Properties['content'];
    if (-not $content -or $null -eq $content.Value)
    {
        return @{ Prose = $prose; Other = $other };
    }
    if ($content.Value -is [string])
    {
        $prose.Add($content.Value);
        return @{ Prose = $prose; Other = $other };
    }
    foreach ($block in @($content.Value))
    {
        if ($block -isnot [pscustomobject])
        {
            continue;
        }
        $type = $block.PSObject.Properties['type'];
        switch ($(if ($type) { [string] $type.Value } else { '' }))
        {
            'text'
            {
                $text = $block.PSObject.Properties['text'];
                if ($text -and $text.Value -is [string])
                {
                    $prose.Add($text.Value);
                }
            }
            'tool_use'
            {
                $inputProperty = $block.PSObject.Properties['input'];
                if ($inputProperty)
                {
                    foreach ($s in @(Get-Strings $inputProperty.Value))
                    {
                        $other.Add($s);
                    }
                }
            }
            'tool_result'
            {
                $result = $block.PSObject.Properties['content'];
                if ($result)
                {
                    foreach ($s in @(Get-Strings $result.Value))
                    {
                        $other.Add($s);
                    }
                }
            }
        }
    }
    return @{ Prose = $prose; Other = $other };
}

function Read-JsonFile
{
    param([string] $Path)

    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable;
}

# The issues a merge request URL works on: cached, or resolved within the per-run budget.
# Returns $null when it is still unresolved (glab failed, or the budget is spent).
function Get-MergeRequestIssues
{
    param([string] $Url)

    if ($script:Disc['mrIssues'].ContainsKey($Url))
    {
        return , @($script:Disc['mrIssues'][$Url]);
    }
    if ($script:MergeRequestBudget -le 0)
    {
        return $null;
    }
    $script:MergeRequestBudget--;
    try
    {
        $json = & $resolveMergeRequestIssue -Url $Url;
        $parsed = ConvertFrom-Json -InputObject ([string] ($json -join "`n"));
        $issues = @(@($parsed) | Where-Object { $_ } | ForEach-Object { [string] $_ });
        $script:Disc['mrIssues'][$Url] = $issues;
        return , $issues;
    }
    catch
    {
        Write-Log "could not resolve $Url : $($_.Exception.Message)";
        return $null;
    }
}

# $true, $false, or $null when glab could not say or the per-run budget of label checks is spent.
function Get-IsSpark
{
    param([string] $Url)

    if ($script:Disc['labels'].ContainsKey($Url))
    {
        return [bool] $script:Disc['labels'][$Url];
    }
    if ($script:LabelBudget -le 0)
    {
        return $null;
    }
    $script:LabelBudget--;
    try
    {
        $value = [bool] (& $testSparkLabel -Url $Url);
        $script:Disc['labels'][$Url] = $value;
        return $value;
    }
    catch
    {
        Write-Log "could not read labels of $Url : $($_.Exception.Message)";
        return $null;
    }
}

# The SPARK-labelled issues of a tier: its issue references plus those of its merge requests.
# Incomplete is set when a merge request is unresolved or a label is unknown, so the tier may
# hold more SPARK issues than Spark lists.
function Get-TierSparkIssues
{
    param($Refs)

    $incomplete = [bool] $Refs.Incomplete;
    $issues = [System.Collections.Generic.List[string]]::new();
    foreach ($url in $Refs.Issues)
    {
        if (-not $issues.Contains($url))
        {
            $issues.Add($url);
        }
    }
    foreach ($mergeRequest in $Refs.MergeRequests)
    {
        $resolved = Get-MergeRequestIssues $mergeRequest;
        if ($null -eq $resolved)
        {
            $incomplete = $true;
            continue;
        }
        foreach ($url in @($resolved))
        {
            if (-not $issues.Contains($url))
            {
                $issues.Add($url);
            }
        }
    }
    $spark = [System.Collections.Generic.List[string]]::new();
    foreach ($url in $issues)
    {
        $isSpark = Get-IsSpark $url;
        if ($null -eq $isSpark)
        {
            $incomplete = $true;
        }
        elseif ($isSpark)
        {
            $spark.Add($url);
        }
    }
    return @{ Spark = $spark; Incomplete = $incomplete };
}

# Tier 1: the merge request of the checked-out branch, by source branch, any state. The lookup
# is reused for the same branch for -MergeRequestLookupMinutes. A glab failure leaves the tier
# incomplete and the lookup unrecorded, so the next run asks again.
function Get-BranchMergeRequestRefs
{
    $refs = New-Refs;
    $lookup = $script:Disc['mrLookup'];
    $checkedAt = [DateTimeOffset]::MinValue;
    $fresh = [string] $lookup['branch'] -eq $script:Branch -and
    [DateTimeOffset]::TryParse([string] $lookup['checkedAt'], [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $checkedAt) -and
    ([DateTimeOffset]::UtcNow - $checkedAt) -lt [TimeSpan]::FromMinutes($MergeRequestLookupMinutes) -and
    ([DateTimeOffset]::UtcNow - $checkedAt) -ge [TimeSpan]::Zero;
    if (-not $fresh)
    {
        $endpoint = "projects/$([uri]::EscapeDataString($script:Project))/merge_requests?source_branch=$([uri]::EscapeDataString($script:Branch))&order_by=updated_at&per_page=1";
        try
        {
            $json = & glab api $endpoint 2>$null;
            if ($LASTEXITCODE -ne 0)
            {
                throw "glab exited with $LASTEXITCODE";
            }
            $found = @(@(ConvertFrom-Json -InputObject ([string] ($json -join "`n"))) | Where-Object { $_ });
        }
        catch
        {
            Write-Log "could not look up the merge request of branch $($script:Branch) : $($_.Exception.Message)";
            $refs.Incomplete = $true;
            return $refs;
        }
        $url = $null;
        $webUrl = if ($found.Count -gt 0) { $found[0].PSObject.Properties['web_url'] } else { $null };
        if ($webUrl -and $webUrl.Value)
        {
            $url = [string] $webUrl.Value;
        }
        $script:Disc['mrLookup'] = @{ branch = $script:Branch; checkedAt = ConvertTo-TimeText ([DateTime]::UtcNow); mrUrl = $url };
        $lookup = $script:Disc['mrLookup'];
    }
    if ($lookup['mrUrl'])
    {
        Add-Refs $refs ([string] $lookup['mrUrl']);
    }
    return $refs;
}

# Tier 2: the last primary of the most recently written other store with this project and branch.
function Get-EarlierSessionRefs
{
    $refs = New-Refs;
    $directory = Split-Path -Parent $StorePath;
    $own = [IO.Path]::GetFullPath($StorePath);
    $best = $null;
    foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.json' -File -ErrorAction SilentlyContinue))
    {
        if ($file.Name -like '*.discovery.json' -or $file.FullName -eq $own)
        {
            continue;
        }
        try
        {
            $other = Read-JsonFile $file.FullName;
        }
        catch
        {
            continue;
        }
        if ([string] $other['project'] -ne $script:Project -or [string] $other['branch'] -ne $script:Branch)
        {
            continue;
        }
        $list = @(@($other['assignments']) | Where-Object { $null -ne $_ });
        if ($list.Count -eq 0 -or -not $list[-1]['primary'])
        {
            continue;
        }
        if (-not $best -or $file.LastWriteTimeUtc -gt $best.File.LastWriteTimeUtc)
        {
            $best = @{ File = $file; Primary = [string] $list[-1]['primary'] };
        }
    }
    if ($best)
    {
        Add-Refs $refs $best.Primary;
    }
    return $refs;
}

function Get-PlanText
{
    param([string] $Path)

    try
    {
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop;
        if ($item.Length -gt $script:MaxPlanBytes)
        {
            return $null;
        }
        return Get-Content -LiteralPath $Path -Raw;
    }
    catch
    {
        return $null;
    }
}

# Tier 3: plan files in the repository root, and plan files outside it named in prose.
function Get-PlanFileRefs
{
    $refs = New-Refs;
    $top = Invoke-Git @('rev-parse', '--show-toplevel');
    if ($top)
    {
        foreach ($file in @(Get-ChildItem -LiteralPath $top -File -ErrorAction SilentlyContinue))
        {
            if ($file.Name -match '(?i)plan.*\.md$')
            {
                Add-Refs $refs (Get-PlanText $file.FullName);
            }
        }
    }
    $named = [System.Collections.Generic.List[string]]::new();
    foreach ($stored in @($script:Disc['transcriptPlanPaths']))
    {
        $path = [string] $stored;
        if ($path.StartsWith('~/'))
        {
            $path = Join-Path $HOME $path.Substring(2);
        }
        if ($path -notmatch '(?i)plan' -or -not (Test-Path -LiteralPath $path -PathType Leaf))
        {
            continue;
        }
        $full = [IO.Path]::GetFullPath($path);
        if ($top -and $full.StartsWith($top.TrimEnd('/') + '/'))
        {
            continue;
        }
        if (-not $named.Contains($full))
        {
            $named.Add($full);
        }
    }
    foreach ($full in ($named | Select-Object -First $script:MaxPlanFiles))
    {
        Add-Refs $refs (Get-PlanText $full);
    }
    return $refs;
}

# Tier 4: commit messages since the default branch. Needs origin/<default> to exist.
function Get-CommitRefs
{
    $refs = New-Refs;
    if (-not $script:DefaultRef)
    {
        return $refs;
    }
    $log = Invoke-Git @('log', "$($script:DefaultRef)..HEAD", '--format=%B', "--max-count=$($script:MaxCommits)");
    Add-Refs $refs $log -AllowBare;
    return $refs;
}

# Reads the transcript lines not read yet: the references for tier 5 and the plan paths for tier 3.
# The texts of each group are joined and parsed in one call.
function Read-Transcript
{
    $result = @{ PlanPaths = [System.Collections.Generic.List[string]]::new(); Refs = New-Refs; LineCount = 0 };
    if (-not $TranscriptPath -or -not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf))
    {
        return $result;
    }
    $lines = @(Get-Content -LiteralPath $TranscriptPath);
    $result.LineCount = $lines.Count;
    $prose = [System.Collections.Generic.List[string]]::new();
    $other = [System.Collections.Generic.List[string]]::new();
    for ($i = [int] $script:Disc['transcriptLines']; $i -lt $lines.Count; $i++)
    {
        if (-not $lines[$i].Trim())
        {
            continue;
        }
        try
        {
            $entry = $lines[$i] | ConvertFrom-Json;
        }
        catch
        {
            # A last line still being written is read again next time.
            if ($i -eq $lines.Count - 1)
            {
                $result.LineCount = $i;
            }
            continue;
        }
        $texts = Get-EntryTexts $entry;
        foreach ($text in $texts.Prose) { $prose.Add($text); }
        foreach ($text in $texts.Other) { $other.Add($text); }
    }
    $proseText = $prose -join "`n";
    $otherText = $other -join "`n";
    Add-Refs $result.Refs $proseText;
    Add-Refs $result.Refs $otherText;
    $pattern = '(?<![\w.~])(?:~/|/)[^\s"''`<>()\[\]]+\.md(?!\w|-|\.\w)';
    foreach ($match in [regex]::Matches($proseText, $pattern))
    {
        if ($match.Value -match '(?i)plan' -and -not $result.PlanPaths.Contains($match.Value))
        {
            $result.PlanPaths.Add($match.Value);
        }
    }
    return $result;
}

try
{
    if (-not (Test-Path -LiteralPath $StorePath -PathType Leaf))
    {
        return;
    }
    $store = Read-JsonFile $StorePath;
    if (@(@($store['assignments']) | Where-Object { $null -ne $_ }).Count -gt 0)
    {
        return;
    }
    $sessionName = [IO.Path]::GetFileNameWithoutExtension($StorePath);
    $discoveryPath = Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($StorePath))) "$sessionName.discovery.json";

    $script:Disc = @{};
    if (Test-Path -LiteralPath $discoveryPath -PathType Leaf)
    {
        try
        {
            $read = Read-JsonFile $discoveryPath;
            if ($read -isnot [System.Collections.IDictionary])
            {
                throw 'not a JSON object';
            }
            $script:Disc = $read;
        }
        catch
        {
            # Start again from nothing; the write at the end replaces the file.
            Write-Log "could not read $discoveryPath, starting afresh: $($_.Exception.Message)";
            $script:Disc = @{};
        }
    }
    if ($script:Disc['assignment'])
    {
        return;
    }
    foreach ($key in 'mrIssues', 'labels')
    {
        if ($script:Disc[$key] -isnot [System.Collections.IDictionary])
        {
            $script:Disc[$key] = @{};
        }
    }
    if ($script:Disc['mrLookup'] -isnot [System.Collections.IDictionary])
    {
        $script:Disc['mrLookup'] = @{ branch = ''; checkedAt = ''; mrUrl = $null };
    }
    if ($script:Disc['transcriptRefs'] -isnot [System.Collections.IDictionary])
    {
        $script:Disc['transcriptRefs'] = @{ issues = @(); mergeRequests = @() };
    }
    # ConvertFrom-Json turns ISO timestamps into DateTime; the file keeps them as text.
    if ($script:Disc['mrLookup']['checkedAt'] -is [datetime])
    {
        $script:Disc['mrLookup']['checkedAt'] = ConvertTo-TimeText $script:Disc['mrLookup']['checkedAt'];
    }
    $script:Disc['schemaVersion'] = 1;
    $script:Disc['transcriptLines'] = [int] $script:Disc['transcriptLines'];
    $script:MergeRequestBudget = $script:MaxNewMergeRequestResolutions;
    $script:LabelBudget = $script:MaxNewLabelChecks;

    # Where the session is: branch-keyed tiers need a named branch that is not the default.
    $script:Project = [string] $store['project'];
    $script:Branch = [string] (Invoke-Git @('branch', '--show-current'));
    $script:DefaultRef = $null;
    $defaultName = $null;
    $head = Invoke-Git @('symbolic-ref', '--short', 'refs/remotes/origin/HEAD');
    if ($head -and $head.StartsWith('origin/'))
    {
        $defaultName = $head.Substring('origin/'.Length);
    }
    else
    {
        foreach ($candidate in 'main', 'master')
        {
            if ($null -ne (Invoke-Git @('rev-parse', '--verify', '--quiet', "refs/remotes/origin/$candidate")))
            {
                $defaultName = $candidate;
                break;
            }
        }
    }
    if ($defaultName -and $null -ne (Invoke-Git @('rev-parse', '--verify', '--quiet', "refs/remotes/origin/$defaultName")))
    {
        $script:DefaultRef = "origin/$defaultName";
    }
    $onDefault = ($script:Branch -and $defaultName -and $script:Branch -eq $defaultName) -or $script:Branch -in 'main', 'master';
    $branchKeyed = [bool] $script:Branch -and -not $onDefault;

    $transcript = Read-Transcript;
    $transcriptRefs = New-Refs;
    foreach ($url in @($script:Disc['transcriptRefs']['issues']))
    {
        if ($url) { $transcriptRefs.Issues.Add([string] $url); }
    }
    foreach ($url in @($script:Disc['transcriptRefs']['mergeRequests']))
    {
        if ($url) { $transcriptRefs.MergeRequests.Add([string] $url); }
    }
    foreach ($url in $transcript.Refs.Issues)
    {
        if (-not $transcriptRefs.Issues.Contains($url)) { $transcriptRefs.Issues.Add($url); }
    }
    foreach ($url in $transcript.Refs.MergeRequests)
    {
        if (-not $transcriptRefs.MergeRequests.Contains($url)) { $transcriptRefs.MergeRequests.Add($url); }
    }
    $script:Disc['transcriptRefs'] = @{ issues = @($transcriptRefs.Issues); mergeRequests = @($transcriptRefs.MergeRequests) };
    $planPaths = [System.Collections.Generic.List[string]]::new();
    foreach ($path in @($script:Disc['transcriptPlanPaths']))
    {
        if ($path) { $planPaths.Add([string] $path); }
    }
    foreach ($path in $transcript.PlanPaths)
    {
        if (-not $planPaths.Contains($path)) { $planPaths.Add($path); }
    }
    $script:Disc['transcriptPlanPaths'] = @($planPaths);
    if ($transcript.LineCount -gt $script:Disc['transcriptLines'])
    {
        $script:Disc['transcriptLines'] = $transcript.LineCount;
    }

    # The tiers, best first; each reads its references only when the tiers above found nothing
    # and were complete.
    $tiers = @(
        @{ Tier = 1; Source = 'branch-mr'; Skip = -not ($branchKeyed -and $script:Project); Get = { Get-BranchMergeRequestRefs } },
        @{ Tier = 2; Source = 'earlier-session'; Skip = -not ($branchKeyed -and $script:Project); Get = { Get-EarlierSessionRefs } },
        @{ Tier = 3; Source = 'plan-file'; Skip = $false; Get = { Get-PlanFileRefs } },
        @{ Tier = 4; Source = 'commit-message'; Skip = -not $branchKeyed; Get = { Get-CommitRefs } },
        @{ Tier = 5; Source = 'transcript'; Skip = $false; Get = { $transcriptRefs } }
    );

    $script:Disc['candidates'] = @();
    $script:Disc.Remove('assignment');
    foreach ($tier in $tiers)
    {
        if ($tier.Skip)
        {
            continue;
        }
        $found = Get-TierSparkIssues (& $tier.Get);
        $spark = @($found.Spark);
        if ($spark.Count -eq 0 -and -not $found.Incomplete)
        {
            continue;
        }
        $script:Disc['candidates'] = @($spark | ForEach-Object { @{ url = $_; source = $tier.Source; tier = $tier.Tier } });
        # An incomplete tier decides nothing, and no lower tier may decide past it; the next run
        # tries again.
        if (-not $found.Incomplete -and $spark.Count -eq 1 -and $store['startedAt'])
        {
            $script:Disc['assignment'] = @{ from = ConvertTo-TimeText $store['startedAt']; primary = $spark[0]; source = $tier.Source };
        }
        break;
    }

    $tempFile = "$discoveryPath.$PID.tmp";
    try
    {
        Set-Content -LiteralPath $tempFile -Value ($script:Disc | ConvertTo-Json -Depth 10);
        Move-Item -LiteralPath $tempFile -Destination $discoveryPath -Force;
    }
    finally
    {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue;
    }
}
catch
{
    Write-Log "failed: $($_.Exception.Message)";
}
