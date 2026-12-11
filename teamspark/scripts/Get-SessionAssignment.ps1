<#
.SYNOPSIS
    The assignments in force for a session: the model's, else the one discovery made.

.DESCRIPTION
    Returns the store's `assignments` when it has any, `-None` entries included: a record by the
    model replaces the automatic one for the whole session. Otherwise returns the discovery
    file's `assignment` (`<session id>.discovery.json` beside the store) as a one-entry list with
    an empty `secondary`. Otherwise returns nothing, also when the discovery file cannot be read. Timestamps stay text. Reads only.

.PARAMETER StorePath
    The session store `<StateRoot>/sessions/<session id>.json`.

.OUTPUTS
    Zero or more hashtables with `from`, `primary` and `secondary`; callers wrap the call in
    `@()`.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $StorePath
)

$ErrorActionPreference = 'Stop';

$store = Get-Content -LiteralPath $StorePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String;
if ($store -is [hashtable] -and $store.ContainsKey('assignments') -and $store['assignments'])
{
    $own = @(@($store['assignments']) | Where-Object { $null -ne $_ });
    if ($own.Count -gt 0)
    {
        return $own;
    }
}

$name = [IO.Path]::GetFileNameWithoutExtension($StorePath);
$discoveryPath = Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($StorePath))) "$name.discovery.json";
if (-not (Test-Path -LiteralPath $discoveryPath -PathType Leaf))
{
    return;
}
try
{
    $discovery = Get-Content -LiteralPath $discoveryPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String;
}
catch
{
    # An unreadable discovery file is the same as none; discovery rewrites it.
    return;
}
if ($discovery -isnot [System.Collections.IDictionary])
{
    return;
}
$assignment = $discovery['assignment'];
if ($assignment -is [System.Collections.IDictionary] -and $assignment['primary'])
{
    return , @{ from = [string] $assignment['from']; primary = [string] $assignment['primary']; secondary = @() };
}
