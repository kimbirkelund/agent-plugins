<#
.SYNOPSIS
    Resolve a GitLab issue URL under the tmsdk group into its canonical form and parts.

.DESCRIPTION
    Accepts `https://gitlab.com/tmsdk/<project path>/-/issues/<iid>`, and the
    `/-/work_items/<iid>` form, which is canonicalised to `issues`. Host and group match in any
    casing and the canonical project path is lower-case. Query, fragment and any trailing
    path are dropped. The project path may be nested (`tmsdk/a/b`).

    Returns nothing, and does not throw, for anything else: another host, another top-level
    group, a merge request, or text that is not a URL.

.PARAMETER Url
    The URL to resolve.

.OUTPUTS
    One object with `Url` (canonical), `ProjectPath` (`tmsdk/a/b`), `ApiProject` (the path
    URL-encoded, `tmsdk%2Fa%2Fb`) and `Iid` (integer), or nothing.
#>
[CmdletBinding()]
param(
    [AllowNull()]
    [AllowEmptyString()]
    [string]$Url
)

$ErrorActionPreference = 'Stop';

if ([string]::IsNullOrWhiteSpace($Url))
{
    return;
}

# Host and group match in any casing; a project path segment is anything but a bare `-`, which
# marks the end of the path; the iid is ASCII digits ending at a word boundary.
$pattern = '^https://gitlab\.com/(?<path>tmsdk(?:/(?!-(?:/|$))[^/?#]+)+)/-/(?:issues|work_items)/(?<iid>[0-9]+)\b';
$match = [regex]::Match($Url.Trim(), $pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase);
if (-not $match.Success)
{
    return;
}

$projectPath = $match.Groups['path'].Value.ToLowerInvariant();
$iid = 0;
if (-not [int]::TryParse($match.Groups['iid'].Value, [Globalization.NumberStyles]::None, [cultureinfo]::InvariantCulture, [ref]$iid))
{
    return;
}

[pscustomobject]@{
    Url         = "https://gitlab.com/$projectPath/-/issues/$iid"
    ProjectPath = $projectPath
    ApiProject  = $projectPath.Replace('/', '%2F')
    Iid         = $iid
};
