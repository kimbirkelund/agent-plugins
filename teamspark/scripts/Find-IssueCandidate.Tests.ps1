BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Find-IssueCandidate.ps1';

    # A real local repository whose origin URL is set by hand; nothing touches the network.
    function script:New-Repo
    {
        param([string] $Name, [string] $Branch = 'main', [string] $Remote)
        $path = Join-Path $TestDrive $Name;
        New-Item -ItemType Directory -Force -Path $path | Out-Null;
        & git -C $path init -q -b $Branch 2>&1 | Out-Null;
        if ($Remote)
        {
            & git -C $path remote add origin $Remote 2>&1 | Out-Null;
        }
        return $path;
    }

    function script:Invoke-Hook
    {
        param(
            [string] $EventName = 'UserPromptSubmit',
            [string] $Prompt,
            [string] $Cwd,
            [string] $SessionId = 'sess-1',
            [string] $StateRoot = (Join-Path $TestDrive 'state')
        )
        $payload = @{ session_id = $SessionId; transcript_path = '/tmp/t.jsonl'; cwd = $Cwd; hook_event_name = $EventName };
        if ($EventName -eq 'UserPromptSubmit')
        {
            $payload.prompt = $Prompt;
        }
        else
        {
            $payload.source = 'startup';
        }
        $out = @(& $script:ScriptPath -InputJson ($payload | ConvertTo-Json -Compress) -StateRoot $StateRoot);
        return ($out -join "`n");
    }

    function script:Get-Store
    {
        param([string] $SessionId = 'sess-1', [string] $StateRoot = (Join-Path $TestDrive 'state'))
        $file = Join-Path $StateRoot 'sessions' "$SessionId.json";
        return Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable;
    }

    function script:Get-Context
    {
        param([string] $Output)
        if (-not $Output)
        {
            return '';
        }
        return ($Output | ConvertFrom-Json).hookSpecificOutput.additionalContext;
    }
}

