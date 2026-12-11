BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Measure-SessionTime.ps1';
    $script:IssueA = 'https://gitlab.com/tmsdk/example/app/-/issues/1';
    $script:IssueB = 'https://gitlab.com/tmsdk/example/app/-/issues/2';
    $script:Base = [datetime]::new(2026, 11, 29, 9, 0, 0, [DateTimeKind]::Utc);

    function script:At
    {
        param([double] $Seconds)
        return $script:Base.AddSeconds($Seconds).ToString('yyyy-MM-ddTHH:mm:ss.fffZ');
    }

    function script:Prompt
    {
        param([double] $Seconds)
        return @{ type = 'user'; timestamp = (At $Seconds); origin = @{ kind = 'human' }; message = @{ role = 'user'; content = 'go' } };
    }

    function script:Reply
    {
        param([double] $Seconds, [string] $Stop = 'end_turn')
        return @{ type = 'assistant'; timestamp = (At $Seconds); message = @{ role = 'assistant'; stop_reason = $Stop; content = @() } };
    }

    function script:New-Transcript
    {
        param([object[]] $Entries, [string[]] $RawLines = @())
        $path = Join-Path $TestDrive 'transcript.jsonl';
        $lines = @($Entries | ForEach-Object { $_ | ConvertTo-Json -Depth 8 -Compress }) + $RawLines;
        Set-Content -LiteralPath $path -Value $lines;
        return $path;
    }

    function script:New-Assignment
    {
        param([double] $From, $Primary = $script:IssueA, [string[]] $Secondary = @())
        return @{ from = (At $From); primary = $Primary; secondary = $Secondary };
    }

    function script:New-Store
    {
        param([object[]] $Assignments)
        $path = Join-Path $TestDrive 'store.json';
        @{ schemaVersion = 1; sessionId = 'sess-1'; assignments = @($Assignments) } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path;
        return $path;
    }

    function script:Measure-Time
    {
        param([object[]] $Entries, [object[]] $Assignments = @((New-Assignment 0)), [string[]] $RawLines = @(), [double] $Threshold = 5)
        $transcript = New-Transcript -Entries $Entries -RawLines $RawLines;
        $store = New-Store -Assignments $Assignments;
        return & $script:ScriptPath -TranscriptPath $transcript -StorePath $store -IdleThresholdMinutes $Threshold;
    }
}

