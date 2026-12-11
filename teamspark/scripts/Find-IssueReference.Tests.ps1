BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Find-IssueReference.ps1';
    $script:Project = 'tmsdk/example/app';
}

Describe 'Find-IssueReference' {
    Context 'full URLs' {
        It 'finds an issue URL with or without the switch' {
            $text = 'see https://gitlab.com/tmsdk/Example/App/-/issues/7#note_1.';
            (& $script:ScriptPath -Text $text).Issues | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/7');
            (& $script:ScriptPath -Text $text -AllowBareRef).Issues | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/7');
        }

        It 'canonicalises a work item URL to an issue' {
            (& $script:ScriptPath -Text 'https://gitlab.com/tmsdk/example/app/-/work_items/9').Issues | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/9');
        }

        It 'finds a merge request URL with or without the switch' {
            $text = '(https://gitlab.com/tmsdk/example/app/-/merge_requests/12)';
            (& $script:ScriptPath -Text $text).MergeRequests | Should -Be @('https://gitlab.com/tmsdk/example/app/-/merge_requests/12');
            (& $script:ScriptPath -Text $text -AllowBareRef -ProjectPath $script:Project).MergeRequests | Should -Be @('https://gitlab.com/tmsdk/example/app/-/merge_requests/12');
        }

        It 'ignores other hosts and groups' {
            $result = & $script:ScriptPath -Text 'https://gitlab.com/other/app/-/issues/1 https://example.com/tmsdk/a/-/issues/2';
            $result.Issues.Count | Should -Be 0;
            $result.MergeRequests.Count | Should -Be 0;
        }
    }

    Context 'project-qualified short references' {
        It 'finds path#n and path!n without the switch or a project' {
            $result = & $script:ScriptPath -Text 'tmsdk/example/lib#4 and tmsdk/example/lib!5';
            $result.Issues | Should -Be @('https://gitlab.com/tmsdk/example/lib/-/issues/4');
            $result.MergeRequests | Should -Be @('https://gitlab.com/tmsdk/example/lib/-/merge_requests/5');
        }

        It 'lower-cases the path' {
            (& $script:ScriptPath -Text 'TMSDK/Example/Lib#4').Issues | Should -Be @('https://gitlab.com/tmsdk/example/lib/-/issues/4');
        }
    }

    Context 'bare short references' {
        It 'finds #n and !n with the switch and a project' {
            $result = & $script:ScriptPath -Text 'do #12 and !34' -ProjectPath $script:Project -AllowBareRef;
            $result.Issues | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/12');
            $result.MergeRequests | Should -Be @('https://gitlab.com/tmsdk/example/app/-/merge_requests/34');
        }

        It 'ignores them without the switch' {
            $result = & $script:ScriptPath -Text 'do #12 and !34' -ProjectPath $script:Project;
            $result.Issues.Count | Should -Be 0;
            $result.MergeRequests.Count | Should -Be 0;
        }

        It 'ignores them without a project' {
            $result = & $script:ScriptPath -Text 'do #12 and !34' -AllowBareRef;
            $result.Issues.Count | Should -Be 0;
            $result.MergeRequests.Count | Should -Be 0;
        }

        It 'accepts a bracketed reference' {
            (& $script:ScriptPath -Text 'the bug (#12)' -ProjectPath $script:Project -AllowBareRef).Issues | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/12');
        }

        It 'ignores a reference glued to a word' {
            (& $script:ScriptPath -Text 'abc#12' -ProjectPath $script:Project -AllowBareRef).Issues.Count | Should -Be 0;
        }
    }

    Context 'robustness' {
        It 'returns empty lists for empty and null text' {
            (& $script:ScriptPath -Text '').Issues.Count | Should -Be 0;
            (& $script:ScriptPath -Text $null).MergeRequests.Count | Should -Be 0;
        }

        It 'skips over-long numbers' {
            $result = & $script:ScriptPath -Text 'tmsdk/example/app#99999999999 !99999999999 https://gitlab.com/tmsdk/example/app/-/merge_requests/99999999999 #4' -ProjectPath $script:Project -AllowBareRef;
            $result.Issues | Should -Be @('https://gitlab.com/tmsdk/example/app/-/issues/4');
            $result.MergeRequests.Count | Should -Be 0;
        }

        It 'removes duplicates across forms' {
            $text = 'https://gitlab.com/tmsdk/example/app/-/issues/5 tmsdk/example/app#5 #5';
            (& $script:ScriptPath -Text $text -ProjectPath $script:Project -AllowBareRef).Issues.Count | Should -Be 1;
        }
    }
}
