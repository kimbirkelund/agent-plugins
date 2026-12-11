BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Find-SessionIssue.ps1';
    $script:SavedEnv = @{ PATH = $env:PATH; GLAB_STUB_DIR = $env:GLAB_STUB_DIR };
    $script:Project = 'tmsdk/example/app';
    $script:ApiProject = 'tmsdk%2Fexample%2Fapp';
    $script:StartedAt = '2026-12-01T09:00:00Z';

    function script:Get-Url
    {
        param([int] $Iid, [string] $Kind = 'issues')
        return "https://gitlab.com/$($script:Project)/-/$Kind/$Iid";
    }

    # A glab stub serving `glab api <endpoint>` from <dir>/<endpoint with / ? & = as _>.json, logging
    # each endpoint to calls.log, and failing for an endpoint without a file.
    function script:New-Fixture
    {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $bin = Join-Path $dir 'bin';
        $stubDir = Join-Path $dir 'stub';
        $sessions = Join-Path $dir 'state/sessions';
        New-Item -ItemType Directory -Path $bin, $stubDir, $sessions -Force | Out-Null;
        $stub = @'
#!/bin/sh
echo "$2" >> "$GLAB_STUB_DIR/calls.log"
key=$(printf '%s' "$2" | /usr/bin/tr '/?&=' '____')
if [ -f "$GLAB_STUB_DIR/$key.json" ]; then /bin/cat "$GLAB_STUB_DIR/$key.json"; else echo "404" >&2; exit 1; fi
'@;
        Set-Content -LiteralPath (Join-Path $bin 'glab') -Value $stub;
        if (-not $IsWindows) { & /bin/chmod +x (Join-Path $bin 'glab') }
        $env:PATH = $script:SavedEnv.PATH;
        $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH;
        $env:GLAB_STUB_DIR = $stubDir;
        return [pscustomobject]@{
            Dir        = $dir
            Stub       = $stubDir
            Sessions   = $sessions
            Store      = Join-Path $sessions 'sess-1.json'
            Discovery  = Join-Path $sessions 'sess-1.discovery.json'
            Transcript = Join-Path $dir 'transcript.jsonl'
            Log        = Join-Path $dir 'publish.log'
            Repo       = Join-Path $dir 'repo'
        };
    }

    function script:Set-Endpoint
    {
        param($Fixture, [string] $Endpoint, [string] $Json)
        $key = $Endpoint -replace '[/?&=]', '_';
        Set-Content -LiteralPath (Join-Path $Fixture.Stub "$key.json") -Value $Json;
    }

    function script:Set-Labels
    {
        param($Fixture, [int] $Iid, [string[]] $Labels = @('SPARK'))
        Set-Endpoint $Fixture "projects/$($script:ApiProject)/issues/$Iid" (@{ labels = $Labels } | ConvertTo-Json -Compress);
    }

    function script:Set-MergeRequest
    {
        param($Fixture, [int] $Iid, [int[]] $Closes = @())
        $items = @($Closes | ForEach-Object { @{ web_url = (Get-Url $_) } });
        Set-Endpoint $Fixture "projects/$($script:ApiProject)/merge_requests/$Iid/closes_issues?per_page=100&page=1" (ConvertTo-Json -InputObject $items -Compress -Depth 4);
        Set-Endpoint $Fixture "projects/$($script:ApiProject)/merge_requests/$Iid" '{"source_branch":"feature"}';
    }

    # The merge request lookup of a branch answers with one merge request, or none.
    function script:Set-BranchMergeRequest
    {
        param($Fixture, [int] $Iid = 0, [string] $Branch = 'feature')
        $body = if ($Iid -gt 0) { "[{`"web_url`":`"$(Get-Url $Iid 'merge_requests')`"}]" } else { '[]' };
        Set-Endpoint $Fixture "projects/$($script:ApiProject)/merge_requests?source_branch=$Branch&order_by=updated_at&per_page=1" $body;
    }

    function script:Get-Calls
    {
        param($Fixture)
        $file = Join-Path $Fixture.Stub 'calls.log';
        if (-not (Test-Path -LiteralPath $file)) { return @(); }
        return @(Get-Content -LiteralPath $file);
    }

    function script:Write-Store
    {
        param($Fixture, [hashtable] $Extra = @{}, [string] $Path = $Fixture.Store)
        $store = @{ schemaVersion = 1; sessionId = 'sess-1'; startedAt = $script:StartedAt; project = $script:Project; branch = 'feature'; assignments = @() };
        foreach ($key in $Extra.Keys) { $store[$key] = $Extra[$key]; }
        $store | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Path;
    }

    # Transcript entries: prompt, reply and tool output texts.
    function script:Write-Transcript
    {
        param($Fixture, [string[]] $Prompts = @(), [string[]] $Replies = @(), [string[]] $ToolOutputs = @(), [string[]] $ToolInputs = @())
        $lines = @();
        foreach ($text in $Prompts)
        {
            $lines += (@{ type = 'user'; message = @{ role = 'user'; content = $text } } | ConvertTo-Json -Depth 8 -Compress);
        }
        foreach ($text in $Replies)
        {
            $lines += (@{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'text'; text = $text }) } } | ConvertTo-Json -Depth 8 -Compress);
        }
        foreach ($text in $ToolInputs)
        {
            $lines += (@{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = 't1'; name = 'Bash'; input = @{ command = $text } }) } } | ConvertTo-Json -Depth 8 -Compress);
        }
        foreach ($text in $ToolOutputs)
        {
            $lines += (@{ type = 'user'; message = @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 't1'; content = $text }) } } | ConvertTo-Json -Depth 8 -Compress);
        }
        Set-Content -LiteralPath $Fixture.Transcript -Value $lines;
    }

    function script:Invoke-Git
    {
        param([string] $Path, [string[]] $Arguments)
        & git -C $Path -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false @Arguments 2>&1 | Out-Null;
    }

    # A repository on branch `feature` with a bare origin holding `main`, one commit per message.
    function script:New-Repo
    {
        param($Fixture, [string[]] $Messages = @(), [string] $Branch = 'feature')
        Set-BranchMergeRequest $Fixture;
        $bare = Join-Path $Fixture.Dir 'origin.git';
        New-Item -ItemType Directory -Path $Fixture.Repo | Out-Null;
        & git init -q --bare -b main $bare 2>&1 | Out-Null;
        Invoke-Git $Fixture.Repo @('init', '-q', '-b', 'main');
        Invoke-Git $Fixture.Repo @('remote', 'add', 'origin', $bare);
        Invoke-Git $Fixture.Repo @('commit', '-q', '--allow-empty', '-m', 'base');
        Invoke-Git $Fixture.Repo @('push', '-q', 'origin', 'main');
        if ($Branch -ne 'main') { Invoke-Git $Fixture.Repo @('switch', '-q', '-c', $Branch); }
        foreach ($message in $Messages)
        {
            Invoke-Git $Fixture.Repo @('commit', '-q', '--allow-empty', '-m', $message);
        }
    }

    function script:Invoke-Discovery
    {
        param($Fixture, [switch] $NoCwd, [int] $LookupMinutes = 5)
        $arguments = @{ StorePath = $Fixture.Store; TranscriptPath = $Fixture.Transcript; LogPath = $Fixture.Log; MergeRequestLookupMinutes = $LookupMinutes };
        if (-not $NoCwd -and (Test-Path -LiteralPath $Fixture.Repo)) { $arguments.Cwd = $Fixture.Repo; }
        & $script:ScriptPath @arguments;
    }

    function script:Get-Discovery
    {
        param($Fixture)
        return Get-Content -LiteralPath $Fixture.Discovery -Raw | ConvertFrom-Json -AsHashtable;
    }
}

