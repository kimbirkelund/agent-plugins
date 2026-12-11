BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Publish-IssueTotal.ps1';
    $script:SavedEnv = @{ PATH = $env:PATH; GLAB_STUB_DIR = $env:GLAB_STUB_DIR };
    $script:Url = 'https://gitlab.com/tmsdk/example/app/-/issues/7';
    $script:Endpoint = 'projects/tmsdk%2Fexample%2Fapp/issues/7/notes';

    # A glab stub: answers `api user` with the name in <dir>/user, answers the paginated notes GET with
    # the lines of <dir>/notes.ndjson, logs every call as "<METHOD> <endpoint>" to calls.log (the GET
    # without its query string), saves each write's body to body-<n>.txt, answers {"id": 900} to a write,
    # and fails the method named in <dir>/fail-method with the text in <dir>/fail-output.
    function New-Fixture
    {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $bin = Join-Path $dir 'bin';
        New-Item -ItemType Directory -Path $bin | Out-Null;
        $stub = @'
#!/bin/sh
if [ "$2" = "user" ]; then
    printf '{"username": "%s"}\n' "$(/bin/cat "$GLAB_STUB_DIR/user")"
    exit 0
fi
if [ "$2" = "--paginate" ]; then
    echo "GET ${5%%\?*}" >> "$GLAB_STUB_DIR/calls.log"
    /bin/cat "$GLAB_STUB_DIR/notes.ndjson"
    exit 0
fi
echo "$3 $4" >> "$GLAB_STUB_DIR/calls.log"
n=$(/usr/bin/wc -l < "$GLAB_STUB_DIR/calls.log" | /usr/bin/tr -d ' ')
printf '%s' "${6#body=}" > "$GLAB_STUB_DIR/body-$n.txt"
if [ -f "$GLAB_STUB_DIR/fail-method" ] && [ "$3" = "$(/bin/cat "$GLAB_STUB_DIR/fail-method")" ]; then
    /bin/cat "$GLAB_STUB_DIR/fail-output" >&2
    exit 1
fi
echo '{"id": 900}'
'@;
        $path = Join-Path $bin 'glab';
        Set-Content -LiteralPath $path -Value $stub;
        if (-not $IsWindows) { & /bin/chmod +x $path }
        $env:PATH = $script:SavedEnv.PATH;
        $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH;
        $env:GLAB_STUB_DIR = $dir;
        Set-Content -LiteralPath (Join-Path $dir 'user') -Value 'me';
        return $dir;
    }

    function Set-Notes
    {
        param([string]$Dir, [array]$Notes)
        $lines = foreach ($note in $Notes) { $note | ConvertTo-Json -Compress -Depth 5 };
        Set-Content -LiteralPath (Join-Path $Dir 'notes.ndjson') -Value $lines;
    }

    function New-Note
    {
        param([int]$Id, [string]$Author, [string]$Body, [bool]$System = $false)
        return @{ id = $Id; body = $Body; system = $System; author = @{ username = $Author } };
    }

    function New-SessionBody
    {
        param([string]$Working = '10 min', [string]$Reviewing = '5 min', [string]$Idle = '2 min')
        return "### Claude Code session time`n`nSession ``s``, started 2026-11-20`n`n| Activity | Time |`n| --- | --- |`n| Claude working | $Working |`n| Reviewing (gaps up to 5 min) | $Reviewing |`n| Idle | $Idle |";
    }

    function New-TotalBody
    {
        param([string]$Sessions = '1 session', [string]$Working = '10 min', [string]$Reviewing = '5 min', [string]$Idle = '2 min')
        return "### Claude Code total time`n`n$Sessions`n`n| Activity       | Time   |`n| -------------- | ------ |`n| Claude working | $Working |`n| Reviewing      | $Reviewing |`n| Idle           | $Idle |";
    }

    function Set-Failure
    {
        param([string]$Dir, [string]$Method, [string]$Output)
        Set-Content -LiteralPath (Join-Path $Dir 'fail-method') -Value $Method;
        Set-Content -LiteralPath (Join-Path $Dir 'fail-output') -Value $Output;
    }

    function Get-Calls
    {
        param([string]$Dir)
        $log = Join-Path $Dir 'calls.log';
        if (Test-Path -LiteralPath $log) { return @(Get-Content -LiteralPath $log) }
        return @();
    }

    # Calls other than the GET.
    function Get-Writes
    {
        param([string]$Dir)
        return @(Get-Calls $Dir | Where-Object { $_ -notlike 'GET *' });
    }

    function Get-Body
    {
        param([string]$Dir, [int]$Number)
        return Get-Content -LiteralPath (Join-Path $Dir "body-$Number.txt") -Raw;
    }
}

AfterAll {
    $env:PATH = $script:SavedEnv.PATH;
    $env:GLAB_STUB_DIR = $script:SavedEnv.GLAB_STUB_DIR;
}

