BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1';
}

Describe 'Resolve-IssueUrl' {
    Context 'a tmsdk issue URL' {
        It 'resolves a project directly under the group' {
            $r = & $script:ScriptPath -Url 'https://gitlab.com/tmsdk/app/-/issues/12';
            $r.Url | Should -Be 'https://gitlab.com/tmsdk/app/-/issues/12';
            $r.ProjectPath | Should -Be 'tmsdk/app';
            $r.ApiProject | Should -Be 'tmsdk%2Fapp';
            $r.Iid | Should -Be 12;
            $r.Iid | Should -BeOfType [int];
        }

        It 'resolves nested groups' {
            $r = & $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/sub/app/-/issues/7';
            $r.ProjectPath | Should -Be 'tmsdk/example/sub/app';
            $r.ApiProject | Should -Be 'tmsdk%2Fexample%2Fsub%2Fapp';
            $r.Iid | Should -Be 7;
        }

        It 'returns exactly one object' {
            @(& $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/app/-/issues/1').Count | Should -Be 1;
        }
    }

    Context 'canonicalisation' {
        It 'turns the work_items form into issues' {
            $r = & $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/app/-/work_items/42';
            $r.Url | Should -Be 'https://gitlab.com/tmsdk/example/app/-/issues/42';
            $r.Iid | Should -Be 42;
        }

        It 'drops query and fragment' {
            $r = & $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/app/-/issues/5?foo=bar#note_9';
            $r.Url | Should -Be 'https://gitlab.com/tmsdk/example/app/-/issues/5';
        }

        It 'drops a fragment on its own' {
            (& $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/app/-/issues/5#note_9').Iid | Should -Be 5;
        }

        It 'drops a trailing path' {
            $r = & $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/app/-/issues/5/designs/x.png';
            $r.Url | Should -Be 'https://gitlab.com/tmsdk/example/app/-/issues/5';
        }

        It 'accepts a trailing slash' {
            (& $script:ScriptPath -Url 'https://gitlab.com/tmsdk/example/app/-/issues/5/').Iid | Should -Be 5;
        }
    }

    Context 'edge cases' {
        It 'ends the iid at a word boundary: $Url' -ForEach @(
            @{ Url = 'https://gitlab.com/tmsdk/example/app/-/issues/5)' }
            @{ Url = 'https://gitlab.com/tmsdk/example/app/-/issues/5.' }
            @{ Url = 'https://gitlab.com/tmsdk/example/app/-/issues/5,' }
        ) {
            (& $script:ScriptPath -Url $Url).Iid | Should -Be 5;
        }

        It 'stops the project path at a bare dash segment' {
            $r = & $script:ScriptPath -Url 'https://gitlab.com/tmsdk/a/-/issues/5/-/issues/6';
            $r.ProjectPath | Should -Be 'tmsdk/a';
            $r.Iid | Should -Be 5;
            $r.Url | Should -Be 'https://gitlab.com/tmsdk/a/-/issues/5';
        }

        It 'lower-cases the canonical form and matches host and group in any casing' {
            $r = & $script:ScriptPath -Url 'https://GitLab.com/TMSDK/Example/App/-/issues/7';
            $r.Url | Should -Be 'https://gitlab.com/tmsdk/example/app/-/issues/7';
            $r.ProjectPath | Should -Be 'tmsdk/example/app';
            $r.ApiProject | Should -Be 'tmsdk%2Fexample%2Fapp';
        }
    }

    Context 'not an issue for this plugin' {
        It 'returns nothing for $Why' -ForEach @(
            @{ Why = 'another host'; Url = 'https://gitlab.example.org/tmsdk/example/app/-/issues/1' }
            @{ Why = 'a lookalike host'; Url = 'https://gitlab.com.evil.test/tmsdk/example/app/-/issues/1' }
            @{ Why = 'another group'; Url = 'https://gitlab.com/other/example/app/-/issues/1' }
            @{ Why = 'a group that only starts with tmsdk'; Url = 'https://gitlab.com/tmsdk2/app/-/issues/1' }
            @{ Why = 'the group alone'; Url = 'https://gitlab.com/tmsdk/-/issues/1' }
            @{ Why = 'a merge request'; Url = 'https://gitlab.com/tmsdk/example/app/-/merge_requests/1' }
            @{ Why = 'an issue list'; Url = 'https://gitlab.com/tmsdk/example/app/-/issues' }
            @{ Why = 'a non-numeric iid'; Url = 'https://gitlab.com/tmsdk/example/app/-/issues/abc' }
            @{ Why = 'an iid past Int32'; Url = 'https://gitlab.com/tmsdk/example/app/-/issues/99999999999' }
            @{ Why = 'non-ASCII digits'; Url = "https://gitlab.com/tmsdk/example/app/-/issues/$([char]0x0665)" }
            @{ Why = 'an iid followed by letters'; Url = 'https://gitlab.com/tmsdk/example/app/-/issues/5abc' }
            @{ Why = 'http'; Url = 'http://gitlab.com/tmsdk/example/app/-/issues/1' }
            @{ Why = 'garbage'; Url = 'not a url at all' }
            @{ Why = 'an empty string'; Url = '' }
        ) {
            @(& $script:ScriptPath -Url $Url).Count | Should -Be 0;
        }

        It 'does not throw for a null Url' {
            { & $script:ScriptPath -Url $null } | Should -Not -Throw;
        }
    }
}
