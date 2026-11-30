BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Resolve-MergeRequestIssue.ps1';
    $script:MrUrl = 'https://gitlab.com/tmsdk/example/app/-/merge_requests/8';
    $script:SavedEnv = @{ PATH = $env:PATH; GLAB_STUB_DIR = $env:GLAB_STUB_DIR };

    # A glab stub: `glab api projects/<p>/merge_requests/<iid>/closes_issues` serves
    # <dir>/closes.json, `.../merge_requests/<iid>` serves <dir>/mr.json, every call is logged
    # to <dir>/calls.log, and <dir>/fail makes it exit 1.
    function New-GlabBin
    {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        New-Item -ItemType Directory -Path $bin | Out-Null;
        $stub = @'
#!/bin/sh
echo "$*" >> "$GLAB_STUB_DIR/calls.log"
if [ -f "$GLAB_STUB_DIR/fail" ]; then echo boom >&2; exit 1; fi
case "$2" in
    */closes_issues*page=2) /bin/cat "$GLAB_STUB_DIR/closes2.json" ;;
    */closes_issues*page=3) echo '[]' ;;
    */closes_issues*) /bin/cat "$GLAB_STUB_DIR/closes.json" ;;
    *) /bin/cat "$GLAB_STUB_DIR/mr.json" ;;
esac
'@;
        $path = Join-Path $bin 'glab';
        Set-Content -LiteralPath $path -Value $stub;
        if (-not $IsWindows) { & /bin/chmod +x $path }
        return $bin;
    }

    function New-Fixture
    {
        param([string] $Closes = '[]', [string] $SourceBranch = 'fix-things')
        $stubDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        New-Item -ItemType Directory -Path $stubDir | Out-Null;
        Set-Content -LiteralPath (Join-Path $stubDir 'closes.json') -Value $Closes;
        Set-Content -LiteralPath (Join-Path $stubDir 'mr.json') -Value (@{ source_branch = $SourceBranch } | ConvertTo-Json -Compress);
        $env:PATH = $script:SavedEnv.PATH;
        $env:PATH = (New-GlabBin) + [IO.Path]::PathSeparator + $env:PATH;
        $env:GLAB_STUB_DIR = $stubDir;
        return $stubDir;
    }

    function script:Invoke-Resolve
    {
        param([string] $Url = $script:MrUrl)
        return @((& $script:ScriptPath -Url $Url) | ConvertFrom-Json);
    }
}

AfterAll {
    $env:PATH = $script:SavedEnv.PATH;
    $env:GLAB_STUB_DIR = $script:SavedEnv.GLAB_STUB_DIR;
}

