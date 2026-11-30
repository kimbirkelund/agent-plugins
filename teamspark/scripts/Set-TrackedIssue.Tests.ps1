BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Set-TrackedIssue.ps1';
    $script:IssueA = 'https://gitlab.com/tmsdk/example/app/-/issues/1';
    $script:IssueB = 'https://gitlab.com/tmsdk/example/app/-/issues/2';
    $script:IssueC = 'https://gitlab.com/tmsdk/example/lib/-/issues/3';
    $script:SavedEnv = @{ PATH = $env:PATH; GLAB_STUB_DIR = $env:GLAB_STUB_DIR; CLAUDE_PLUGIN_DATA = $env:CLAUDE_PLUGIN_DATA };

    # A glab stub serving `glab api projects/<project>/issues/<iid>` from <dir>/<iid>.json,
    # failing when <dir>/fail exists, and answering an issue without a file with no labels.
    function New-GlabBin
    {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        New-Item -ItemType Directory -Path $bin | Out-Null;
        $stub = @'
#!/bin/sh
if [ -f "$GLAB_STUB_DIR/fail" ]; then echo boom >&2; exit 1; fi
iid="${2##*/}"
if [ -f "$GLAB_STUB_DIR/$iid.json" ]; then /bin/cat "$GLAB_STUB_DIR/$iid.json"; else echo '{"labels":[]}'; fi
'@;
        $path = Join-Path $bin 'glab';
        Set-Content -LiteralPath $path -Value $stub;
        if (-not $IsWindows) { & /bin/chmod +x $path }
        return $bin;
    }

    function New-Fixture
    {
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $stubDir = Join-Path $base 'stub';
        New-Item -ItemType Directory -Path $stubDir -Force | Out-Null;
        foreach ($iid in 1, 2, 3)
        {
            Set-Content -LiteralPath (Join-Path $stubDir "$iid.json") -Value '{"labels":["bug","SPARK"]}';
        }
        $env:PATH = $script:SavedEnv.PATH;
        $env:PATH = New-GlabBin;
        $env:GLAB_STUB_DIR = $stubDir;
        $env:CLAUDE_PLUGIN_DATA = $null;
        return @{
            Root = Join-Path $base 'state'
            Stub = $stubDir
            File = Join-Path $base 'state/sessions/s1.json'
        };
    }

    function Set-Labels($Fixture, [int]$Iid, [string[]]$Labels)
    {
        $json = @{ labels = @($Labels) } | ConvertTo-Json -Compress;
        Set-Content -LiteralPath (Join-Path $Fixture.Stub "$Iid.json") -Value $json;
    }

    function Write-Store($Fixture, [hashtable]$Store)
    {
        New-Item -ItemType Directory -Path (Split-Path $Fixture.File) -Force | Out-Null;
        $Store | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Fixture.File;
    }

    function Read-Store($Fixture)
    {
        return (Get-Content -LiteralPath $Fixture.File -Raw | ConvertFrom-Json -AsHashtable);
    }

    function Invoke-Set($Fixture, [hashtable]$Params)
    {
        $all = @{ SessionId = 's1'; StateRoot = $Fixture.Root } + $Params;
        return (& $script:ScriptPath @all | ConvertFrom-Json);
    }

    # ConvertFrom-Json turns ISO timestamps into DateTime; compare them in the script's format.
    function Format-Time($Value)
    {
        return $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture);
    }
}

AfterAll {
    $env:PATH = $script:SavedEnv.PATH;
    $env:GLAB_STUB_DIR = $script:SavedEnv.GLAB_STUB_DIR;
    $env:CLAUDE_PLUGIN_DATA = $script:SavedEnv.CLAUDE_PLUGIN_DATA;
}

