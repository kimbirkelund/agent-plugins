<#
.SYNOPSIS
    Resolve a gitlab.com/tmsdk merge request into the issues it works on.

.DESCRIPTION
    Returns the union of the issues the merge request closes (`closes_issues`) and the issue
    numbered by its source branch (`<digits>-...`, in the merge request's own project). Closing
    issues are canonicalised through Resolve-IssueUrl.ps1; those that do not resolve (another
    host or group) are dropped. The SPARK label is not checked here; Set-TrackedIssue.ps1 does.

    Throws when the URL is not a tmsdk merge request URL, or when glab fails.

.PARAMETER Url
    `https://gitlab.com/tmsdk/<project path>/-/merge_requests/<iid>`. Query, fragment and any
    trailing path are ignored.

.OUTPUTS
    A JSON array of canonical issue URLs, de-duplicated; `[]` when there are none.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Url
)

$ErrorActionPreference = 'Stop';

$resolveIssueUrl = Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1';

$pattern = '^https://gitlab\.com/(?<path>tmsdk(?:/(?!-(?:/|$))[^/?#]+)+)/-/merge_requests/(?<iid>[0-9]+)\b';
$match = [regex]::Match($Url.Trim(), $pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase);
$iid = 0;
if (-not $match.Success -or -not [int]::TryParse($match.Groups['iid'].Value, [ref]$iid))
{
    throw "Not a gitlab.com/tmsdk merge request URL: $Url";
}
$projectPath = $match.Groups['path'].Value.ToLowerInvariant();
$apiProject = $projectPath.Replace('/', '%2F');

function Invoke-Glab
{
    param([string] $Endpoint)

    $json = & glab api $Endpoint 2>$null;
    if ($LASTEXITCODE -ne 0)
    {
        throw "glab api $Endpoint exited with $LASTEXITCODE";
    }
    return (($json -join "`n") | ConvertFrom-Json);
}

$issues = [System.Collections.Generic.List[string]]::new();

# closes_issues is paginated; read pages of 100 until one comes back short.
$perPage = 100;
$closing = @();
for ($page = 1; $page -le 100; $page++)
{
    $items = @(Invoke-Glab "projects/$apiProject/merge_requests/$iid/closes_issues?per_page=$perPage&page=$page");
    $closing += $items;
    if ($items.Count -lt $perPage)
    {
        break;
    }
}

foreach ($item in $closing)
{
    $resolved = & $resolveIssueUrl -Url ([string] $item.web_url);
    if ($resolved -and -not $issues.Contains($resolved.Url))
    {
        $issues.Add($resolved.Url);
    }
}

$request = Invoke-Glab "projects/$apiProject/merge_requests/$iid";
$branchMatch = [regex]::Match([string] $request.source_branch, '^(\d+)-');
$branchIid = 0;
if ($branchMatch.Success -and [int]::TryParse($branchMatch.Groups[1].Value, [ref]$branchIid))
{
    $branchUrl = "https://gitlab.com/$projectPath/-/issues/$branchIid";
    if (-not $issues.Contains($branchUrl))
    {
        $issues.Add($branchUrl);
    }
}

ConvertTo-Json -InputObject @($issues) -Compress;
