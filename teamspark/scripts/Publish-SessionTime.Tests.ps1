BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Publish-SessionTime.ps1';
    $script:SavedEnv = @{ PATH = $env:PATH; GLAB_STUB_DIR = $env:GLAB_STUB_DIR };
    $script:UrlA = 'https://gitlab.com/tmsdk/example/app/-/issues/1';
    $script:UrlB = 'https://gitlab.com/tmsdk/example/lib/-/issues/2';
    $script:UrlC = 'https://gitlab.com/tmsdk/example/web/-/issues/3';
    $script:T0 = [DateTime]::new(2026, 11, 20, 9, 0, 0, [DateTimeKind]::Utc);

    # A glab stub: answers `api user` with "me", answers the total step's paginated notes read with the lines of
    # <dir>/notes.ndjson (none when absent, so the total step writes nothing), logs that read's endpoint to totals.log
    # and fails it with "total boom" when the endpoint contains the text in <dir>/fail-total. Otherwise logs "<method> <endpoint>" to calls.log and its full argument list to args.log, runs
    # <dir>/hook-<call number>.sh and <dir>/hook.sh once on its first call, fails PUT with a 404 when <dir>/fail404 exists, saves each body to body-<n>.txt,
    # answers {"id": <100 + n>}, and exits 1 when the endpoint contains the text in <dir>/fail.
    function New-GlabBin
    {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        New-Item -ItemType Directory -Path $bin | Out-Null;
        $stub = @'
#!/bin/sh
if [ "$2" = "user" ]; then echo '{"username": "me"}'; exit 0; fi
if [ "$2" = "--paginate" ]; then
    echo "${5%%\?*}" >> "$GLAB_STUB_DIR/totals.log"
    if [ -f "$GLAB_STUB_DIR/fail-total" ] && case "$5" in *"$(/bin/cat "$GLAB_STUB_DIR/fail-total")"*) true ;; *) false ;; esac; then echo "total boom" >&2; exit 1; fi
    if [ -f "$GLAB_STUB_DIR/notes.ndjson" ]; then /bin/cat "$GLAB_STUB_DIR/notes.ndjson"; fi
    exit 0
fi
if [ "$2" != "--method" ]; then
    echo "$2" >> "$GLAB_STUB_DIR/gets.log"
    case "$2" in *merge_requests*) echo '[]'; exit 0 ;; esac
    if [ -f "$GLAB_STUB_DIR/get-hook.sh" ]; then /bin/sh "$GLAB_STUB_DIR/get-hook.sh"; fi
    if [ -f "$GLAB_STUB_DIR/get.json" ]; then /bin/cat "$GLAB_STUB_DIR/get.json"; exit 0; fi
    echo "404" >&2; exit 1