AfterAll {
    $env:PATH = $script:SavedEnv.PATH;
    $env:GLAB_STUB_DIR = $script:SavedEnv.GLAB_STUB_DIR;
}

Describe 'Find-SessionIssue' {
    BeforeEach {
        $script:F = New-Fixture;
        Write-Store $script:F;
    }

    Context 'early returns' {
        It 'writes nothing when the store has an assignment' {
            Write-Store $script:F @{ assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 1); secondary = @() }) };
            Write-Transcript $script:F -Prompts @("work on $(Get-Url 2)");
            Set-Labels $script:F 2;
            Invoke-Discovery $script:F;
            Test-Path -LiteralPath $script:F.Discovery | Should -BeFalse;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'writes nothing when the discovery file already has an assignment' {
            $content = '{"schemaVersion":1,"assignment":{"from":"2026-12-01T09:00:00Z","primary":"https://gitlab.com/tmsdk/example/app/-/issues/9","source":"transcript"}}';
            Set-Content -LiteralPath $script:F.Discovery -Value $content;
            Write-Transcript $script:F -Prompts @("work on $(Get-Url 2)");
            Set-Labels $script:F 2;
            Invoke-Discovery $script:F;
            (Get-Content -LiteralPath $script:F.Discovery -Raw).Trim() | Should -Be $content;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'writes nothing when there is no store' {
            Remove-Item -LiteralPath $script:F.Store;
            Invoke-Discovery $script:F;
            Test-Path -LiteralPath $script:F.Discovery | Should -BeFalse;
        }
    }

    Context 'unreadable discovery file' {
        It 'logs it, starts afresh and replaces the file' {
            Set-Content -LiteralPath $script:F.Discovery -Value '{"assignment": {"from": ';
            Write-Transcript $script:F -Prompts @("see $(Get-Url 4)");
            Set-Labels $script:F 4;
            Invoke-Discovery $script:F;
            Get-Content -LiteralPath $script:F.Log -Raw | Should -Match 'could not read .*discovery.json, starting afresh';
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 4);
        }

        It 'does the same for a file that is not a JSON object' {
            Set-Content -LiteralPath $script:F.Discovery -Value '[1]';
            Write-Transcript $script:F -Prompts @("see $(Get-Url 4)");
            Set-Labels $script:F 4;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 4);
        }
    }

    Context 'tier 5, transcript' {
        It 'records the one SPARK issue from tool output, from the session start' {
            Write-Transcript $script:F -ToolOutputs @("created $(Get-Url 4)");
            Set-Labels $script:F 4;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 4);
            Get-Content -LiteralPath $script:F.Discovery -Raw | Should -Match '"from": "2026-12-01T09:00:00Z"';
            $disc.assignment.source | Should -Be 'transcript';
            $disc.candidates[0].tier | Should -Be 5;
        }

        It 'reads prompts, assistant text and tool input too' {
            foreach ($case in @(@{ P = @('x'); R = @(); I = @() }, @{ P = @(); R = @('x'); I = @() }, @{ P = @(); R = @(); I = @('x') }))
            {
                $f = New-Fixture;
                Write-Store $f;
                Set-Labels $f 4;
                $text = "see $(Get-Url 4)";
                Write-Transcript $f -Prompts @($case.P | ForEach-Object { $text }) -Replies @($case.R | ForEach-Object { $text }) -ToolInputs @($case.I | ForEach-Object { "glab $text" });
                Invoke-Discovery $f;
                (Get-Discovery $f).assignment.primary | Should -Be (Get-Url 4);
            }
        }

        It 'finds a qualified reference after a JSON escape' {
            Write-Transcript $script:F -ToolOutputs @("line one`ntmsdk/example/app#5");
            Set-Labels $script:F 5;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 5);
        }

        It 'ignores a bare short reference' {
            Write-Transcript $script:F -Prompts @('step #3 and !4');
            Set-Labels $script:F 3;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'reads only new lines on a later run and counts lines' {
            Write-Transcript $script:F -Prompts @('nothing yet');
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).transcriptLines | Should -Be 1;
            Write-Transcript $script:F -Prompts @('nothing yet', "now $(Get-Url 6)");
            Set-Labels $script:F 6;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.transcriptLines | Should -Be 2;
            $disc.assignment.primary | Should -Be (Get-Url 6);
        }

        It 'keeps references from earlier lines when a later run cannot reach glab' {
            Write-Transcript $script:F -Prompts @("see $(Get-Url 7)");
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
            Set-Labels $script:F 7;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 7);
        }

        It 'skips a malformed line and an unfinished last line' {
            Write-Transcript $script:F -Prompts @("see $(Get-Url 8)");
            Add-Content -LiteralPath $script:F.Transcript -Value 'not json';
            Add-Content -LiteralPath $script:F.Transcript -Value '{"type":"user","message":{"content":"par';
            Set-Labels $script:F 8;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 8);
            $disc.transcriptLines | Should -Be 2;
        }
    }

    Context 'tier 4, commit messages' {
        It 'reads a bare reference in a commit message of the branch' {
            New-Repo $script:F -Messages @("fix the thing`n`nCloses #9");
            Set-Labels $script:F 9;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 9);
            $disc.assignment.source | Should -Be 'commit-message';
        }

        It 'ignores commits already on the default branch' {
            New-Repo $script:F -Messages @();
            Invoke-Git $script:F.Repo @('switch', '-q', 'main');
            Invoke-Git $script:F.Repo @('commit', '-q', '--allow-empty', '-m', 'old work #9');
            Invoke-Git $script:F.Repo @('push', '-q', 'origin', 'main');
            Invoke-Git $script:F.Repo @('switch', '-q', '-c', 'feature');
            Set-Labels $script:F 9;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
        }

        It 'uses origin HEAD for the default branch name' {
            New-Repo $script:F -Messages @('work #9');
            Invoke-Git $script:F.Repo @('remote', 'set-head', 'origin', 'main');
            Set-Labels $script:F 9;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 9);
        }

        It 'resolves a merge request reference in a commit message through its closing issues' {
            New-Repo $script:F -Messages @('part of !12');
            Set-MergeRequest $script:F 12 -Closes @(13);
            Set-Labels $script:F 13;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 13);
        }
    }

    Context 'tier 3, plan files' {
        It 'reads a plan file in the repository root in any casing' {
            New-Repo $script:F;
            Set-Content -LiteralPath (Join-Path $script:F.Repo 'MY-PLAN.md') -Value "Issue: $(Get-Url 14)";
            Set-Content -LiteralPath (Join-Path $script:F.Repo 'notes.md') -Value "Issue: $(Get-Url 15)";
            Set-Labels $script:F 14;
            Set-Labels $script:F 15;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 14);
            $disc.assignment.source | Should -Be 'plan-file';
        }

        It 'ignores a bare reference in a plan file' {
            New-Repo $script:F;
            Set-Content -LiteralPath (Join-Path $script:F.Repo 'plan.md') -Value '1. do #3';
            Set-Labels $script:F 3;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
        }

        It 'reads a plan outside the repository named in a prompt' {
            New-Repo $script:F;
            $plan = Join-Path $script:F.Dir 'plans/2026-feature-plan.md';
            New-Item -ItemType Directory -Path (Split-Path $plan) | Out-Null;
            Set-Content -LiteralPath $plan -Value "Issue: $(Get-Url 16)";
            Write-Transcript $script:F -Prompts @("implement $plan please");
            Set-Labels $script:F 16;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 16);
            $disc.assignment.source | Should -Be 'plan-file';
        }

        It 'reads a plan named in assistant text, with a trailing full stop' {
            New-Repo $script:F;
            $plan = Join-Path $script:F.Dir 'Plan-notes.md';
            Set-Content -LiteralPath $plan -Value "Issue: $(Get-Url 16)";
            Write-Transcript $script:F -Replies @("I wrote $plan.");
            Set-Labels $script:F 16;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.source | Should -Be 'plan-file';
        }

        It 'does not read a named plan that is only in tool output' {
            New-Repo $script:F;
            $plan = Join-Path $script:F.Dir 'the-plan.md';
            Set-Content -LiteralPath $plan -Value "Issue: $(Get-Url 16)";
            Write-Transcript $script:F -ToolOutputs @("found $plan");
            Set-Labels $script:F 16;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
        }

        It 'does not read a named file without plan in its path, a missing one or one over 1 MB' {
            New-Repo $script:F;
            $other = Join-Path $script:F.Dir 'readme.md';
            Set-Content -LiteralPath $other -Value "Issue: $(Get-Url 16)";
            $big = Join-Path $script:F.Dir 'big-plan.md';
            Set-Content -LiteralPath $big -Value ('x' * 1048577 + "`n$(Get-Url 16)");
            $missing = Join-Path $script:F.Dir 'missing-plan.md';
            Write-Transcript $script:F -Prompts @("$other $big $missing");
            Set-Labels $script:F 16;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
        }

        It 'keeps named plan paths in the discovery file and uses them without re-reading old lines' {
            New-Repo $script:F;
            $plan = Join-Path $script:F.Dir 'stored-plan.md';
            Set-Content -LiteralPath $plan -Value 'no issue yet';
            Write-Transcript $script:F -Prompts @("see $plan");
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            @($disc.transcriptPlanPaths) | Should -Be @($plan);
            Set-Content -LiteralPath $plan -Value "Issue: $(Get-Url 17)";
            Set-Labels $script:F 17;
            Write-Transcript $script:F -Prompts @('unrelated', 'second line');
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 17);
            @($disc.transcriptPlanPaths) | Should -Be @($plan);
        }

        It 'adds plan paths from new lines to the stored ones' {
            New-Repo $script:F;
            $one = Join-Path $script:F.Dir 'one-plan.md';
            $two = Join-Path $script:F.Dir 'two-plan.md';
            Set-Content -LiteralPath $one -Value 'nothing';
            Set-Content -LiteralPath $two -Value 'nothing';
            Write-Transcript $script:F -Prompts @("see $one");
            Invoke-Discovery $script:F;
            Write-Transcript $script:F -Prompts @("see $one", "and $two");
            Invoke-Discovery $script:F;
            @((Get-Discovery $script:F).transcriptPlanPaths) | Should -Be @($one, $two);
        }

        It 'reads at most 10 named plans' {
            New-Repo $script:F;
            $paths = foreach ($n in 1..11)
            {
                $p = Join-Path $script:F.Dir "p$n-plan.md";
                Set-Content -LiteralPath $p -Value "Issue: $(Get-Url (100 + $n))";
                Set-Labels $script:F (100 + $n) -Labels @('bug');
                $p;
            }
            Write-Transcript $script:F -Prompts @($paths -join ' ');
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -like '*issues/1*' }).Count | Should -Be 10;
        }
    }

    Context 'tier 1, merge request of the branch' {
        BeforeEach {
            $script:LookupCall = "projects/$($script:ApiProject)/merge_requests?source_branch=feature&order_by=updated_at&per_page=1";
            New-Repo $script:F;
        }

        It 'records the one SPARK issue the merge request closes' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101);
            Set-Labels $script:F 101;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 101);
            $disc.assignment.source | Should -Be 'branch-mr';
            $disc.candidates[0].tier | Should -Be 1;
            $disc.mrLookup.branch | Should -Be 'feature';
            $disc.mrLookup.mrUrl | Should -Be (Get-Url 100 'merge_requests');
        }

        It 'leaves candidates only when the merge request closes several SPARK issues' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101, 102);
            Set-Labels $script:F 101;
            Set-Labels $script:F 102;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            @($disc.candidates | ForEach-Object { $_.url }) | Should -Be @((Get-Url 101), (Get-Url 102));
        }

        It 'falls through to the next tier when the merge request closes no SPARK issue' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @();
            Write-Transcript $script:F -Prompts @("see $(Get-Url 103)");
            Set-Labels $script:F 103;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.source | Should -Be 'transcript';
        }

        It 'falls through when the branch has no merge request' {
            Write-Transcript $script:F -Prompts @("see $(Get-Url 103)");
            Set-Labels $script:F 103;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.source | Should -Be 'transcript';
            $disc.mrLookup.mrUrl | Should -BeNullOrEmpty;
            $disc.mrLookup.branch | Should -Be 'feature';
        }

        It 'beats every other tier' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101);
            Write-Transcript $script:F -Prompts @("see $(Get-Url 103)");
            Set-Labels $script:F 101;
            Set-Labels $script:F 103;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 101);
        }

        It 'is skipped on the default branch and on a detached HEAD' {
            Invoke-Git $script:F.Repo @('switch', '-q', 'main');
            Write-Store $script:F -Extra @{ branch = 'main' };
            Invoke-Discovery $script:F;
            Invoke-Git $script:F.Repo @('switch', '-q', '--detach');
            Invoke-Discovery $script:F;
            Get-Calls $script:F | Should -Not -Contain $script:LookupCall;
        }

        It 'reuses the lookup of the same branch within the throttle' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101, 102);
            Set-Labels $script:F 101;
            Set-Labels $script:F 102;
            Invoke-Discovery $script:F;
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -eq $script:LookupCall }).Count | Should -Be 1;
        }

        It 'asks again once the lookup is older than the throttle' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101, 102);
            Set-Labels $script:F 101;
            Set-Labels $script:F 102;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.mrLookup.checkedAt = [DateTime]::UtcNow.AddMinutes(-6).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
            Set-Content -LiteralPath $script:F.Discovery -Value ($disc | ConvertTo-Json -Depth 10);
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -eq $script:LookupCall }).Count | Should -Be 2;
            Get-Content -LiteralPath $script:F.Discovery -Raw | Should -Match '"checkedAt": "\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"';
        }

        It 'takes the throttle from the parameter' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101, 102);
            Set-Labels $script:F 101;
            Set-Labels $script:F 102;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.mrLookup.checkedAt = [DateTime]::UtcNow.AddMinutes(-2).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");
            Set-Content -LiteralPath $script:F.Discovery -Value ($disc | ConvertTo-Json -Depth 10);
            Invoke-Discovery $script:F -LookupMinutes 1;
            @(Get-Calls $script:F | Where-Object { $_ -eq $script:LookupCall }).Count | Should -Be 2;
        }

        It 'writes the lookup time back as text when the throttle holds' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101, 102);
            Set-Labels $script:F 101;
            Set-Labels $script:F 102;
            Invoke-Discovery $script:F;
            Invoke-Discovery $script:F;
            Get-Content -LiteralPath $script:F.Discovery -Raw | Should -Match '"checkedAt": "\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"';
        }

        It 'looks up again when the branch changed' {
            Set-BranchMergeRequest $script:F 100;
            Set-MergeRequest $script:F 100 -Closes @(101, 102);
            Set-Labels $script:F 101;
            Set-Labels $script:F 102;
            Invoke-Discovery $script:F;
            Invoke-Git $script:F.Repo @('switch', '-q', '-c', 'other');
            Set-BranchMergeRequest $script:F 0 -Branch 'other';
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.mrLookup.branch | Should -Be 'other';
            $disc.mrLookup.mrUrl | Should -BeNullOrEmpty;
            Get-Calls $script:F | Should -Contain "projects/$($script:ApiProject)/merge_requests?source_branch=other&order_by=updated_at&per_page=1";
        }

        It 'encodes the project and a branch name with a slash in the lookup' {
            Invoke-Git $script:F.Repo @('switch', '-q', '-c', 'topic/x');
            Set-BranchMergeRequest $script:F 100 -Branch 'topic%2Fx';
            Set-MergeRequest $script:F 100 -Closes @(101);
            Set-Labels $script:F 101;
            Invoke-Discovery $script:F;
            Get-Calls $script:F | Should -Contain 'projects/tmsdk%2Fexample%2Fapp/merge_requests?source_branch=topic%2Fx&order_by=updated_at&per_page=1';
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 101);
        }

        It 'treats a lookup answer without web_url as no merge request' {
            Set-Endpoint $script:F "projects/$($script:ApiProject)/merge_requests?source_branch=feature&order_by=updated_at&per_page=1" '[{"iid":5}]';
            Write-Transcript $script:F -Prompts @("see $(Get-Url 103)");
            Set-Labels $script:F 103;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.source | Should -Be 'transcript';
            $disc.mrLookup.mrUrl | Should -BeNullOrEmpty;
            $disc.mrLookup.branch | Should -Be 'feature';
        }

        It 'logs a glab failure, decides nothing and asks again next time' {
            Get-ChildItem -LiteralPath $script:F.Stub -Filter '*source_branch*' | Remove-Item;
            Write-Transcript $script:F -Prompts @("see $(Get-Url 103)");
            Set-Labels $script:F 103;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            $disc.mrLookup.branch | Should -BeNullOrEmpty;
            Get-Content -LiteralPath $script:F.Log -Raw | Should -Match 'could not look up the merge request of branch feature';
            Get-Calls $script:F | Should -Not -Contain "projects/$($script:ApiProject)/issues/103";
            Set-BranchMergeRequest $script:F;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.source | Should -Be 'transcript';
        }
    }

    Context 'tier 2, earlier session' {
        BeforeEach {
            $script:Earlier = Join-Path $script:F.Sessions 'sess-0.json';
        }

        It 'takes the last primary of an earlier session on the same project and branch' {
            Write-Store $script:F -Path $script:Earlier -Extra @{ sessionId = 'sess-0'; assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 20); secondary = @() }, @{ from = $script:StartedAt; primary = (Get-Url 21); secondary = @(Get-Url 22) }) };
            New-Repo $script:F;
            Set-Labels $script:F 21;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 21);
            $disc.assignment.source | Should -Be 'earlier-session';
        }

        It 'takes the most recently written of several' {
            New-Repo $script:F;
            $older = Join-Path $script:F.Sessions 'sess-older.json';
            Write-Store $script:F -Path $older -Extra @{ assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 23); secondary = @() }) };
            (Get-Item $older).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2);
            Write-Store $script:F -Path $script:Earlier -Extra @{ assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 24); secondary = @() }) };
            Set-Labels $script:F 23;
            Set-Labels $script:F 24;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 24);
        }

        It 'ignores a session on another branch or project, or without a primary' {
            New-Repo $script:F;
            Write-Store $script:F -Path $script:Earlier -Extra @{ branch = 'other'; assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 25); secondary = @() }) };
            Write-Store $script:F -Path (Join-Path $script:F.Sessions 'sess-b.json') -Extra @{ project = 'tmsdk/example/lib'; assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 25); secondary = @() }) };
            Write-Store $script:F -Path (Join-Path $script:F.Sessions 'sess-c.json') -Extra @{ assignments = @(@{ from = $script:StartedAt; primary = $null; secondary = @() }) };
            Set-Labels $script:F 25;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
        }
    }

    Context 'tier precedence and the SPARK rule' {
        It 'lets the better tier decide over a lower tier with another issue' {
            Write-Store $script:F -Path (Join-Path $script:F.Sessions 'sess-0.json') -Extra @{ assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 30); secondary = @() }) };
            New-Repo $script:F -Messages @('work #31');
            Write-Transcript $script:F -ToolOutputs @("saw $(Get-Url 32)");
            foreach ($iid in 30, 31, 32) { Set-Labels $script:F $iid; }
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 30);
        }

        It 'falls through a tier whose issues lack the SPARK label' {
            New-Repo $script:F -Messages @('work #31');
            Write-Transcript $script:F -ToolOutputs @("saw $(Get-Url 32)");
            Set-Labels $script:F 31 -Labels @('bug');
            Set-Labels $script:F 32;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 32);
            $disc.assignment.source | Should -Be 'transcript';
        }

        It 'does not query a lower tier once a better one decided' {
            New-Repo $script:F -Messages @('work #31');
            Write-Transcript $script:F -ToolOutputs @("saw $(Get-Url 32)");
            Set-Labels $script:F 31;
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -like '*issues/32' }).Count | Should -Be 0;
        }

        It 'leaves candidates only when the deciding tier has several issues' {
            Write-Transcript $script:F -Prompts @("$(Get-Url 33) and $(Get-Url 34)");
            Set-Labels $script:F 33;
            Set-Labels $script:F 34;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            @($disc.candidates | ForEach-Object { $_.url }) | Should -Be @((Get-Url 33), (Get-Url 34));
            $disc.candidates[0].source | Should -Be 'transcript';
        }

        It 'counts the SPARK issues only when deciding between several' {
            Write-Transcript $script:F -Prompts @("$(Get-Url 33) and $(Get-Url 34)");
            Set-Labels $script:F 33;
            Set-Labels $script:F 34 -Labels @('bug');
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 33);
        }

        It 'does not write the store' {
            $before = Get-Content -LiteralPath $script:F.Store -Raw;
            Write-Transcript $script:F -Prompts @("$(Get-Url 33)");
            Set-Labels $script:F 33;
            Invoke-Discovery $script:F;
            Get-Content -LiteralPath $script:F.Store -Raw | Should -Be $before;
        }

        It 'leaves no temp file behind' {
            Write-Transcript $script:F -Prompts @("$(Get-Url 33)");
            Set-Labels $script:F 33;
            Invoke-Discovery $script:F;
            @(Get-ChildItem -LiteralPath $script:F.Sessions -Filter '*.tmp').Count | Should -Be 0;
        }
    }

    Context 'branch-keyed skips' {
        BeforeEach {
            Write-Store $script:F -Path (Join-Path $script:F.Sessions 'sess-0.json') -Extra @{ branch = 'main'; assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 40); secondary = @() }) };
            Set-Labels $script:F 40;
            Set-Labels $script:F 41;
            Set-Labels $script:F 42;
        }

        It 'skips tiers 2 and 4 on the default branch but still reads plan files and the transcript' {
            New-Repo $script:F -Branch 'main';
            Invoke-Git $script:F.Repo @('commit', '-q', '--allow-empty', '-m', 'work #41');
            Write-Store $script:F -Extra @{ branch = 'main' };
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
            Write-Transcript $script:F -Prompts @("see $(Get-Url 42)");
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.source | Should -Be 'transcript';
            Get-Calls $script:F | Should -Not -Contain "projects/$($script:ApiProject)/issues/40";
            Get-Calls $script:F | Should -Not -Contain "projects/$($script:ApiProject)/issues/41";
        }

        It 'skips tiers 2 and 4 on a detached HEAD' {
            New-Repo $script:F -Messages @('work #41');
            Invoke-Git $script:F.Repo @('switch', '-q', '--detach');
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'skips them without a working directory' {
            Invoke-Discovery $script:F -NoCwd;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
            Get-Calls $script:F | Should -BeNullOrEmpty;
        }

        It 'treats main and master as default without an origin' {
            $repo = $script:F.Repo;
            New-Item -ItemType Directory -Path $repo | Out-Null;
            Invoke-Git $repo @('init', '-q', '-b', 'master');
            Invoke-Git $repo @('commit', '-q', '--allow-empty', '-m', 'work #41');
            Write-Store $script:F -Extra @{ branch = 'master' };
            Write-Store $script:F -Path (Join-Path $script:F.Sessions 'sess-0.json') -Extra @{ branch = 'master'; assignments = @(@{ from = $script:StartedAt; primary = (Get-Url 40); secondary = @() }) };
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
        }
    }

    Context 'caches' {
        It 'does not repeat a label call for an issue already cached' {
            Write-Transcript $script:F -Prompts @("$(Get-Url 33) and $(Get-Url 34)");
            Set-Labels $script:F 33;
            Set-Labels $script:F 34;
            Invoke-Discovery $script:F;
            $calls = @(Get-Calls $script:F).Count;
            $calls | Should -Be 2;
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F).Count | Should -Be 2;
        }

        It 'caches a merge request resolution' {
            Write-Transcript $script:F -Prompts @("$(Get-Url 50 'merge_requests')");
            Set-MergeRequest $script:F 50 -Closes @(51, 52);
            Set-Labels $script:F 51;
            Set-Labels $script:F 52;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.mrIssues[(Get-Url 50 'merge_requests')] | Should -Be @((Get-Url 51), (Get-Url 52));
            $disc.candidates.Count | Should -Be 2;
            $calls = @(Get-Calls $script:F).Count;
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F).Count | Should -Be $calls;
        }

        It 'resolves at most 5 new merge requests per run and the rest on the next run' {
            $urls = foreach ($n in 60..66)
            {
                Set-MergeRequest $script:F $n -Closes @(0 + $n + 100);
                Set-Labels $script:F ($n + 100) -Labels @('bug');
                Get-Url $n 'merge_requests';
            }
            Write-Transcript $script:F -Prompts @($urls -join ' ');
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -like '*closes_issues*' }).Count | Should -Be 5;
            (Get-Discovery $script:F).mrIssues.Count | Should -Be 5;
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -like '*closes_issues*' }).Count | Should -Be 7;
            (Get-Discovery $script:F).mrIssues.Count | Should -Be 7;
        }
    }

    Context 'merge request budget and an incomplete tier' {
        It 'decides nothing while the budget leaves a merge request of the tier unresolved' {
            $urls = foreach ($n in 80..85)
            {
                Set-MergeRequest $script:F $n -Closes @($n + 100);
                Set-Labels $script:F ($n + 100) -Labels @($(if ($n -eq 80) { 'SPARK' } else { 'bug' }));
                Get-Url $n 'merge_requests';
            }
            Write-Transcript $script:F -Prompts @($urls -join ' ');
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            @($disc.candidates | ForEach-Object { $_.url }) | Should -Be @((Get-Url 180));
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.assignment.primary | Should -Be (Get-Url 180);
            $disc.assignment.source | Should -Be 'transcript';
        }

        It 'finds a SPARK issue behind the merge request that was over the budget' {
            $urls = foreach ($n in 90..95)
            {
                Set-MergeRequest $script:F $n -Closes @($n + 100);
                Set-Labels $script:F ($n + 100) -Labels @($(if ($n -eq 95) { 'SPARK' } else { 'bug' }));
                Get-Url $n 'merge_requests';
            }
            Write-Transcript $script:F -Prompts @($urls -join ' ');
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 195);
        }
    }

    Context 'label check budget' {
        It 'checks at most 10 new labels per run, decides nothing until all are checked, then decides' {
            $urls = foreach ($n in 201..212)
            {
                Set-Labels $script:F $n -Labels @($(if ($n -eq 212) { 'SPARK' } else { 'bug' }));
                Get-Url $n;
            }
            Write-Transcript $script:F -Prompts @($urls -join ' ');
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -like '*/issues/2??' }).Count | Should -Be 10;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            $disc.labels.Count | Should -Be 10;
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -like '*/issues/2??' }).Count | Should -Be 12;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 212);
        }

        It 'does not count cached labels against the budget' {
            $urls = foreach ($n in 221..232)
            {
                Set-Labels $script:F $n -Labels @('bug');
                Get-Url $n;
            }
            Write-Transcript $script:F -Prompts @($urls -join ' ');
            Invoke-Discovery $script:F;
            Invoke-Discovery $script:F;
            @(Get-Calls $script:F | Where-Object { $_ -like '*/issues/2??' }).Count | Should -Be 12;
            (Get-Discovery $script:F).labels.Count | Should -Be 12;
        }
    }

    Context 'glab failure' {
        It 'logs a failed label read, records nothing and does not cache it' {
            Write-Transcript $script:F -Prompts @("$(Get-Url 70)");
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            $disc.labels.ContainsKey((Get-Url 70)) | Should -BeFalse;
            Get-Content -LiteralPath $script:F.Log -Raw | Should -Match 'could not read labels of .*issues/70';
        }

        It 'logs a failed merge request resolution and decides nothing until it resolves' {
            New-Repo $script:F -Messages @('work #71 and !72');
            Set-Labels $script:F 71;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            @($disc.candidates | ForEach-Object { $_.url }) | Should -Be @((Get-Url 71));
            $disc.mrIssues.ContainsKey((Get-Url 72 'merge_requests')) | Should -BeFalse;
            Get-Content -LiteralPath $script:F.Log -Raw | Should -Match 'could not resolve .*merge_requests/72';
            Set-MergeRequest $script:F 72 -Closes @();
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 71);
        }

        It 'does not let a lower tier decide past an incomplete tier' {
            New-Repo $script:F -Messages @('work !72');
            Write-Transcript $script:F -Prompts @("see $(Get-Url 73)");
            Set-Labels $script:F 73;
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).ContainsKey('assignment') | Should -BeFalse;
            Get-Calls $script:F | Should -Not -Contain "projects/$($script:ApiProject)/issues/73";
        }

        It 'does not decide while a label is unknown' {
            New-Repo $script:F -Messages @('work #71 and #74');
            Set-Labels $script:F 71;
            Invoke-Discovery $script:F;
            $disc = Get-Discovery $script:F;
            $disc.ContainsKey('assignment') | Should -BeFalse;
            Set-Labels $script:F 74 -Labels @('bug');
            Invoke-Discovery $script:F;
            (Get-Discovery $script:F).assignment.primary | Should -Be (Get-Url 71);
        }
    }
}