Describe 'Publish-IssueTotal.ps1' {
    BeforeEach {
        $script:Dir = New-Fixture;
    }

    It 'makes no write when no session comment counts' {
        Set-Notes $script:Dir @(
            (New-Note 1 'bob' 'just a human comment')
            (New-Note 2 'me' "### Claude Code session time`n`nSession ``s`` also progressed this issue. Its time is tracked on x.")
        );
        & $script:ScriptPath -Url $script:Url;
        Get-Writes $script:Dir | Should -BeNullOrEmpty;
    }

    It 'posts the first total' {
        Set-Notes $script:Dir @((New-Note 1 'me' (New-SessionBody)));
        & $script:ScriptPath -Url $script:Url;
        Get-Writes $script:Dir | Should -Be @("POST $script:Endpoint");
        Get-Calls $script:Dir | Select-Object -First 1 | Should -Be "GET $script:Endpoint";
        (Get-Body $script:Dir 2) | Should -Be (New-TotalBody);
    }

    It 'sums several authors and both time forms, carrying hours' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody '1 h 30 min' '20 min' '1 min'))
            (New-Note 2 'bob' (New-SessionBody '45 min' '1 h 50 min' '3 min'))
            (New-Note 3 'amy' (New-SessionBody '5 min' '5 min' '58 min'))
            (New-Note 4 'bob' 'a human comment')
        );
        & $script:ScriptPath -Url $script:Url;
        $expected = New-TotalBody '3 sessions' '2 h 20 min' '2 h 15 min' '1 h 2 min';
        (Get-Body $script:Dir 2) | Should -Be $expected;
    }

    It 'writes 1 session for a single session comment' {
        Set-Notes $script:Dir @((New-Note 1 'bob' (New-SessionBody)));
        & $script:ScriptPath -Url $script:Url;
        (Get-Body $script:Dir 2) | Should -BeLike "*`n`n1 session`n`n*";
    }

    It 'skips system notes' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody) $true)
            (New-Note 2 'me' (New-SessionBody '3 min' '3 min' '3 min'))
        );
        & $script:ScriptPath -Url $script:Url;
        (Get-Body $script:Dir 2) | Should -Be (New-TotalBody '1 session' '3 min' '3 min' '3 min');
    }

    It 'does not count a secondary-only session comment' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'me' "### Claude Code session time`n`nSession ``s2`` also progressed this issue. Its time is tracked on x.")
        );
        & $script:ScriptPath -Url $script:Url;
        (Get-Body $script:Dir 2) | Should -BeLike "*`n`n1 session`n`n*";
    }

    It 'flattens a line that is a JSON array' {
        $a = New-Note 1 'me' (New-SessionBody '4 min' '1 min' '1 min') | ConvertTo-Json -Compress -Depth 5;
        $b = New-Note 2 'bob' (New-SessionBody '6 min' '1 min' '1 min') | ConvertTo-Json -Compress -Depth 5;
        Set-Content -LiteralPath (Join-Path $script:Dir 'notes.ndjson') -Value @("[$a,$b]", '');
        & $script:ScriptPath -Url $script:Url;
        (Get-Body $script:Dir 2) | Should -Be (New-TotalBody '2 sessions' '10 min' '2 min' '2 min');
    }

    It 'makes no write when the own total is last and unchanged' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'me' ((New-TotalBody) + "`r`n  "))
        );
        & $script:ScriptPath -Url $script:Url;
        Get-Writes $script:Dir | Should -BeNullOrEmpty;
    }

    It 'edits the own total in place when it is last and changed' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'me' (New-TotalBody '1 session' '1 min' '1 min' '1 min'))
        );
        & $script:ScriptPath -Url $script:Url;
        Get-Writes $script:Dir | Should -Be @("PUT $script:Endpoint/2");
        (Get-Body $script:Dir 2) | Should -Be (New-TotalBody);
    }

    It 'posts a new total and deletes the old one when a human comment came after it' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'me' (New-TotalBody))
            (New-Note 3 'bob' 'a human comment')
        );
        & $script:ScriptPath -Url $script:Url;
        Get-Writes $script:Dir | Should -Be @("POST $script:Endpoint", "DELETE $script:Endpoint/2");
    }

    It 'does not count a later total by another author as after' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'me' (New-TotalBody '1 session' '1 min' '1 min' '1 min'))
            (New-Note 3 'bob' (New-TotalBody))
        );
        Set-Failure $script:Dir 'DELETE' 'glab: 403 Forbidden';
        & $script:ScriptPath -Url $script:Url;
        Get-Writes $script:Dir | Should -Be @("PUT $script:Endpoint/2", "DELETE $script:Endpoint/3");
    }

    It 'deletes another author total and ignores its 403' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'bob' (New-TotalBody))
        );
        Set-Failure $script:Dir 'DELETE' 'glab: 403 Forbidden (HTTP 403)';
        { & $script:ScriptPath -Url $script:Url } | Should -Not -Throw;
        Get-Writes $script:Dir | Should -Be @("POST $script:Endpoint", "DELETE $script:Endpoint/2");
    }

    It 'deletes a second own total' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'me' (New-TotalBody))
            (New-Note 3 'me' (New-TotalBody))
        );
        & $script:ScriptPath -Url $script:Url;
        Get-Writes $script:Dir | Should -Be @("DELETE $script:Endpoint/2");
    }

    It 'throws on a failure that is not a 403' {
        Set-Notes $script:Dir @((New-Note 1 'me' (New-SessionBody)));
        Set-Failure $script:Dir 'POST' 'boom';
        { & $script:ScriptPath -Url $script:Url } | Should -Throw '*glab exited with 1*boom*';
    }

    It 'throws when deleting fails with something other than 403' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'bob' (New-TotalBody))
        );
        Set-Failure $script:Dir 'DELETE' 'boom';
        { & $script:ScriptPath -Url $script:Url } | Should -Throw '*glab exited with 1*boom*';
    }

    It 'throws when a delete fails with a number that merely contains 403' {
        Set-Notes $script:Dir @(
            (New-Note 1 'me' (New-SessionBody))
            (New-Note 2 'bob' (New-TotalBody))
        );
        Set-Failure $script:Dir 'DELETE' 'glab: 500 error on notes/14031';
        { & $script:ScriptPath -Url $script:Url } | Should -Throw '*14031*';
    }

    It 'throws for a URL that is not a tmsdk issue' {
        { & $script:ScriptPath -Url 'https://example.com/a/-/issues/1' } | Should -Throw 'not a tmsdk issue URL';
        Get-Calls $script:Dir | Should -BeNullOrEmpty;
    }
}