fi
echo "$3 $4" >> "$GLAB_STUB_DIR/calls.log"
echo "$*" >> "$GLAB_STUB_DIR/args.log"
n=$(/usr/bin/wc -l < "$GLAB_STUB_DIR/calls.log" | /usr/bin/tr -d ' ')
printf '%s' "${6#body=}" > "$GLAB_STUB_DIR/body-$n.txt"
if [ -f "$GLAB_STUB_DIR/hook-$n.sh" ]; then /bin/sh "$GLAB_STUB_DIR/hook-$n.sh"; fi
if [ -f "$GLAB_STUB_DIR/hook.sh" ]; then /bin/mv "$GLAB_STUB_DIR/hook.sh" "$GLAB_STUB_DIR/hook.run"; /bin/sh "$GLAB_STUB_DIR/hook.run"; fi
if [ -f "$GLAB_STUB_DIR/fail404" ] && [ "$3" = PUT ]; then echo "glab: 404 Not Found (HTTP 404)" >&2; exit 1; fi
if [ -f "$GLAB_STUB_DIR/fail" ] && case "$4" in *"$(/bin/cat "$GLAB_STUB_DIR/fail")"*) true ;; *) false ;; esac; then echo boom >&2; exit 1; fi
echo "{\"id\": $((100 + n))}"
'@;
        $path = Join-Path $bin 'glab';
        Set-Content -LiteralPath $path -Value $stub;
        if (-not $IsWindows) { & /bin/chmod +x $path }
        return $bin;
    }

    function New-Fixture
    {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $stubDir = Join-Path $dir 'stub';
        $state = Join-Path $dir 'state';
        New-Item -ItemType Directory -Path $stubDir, (Join-Path $state 'sessions') | Out-Null;
        $env:PATH = $script:SavedEnv.PATH;
        $env:PATH = (New-GlabBin) + [IO.Path]::PathSeparator + $env:PATH;
        $env:GLAB_STUB_DIR = $stubDir;
        return [pscustomobject]@{ Dir = $dir; Stub = $stubDir; State = $state; Sessions = (Join-Path $state 'sessions'); Transcript = (Join-Path $dir 'transcript.jsonl') };
    }

    function Format-Instant
    {
        param([double]$Minutes)
        return $script:T0.AddMinutes($Minutes).ToString('yyyy-MM-ddTHH:mm:ss.fffZ');
    }

    # Turns are @(startMinute, endMinute) pairs, minutes after T0: a human prompt, then an end_turn.
    function Write-Transcript
    {
        param($Fixture, [array]$Turns)
        $lines = foreach ($turn in $Turns)
        {
            (@{ type = 'user'; timestamp = (Format-Instant $turn[0]); origin = @{ kind = 'human' }; message = @{ role = 'user'; content = 'go' } } | ConvertTo-Json -Depth 5 -Compress);
            (@{ type = 'assistant'; timestamp = (Format-Instant $turn[1]); message = @{ role = 'assistant'; stop_reason = 'end_turn'; content = @() } } | ConvertTo-Json -Depth 5 -Compress);
        }
        Set-Content -LiteralPath $Fixture.Transcript -Value $lines;
    }

    # Assignments are @{ fromMinute; primary; secondary } hashtables.
    function Write-Store
    {
        param($Fixture, [array]$Assignments, [string]$SessionId = 's1')
        $list = @($Assignments | ForEach-Object { @{ from = (Format-Instant $_.fromMinute); primary = $_.primary; secondary = $(if ($_.ContainsKey('secondary')) { @($_.secondary) } else { @() }) } });
        $json = @{ schemaVersion = 1; sessionId = $SessionId; assignments = $list } | ConvertTo-Json -Depth 6;
        Set-Content -LiteralPath (Join-Path $Fixture.Sessions "$SessionId.json") -Value $json;
    }

    function Invoke-Publish
    {
        param($Fixture, [string]$InputJson = $null)
        if (-not $InputJson)
        {
            $InputJson = @{ session_id = 's1'; transcript_path = $Fixture.Transcript } | ConvertTo-Json -Compress;
        }
        $global:LASTEXITCODE = 0;
        & $script:ScriptPath -InputJson $InputJson -StateRoot $Fixture.State | Out-Null;
        return $global:LASTEXITCODE;
    }

    function Get-Calls
    {
        param($Fixture)
        $log = Join-Path $Fixture.Stub 'calls.log';
        if (Test-Path -LiteralPath $log) { return @(Get-Content -LiteralPath $log) }
        return @();
    }

    function Get-Body
    {
        param($Fixture, [int]$Number)
        return Get-Content -LiteralPath (Join-Path $Fixture.Stub "body-$Number.txt") -Raw;
    }

    function Get-Notes
    {
        param($Fixture)
        $path = Join-Path $Fixture.Sessions 's1.notes.json';
        if (Test-Path -LiteralPath $path) { return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable }
        return $null;
    }

    function Get-Log
    {
        param($Fixture)
        $path = Join-Path $Fixture.State 'publish.log';
        if (Test-Path -LiteralPath $path) { return (Get-Content -LiteralPath $path -Raw) }
        return '';
    }
}