Describe 'Find-IssueCandidate' {
    BeforeEach {
        $script:Repo = New-Repo -Name 'repo' -Remote 'git@gitlab.com:tmsdk/example/app.git';
        Remove-Item -LiteralPath (Join-Path $TestDrive 'state') -Recurse -Force -ErrorAction SilentlyContinue;
    }

    Context 'issue URL in the prompt' {
        It 'hints it once and not again' {
            $prompt = 'please look at https://gitlab.com/tmsdk/example/app/-/issues/5 now';
            $first = Get-Context (Invoke-Hook -Prompt $prompt -Cwd $script:Repo);
            $first | Should -Match 'https://gitlab.com/tmsdk/example/app/-/issues/5';
            $first | Should -Match 'the prompt';
            $first | Should -Match 'teamspark:track-issue';
            Invoke-Hook -Prompt $prompt -Cwd $script:Repo | Should -BeNullOrEmpty;
            (Get-Store).hinted | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/5');
        }

        It 'canonicalises the work_items form and drops trailing punctuation' {
            $ctx = Get-Context (Invoke-Hook -Prompt 'see https://gitlab.com/tmsdk/example/app/-/work_items/9#note_1.' -Cwd $script:Repo);
            $ctx | Should -Match 'https://gitlab.com/tmsdk/example/app/-/issues/9\b';
        }

        It 'ignores a URL outside tmsdk' {
            Invoke-Hook -Prompt 'https://gitlab.com/other/app/-/issues/5' -Cwd $script:Repo | Should -BeNullOrEmpty;
        }
    }

    Context 'store' {
        It 'sets startedAt on creation and leaves it alone later' {
            Invoke-Hook -EventName SessionStart -Cwd $script:Repo | Out-Null;
            $file = Join-Path $TestDrive 'state' 'sessions' 'sess-1.json';
            $raw = Get-Content -LiteralPath $file -Raw;
            $raw | Should -Match '"startedAt": "\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"';
            $raw = $raw -replace '"startedAt": "[^"]+"', '"startedAt": "2020-01-01T00:00:00Z"';
            Set-Content -LiteralPath $file -Value $raw;
            Invoke-Hook -Prompt 'hello' -Cwd $script:Repo | Out-Null;
            (Get-Content -LiteralPath $file -Raw) | Should -Match '"startedAt": "2020-01-01T00:00:00Z"';
        }

        It 'records session id, transcript path and cwd' {
            Invoke-Hook -EventName SessionStart -Cwd $script:Repo | Out-Null;
            $store = Get-Store;
            $store.schemaVersion | Should -Be 1;
            $store.sessionId | Should -Be 'sess-1';
            $store.transcriptPath | Should -Be '/tmp/t.jsonl';
            $store.cwd | Should -Be $script:Repo;
        }

        It 'appends one prompt per UserPromptSubmit and none on SessionStart' {
            Invoke-Hook -EventName SessionStart -Cwd $script:Repo | Out-Null;
            @((Get-Store).prompts).Count | Should -Be 0;
            Invoke-Hook -Prompt 'one' -Cwd $script:Repo | Out-Null;
            Invoke-Hook -Prompt 'two' -Cwd $script:Repo | Out-Null;
            @((Get-Store).prompts).Count | Should -Be 2;
            Invoke-Hook -EventName SessionStart -Cwd $script:Repo | Out-Null;
            @((Get-Store).prompts).Count | Should -Be 2;
        }

        It 'keeps properties it does not own' {
            Invoke-Hook -Prompt 'one' -Cwd $script:Repo | Out-Null;
            $file = Join-Path $TestDrive 'state' 'sessions' 'sess-1.json';
            $store = Get-Store;
            $store.extra = @{ keep = 'me' };
            $store.assignments = @(@{ from = '2026-01-01T00:00:00Z'; primary = $null; secondary = @() });
            Set-Content -LiteralPath $file -Value ($store | ConvertTo-Json -Depth 10);
            Invoke-Hook -Prompt 'two' -Cwd $script:Repo | Out-Null;
            $after = Get-Store;
            $after.extra.keep | Should -Be 'me';
            @($after.assignments).Count | Should -Be 1;
        }

        It 'sanitises the session id for the file name' {
            Invoke-Hook -Prompt 'x' -Cwd $script:Repo -SessionId 'a/b c' | Out-Null;
            Test-Path (Join-Path $TestDrive 'state' 'sessions' 'a_b_c.json') | Should -BeTrue;
            (Get-Store -SessionId 'a_b_c').sessionId | Should -Be 'a/b c';
        }
    }

    Context 'branch and project in the store' {
        It 'writes branch and project on every run' {
            $repo = New-Repo -Name 'bp' -Branch 'feature-x' -Remote 'git@gitlab.com:tmsdk/Example/App.git';
            Invoke-Hook -EventName SessionStart -Cwd $repo | Out-Null;
            $store = Get-Store;
            $store['branch'] | Should -Be 'feature-x';
            $store['project'] | Should -Be 'tmsdk/example/app';
            & git -C $repo switch -q -c other 2>&1 | Out-Null;
            Invoke-Hook -Prompt 'hi' -Cwd $repo | Out-Null;
            (Get-Store)['branch'] | Should -Be 'other';
        }
    }

    Context 'discovery announcements' {
        BeforeEach {
            $script:Url = 'https://gitlab.com/tmsdk/example/app/-/issues/21';
            $script:DiscoveryFile = Join-Path $TestDrive 'state' 'sessions' 'sess-1.discovery.json';
            Invoke-Hook -EventName SessionStart -Cwd $script:Repo | Out-Null;
        }

        It 'announces an automatic assignment once, naming the issue and where it was found' {
            Set-Content -LiteralPath $script:DiscoveryFile -Value (@{ schemaVersion = 1; assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:Url; source = 'branch-mr' } } | ConvertTo-Json -Depth 5);
            $first = Get-Context (Invoke-Hook -Prompt 'hello' -Cwd $script:Repo);
            $first | Should -Match 'time is being posted to https://gitlab.com/tmsdk/example/app/-/issues/21';
            $first | Should -Match 'the merge request of the branch';
            $first | Should -Match 'track-issue';
            $first | Should -Match 'no issue applies';
            Get-Context (Invoke-Hook -Prompt 'again' -Cwd $script:Repo) | Should -Be '';
            Get-Context (Invoke-Hook -EventName SessionStart -Cwd $script:Repo) | Should -Be '';
            (Get-Store).hinted | Should -Contain "auto:$($script:Url)";
        }

        It 'names each source in words' {
            $expected = @{ 'earlier-session' = 'earlier session'; 'plan-file' = 'plan file'; 'commit-message' = 'commit message'; 'transcript' = 'earlier in this session' };
            foreach ($source in $expected.Keys)
            {
                $id = "src-$source";
                Invoke-Hook -EventName SessionStart -Cwd $script:Repo -SessionId $id | Out-Null;
                $file = Join-Path $TestDrive 'state' 'sessions' "$id.discovery.json";
                Set-Content -LiteralPath $file -Value (@{ assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:Url; source = $source } } | ConvertTo-Json -Depth 5);
                Get-Context (Invoke-Hook -Prompt 'x' -Cwd $script:Repo -SessionId $id) | Should -Match $expected[$source];
            }
        }

        It 'announces several candidates once through the usual hint, naming the source' {
            $other = 'https://gitlab.com/tmsdk/example/app/-/issues/22';
            Set-Content -LiteralPath $script:DiscoveryFile -Value (@{ schemaVersion = 1; candidates = @(@{ url = $script:Url; source = 'plan-file'; tier = 3 }, @{ url = $other; source = 'plan-file'; tier = 3 }) } | ConvertTo-Json -Depth 5);
            $first = Get-Context (Invoke-Hook -Prompt 'hello' -Cwd $script:Repo);
            $first | Should -Match 'may be working on these';
            $first | Should -Match 'issues/21\b.*from a plan file';
            $first | Should -Match 'issues/22\b.*from a plan file';
            Get-Context (Invoke-Hook -Prompt 'again' -Cwd $script:Repo) | Should -Be '';
        }

        It 'announces nothing when the model has recorded an assignment, none included' {
            Set-Content -LiteralPath $script:DiscoveryFile -Value (@{ assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:Url; source = 'transcript' } } | ConvertTo-Json -Depth 5);
            $store = Get-Store;
            $store.assignments = @(@{ from = '2026-12-01T09:00:00Z'; primary = $null; secondary = @() });
            Set-Content -LiteralPath (Join-Path $TestDrive 'state' 'sessions' 'sess-1.json') -Value ($store | ConvertTo-Json -Depth 10);
            Get-Context (Invoke-Hook -Prompt 'hello' -Cwd $script:Repo) | Should -Be '';
            (Get-Store).hinted | Should -Not -Contain "auto:$($script:Url)";
        }

        It 'treats an unreadable discovery file as absent and still records the prompt' {
            Set-Content -LiteralPath $script:DiscoveryFile -Value '{"assignment": ';
            Get-Context (Invoke-Hook -Prompt 'hello' -Cwd $script:Repo) | Should -Be '';
            @((Get-Store).prompts).Count | Should -Be 1;
        }

        It 'never writes the discovery file' {
            $content = (@{ assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:Url; source = 'transcript' } } | ConvertTo-Json -Depth 5);
            Set-Content -LiteralPath $script:DiscoveryFile -Value $content;
            Invoke-Hook -Prompt 'hello' -Cwd $script:Repo | Out-Null;
            (Get-Content -LiteralPath $script:DiscoveryFile -Raw).Trim() | Should -Be $content.Trim();
        }

        It 'announces nothing without a discovery file' {
            Get-Context (Invoke-Hook -Prompt 'hello' -Cwd $script:Repo) | Should -Be '';
        }
    }

    Context 'branch candidate' {
        It 'uses a numbered branch with an SSH tmsdk remote' {
            $repo = New-Repo -Name 'ssh' -Branch '123-fix' -Remote 'git@gitlab.com:tmsdk/example/app.git';
            $ctx = Get-Context (Invoke-Hook -EventName SessionStart -Cwd $repo);
            $ctx | Should -Match 'https://gitlab.com/tmsdk/example/app/-/issues/123';
            $ctx | Should -Match 'branch name';
        }

        It 'uses a numbered branch with an HTTPS tmsdk remote' {
            $repo = New-Repo -Name 'https' -Branch '123-fix' -Remote 'https://gitlab.com/tmsdk/example/app.git';
            Get-Context (Invoke-Hook -EventName SessionStart -Cwd $repo) | Should -Match 'https://gitlab.com/tmsdk/example/app/-/issues/123';
        }

        It 'gives nothing for a branch without a number' {
            $repo = New-Repo -Name 'plain' -Branch 'fix-things' -Remote 'git@gitlab.com:tmsdk/example/app.git';
            Invoke-Hook -EventName SessionStart -Cwd $repo | Should -BeNullOrEmpty;
        }

        It 'gives nothing and writes no store for a remote in another group' {
            $repo = New-Repo -Name 'other' -Branch '123-fix' -Remote 'git@gitlab.com:other/app.git';
            Invoke-Hook -EventName SessionStart -Cwd $repo | Should -BeNullOrEmpty;
            Test-Path (Join-Path $TestDrive 'state' 'sessions' 'sess-1.json') | Should -BeFalse;
        }

        It 'gives nothing for another host' {
            $repo = New-Repo -Name 'host' -Branch '123-fix' -Remote 'git@example.com:tmsdk/app.git';
            Invoke-Hook -EventName SessionStart -Cwd $repo | Should -BeNullOrEmpty;
        }

        It 'gives nothing and writes no store when cwd is not a repository' {
            $plain = Join-Path $TestDrive 'not-a-repo';
            New-Item -ItemType Directory -Force -Path $plain | Out-Null;
            Invoke-Hook -EventName SessionStart -Cwd $plain | Should -BeNullOrEmpty;
            Test-Path (Join-Path $TestDrive 'state' 'sessions' 'sess-1.json') | Should -BeFalse;
        }

        It 'gives nothing when cwd does not exist' {
            Invoke-Hook -EventName SessionStart -Cwd (Join-Path $TestDrive 'missing') | Should -BeNullOrEmpty;
        }

        It 'hints the branch issue once' {
            $repo = New-Repo -Name 'once' -Branch '7-thing' -Remote 'git@gitlab.com:tmsdk/example/app.git';
            Invoke-Hook -EventName SessionStart -Cwd $repo | Should -Not -BeNullOrEmpty;
            Invoke-Hook -Prompt 'hi' -Cwd $repo | Should -BeNullOrEmpty;
        }
    }

    Context 'short references' {
        It 'reads #12 and !34 against the tmsdk repository' {
            $ctx = Get-Context (Invoke-Hook -Prompt 'do #12 and !34' -Cwd $script:Repo);
            $ctx | Should -Match 'https://gitlab.com/tmsdk/example/app/-/issues/12';
            $ctx | Should -Match 'https://gitlab.com/tmsdk/example/app/-/merge_requests/34';
            $ctx | Should -Match 'resolves a merge request to its issues';
        }

        It 'gives nothing and writes no store for a project path with no repository' {
            $plain = Join-Path $TestDrive 'norepo';
            New-Item -ItemType Directory -Force -Path $plain | Out-Null;
            Invoke-Hook -Prompt 'look at tmsdk/example/app#12' -Cwd $plain | Should -BeNullOrEmpty;
            Test-Path (Join-Path $TestDrive 'state' 'sessions' 'sess-1.json') | Should -BeFalse;
        }

        It 'accepts a project path on a merge request' {
            $ctx = Get-Context (Invoke-Hook -Prompt 'tmsdk/example/lib!3' -Cwd $script:Repo);
            $ctx | Should -Match 'https://gitlab.com/tmsdk/example/lib/-/merge_requests/3';
        }

        It 'gives nothing for a bare reference without a tmsdk remote' {
            $repo = New-Repo -Name 'foreign' -Remote 'git@gitlab.com:other/app.git';
            Invoke-Hook -Prompt 'fix #12' -Cwd $repo | Should -BeNullOrEmpty;
        }

        It 'gives nothing for text glued to the reference' {
            Invoke-Hook -Prompt 'abc#12' -Cwd $script:Repo | Should -BeNullOrEmpty;
            Invoke-Hook -Prompt 'fix #12abc' -Cwd $script:Repo | Should -BeNullOrEmpty;
        }

        It 'gives nothing for a markdown heading' {
            Invoke-Hook -Prompt "# 12 things`n## 3 more" -Cwd $script:Repo | Should -BeNullOrEmpty;
        }

        It 'counts a reference in brackets' {
            Get-Context (Invoke-Hook -Prompt 'the bug (#12)' -Cwd $script:Repo) | Should -Match 'issues/12';
        }

        It 'counts a reference at the start of the text and before punctuation' {
            Get-Context (Invoke-Hook -Prompt '#12, then more' -Cwd $script:Repo) | Should -Match 'issues/12';
        }
    }

    Context 'over-long and malformed numbers' {
        It 'skips an over-long short reference, hints the rest and records the prompt' {
            $ctx = Get-Context (Invoke-Hook -Prompt 'tmsdk/example/app#12 and tmsdk/example/app#99999999999 and !99999999999' -Cwd $script:Repo);
            $ctx | Should -Match 'issues/12\b';
            $ctx | Should -Not -Match '99999999999';
            @((Get-Store).prompts).Count | Should -Be 1;
            @((Get-Store).hinted).Count | Should -Be 1;
        }

        It 'skips an over-long merge request URL number' {
            $ctx = Get-Context (Invoke-Hook -Prompt 'https://gitlab.com/tmsdk/example/app/-/merge_requests/99999999999 #4' -Cwd $script:Repo);
            $ctx | Should -Not -Match 'merge_requests';
            $ctx | Should -Match 'issues/4\b';
            @((Get-Store).prompts).Count | Should -Be 1;
        }

        It 'skips an over-long branch number and still records the session' {
            $repo = New-Repo -Name 'longbranch' -Branch '99999999999-x' -Remote 'git@gitlab.com:tmsdk/example/app.git';
            Invoke-Hook -EventName SessionStart -Cwd $repo | Should -BeNullOrEmpty;
            Test-Path (Join-Path $TestDrive 'state' 'sessions' 'sess-1.json') | Should -BeTrue;
        }

        It 'ignores a merge request URL with a bare dash path segment' {
            Invoke-Hook -Prompt 'https://gitlab.com/tmsdk/-/-/merge_requests/3' -Cwd $script:Repo | Should -BeNullOrEmpty;
        }

        It 'ignores a merge request URL with non-ASCII digits' {
            Invoke-Hook -Prompt "https://gitlab.com/tmsdk/example/app/-/merge_requests/$([char]0x0663)" -Cwd $script:Repo | Should -BeNullOrEmpty;
        }

        It 'reads an SSH remote with a port' {
            $repo = New-Repo -Name 'port' -Branch '6-x' -Remote 'ssh://git@gitlab.com:22/tmsdk/example/app.git';
            Get-Context (Invoke-Hook -EventName SessionStart -Cwd $repo) | Should -Match 'tmsdk/example/app/-/issues/6\b';
        }
    }

    Context 'outside a tmsdk project' {
        BeforeEach {
            $script:Other = New-Repo -Name 'elsewhere' -Branch '5-x' -Remote 'git@gitlab.com:other/app.git';
            $script:StoreFile = Join-Path $TestDrive 'state' 'sessions' 'sess-1.json';
        }

        It 'creates no store on SessionStart' {
            Invoke-Hook -EventName SessionStart -Cwd $script:Other | Should -BeNullOrEmpty;
            Test-Path $script:StoreFile | Should -BeFalse;
        }

        It 'creates no store on UserPromptSubmit' {
            Invoke-Hook -Prompt 'hello' -Cwd $script:Other | Should -BeNullOrEmpty;
            Test-Path $script:StoreFile | Should -BeFalse;
        }

        It 'creates no store and no hint for a full tmsdk issue URL' {
            Invoke-Hook -Prompt 'see https://gitlab.com/tmsdk/example/app/-/issues/5' -Cwd $script:Other | Should -BeNullOrEmpty;
            Test-Path $script:StoreFile | Should -BeFalse;
        }

        It 'keeps working from a non-tmsdk directory once the session has a store' {
            Invoke-Hook -Prompt 'first' -Cwd $script:Repo | Out-Null;
            Test-Path $script:StoreFile | Should -BeTrue;
            $ctx = Get-Context (Invoke-Hook -Prompt 'now https://gitlab.com/tmsdk/example/app/-/issues/5' -Cwd $script:Other);
            $ctx | Should -Match 'https://gitlab.com/tmsdk/example/app/-/issues/5';
            $store = Get-Store;
            @($store.prompts).Count | Should -Be 2;
            $store.cwd | Should -Be $script:Other;
        }
    }

    Context 'casing' {
        It 'lower-cases project paths so one issue named two ways is hinted once' {
            $prompt = 'https://gitlab.com/tmsdk/example/app/-/issues/12 and TMSDK/Example/App#12 and !3 https://GitLab.com/TMSDK/Example/App/-/merge_requests/3';
            $ctx = Get-Context (Invoke-Hook -Prompt $prompt -Cwd $script:Repo);
            ([regex]::Matches($ctx, 'issues/12\b')).Count | Should -Be 1;
            ([regex]::Matches($ctx, 'merge_requests/3\b')).Count | Should -Be 1;
            $ctx | Should -CMatch 'tmsdk/example/app/-/merge_requests/3';
        }

        It 'lower-cases the remote path for the branch candidate' {
            $repo = New-Repo -Name 'upper' -Branch '5-x' -Remote 'git@gitlab.com:tmsdk/Example/App.git';
            Get-Context (Invoke-Hook -EventName SessionStart -Cwd $repo) | Should -CMatch 'tmsdk/example/app/-/issues/5';
        }
    }

    Context 'merge request URL' {
        It 'is hinted as a merge request, once' {
            $prompt = 'review https://gitlab.com/tmsdk/example/app/-/merge_requests/8/diffs?x=1';
            $ctx = Get-Context (Invoke-Hook -Prompt $prompt -Cwd $script:Repo);
            $ctx | Should -Match 'https://gitlab.com/tmsdk/example/app/-/merge_requests/8\b';
            $ctx | Should -Match 'resolves a merge request to its issues';
            $ctx | Should -Not -Match 'issues:';
            Invoke-Hook -Prompt $prompt -Cwd $script:Repo | Should -BeNullOrEmpty;
        }

        It 'ignores a merge request outside tmsdk' {
            Invoke-Hook -Prompt 'https://gitlab.com/other/app/-/merge_requests/8' -Cwd $script:Repo | Should -BeNullOrEmpty;
        }
    }

    Context 'de-duplication' {
        It 'hints one issue named by URL and by short reference once' {
            $prompt = 'https://gitlab.com/tmsdk/example/app/-/issues/12 and #12';
            $ctx = Get-Context (Invoke-Hook -Prompt $prompt -Cwd $script:Repo);
            ([regex]::Matches($ctx, 'issues/12\b')).Count | Should -Be 1;
            @((Get-Store).hinted).Count | Should -Be 1;
        }

        It 'does not hint a candidate that is already primary or secondary' {
            Invoke-Hook -Prompt 'hello' -Cwd $script:Repo | Out-Null;
            $file = Join-Path $TestDrive 'state' 'sessions' 'sess-1.json';
            $store = Get-Store;
            $store.assignments = @(@{
                    from      = '2026-01-01T00:00:00Z'
                    primary   = 'https://gitlab.com/tmsdk/example/app/-/issues/12'
                    secondary = @('https://gitlab.com/tmsdk/example/app/-/issues/13')
                });
            Set-Content -LiteralPath $file -Value ($store | ConvertTo-Json -Depth 10);
            Invoke-Hook -Prompt '#12 #13' -Cwd $script:Repo | Should -BeNullOrEmpty;
            @((Get-Store).hinted).Count | Should -Be 0;
        }
    }

    Context 'SessionStart with an assignment' {
        It 'restates the primary and secondary issues' {
            Invoke-Hook -Prompt 'hello' -Cwd $script:Repo | Out-Null;
            $file = Join-Path $TestDrive 'state' 'sessions' 'sess-1.json';
            $store = Get-Store;
            $store.assignments = @(@{
                    from      = '2026-01-01T00:00:00Z'
                    primary   = 'https://gitlab.com/tmsdk/example/app/-/issues/12'
                    secondary = @('https://gitlab.com/tmsdk/example/app/-/issues/13')
                });
            Set-Content -LiteralPath $file -Value ($store | ConvertTo-Json -Depth 10);
            $ctx = Get-Context (Invoke-Hook -EventName SessionStart -Cwd $script:Repo);
            $ctx | Should -Match 'tracking https://gitlab.com/tmsdk/example/app/-/issues/12 as the primary';
            $ctx | Should -Match 'issues/13 as secondary';
        }

        It 'says nothing when the primary is null' {
            Invoke-Hook -Prompt 'hello' -Cwd $script:Repo | Out-Null;
            $file = Join-Path $TestDrive 'state' 'sessions' 'sess-1.json';
            $store = Get-Store;
            $store.assignments = @(@{ from = '2026-01-01T00:00:00Z'; primary = $null; secondary = @() });
            Set-Content -LiteralPath $file -Value ($store | ConvertTo-Json -Depth 10);
            Invoke-Hook -EventName SessionStart -Cwd $script:Repo | Should -BeNullOrEmpty;
        }
    }

    Context 'failure handling' {
        It 'exits 0 with no output for a malformed payload' {
            $out = @(& $script:ScriptPath -InputJson '{not json' -StateRoot (Join-Path $TestDrive 'state'));
            $out | Should -BeNullOrEmpty;
            $global:LASTEXITCODE | Should -Be 0;
            Test-Path (Join-Path $TestDrive 'state') | Should -BeFalse;
        }

        It 'exits quietly for an empty payload or one without a session id' {
            @(& $script:ScriptPath -InputJson '' -StateRoot (Join-Path $TestDrive 'state')) | Should -BeNullOrEmpty;
            @(& $script:ScriptPath -InputJson '{"prompt":"#1"}' -StateRoot (Join-Path $TestDrive 'state')) | Should -BeNullOrEmpty;
            Test-Path (Join-Path $TestDrive 'state') | Should -BeFalse;
        }

        It 'exits 0 with no output and writes nothing without a state root' {
            $saved = $env:CLAUDE_PLUGIN_DATA;
            $env:CLAUDE_PLUGIN_DATA = $null;
            try
            {
                $payload = @{ session_id = 's9'; cwd = $script:Repo; prompt = '#12'; hook_event_name = 'UserPromptSubmit' } | ConvertTo-Json -Compress;
                @(& $script:ScriptPath -InputJson $payload) | Should -BeNullOrEmpty;
            }
            finally
            {
                $env:CLAUDE_PLUGIN_DATA = $saved;
            }
        }

        It 'defaults the state root to CLAUDE_PLUGIN_DATA' {
            $saved = $env:CLAUDE_PLUGIN_DATA;
            $env:CLAUDE_PLUGIN_DATA = Join-Path $TestDrive 'envroot';
            try
            {
                $payload = @{ session_id = 's8'; cwd = $script:Repo; prompt = 'x'; hook_event_name = 'UserPromptSubmit' } | ConvertTo-Json -Compress;
                & $script:ScriptPath -InputJson $payload | Out-Null;
                Test-Path (Join-Path $TestDrive 'envroot' 'sessions' 's8.json') | Should -BeTrue;
            }
            finally
            {
                $env:CLAUDE_PLUGIN_DATA = $saved;
            }
        }

        It 'does not overwrite a store it cannot read' {
            Invoke-Hook -Prompt 'x' -Cwd $script:Repo | Out-Null;
            $file = Join-Path $TestDrive 'state' 'sessions' 'sess-1.json';
            Set-Content -LiteralPath $file -Value '{broken';
            Invoke-Hook -Prompt 'y #12' -Cwd $script:Repo | Should -BeNullOrEmpty;
            (Get-Content -LiteralPath $file -Raw).Trim() | Should -Be '{broken';
        }
    }

    Context 'output' {
        It 'is JSON with the UserPromptSubmit event name' {
            $out = Invoke-Hook -Prompt '#12' -Cwd $script:Repo;
            $json = $out | ConvertFrom-Json;
            $json.hookSpecificOutput.hookEventName | Should -Be 'UserPromptSubmit';
            $json.hookSpecificOutput.additionalContext | Should -Not -BeNullOrEmpty;
        }

        It 'is JSON with the SessionStart event name' {
            $repo = New-Repo -Name 'ss' -Branch '4-x' -Remote 'git@gitlab.com:tmsdk/example/app.git';
            $json = (Invoke-Hook -EventName SessionStart -Cwd $repo) | ConvertFrom-Json;
            $json.hookSpecificOutput.hookEventName | Should -Be 'SessionStart';
        }
    }
}