Describe 'Measure-SessionTime' {
    Context 'categories' {
        It 'measures one prompt and one end_turn' {
            $r = Measure-Time @((prompt 0), (Reply 60));
            $r.sessionId | Should -Be 'sess-1';
            $r.startedAt | Should -Be (At 0);
            $r.idleThresholdMinutes | Should -Be 5;
            $r.issues.Count | Should -Be 1;
            $r.issues[0].url | Should -Be $script:IssueA;
            $r.issues[0].workingSeconds | Should -Be 60;
            $r.issues[0].reviewingSeconds | Should -Be 0;
            $r.issues[0].idleSeconds | Should -Be 0;
            $r.untrackedSeconds | Should -Be 0;
        }

        It 'counts the last of several end_turn entries' {
            $r = Measure-Time @((prompt 0), (Reply 30), (Reply 50 'tool_use'), (Reply 90), (prompt 120));
            $r.issues[0].workingSeconds | Should -Be 90;
            $r.issues[0].reviewingSeconds | Should -Be 30;
        }

        It 'treats a gap exactly at the threshold as reviewing' {
            $r = Measure-Time @((prompt 0), (Reply 10), (prompt 310), (Reply 320));
            $r.issues[0].reviewingSeconds | Should -Be 300;
            $r.issues[0].idleSeconds | Should -Be 0;
        }

        It 'treats a gap one second over the threshold as idle in full' {
            $r = Measure-Time @((prompt 0), (Reply 10), (prompt 311), (Reply 320));
            $r.issues[0].reviewingSeconds | Should -Be 0;
            $r.issues[0].idleSeconds | Should -Be 301;
        }

        It 'honours a custom threshold' {
            $r = Measure-Time @((prompt 0), (Reply 10), (prompt 80), (Reply 90)) -Threshold 1;
            $r.idleThresholdMinutes | Should -Be 1;
            $r.issues[0].idleSeconds | Should -Be 70;
        }

        It 'ends an interrupted turn at the last timestamped entry before the next prompt' {
            $r = Measure-Time @((prompt 0), (Reply 20 'tool_use'), (Reply 45 'tool_use'), (prompt 100), (Reply 110));
            $r.issues[0].workingSeconds | Should -Be 55;
            $r.issues[0].reviewingSeconds | Should -Be 55;
        }

        It 'ends a final turn without end_turn at its last timestamped entry' {
            $r = Measure-Time @((prompt 0), (Reply 25 'tool_use'), (Reply 70 'tool_use'));
            $r.issues[0].workingSeconds | Should -Be 70;
        }

        It 'does not count the trailing gap' {
            $r = Measure-Time @((prompt 0), (Reply 30), @{ type = 'system'; timestamp = (At 5000) });
            $r.issues[0].workingSeconds | Should -Be 30;
            $r.issues[0].reviewingSeconds | Should -Be 0;
            $r.issues[0].idleSeconds | Should -Be 0;
        }

        It 'counts a turn that ends before the next prompt through background work' {
            $r = Measure-Time @((prompt 0), (Reply 20), @{ type = 'user'; timestamp = (At 40); origin = @{ kind = 'task-notification' } }, (Reply 200), (prompt 230));
            $r.issues[0].workingSeconds | Should -Be 200;
            $r.issues[0].reviewingSeconds | Should -Be 30;
        }
    }

    Context 'what is a prompt' {
        It 'ignores tool results, isMeta, task-notification and origin-less user entries' {
            $notPrompts = @(
                @{ type = 'user'; timestamp = (At 10); message = @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 'x' }) } },
                @{ type = 'user'; timestamp = (At 20); origin = @{ kind = 'human' }; isMeta = $true },
                @{ type = 'user'; timestamp = (At 30); origin = @{ kind = 'task-notification' } },
                @{ type = 'user'; timestamp = (At 40); message = @{ role = 'user'; content = 'hi' } }
            );
            $r = Measure-Time (@((prompt 0)) + $notPrompts + @((Reply 100)));
            $r.issues[0].workingSeconds | Should -Be 100;
            $r.issues[0].reviewingSeconds | Should -Be 0;
        }

        It 'skips entries without timestamp and malformed lines' {
            $r = Measure-Time @((prompt 0), @{ type = 'user'; origin = @{ kind = 'human' } }, (Reply 60)) -RawLines @('{not json', '', 'null');
            $r.issues[0].workingSeconds | Should -Be 60;
        }

        It 'reports no start and no time for a transcript without prompts' {
            $r = Measure-Time @((Reply 60));
            $r.startedAt | Should -BeNullOrEmpty;
            $r.issues[0].workingSeconds | Should -Be 0;
            $r.untrackedSeconds | Should -Be 0;
        }
    }

    Context 'attribution' {
        It 'credits a turn whole to an assignment whose from is a moment after the prompt' {
            $r = Measure-Time @((prompt 0), (Reply 60)) @((New-Assignment 2));
            $r.issues[0].workingSeconds | Should -Be 60;
            $r.untrackedSeconds | Should -Be 0;
        }

        It 'credits the whole turn and its following gap to an assignment made mid-turn' {
            $r = Measure-Time @((prompt 0), (Reply 60), (prompt 100), (Reply 130)) @((New-Assignment 0 $script:IssueA), (New-Assignment 30 $script:IssueB));
            $r.issues.Count | Should -Be 2;
            $r.issues[0].url | Should -Be $script:IssueA;
            $r.issues[0].workingSeconds | Should -Be 0;
            $r.issues[1].url | Should -Be $script:IssueB;
            $r.issues[1].workingSeconds | Should -Be 90;
            $r.issues[1].reviewingSeconds | Should -Be 40;
        }

        It 'credits a turn ending exactly at an assignment from to that assignment' {
            $r = Measure-Time @((prompt 0), (Reply 60)) @((New-Assignment 0 $script:IssueA), (New-Assignment 60 $script:IssueB));
            $r.issues[0].workingSeconds | Should -Be 0;
            $r.issues[1].workingSeconds | Should -Be 60;
        }

        It 'credits every turn to an assignment at the session start' {
            $r = Measure-Time @((prompt 0), (Reply 10), (prompt 20), (Reply 50)) @((New-Assignment 0));
            $r.issues[0].workingSeconds | Should -Be 40;
            $r.issues[0].reviewingSeconds | Should -Be 10;
            $r.untrackedSeconds | Should -Be 0;
        }

        It 'puts a turn ending before the first from, with its gap, in untracked' {
            $r = Measure-Time @((prompt 0), (Reply 10), (prompt 20), (Reply 50)) @((New-Assignment 15));
            $r.untrackedSeconds | Should -Be 20;
            $r.issues[0].workingSeconds | Should -Be 30;
        }

        It 'puts primary null in untracked' {
            $r = Measure-Time @((prompt 0), (Reply 10), (prompt 20), (Reply 50)) @((New-Assignment 0), (New-Assignment 15 $null));
            $r.issues.Count | Should -Be 1;
            $r.issues[0].workingSeconds | Should -Be 10;
            $r.issues[0].reviewingSeconds | Should -Be 10;
            $r.untrackedSeconds | Should -Be 30;
        }

        It 'lists issues in first-seen order and merges repeats' {
            $r = Measure-Time @((prompt 0), (Reply 10), (prompt 20), (Reply 30), (prompt 40), (Reply 70)) @((New-Assignment 0 $script:IssueB), (New-Assignment 15 $script:IssueA), (New-Assignment 35 $script:IssueB));
            @($r.issues.url) | Should -Be @($script:IssueB, $script:IssueA);
            $r.issues[0].workingSeconds | Should -Be 40;
            $r.issues[1].workingSeconds | Should -Be 10;
        }
    }

    Context 'guards' {
        It 'throws when the transcript is missing' {
            $store = New-Store @((New-Assignment 0));
            { & $script:ScriptPath -TranscriptPath (Join-Path $TestDrive 'nope.jsonl') -StorePath $store } | Should -Throw '*Transcript not found*';
        }

        It 'throws when the store is missing' {
            $transcript = New-Transcript @((prompt 0));
            { & $script:ScriptPath -TranscriptPath $transcript -StorePath (Join-Path $TestDrive 'nope.json') } | Should -Throw '*Store not found*';
        }

        It 'throws when assignments is empty' {
            $transcript = New-Transcript @((prompt 0));
            $store = New-Store @();
            { & $script:ScriptPath -TranscriptPath $transcript -StorePath $store } | Should -Throw '*no assignment*';
        }
    }

    Context 'discovered assignment' {
        It 'credits every turn to the discovered issue when the store has no assignment' {
            $transcript = New-Transcript -Entries @((prompt 0), (Reply 60), (prompt 120), (Reply 180));
            $store = New-Store -Assignments @();
            @{ schemaVersion = 1; assignment = @{ from = (At -30); primary = $script:IssueB; source = 'transcript' } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path (Split-Path $store) 'store.discovery.json');
            $r = & $script:ScriptPath -TranscriptPath $transcript -StorePath $store;
            $r.issues.Count | Should -Be 1;
            $r.issues[0].url | Should -Be $script:IssueB;
            $r.issues[0].workingSeconds | Should -Be 120;
            $r.untrackedSeconds | Should -Be 0;
        }

        It 'prefers the store assignment over the discovered one' {
            $transcript = New-Transcript -Entries @((prompt 0), (Reply 60));
            $store = New-Store -Assignments @((New-Assignment 0));
            @{ schemaVersion = 1; assignment = @{ from = (At 0); primary = $script:IssueB; source = 'transcript' } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path (Split-Path $store) 'store.discovery.json');
            $r = & $script:ScriptPath -TranscriptPath $transcript -StorePath $store;
            $r.issues[0].url | Should -Be $script:IssueA;
        }
    }
}