AfterAll {
    $env:PATH = $script:SavedEnv.PATH;
    $env:GLAB_STUB_DIR = $script:SavedEnv.GLAB_STUB_DIR;
}

Describe 'Publish-SessionTime' {
    Context 'posting and updating' {
        BeforeEach {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
        }

        It 'posts the primary form on the first run and records the note' {
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes');
            $body = Get-Body $script:F 1;
            $body | Should -BeLike '### Claude Code session time*';
            $body | Should -Match ([regex]::Escape('Session `s1`, started 2026-11-20'));
            $body | Should -BeLike '*| Claude working | 10 min |*';
            $body | Should -BeLike '*| Reviewing (gaps up to 5 min) | 0 min |*';
            $body | Should -BeLike '*| Idle | 0 min |*';
            $notes = Get-Notes $script:F;
            $notes[$script:UrlA].noteId | Should -Be 101;
            $notes[$script:UrlA].bodyHash | Should -Match '^[0-9a-f]{64}$';
        }

        It 'leaves out Also progressed when there are no secondaries' {
            Invoke-Publish $script:F | Out-Null;
            (Get-Body $script:F 1) | Should -Not -BeLike '*Also progressed*';
        }

        It 'makes no call on a second run with an unchanged transcript' {
            Invoke-Publish $script:F | Out-Null;
            Invoke-Publish $script:F | Should -Be 0;
            @(Get-Calls $script:F).Count | Should -Be 1;
        }

        It 'sends PUT to the stored note id when the transcript grows' {
            Invoke-Publish $script:F | Out-Null;
            Write-Transcript $script:F @(@(0, 10), @(12, 30));
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'PUT projects/tmsdk%2Fexample%2Fapp/issues/1/notes/101');
            (Get-Body $script:F 2) | Should -BeLike '*| Claude working | 28 min |*';
            (Get-Notes $script:F)[$script:UrlA].noteId | Should -Be 101;
        }

        It 'releases the lock after a run' {
            Invoke-Publish $script:F | Out-Null;
            Test-Path (Join-Path $script:F.Sessions 's1.publish.lock') | Should -BeFalse;
        }
    }

    Context 'secondary issues' {
        BeforeEach {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(@(0, 10), @(12, 20));
        }

        It 'posts the pointer form on an issue that is only secondary' {
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA; secondary = @($script:UrlC) });
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'POST projects/tmsdk%2Fexample%2Fweb/issues/3/notes');
            (Get-Body $script:F 1) | Should -BeLike "*Also progressed: $($script:UrlC)";
            $pointer = Get-Body $script:F 2;
            $pointer | Should -Be "### Claude Code session time`n`nSession ``s1`` also progressed this issue. Its time is tracked on $($script:UrlA).";
        }

        It 'posts one primary-form comment for an issue that is primary and secondary' {
            Write-Store $script:F @(
                @{ fromMinute = -1; primary = $script:UrlA; secondary = @($script:UrlB, $script:UrlC) },
                @{ fromMinute = 11; primary = $script:UrlB; secondary = @($script:UrlA) });
            Invoke-Publish $script:F | Should -Be 0;
            @(Get-Calls $script:F).Count | Should -Be 3;
            $bodies = @(1..3 | ForEach-Object { Get-Body $script:F $_ });
            @($bodies | Where-Object { $_ -like '*also progressed this issue*' }).Count | Should -Be 1;
            @($bodies | Where-Object { $_ -like '*| Claude working | 10 min |*' -and $_ -like "*Also progressed: $($script:UrlB), $($script:UrlC)" }).Count | Should -Be 1;
            @($bodies | Where-Object { $_ -like '*| Claude working | 8 min |*' -and $_ -like "*Also progressed: $($script:UrlA)" }).Count | Should -Be 1;
            (Get-Notes $script:F).Keys.Count | Should -Be 3;
        }
    }

    Context 'duration format' {
        BeforeEach { $script:F = New-Fixture; Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA }) }

        It 'formats minutes below and hours above one hour' {
            Write-Transcript $script:F @(@(0, 72), @(75, 76), @(199, 200));
            Invoke-Publish $script:F | Out-Null;
            $body = Get-Body $script:F 1;
            $body | Should -BeLike '*| Claude working | 1 h 14 min |*';
            $body | Should -BeLike '*| Reviewing (gaps up to 5 min) | 3 min |*';
            $body | Should -BeLike '*| Idle | 2 h 3 min |*';
        }

        It 'writes a whole number of hours with zero minutes' {
            Write-Transcript $script:F @(, @(0, 60));
            Invoke-Publish $script:F | Out-Null;
            (Get-Body $script:F 1) | Should -BeLike '*| Claude working | 1 h 0 min |*';
        }
    }

    Context 'nothing to do' {
        BeforeEach { $script:F = New-Fixture }

        It 'makes no call and keeps the notes file when the transcript is missing' {
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            Set-Content -LiteralPath (Join-Path $script:F.Sessions 's1.notes.json') -Value '{}';
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            (Get-Content -LiteralPath (Join-Path $script:F.Sessions 's1.notes.json') -Raw).Trim() | Should -Be '{}';
        }

        It 'makes no call when the store is missing' {
            Write-Transcript $script:F @(, @(0, 10));
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'makes no call when the state root is missing' {
            Write-Transcript $script:F @(, @(0, 10));
            $global:LASTEXITCODE = 0;
            & $script:ScriptPath -InputJson (@{ session_id = 's1'; transcript_path = $script:F.Transcript } | ConvertTo-Json -Compress) -StateRoot (Join-Path $script:F.Dir 'nope') | Out-Null;
            $global:LASTEXITCODE | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'makes no call when the store has no assignment' {
            Write-Transcript $script:F @(, @(0, 10));
            Set-Content -LiteralPath (Join-Path $script:F.Sessions 's1.json') -Value '{"assignments":[]}';
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'makes no call when every assignment is untracked' {
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $null });
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'makes no call when the transcript has no human prompt' {
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            Set-Content -LiteralPath $script:F.Transcript -Value ('{"type":"assistant","timestamp":"' + (Format-Instant 1) + '"}');
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'exits 0 on a malformed payload' {
            Invoke-Publish $script:F 'not json' | Should -Be 0;
            Invoke-Publish $script:F '{"foo":1}' | Should -Be 0;
            Invoke-Publish $script:F '   ' | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }
    }

    Context 'automatic assignment' {
        BeforeEach {
            $script:F = New-Fixture;
            $script:Lock = Join-Path $script:F.Sessions 's1.publish.lock';
            $script:Disc = Join-Path $script:F.Sessions 's1.discovery.json';
            # Serves the glab GETs: every issue carries the SPARK label, no merge request is found.
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'get.json') -Value '{"labels":["SPARK"]}';
        }

        # Turns are @(startMinute, endMinute, prompt text).
        function script:Write-TextTranscript
        {
            param($Fixture, [array]$Turns)
            $lines = foreach ($turn in $Turns)
            {
                (@{ type = 'user'; timestamp = (Format-Instant $turn[0]); origin = @{ kind = 'human' }; message = @{ role = 'user'; content = $turn[2] } } | ConvertTo-Json -Depth 5 -Compress);
                (@{ type = 'assistant'; timestamp = (Format-Instant $turn[1]); message = @{ role = 'assistant'; stop_reason = 'end_turn'; content = @() } } | ConvertTo-Json -Depth 5 -Compress);
            }
            Set-Content -LiteralPath $Fixture.Transcript -Value $lines;
        }

        function script:Write-RawStore
        {
            param($Fixture, [hashtable]$Extra = @{})
            $store = @{ schemaVersion = 1; sessionId = 's1'; startedAt = (Format-Instant -1); assignments = @() };
            foreach ($key in $Extra.Keys) { $store[$key] = $Extra[$key]; }
            $store | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Fixture.Sessions 's1.json');
        }

        It 'posts a note from session start for a session the model recorded nothing for' {
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Write-RawStore $script:F;
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes');
            (Get-Body $script:F 1) | Should -BeLike '*| Claude working | 10 min |*';
            Test-Path $script:Lock | Should -BeFalse;
            (Get-Content -LiteralPath $script:Disc -Raw | ConvertFrom-Json).assignment.primary | Should -Be $script:UrlA;
        }

        It 'credits the turns before the issue showed up' {
            Write-TextTranscript $script:F @(@(0, 10, 'start'), @(20, 30, "now $($script:UrlA)"));
            Write-RawStore $script:F;
            Invoke-Publish $script:F | Should -Be 0;
            (Get-Body $script:F 1) | Should -BeLike '*| Claude working | 20 min |*';
        }

        It 'edits the note, not a second one, on the next pass' {
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Write-RawStore $script:F;
            Invoke-Publish $script:F | Should -Be 0;
            Write-TextTranscript $script:F @(@(0, 10, "work on $($script:UrlA)"), @(12, 20, 'more'));
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'PUT projects/tmsdk%2Fexample%2Fapp/issues/1/notes/101');
        }

        It 'lets a store assignment replace the discovered one' {
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlB });
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Flib/issues/2/notes');
            Test-Path $script:Disc | Should -BeFalse;
        }

        It 'lets a none assignment suppress the discovered one' {
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $null });
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            Test-Path $script:Disc | Should -BeFalse;
            Test-Path $script:Lock | Should -BeFalse;
        }

        It 'lets a later store assignment replace one already discovered, for every turn' {
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Write-RawStore $script:F;
            Invoke-Publish $script:F | Should -Be 0;
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlB });
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'POST projects/tmsdk%2Fexample%2Flib/issues/2/notes');
            (Get-Body $script:F 2) | Should -BeLike '*| Claude working | 10 min |*';
        }

        It 'exits silently and leaves no lock for a session with nothing to find' {
            Write-TextTranscript $script:F @(, @(0, 10, 'no issue here'));
            Write-RawStore $script:F;
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            Test-Path $script:Lock | Should -BeFalse;
            Test-Path (Join-Path $script:F.Sessions 's1.publish.pending') | Should -BeFalse;
            Get-Log $script:F | Should -BeNullOrEmpty;
        }

        It 'does nothing, and creates no lock or discovery file, without a store' {
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            Test-Path $script:Lock | Should -BeFalse;
            Test-Path $script:Disc | Should -BeFalse;
        }

        It 'still exits 0 and posts nothing when glab fails during discovery' {
            Remove-Item -LiteralPath (Join-Path $script:F.Stub 'get.json');
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Write-RawStore $script:F;
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            Test-Path $script:Lock | Should -BeFalse;
            Get-Log $script:F | Should -Match 'could not read labels';
        }

        It 'still posts for a store primary next to an unreadable discovery file' {
            Write-TextTranscript $script:F @(, @(0, 10, 'go'));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlB });
            Set-Content -LiteralPath $script:Disc -Value '{"assignment": ';
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Flib/issues/2/notes');
            Test-Path $script:Lock | Should -BeFalse;
        }

        It 'posts nothing, exits 0 and releases the lock for an unreadable discovery file and no store primary' {
            Write-TextTranscript $script:F @(, @(0, 10, 'nothing to find'));
            Write-RawStore $script:F;
            Set-Content -LiteralPath $script:Disc -Value '{"assignment": ';
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            Test-Path $script:Lock | Should -BeFalse;
        }

        It 'releases the lock and exits 0 when the pass throws' {
            Write-TextTranscript $script:F @(, @(0, 10, 'go'));
            Set-Content -LiteralPath (Join-Path $script:F.Sessions 's1.json') -Value '{"assignments": [';
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            Test-Path $script:Lock | Should -BeFalse;
            Get-Log $script:F | Should -Not -BeNullOrEmpty;
        }

        It 'refreshes the lock after discovery, before measuring and posting' {
            Write-TextTranscript $script:F @(, @(0, 10, "work on $($script:UrlA)"));
            Write-RawStore $script:F;
            # Discovery's glab call makes the lock look old; the first post records whether it is fresh again.
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'get-hook.sh') -Value "/usr/bin/touch -t 200001010000 '$($script:Lock)'";
            $check = @'