Describe 'Set-TrackedIssue' {
    Context 'creating and resolving from' {
        It 'creates the file on a first assignment' {
            $f = New-Fixture;
            $out = Invoke-Set $f @{ Primary = $script:IssueA };

            $store = Read-Store $f;
            $store.schemaVersion | Should -Be 1;
            $store.sessionId | Should -Be 's1';
            @($store.hinted).Count | Should -Be 0;
            @($store.assignments).Count | Should -Be 1;
            $store.assignments[0].primary | Should -Be $script:IssueA;
            @($store.assignments[0].secondary).Count | Should -Be 0;
            $out.primary | Should -Be $script:IssueA;
            $out.from | Should -BeOfType [datetime];
        }

        It 'takes startedAt as from for a first assignment' {
            $f = New-Fixture;
            Write-Store $f @{ startedAt = '2026-11-29T09:00:02Z'; prompts = @('2026-11-29T09:00:40Z') };

            Format-Time ((Invoke-Set $f @{ Primary = $script:IssueA }).from) | Should -Be '2026-11-29T09:00:02Z';
        }

        It 'takes the last prompt for a later assignment' {
            $f = New-Fixture;
            Write-Store $f @{
                startedAt   = '2026-11-29T09:00:02Z'
                prompts     = @('2026-11-29T09:00:40Z', '2026-11-29T09:02:11Z', '2026-11-29T09:05:00Z')
                assignments = @(@{ from = '2026-11-29T09:00:02Z'; primary = $script:IssueA; secondary = @() })
            };

            Format-Time ((Invoke-Set $f @{ Primary = $script:IssueB }).from) | Should -Be '2026-11-29T09:05:00Z';
        }

        It 'takes the prompt two back with PromptsAgo 2' {
            $f = New-Fixture;
            Write-Store $f @{
                startedAt = '2026-11-29T09:00:02Z'
                prompts   = @('2026-11-29T09:00:40Z', '2026-11-29T09:02:11Z', '2026-11-29T09:05:00Z', '2026-11-29T09:06:00Z')
            };

            Format-Time ((Invoke-Set $f @{ Primary = $script:IssueA; From = 'Prompt'; PromptsAgo = 2 }).from) | Should -Be '2026-11-29T09:02:11Z';
        }

        It 'takes the first prompt when the count passes it' {
            $f = New-Fixture;
            Write-Store $f @{ prompts = @('2026-11-29T09:00:40Z', '2026-11-29T09:02:11Z') };

            Format-Time ((Invoke-Set $f @{ Primary = $script:IssueA; From = 'Prompt'; PromptsAgo = 9 }).from) | Should -Be '2026-11-29T09:00:40Z';
        }

        It 'replaces every earlier entry with From SessionStart on a later assignment' {
            $f = New-Fixture;
            Write-Store $f @{
                startedAt   = '2026-11-29T09:00:02Z'
                prompts     = @('2026-11-29T09:05:00Z')
                assignments = @(
                    @{ from = '2026-11-29T09:01:00Z'; primary = $script:IssueA; secondary = @() }
                    @{ from = '2026-11-29T09:04:00Z'; primary = $script:IssueB; secondary = @() }
                )
            };

            Invoke-Set $f @{ Primary = $script:IssueC; From = 'SessionStart' } | Out-Null;

            $store = Read-Store $f;
            @($store.assignments).Count | Should -Be 1;
            Format-Time ($store.assignments[0].from) | Should -Be '2026-11-29T09:00:02Z';
            $store.assignments[0].primary | Should -Be $script:IssueC;
        }

        It 'removes only the later entry when from falls between two' {
            $f = New-Fixture;
            Write-Store $f @{
                prompts     = @('2026-11-29T09:00:40Z', '2026-11-29T09:03:00Z', '2026-11-29T09:06:00Z')
                assignments = @(
                    @{ from = '2026-11-29T09:00:02Z'; primary = $script:IssueA; secondary = @() }
                    @{ from = '2026-11-29T09:05:00Z'; primary = $script:IssueB; secondary = @() }
                )
            };

            Invoke-Set $f @{ Primary = $script:IssueC; From = 'Prompt'; PromptsAgo = 1 } | Out-Null;

            $store = Read-Store $f;
            @($store.assignments).Count | Should -Be 2;
            $store.assignments[0].primary | Should -Be $script:IssueA;
            $store.assignments[1].primary | Should -Be $script:IssueC;
            Format-Time ($store.assignments[1].from) | Should -Be '2026-11-29T09:03:00Z';
        }

        It 'falls back to the current time without startedAt' {
            $f = New-Fixture;
            Write-Store $f @{ prompts = @('2026-11-29T09:00:40Z') };
            $before = [datetime]::UtcNow.AddSeconds(-2);

            $out = Invoke-Set $f @{ Primary = $script:IssueA };

            $out.from.ToUniversalTime() | Should -BeGreaterOrEqual $before;
        }

        It 'falls back to the current time with no prompts' {
            $f = New-Fixture;
            Write-Store $f @{ startedAt = '2026-11-29T09:00:02Z'; prompts = @() };
            $before = [datetime]::UtcNow.AddSeconds(-2);

            $out = Invoke-Set $f @{ Primary = $script:IssueA; From = 'Prompt' };

            $out.from.ToUniversalTime() | Should -BeGreaterOrEqual $before;
        }

        It 'rejects PromptsAgo with From SessionStart' {
            $f = New-Fixture;
            { Invoke-Set $f @{ Primary = $script:IssueA; From = 'SessionStart'; PromptsAgo = 1 } } | Should -Throw '*PromptsAgo*';
        }
    }

    Context 'appending' {
        It 'appends a switch' {
            $f = New-Fixture;
            Write-Store $f @{
                prompts     = @('2026-11-29T09:00:40Z', '2026-11-29T09:05:00Z')
                assignments = @(@{ from = '2026-11-29T09:00:02Z'; primary = $script:IssueA; secondary = @() })
            };

            Invoke-Set $f @{ Primary = $script:IssueB } | Out-Null;

            $store = Read-Store $f;
            @($store.assignments).Count | Should -Be 2;
            $store.assignments[1].primary | Should -Be $script:IssueB;
        }

        It 'adds nothing for a repeat' {
            $f = New-Fixture;
            Write-Store $f @{
                prompts     = @('2026-11-29T09:00:40Z', '2026-11-29T09:05:00Z')
                assignments = @(@{ from = '2026-11-29T09:00:02Z'; primary = $script:IssueA; secondary = @($script:IssueB) })
            };

            $out = Invoke-Set $f @{ Primary = $script:IssueA; Secondary = @($script:IssueB) };

            @((Read-Store $f).assignments).Count | Should -Be 1;
            Format-Time ($out.from) | Should -Be '2026-11-29T09:00:02Z';
        }

        It 'drops a secondary equal to the primary and de-duplicates' {
            $f = New-Fixture;
            $out = Invoke-Set $f @{ Primary = $script:IssueA; Secondary = @($script:IssueA, $script:IssueB, $script:IssueB, $script:IssueC) };

            @($out.secondary) | Should -Be @($script:IssueB, $script:IssueC);
        }

        It 'splits a comma-separated secondary string, as pwsh -File passes it' {
            $f = New-Fixture;
            $out = Invoke-Set $f @{ Primary = $script:IssueA; Secondary = @("$($script:IssueB),$($script:IssueC)") };

            @($out.secondary) | Should -Be @($script:IssueB, $script:IssueC);
        }

        It 'canonicalises URLs' {
            $f = New-Fixture;
            $out = Invoke-Set $f @{ Primary = 'https://gitlab.com/tmsdk/example/app/-/work_items/1?x=1#y' };

            $out.primary | Should -Be $script:IssueA;
        }

        It 'records None with a null primary and empty secondary' {
            $f = New-Fixture;
            Write-Store $f @{
                prompts     = @('2026-11-29T09:00:40Z', '2026-11-29T09:05:00Z')
                assignments = @(@{ from = '2026-11-29T09:00:02Z'; primary = $script:IssueA; secondary = @() })
            };

            $out = Invoke-Set $f @{ None = $true };

            $out.primary | Should -BeNullOrEmpty;
            @($out.secondary).Count | Should -Be 0;
            $store = Read-Store $f;
            @($store.assignments).Count | Should -Be 2;
            $store.assignments[1].primary | Should -BeNullOrEmpty;
        }

        It 'rejects None together with Primary' {
            $f = New-Fixture;
            { Invoke-Set $f @{ None = $true; Primary = $script:IssueA } } | Should -Throw;
        }
    }

    Context 'the SPARK label' {
        It 'accepts the label in another casing' {
            $f = New-Fixture;
            Set-Labels $f 1 @('spark');

            (Invoke-Set $f @{ Primary = $script:IssueA }).primary | Should -Be $script:IssueA;
        }

        It 'throws for an unlabelled primary and writes nothing' {
            $f = New-Fixture;
            Set-Labels $f 1 @('bug');

            { Invoke-Set $f @{ Primary = $script:IssueA } } | Should -Throw "*$($script:IssueA)*";
            Test-Path $f.File | Should -BeFalse;
        }

        It 'throws for an unlabelled secondary and writes nothing' {
            $f = New-Fixture;
            Set-Labels $f 2 @();

            { Invoke-Set $f @{ Primary = $script:IssueA; Secondary = @($script:IssueB) } } | Should -Throw "*$($script:IssueB)*";
            Test-Path $f.File | Should -BeFalse;
        }

        It 'leaves an existing file untouched when it throws' {
            $f = New-Fixture;
            Write-Store $f @{ assignments = @() };
            $before = Get-Content -LiteralPath $f.File -Raw;
            Set-Labels $f 1 @();

            { Invoke-Set $f @{ Primary = $script:IssueA } } | Should -Throw;
            Get-Content -LiteralPath $f.File -Raw | Should -Be $before;
        }

        It 'throws when glab fails' {
            $f = New-Fixture;
            Set-Content -LiteralPath (Join-Path $f.Stub 'fail') -Value '';

            { Invoke-Set $f @{ Primary = $script:IssueA } } | Should -Throw '*could not read*';
            Test-Path $f.File | Should -BeFalse;
        }
    }

    Context 'guards and preservation' {
        It 'throws for an invalid URL' {
            $f = New-Fixture;
            { Invoke-Set $f @{ Primary = 'https://example.org/nope' } } | Should -Throw '*Not a gitlab.com/tmsdk issue URL*';
            Test-Path $f.File | Should -BeFalse;
        }

        It 'throws for an invalid secondary URL' {
            $f = New-Fixture;
            { Invoke-Set $f @{ Primary = $script:IssueA; Secondary = @('garbage') } } | Should -Throw '*garbage*';
        }

        It 'throws with no state root' {
            $f = New-Fixture;
            { & $script:ScriptPath -SessionId 's1' -Primary $script:IssueA } | Should -Throw '*No state root*';
        }

        It 'uses CLAUDE_PLUGIN_DATA as the default state root' {
            $f = New-Fixture;
            $env:CLAUDE_PLUGIN_DATA = $f.Root;

            & $script:ScriptPath -SessionId 's1' -Primary $script:IssueA | Out-Null;

            Test-Path $f.File | Should -BeTrue;
        }

        It 'sanitises the session ID for the file name' {
            $f = New-Fixture;
            & $script:ScriptPath -SessionId '../x y' -StateRoot $f.Root -Primary $script:IssueA | Out-Null;

            Test-Path (Join-Path $f.Root 'sessions/___x_y.json') | Should -BeTrue;
        }

        It 'keeps unknown properties and the other fields' {
            $f = New-Fixture;
            Write-Store $f @{
                schemaVersion  = 1
                sessionId      = 's1'
                transcriptPath = '/tmp/t.jsonl'
                cwd            = '/tmp/c'
                startedAt      = '2026-11-29T09:00:02Z'
                prompts        = @('2026-11-29T09:00:40Z')
                hinted         = @('https://gitlab.com/tmsdk/example/app/-/issues/9')
                custom         = @{ nested = 'kept' }
                assignments    = @(@{ from = '2026-11-29T09:00:02Z'; primary = $script:IssueA; secondary = @(); note = 'kept too' })
            };

            Invoke-Set $f @{ Primary = $script:IssueB } | Out-Null;

            $store = Read-Store $f;
            $store.custom.nested | Should -Be 'kept';
            $store.transcriptPath | Should -Be '/tmp/t.jsonl';
            $store.cwd | Should -Be '/tmp/c';
            Format-Time ($store.startedAt) | Should -Be '2026-11-29T09:00:02Z';
            Format-Time ($store.prompts[0]) | Should -Be '2026-11-29T09:00:40Z';
            @($store.hinted) | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/9');
            $store.assignments[0].note | Should -Be 'kept too';
        }

        It 'writes nothing with WhatIf' {
            $f = New-Fixture;

            Invoke-Set $f @{ Primary = $script:IssueA; WhatIf = $true } | Out-Null;

            Test-Path $f.File | Should -BeFalse;
        }

        It 'leaves no temp file behind' {
            $f = New-Fixture;
            Invoke-Set $f @{ Primary = $script:IssueA } | Out-Null;

            @(Get-ChildItem (Split-Path $f.File) -Filter '*.tmp').Count | Should -Be 0;
        }
    }
}