Describe 'Resolve-MergeRequestIssue' {
    Context 'issues found' {
        It 'returns the closing issues when the branch has no number' {
            New-Fixture -Closes '[{"web_url":"https://gitlab.com/tmsdk/example/app/-/issues/3"},{"web_url":"https://gitlab.com/tmsdk/example/lib/-/work_items/4"}]' | Out-Null;
            Invoke-Resolve | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/3', 'https://gitlab.com/tmsdk/example/lib/-/issues/4');
        }

        It 'returns the branch issue when nothing is closed' {
            New-Fixture -SourceBranch '123-fix-thing' | Out-Null;
            Invoke-Resolve | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/123');
        }

        It 'de-duplicates an issue that is both closed and in the branch name' {
            New-Fixture -Closes '[{"web_url":"https://gitlab.com/tmsdk/example/app/-/issues/5"},{"web_url":"https://gitlab.com/tmsdk/example/app/-/issues/9"}]' -SourceBranch '5-fix' | Out-Null;
            Invoke-Resolve | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/5', 'https://gitlab.com/tmsdk/example/app/-/issues/9');
        }

        It 'puts the branch issue in the merge request project, lower-cased' {
            New-Fixture -SourceBranch '7-x' | Out-Null;
            & $script:ScriptPath -Url 'https://GitLab.com/TMSDK/Example/App/-/merge_requests/8' | ConvertFrom-Json | Should -Be 'https://gitlab.com/tmsdk/example/app/-/issues/7';
        }

        It 'drops a closing issue outside tmsdk' {
            New-Fixture -Closes '[{"web_url":"https://gitlab.com/other/app/-/issues/3"},{"web_url":"https://gitlab.com/tmsdk/example/app/-/issues/4"},{"web_url":"https://example.com/x"}]' | Out-Null;
            Invoke-Resolve | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/4');
        }

        It 'does not check the SPARK label' {
            $stub = New-Fixture -Closes '[{"web_url":"https://gitlab.com/tmsdk/example/app/-/issues/3","labels":[]}]';
            Invoke-Resolve | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/3');
            @(Get-Content -LiteralPath (Join-Path $stub 'calls.log')).Count | Should -Be 2;
        }

        It 'calls the closes_issues and merge request endpoints for the project' {
            $stub = New-Fixture;
            Invoke-Resolve | Out-Null;
            $calls = @(Get-Content -LiteralPath (Join-Path $stub 'calls.log'));
            $calls | Should -Contain 'api projects/tmsdk%2Fexample%2Fapp/merge_requests/8/closes_issues?per_page=100&page=1';
            $calls | Should -Contain 'api projects/tmsdk%2Fexample%2Fapp/merge_requests/8';
        }

        It 'accepts a URL with a trailing path and query' {
            New-Fixture -SourceBranch '2-a' | Out-Null;
            & $script:ScriptPath -Url "$script:MrUrl/diffs?x=1" | ConvertFrom-Json | Should -Be 'https://gitlab.com/tmsdk/example/app/-/issues/2';
        }
    }

    Context 'pagination' {
        It 'reads every page of closing issues' {
            $page1 = @(1..100 | ForEach-Object { @{ web_url = "https://gitlab.com/tmsdk/example/app/-/issues/$_" } }) | ConvertTo-Json -Compress;
            $stub = New-Fixture -Closes $page1;
            Set-Content -LiteralPath (Join-Path $stub 'closes2.json') -Value '[{"web_url":"https://gitlab.com/tmsdk/example/app/-/issues/101"}]';
            $result = Invoke-Resolve;
            $result.Count | Should -Be 101;
            $result[100] | Should -Be 'https://gitlab.com/tmsdk/example/app/-/issues/101';
            @(Get-Content -LiteralPath (Join-Path $stub 'calls.log') | Where-Object { $_ -match 'closes_issues' }).Count | Should -Be 2;
        }

        It 'stops after a short first page' {
            $stub = New-Fixture -Closes '[{"web_url":"https://gitlab.com/tmsdk/example/app/-/issues/3"}]';
            Invoke-Resolve | Out-Null;
            @(Get-Content -LiteralPath (Join-Path $stub 'calls.log') | Where-Object { $_ -match 'closes_issues' }).Count | Should -Be 1;
        }
    }

    Context 'no issues' {
        It 'prints an empty JSON array' {
            New-Fixture | Out-Null;
            (& $script:ScriptPath -Url $script:MrUrl) | Should -Be '[]';
        }

        It 'prints a single issue as an array' {
            New-Fixture -SourceBranch '3-a' | Out-Null;
            (& $script:ScriptPath -Url $script:MrUrl) | Should -Be '["https://gitlab.com/tmsdk/example/app/-/issues/3"]';
        }
    }

    Context 'failures' {
        It 'throws for an issue URL' {
            New-Fixture | Out-Null;
            { & $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/app/-/issues/8' } | Should -Throw;
        }

        It 'throws for another group' {
            New-Fixture | Out-Null;
            { & $script:ScriptPath -Url 'https://gitlab.com/other/app/-/merge_requests/8' } | Should -Throw;
        }

        It 'throws for another host and for garbage' {
            New-Fixture | Out-Null;
            { & $script:ScriptPath -Url 'https://example.com/tmsdk/app/-/merge_requests/8' } | Should -Throw;
            { & $script:ScriptPath -Url 'not a url' } | Should -Throw;
        }

        It 'throws, without calling glab, for a bad URL' {
            $stub = New-Fixture;
            { & $script:ScriptPath -Url 'https://gitlab.com/other/app/-/merge_requests/8' } | Should -Throw;
            Test-Path (Join-Path $stub 'calls.log') | Should -BeFalse;
        }

        It 'throws when glab fails' {
            $stub = New-Fixture;
            New-Item -ItemType File -Path (Join-Path $stub 'fail') | Out-Null;
            { & $script:ScriptPath -Url $script:MrUrl } | Should -Throw;
        }
    }
}