if [ -n "$(/usr/bin/find 'LOCK' -mmin -1)" ]; then echo fresh > "$GLAB_STUB_DIR/lock-state.txt"; else echo stale > "$GLAB_STUB_DIR/lock-state.txt"; fi
'@;
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'hook-1.sh') -Value $check.Replace('LOCK', $script:Lock);
            Invoke-Publish $script:F | Should -Be 0;
            (Get-Content -LiteralPath (Join-Path $script:F.Stub 'lock-state.txt') -Raw).Trim() | Should -Be 'fresh';
        }

        Context 'working directory' {
            BeforeEach {
                # A repository on branch feature whose one commit names issue 1; origin holds main.
                $script:Repo = Join-Path $script:F.Dir 'repo';
                $bare = Join-Path $script:F.Dir 'origin.git';
                New-Item -ItemType Directory -Path $script:Repo | Out-Null;
                & git init -q --bare -b main $bare 2>&1 | Out-Null;
                $git = @('-C', $script:Repo, '-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'commit.gpgsign=false');
                & git @git init -q -b main 2>&1 | Out-Null;
                & git @git remote add origin $bare 2>&1 | Out-Null;
                & git @git commit -q --allow-empty -m base 2>&1 | Out-Null;
                & git @git push -q origin main 2>&1 | Out-Null;
                & git @git switch -q -c feature 2>&1 | Out-Null;
                & git @git commit -q --allow-empty -m 'work #1' 2>&1 | Out-Null;
                Write-TextTranscript $script:F @(, @(0, 10, 'no issue named'));
            }

            It 'takes the working directory from the store when the payload has none' {
                Write-RawStore $script:F @{ cwd = $script:Repo; project = 'tmsdk/example/app'; branch = 'feature' };
                Invoke-Publish $script:F | Should -Be 0;
                Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes');
            }

            It 'prefers the working directory of the payload' {
                Write-RawStore $script:F @{ cwd = (Join-Path $script:F.Dir 'elsewhere'); project = 'tmsdk/example/app'; branch = 'feature' };
                $json = @{ session_id = 's1'; transcript_path = $script:F.Transcript; cwd = $script:Repo } | ConvertTo-Json -Compress;
                Invoke-Publish $script:F $json | Should -Be 0;
                Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes');
            }
        }
    }

    Context 'lock' {
        BeforeEach {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            $script:Lock = Join-Path $script:F.Sessions 's1.publish.lock';
            Set-Content -LiteralPath $script:Lock -Value 'x';
        }

        It 'exits without a call when the lock is fresh' {
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -BeNullOrEmpty;
            Test-Path $script:Lock | Should -BeTrue;
        }

        It 'takes over a stale lock and releases it' {
            (Get-Item -LiteralPath $script:Lock).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-10);
            Invoke-Publish $script:F | Should -Be 0;
            @(Get-Calls $script:F).Count | Should -Be 1;
            Test-Path $script:Lock | Should -BeFalse;
        }
    }

    Context 'failures' {
        It 'posts the other issue and logs when glab fails on one' {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(@(0, 10), @(12, 20));
            Write-Store $script:F @(
                @{ fromMinute = -1; primary = $script:UrlA },
                @{ fromMinute = 11; primary = $script:UrlB });
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'fail') -Value 'example%2Flib' -NoNewline;
            Invoke-Publish $script:F | Should -Be 0;
            @(Get-Calls $script:F).Count | Should -Be 2;
            $notes = Get-Notes $script:F;
            $notes.ContainsKey($script:UrlA) | Should -BeTrue;
            $notes.ContainsKey($script:UrlB) | Should -BeFalse;
            Get-Log $script:F | Should -BeLike "*$($script:UrlB)*boom*";
        }

        It 'retries a failed issue on the next run' {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            $fail = Join-Path $script:F.Stub 'fail';
            Set-Content -LiteralPath $fail -Value 'example%2Fapp' -NoNewline;
            Invoke-Publish $script:F | Out-Null;
            Remove-Item -LiteralPath $fail;
            Invoke-Publish $script:F | Should -Be 0;
            (Get-Notes $script:F).ContainsKey($script:UrlA) | Should -BeTrue;
        }
    }

    Context 'issue total' {
        BeforeEach {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            $sessionBody = "### Claude Code session time`n`n| Activity | Time |`n| --- | --- |`n| Claude working | 10 min |`n| Reviewing (gaps up to 5 min) | 0 min |`n| Idle | 0 min |";
            $note = @{ id = 1; system = $false; author = @{ username = 'bob' }; body = $sessionBody };
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'notes.ndjson') -Value ($note | ConvertTo-Json -Compress);
        }

        function script:Get-TotalReads
        {
            param($Fixture)
            $log = Join-Path $Fixture.Stub 'totals.log';
            if (Test-Path -LiteralPath $log) { return @(Get-Content -LiteralPath $log) }
            return @();
        }

        It 'runs the total step for an issue whose session comment was created' {
            Invoke-Publish $script:F | Should -Be 0;
            Get-TotalReads $script:F | Should -Be @('projects/tmsdk%2Fexample%2Fapp/issues/1/notes');
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes');
            (Get-Body $script:F 2) | Should -BeLike '### Claude Code total time*';
        }

        It 'runs the total step again when the session comment is edited' {
            Invoke-Publish $script:F | Out-Null;
            Write-Transcript $script:F @(@(0, 10), @(12, 30));
            Invoke-Publish $script:F | Should -Be 0;
            @(Get-TotalReads $script:F).Count | Should -Be 2;
        }

        It 'makes no call at all when the body is unchanged' {
            Invoke-Publish $script:F | Out-Null;
            Invoke-Publish $script:F | Should -Be 0;
            @(Get-TotalReads $script:F).Count | Should -Be 1;
            @(Get-Calls $script:F).Count | Should -Be 2;
        }

        It 'logs a failing total step and still stores the note entry' {
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'fail-total') -Value 'example%2Fapp' -NoNewline;
            Invoke-Publish $script:F | Should -Be 0;
            Get-Log $script:F | Should -BeLike "* s1 $($script:UrlA) total: *total boom*";
            (Get-Notes $script:F)[$script:UrlA].noteId | Should -Be 101;
        }

        It 'does not retry a failed total step while the session comment is unchanged' {
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'fail-total') -Value 'example%2Fapp' -NoNewline;
            Invoke-Publish $script:F | Out-Null;
            Invoke-Publish $script:F | Out-Null;
            @(Get-TotalReads $script:F).Count | Should -Be 1;
        }

        It 'continues with the next issue when the total of one fails' {
            Write-Transcript $script:F @(@(0, 10), @(12, 20));
            Write-Store $script:F @(
                @{ fromMinute = -1; primary = $script:UrlA },
                @{ fromMinute = 11; primary = $script:UrlB });
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'fail-total') -Value 'example%2Fapp' -NoNewline;
            Invoke-Publish $script:F | Should -Be 0;
            Get-TotalReads $script:F | Should -Be @('projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'projects/tmsdk%2Fexample%2Flib/issues/2/notes');
            $notes = Get-Notes $script:F;
            $notes.ContainsKey($script:UrlA) | Should -BeTrue;
            $notes.ContainsKey($script:UrlB) | Should -BeTrue;
            Get-Calls $script:F | Should -Contain 'POST projects/tmsdk%2Fexample%2Flib/issues/2/notes';
            @(Get-Calls $script:F).Count | Should -Be 3;
        }

        It 'does not run the total step for an issue whose session comment failed' {
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'fail') -Value 'example%2Fapp' -NoNewline;
            Invoke-Publish $script:F | Should -Be 0;
            Get-TotalReads $script:F | Should -BeNullOrEmpty;
        }
    }

    Context 'host selection' {
        It 'does not pass --hostname to glab' {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            Invoke-Publish $script:F | Out-Null;
            (Get-Content -LiteralPath (Join-Path $script:F.Stub 'args.log') -Raw) | Should -Not -Match '--hostname';
        }
    }

    Context 'deleted comment' {
        It 'posts a new note and stores its id when the PUT answers 404' {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            Invoke-Publish $script:F | Out-Null;
            Write-Transcript $script:F @(@(0, 10), @(12, 30));
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'fail404') -Value 'x';
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'PUT projects/tmsdk%2Fexample%2Fapp/issues/1/notes/101', 'POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes');
            (Get-Notes $script:F)[$script:UrlA].noteId | Should -Be 103;
            (Get-Body $script:F 3) | Should -BeLike '*| Claude working | 28 min |*';
        }
    }

    Context 'run that lost the lock' {
        BeforeEach {
            $script:F = New-Fixture;
            Write-Transcript $script:F @(, @(0, 10));
            Write-Store $script:F @(@{ fromMinute = -1; primary = $script:UrlA });
            $script:Lock = Join-Path $script:F.Sessions 's1.publish.lock';
            $script:Pending = Join-Path $script:F.Sessions 's1.publish.pending';
        }

        It 'leaves a pending note when it finds a fresh lock' {
            Set-Content -LiteralPath $script:Lock -Value 'x';
            Invoke-Publish $script:F | Should -Be 0;
            Test-Path $script:Pending | Should -BeTrue;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'runs a second pass when a pending note appears during the first' {
            $longer = Join-Path $script:F.Dir 'longer.jsonl';
            Write-Transcript $script:F @(@(0, 10), @(12, 30));
            Move-Item -LiteralPath $script:F.Transcript -Destination $longer;
            Write-Transcript $script:F @(, @(0, 10));
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'hook.sh') -Value "/bin/cp '$longer' '$($script:F.Transcript)'; : > '$($script:Pending)'";
            Invoke-Publish $script:F | Should -Be 0;
            Get-Calls $script:F | Should -Be @('POST projects/tmsdk%2Fexample%2Fapp/issues/1/notes', 'PUT projects/tmsdk%2Fexample%2Fapp/issues/1/notes/101');
            (Get-Body $script:F 2) | Should -BeLike '*| Claude working | 28 min |*';
            Test-Path $script:Pending | Should -BeFalse;
            Test-Path $script:Lock | Should -BeFalse;
        }

        It 'refreshes the lock before a second pass' {
            $longer = Join-Path $script:F.Dir 'longer.jsonl';
            Write-Transcript $script:F @(@(0, 10), @(12, 30));
            Move-Item -LiteralPath $script:F.Transcript -Destination $longer;
            Write-Transcript $script:F @(, @(0, 10));
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'hook-1.sh') -Value "/bin/cp '$longer' '$($script:F.Transcript)'; : > '$($script:Pending)'; /usr/bin/touch -t 202001010000 '$($script:Lock)'";
            Set-Content -LiteralPath (Join-Path $script:F.Stub 'hook-2.sh') -Value "/usr/bin/find '$($script:Lock)' -mmin -1 > '$($script:F.Stub)/lock-young.txt'";
            Invoke-Publish $script:F | Should -Be 0;
            @(Get-Calls $script:F).Count | Should -Be 2;
            (Get-Content -LiteralPath (Join-Path $script:F.Stub 'lock-young.txt') -Raw) | Should -Match 'publish\.lock';
        }

        It 'makes no second pass without a pending note' {
            Invoke-Publish $script:F | Out-Null;
            @(Get-Calls $script:F).Count | Should -Be 1;
        }
    }
}
