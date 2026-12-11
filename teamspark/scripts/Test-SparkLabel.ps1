<#
.SYNOPSIS
    Test whether a gitlab.com/tmsdk issue carries the SPARK label.

.DESCRIPTION
    Resolves the URL with Resolve-IssueUrl.ps1, reads the issue through `glab api` and looks for
    a label equal to `SPARK` in any casing. Throws when the URL is not a tmsdk issue URL or when
    `glab` fails or returns something unreadable.

.PARAMETER Url
    The issue URL.

.OUTPUTS
    `$true` when the label is present, `$false` when it is not.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Url
)

$ErrorActionPreference = 'Stop';

$issue = & (Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1') -Url $Url;
if (-not $issue)
{
    throw "Not a gitlab.com/tmsdk issue URL: $Url";
}

$json = & glab api "projects/$($issue.ApiProject)/issues/$($issue.Iid)" 2>$null;
if ($LASTEXITCODE -ne 0)
{
    throw "glab exited with $LASTEXITCODE";
}
$labels = @((($json -join "`n") | ConvertFrom-Json).labels);
return (@($labels | Where-Object { "$_" -ieq 'SPARK' }).Count -gt 0);
