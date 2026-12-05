BeforeAll {
  Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force
  $script:Now = [DateTimeOffset]::Parse('2026-12-04T12:00:00Z')

  function script:New-Cfg([bool]$Approval = $false) {
    $c = Get-ApDefaultConfig
    $c.repos = @(@{ name = 'o/r' })
    $c.planning.require_approval = $Approval
    $c
  }
  # $Stories: @{ id; touch; priority; size; deps }. The files list is derived so every path validates.
  function script:Plan-Comment($Stories) {
    $y = "stories:`n"
    foreach ($s in $Stories) {
      $y += "  - id: $($s.id)`n    title: t $($s.id)`n    priority: $(if ($s.priority) { $s.priority } else { 'p1' })`n    size: $(if ($s.size) { $s.size } else { 's' })`n    touch:`n"
      foreach ($t in $s.touch) { $y += "      - $t`n" }
      if ($s.deps) { $y += "    depends_on: [$($s.deps -join ', ')]`n" }
    }
    @{ Body = "<!-- autopilot:plan -->`n``````yaml`n$y``````"; Author = 'bot'; CreatedAt = '2026-12-01T00:05:00Z'; NoteAttrs = @{} }
  }
  function script:Note([string]$Story, [hashtable]$Attrs, [string]$At = '2026-12-02T00:00:00Z') { @{ Body = '<!-- autopilot:note -->'; Author = 'bot'; CreatedAt = $At; NoteAttrs = (@{ story = $Story } + $Attrs) } }
  function script:Issue([int]$N, $Stories, [string[]]$Labels = @('agent', 'agent:planned'), [string]$Created = '2026-12-01T09:00:00Z', $Extra = @()) {
    @{ Number = $N; Labels = $Labels; CreatedAt = $Created; Comments = @((Plan-Comment $Stories)) + @($Extra) }
  }
  function script:Snap($Issues, $StoryPrs = @(), $PullRequests = @()) {
    @{
      Repo = 'o/r'; RegistryText = "features: []`n"; Issues = @($Issues); StoryPrs = @($StoryPrs); PullRequests = @($PullRequests)
      RepoFiles = [string[]]@('src/a.ts', 'src/b.ts', 'src/c.ts', 'src/billing/x.ts', 'src/billing/y.ts', 'docs/x.md')
    }
  }
  function script:Pr([int]$Issue, [string]$Id, [string]$State, [string[]]$Files = @()) {
    @{ Number = 100 + $Issue; Issue = $Issue; StoryId = $Id; State = $State; IsDraft = $false; HeadRef = "agent/issue-$Issue-$Id"; Files = $Files }
  }
  function script:Pick($Snaps, $Cfg = (New-Cfg)) { Select-ApRunnableStories -Config $Cfg -Snapshots @($Snaps) -Now $script:Now }
  function script:Ids($Items) { @($Items | ForEach-Object { "$(if ($_.Number) { $_.Number } else { $_.Issue })/$($_.StoryId)" }) }
}

Describe 'Get-ApInFlight' {
  It 'counts an open story PR, with the plan touch plus the PR files' {
    $snap = Snap @(Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })) @(Pr 1 's1' 'open' @('src/c.ts'))
    $f = @(Get-ApInFlight -Snapshot $snap)
    $f.Count | Should -Be 1
    $f[0].Why | Should -Be 'open-pr'
    $f[0].Issue | Should -Be 1
    $f[0].StoryId | Should -Be 's1'
    $f[0].Touch | Should -Be @('src/a.ts', 'src/c.ts')
  }
  It 'does not count a merged story PR' {
    $snap = Snap @(Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })) @(Pr 1 's1' 'merged' @('src/a.ts'))
    @(Get-ApInFlight -Snapshot $snap).Count | Should -Be 0
  }
  It 'adds widen= paths from the story notes' {
    $snap = Snap @(Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Extra @(Note 's1' @{ widen = 'src/b.ts, docs/x.md' })) @(Pr 1 's1' 'open')
    (@(Get-ApInFlight -Snapshot $snap))[0].Touch | Should -Be @('src/a.ts', 'src/b.ts', 'docs/x.md')
  }
  It 'treats every story without a merged PR on an agent:working issue as in flight (F17)' {
    $snap = Snap @(Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }, @{ id = 's2'; touch = @('src/b.ts') }, @{ id = 's3'; touch = @('src/c.ts') }) -Labels @('agent', 'agent:planned', 'agent:working')) @(Pr 1 's3' 'merged')
    $f = @(Get-ApInFlight -Snapshot $snap)
    $f.StoryId | Should -Be @('s1', 's2')
    $f.Why | Should -Be @('working', 'working')
  }
  It 'takes files from open agent/ PRs that the story list does not cover' {
    $pr = @{ Number = 5; HeadRef = 'agent/issue-9-s1'; Labels = @(); Comments = @(); Files = @(@{ Path = 'src/b.ts'; Additions = 1; Deletions = 0 }) }
    $other = @{ Number = 6; HeadRef = 'feature/x'; Labels = @(); Comments = @(); Files = @(@{ Path = 'src/c.ts'; Additions = 1; Deletions = 0 }) }
    $f = @(Get-ApInFlight -Snapshot (Snap @() @() @($pr, $other)))
    $f.Count | Should -Be 1
    $f[0].Issue | Should -Be 9
    $f[0].Touch | Should -Be @('src/b.ts')
  }
}

Describe 'Select-ApRunnableStories' {
  It 'accepts p0 before an older p1' {
    $old = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts'); priority = 'p1' }) -Created '2026-11-01T00:00:00Z'
    $new = Issue 2 @(@{ id = 's1'; touch = @('src/b.ts'); priority = 'p0' }) -Created '2026-12-01T00:00:00Z'
    $r = Pick (Snap @($old, $new))
    Ids $r.Runnable | Should -Be @('2/s1', '1/s1')
  }
  It 'orders equal priority by issue age, then story id' {
    $a = Issue 5 @(@{ id = 's2'; touch = @('src/a.ts') }, @{ id = 's1'; touch = @('src/b.ts') }) -Created '2026-12-02T00:00:00Z'
    $b = Issue 6 @(@{ id = 's1'; touch = @('src/c.ts') }) -Created '2026-12-01T00:00:00Z'
    Ids (Pick (Snap @($a, $b))).Runnable | Should -Be @('6/s1', '5/s1', '5/s2')
  }
  It 'builds the story item' {
    $r = Pick (Snap @(Issue 3 @(@{ id = 's1'; touch = @('src/a.ts'); priority = 'p2'; size = 'm' })))
    $i = $r.Runnable[0]
    $i.Repo | Should -Be 'o/r'
    $i.Number | Should -Be 3
    $i.Kind | Should -Be 'story'
    $i.StoryId | Should -Be 's1'
    $i.Priority | Should -Be 'p2'
    $i.Size | Should -Be 'm'
    $i.Jobs | Should -Be @('implement_story')
    $i.Model | Should -Be 'sonnet'
    $i.CreatedAt | Should -Be '2026-12-01T09:00:00Z'
  }
  It 'uses the escalation model for size l' {
    (Pick (Snap @(Issue 3 @(@{ id = 's1'; touch = @('src/a.ts'); size = 'l' })))).Runnable[0].Model | Should -Be 'opus'
  }
  It 'makes a story wait with reason lane when it overlaps an open story PR' {
    $snap = Snap @((Issue 1 @(@{ id = 's1'; touch = @('src/billing/x.ts') })), (Issue 2 @(@{ id = 's1'; touch = @('src/billing/**') }))) @(Pr 1 's1' 'open')
    $r = Pick $snap
    $r.Runnable.Count | Should -Be 0
    $r.Waiting.Count | Should -Be 1
    $r.Waiting[0].Reason | Should -Be 'lane'
    $r.Waiting[0].BlockedBy | Should -Be @('#1/s1')
  }
  It 'accepts the first of two overlapping candidates and makes the second wait' {
    $a = Issue 1 @(@{ id = 's1'; touch = @('src/billing/**') }) -Created '2026-12-01T00:00:00Z'
    $b = Issue 2 @(@{ id = 's1'; touch = @('src/billing/y.ts') }) -Created '2026-12-02T00:00:00Z'
    $r = Pick (Snap @($a, $b))
    Ids $r.Runnable | Should -Be @('1/s1')
    $r.Waiting[0].Reason | Should -Be 'lane'
    $r.Waiting[0].Issue | Should -Be 2
    $r.Waiting[0].BlockedBy | Should -Be @('#1/s1')
  }
  It 'does not let a story that waits on deps hold a lane' {
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/billing/x.ts'); priority = 'p0'; deps = @('s3') }, @{ id = 's2'; touch = @('src/billing/**') }, @{ id = 's3'; touch = @('src/c.ts'); priority = 'p2' })
    $r = Pick (Snap @($i))
    ($r.Waiting | Where-Object StoryId -eq 's1').Reason | Should -Be 'deps'
    Ids $r.Runnable | Should -Be @('1/s2', '1/s3')
  }
  It 'reports deps when a dependency has no merged PR, and releases it once merged' {
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }, @{ id = 's2'; touch = @('src/b.ts'); deps = @('s1') })
    $r = Pick (Snap @($i))
    ($r.Waiting | Where-Object StoryId -eq 's2').Reason | Should -Be 'deps'
    ($r.Waiting | Where-Object StoryId -eq 's2').BlockedBy | Should -Be @('#1/s1')
    $r2 = Pick (Snap @($i) @(Pr 1 's1' 'open'))
    ($r2.Waiting | Where-Object StoryId -eq 's2').Reason | Should -Be 'deps'
    $r3 = Pick (Snap @($i) @(Pr 1 's1' 'merged' @('src/a.ts')))
    Ids $r3.Runnable | Should -Be @('1/s2')
  }
  It 'waits for approval when require_approval is on and plan-ok is missing' {
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })
    $r = Pick (Snap @($i)) (New-Cfg $true)
    $r.Runnable.Count | Should -Be 0
    $r.Waiting[0].Reason | Should -Be 'approval'
    $ok = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Labels @('agent', 'agent:planned', 'plan-ok')
    $ok.PlanOkAt = '2026-12-01T08:00:00Z'   # added after the plan (2026-12-01T00:05:00Z)
    Ids (Pick (Snap @($ok)) (New-Cfg $true)).Runnable | Should -Be @('1/s1')
  }
  It 'I1: a plan posted after plan-ok is not approved' {
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Labels @('agent', 'agent:planned', 'plan-ok')
    $i.PlanOkAt = '2026-12-01T00:00:00Z'    # before the plan (2026-12-01T00:05:00Z)
    $r = Pick (Snap @($i)) (New-Cfg $true)
    $r.Runnable.Count | Should -Be 0
    $r.Waiting[0].Reason | Should -Be 'approval'
  }
  It 'I1: a plan-ok label with no known time is not approval' {
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Labels @('agent', 'agent:planned', 'plan-ok')
    (Pick (Snap @($i)) (New-Cfg $true)).Waiting[0].Reason | Should -Be 'approval'
  }
  It 'I1: a newer plan comment from another login is ignored; the approved plan still runs' {
    $foreign = Plan-Comment @(@{ id = 'evil'; touch = @('src/b.ts') })
    $foreign.Author = 'mallory'; $foreign.CreatedAt = '2026-12-02T00:00:00Z'; $foreign.Untrusted = $true
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Labels @('agent', 'agent:planned', 'plan-ok') -Extra @($foreign)
    $i.PlanOkAt = '2026-12-01T08:00:00Z'
    Ids (Pick (Snap @($i)) (New-Cfg $true)).Runnable | Should -Be @('1/s1')
  }
  It 'does not need plan-ok when require_approval is off' {
    Ids (Pick (Snap @(Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })))).Runnable | Should -Be @('1/s1')
  }
  It 'escalates the model after one failed note and stops after two' {
    $one = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Extra @(Note 's1' @{ result = 'failed' })
    (Pick (Snap @($one))).Runnable[0].Model | Should -Be 'opus'
    $two = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Extra @((Note 's1' @{ result = 'failed' }), (Note 's1' @{ result = 'failed' }))
    $r = Pick (Snap @($two))
    $r.Runnable.Count | Should -Be 0
    $r.Waiting[0].Reason | Should -Be 'failed-twice'
  }
  Context 'failed-twice and human comments' {
    BeforeAll {
      function script:Failed2([object[]]$Extra) {
        Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Extra (@((Note 's1' @{ result = 'failed' } '2026-12-02T00:00:00Z'), (Note 's1' @{ result = 'failed' } '2026-12-03T00:00:00Z')) + $Extra)
      }
      function script:Human([string]$At, [string]$Body = 'please retry') { @{ Body = $Body; Author = 'dev'; CreatedAt = $At; NoteAttrs = @{} } }
    }
    It 'retries on the escalation model after a human comment, then stops again after a third failure' {
      $r = Pick (Snap @(Failed2 @(Human '2026-12-04T00:00:00Z')))
      Ids $r.Runnable | Should -Be @('1/s1')
      $r.Runnable[0].Model | Should -Be 'opus'
      $r3 = Pick (Snap @(Failed2 @((Human '2026-12-04T00:00:00Z'), (Note 's1' @{ result = 'failed' } '2026-12-05T00:00:00Z'))))
      $r3.Runnable.Count | Should -Be 0
      $r3.Waiting[0].Reason | Should -Be 'failed-twice'
    }
    It 'stays stopped when only agent plan, summary or note comments follow the failures' {
      $agent = @(
        @{ Body = "<!-- autopilot:summary -->`nx"; Author = 'bot'; CreatedAt = '2026-12-04T00:00:00Z'; NoteAttrs = @{} }
        @{ Body = '<!-- autopilot:note plan=invalid -->'; Author = 'bot'; CreatedAt = '2026-12-04T01:00:00Z'; NoteAttrs = @{ plan = 'invalid' } }
        (Plan-Comment @(@{ id = 's1'; touch = @('src/a.ts') }) | ForEach-Object { $_.CreatedAt = '2026-12-04T02:00:00Z'; $_ })
      )
      $r = Pick (Snap @(Failed2 $agent))
      $r.Runnable.Count | Should -Be 0
      $r.Waiting[0].Reason | Should -Be 'failed-twice'
    }
    It 'ignores a human comment that came before the failures' {
      (Pick (Snap @(Failed2 @(Human '2026-12-01T12:00:00Z')))).Waiting[0].Reason | Should -Be 'failed-twice'
    }
    It 'compares instants, not strings, across time zones' {
      # 2026-12-03T05:00+10:00 is 2026-12-02T19:00Z: before the second failure (12-03T00:00Z) although it sorts after as text
      (Pick (Snap @(Failed2 @(Human '2026-12-03T05:00:00+10:00')))).Waiting[0].Reason | Should -Be 'failed-twice'
    }
  }
  It 'counts only failed notes about that story' {
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }, @{ id = 's2'; touch = @('src/b.ts') }) -Extra @((Note 's1' @{ result = 'failed' }), (Note 's2' @{ result = 'done' }))
    $r = Pick (Snap @($i))
    ($r.Runnable | Where-Object StoryId -eq 's1').Model | Should -Be 'opus'
    ($r.Runnable | Where-Object StoryId -eq 's2').Model | Should -Be 'sonnet'
  }
  It 'treats a widen= note on an open story as extending the in-flight touch set' {
    $inflight = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }) -Extra @(Note 's1' @{ widen = 'src/billing/x.ts' })
    $cand = Issue 2 @(@{ id = 's1'; touch = @('src/billing/x.ts') })
    $r = Pick (Snap @($inflight, $cand) @(Pr 1 's1' 'open'))
    $r.Runnable.Count | Should -Be 0
    $r.Waiting[0].Reason | Should -Be 'lane'
    # without the note the candidate would run
    $plain = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })
    Ids (Pick (Snap @($plain, $cand) @(Pr 1 's1' 'open'))).Runnable | Should -Be @('2/s1')
  }
  It 'blocks a candidate on the actual files of an open agent/ PR with no story entry' {
    $pr = @{ Number = 5; HeadRef = 'agent/issue-9-s1'; Labels = @(); Comments = @(); Files = @(@{ Path = 'src/c.ts'; Additions = 1; Deletions = 0 }) }
    $r = Pick (Snap @(Issue 2 @(@{ id = 's1'; touch = @('src/c.ts') })) @() @($pr))
    $r.Waiting[0].Reason | Should -Be 'lane'
  }
  It 'finds an open story PR by its body line when the line and its same-repo head ref agree' {
    $pr = @{ Number = 5; HeadRef = 'agent/issue-9-s1'; IsCrossRepository = $false; Body = "Part of #9`nAutopilot-Story: #9/s1`n"; Labels = @(); Comments = @(); Files = @(@{ Path = 'src/c.ts'; Additions = 1; Deletions = 0 }) }
    $f = @(Get-ApInFlight -Snapshot (Snap @() @() @($pr)))
    $f.Count | Should -Be 1
    $f[0].Issue | Should -Be 9
    $f[0].StoryId | Should -Be 's1'
    (Pick (Snap @(Issue 2 @(@{ id = 's1'; touch = @('src/c.ts') })) @() @($pr))).Waiting[0].Reason | Should -Be 'lane'
  }
  It 'ignores a story line on a PR whose head is not that story''s branch: <Why>' -ForEach @(
    @{ Why = 'a custom same-repo branch'; Head = 'someone/custom-branch'; Fork = $false }
    @{ Why = 'a fork on a non-agent branch'; Head = 'agent-issue-9-s1'; Fork = $true }
    @{ Why = 'a fork on the exact story branch name'; Head = 'agent/issue-9-s1'; Fork = $true }
  ) {
    $pr = @{ Number = 5; HeadRef = $Head; IsCrossRepository = $Fork; Body = "Autopilot-Story: #9/s1"; Labels = @(); Comments = @(); Files = @(@{ Path = 'src/c.ts'; Additions = 1; Deletions = 0 }) }
    @(Get-ApInFlight -Snapshot (Snap @() @() @($pr))).Count | Should -Be 0
    (Pick (Snap @(Issue 2 @(@{ id = 's1'; touch = @('src/c.ts') })) @() @($pr))).Runnable.Count | Should -Be 1
  }
  It 'honours a custom branch_prefix from the repo config' {
    $pr = @{ Number = 5; HeadRef = 'bot/issue-9-s1'; Labels = @(); Comments = @(); Files = @(@{ Path = 'src/c.ts'; Additions = 1; Deletions = 0 }) }
    @(Get-ApInFlight -Snapshot (Snap @() @() @($pr))).Count | Should -Be 0
    $f = @(Get-ApInFlight -Snapshot (Snap @() @() @($pr)) -BranchPrefix 'bot/')
    $f.Count | Should -Be 1
    $f[0].Issue | Should -Be 9
    $cfg = New-Cfg; $cfg.jobs.issues_to_prs.branch_prefix = 'bot/'
    $cand = Issue 2 @(@{ id = 's1'; touch = @('src/c.ts') })
    (Pick (Snap @($cand) @() @($pr)) $cfg).Waiting[0].Reason | Should -Be 'lane'
    (Pick (Snap @($cand) @() @($pr))).Runnable.Count | Should -Be 1
  }
  It 'makes no story of an agent:working issue runnable, and holds its touch set (F17)' {
    $w = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }, @{ id = 's2'; touch = @('src/b.ts') }) -Labels @('agent', 'agent:planned', 'agent:working')
    $other = Issue 2 @(@{ id = 's1'; touch = @('src/b.ts') }, @{ id = 's2'; touch = @('src/c.ts') })
    $r = Pick (Snap @($w, $other))
    Ids $r.Runnable | Should -Be @('2/s2')
    $r.Waiting.Count | Should -Be 1
    $r.Waiting[0].Issue | Should -Be 2
    $r.Waiting[0].BlockedBy | Should -Be @('#1/s2')
  }
  It 'skips invalid plans, issues without agent:planned, and stories with an open or merged PR' {
    $bad = Issue 1 @(@{ id = 's1'; touch = @('src/missing/none.ts') })
    $unlabeled = Issue 2 @(@{ id = 's1'; touch = @('src/a.ts') }) -Labels @('agent')
    $withPr = Issue 3 @(@{ id = 's1'; touch = @('src/b.ts') }, @{ id = 's2'; touch = @('src/c.ts') })
    $r = Pick (Snap @($bad, $unlabeled, $withPr) @(Pr 3 's1' 'merged' @('docs/x.md')))
    Ids $r.Runnable | Should -Be @('3/s2')
  }
  It 'retries a story whose earlier PR was closed' {
    $i = Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })
    Ids (Pick (Snap @($i) @(Pr 1 's1' 'closed'))).Runnable | Should -Be @('1/s1')
  }
  It 'keeps repos apart: the same path in two repos does not conflict' {
    $cfg = New-Cfg; $cfg.repos = @(@{ name = 'o/r' }, @{ name = 'o/s' })
    $s1 = Snap @(Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') }))
    $s2 = Snap @(Issue 1 @(@{ id = 's1'; touch = @('src/a.ts') })); $s2.Repo = 'o/s'
    $r = Pick @($s1, $s2) $cfg
    $r.Runnable.Count | Should -Be 2
  }
  It 'returns empty lists for no snapshots' {
    $r = Pick @()
    $r.Runnable.Count | Should -Be 0
    $r.Waiting.Count | Should -Be 0
  }

  Context 'Review Focus 7: nothing selected in one snapshot overlaps another selected story or anything in flight' {
    BeforeAll {
      $script:Snap20 = Get-Content -Raw "$PSScriptRoot/fixtures/lanes/twenty.json" | ConvertFrom-Json -AsHashtable -Depth 100
      $script:Snap20.RepoFiles = [string[]]$script:Snap20.RepoFiles
      $script:Res = Select-ApRunnableStories -Config (New-Cfg) -Snapshots @($script:Snap20) -Now $script:Now
      $script:Touch = @{}
      foreach ($iss in $script:Snap20.Issues) {
        foreach ($s in (Get-ApPlanFromComments -Comments @($iss.Comments)).Stories) { $script:Touch["$($iss.Number)/$($s.Id)"] = $s.Touch }
      }
      $script:Flight = @(Get-ApInFlight -Snapshot $script:Snap20)
    }
    It 'fixture really has 20 valid stories, some in flight, some runnable, some waiting' {
      $script:Touch.Count | Should -Be 20
      $script:Flight.Count | Should -BeGreaterThan 1
      $script:Res.Runnable.Count | Should -BeGreaterThan 2
      $script:Res.Waiting.Count | Should -BeGreaterThan 2
      ($script:Res.Runnable.Count + $script:Res.Waiting.Count + 1) | Should -Be 20   # one story has an open PR
    }
    It 'has no overlapping pair in Runnable' {
      $run = @($script:Res.Runnable)
      $bad = @()
      for ($i = 0; $i -lt $run.Count; $i++) {
        for ($j = $i + 1; $j -lt $run.Count; $j++) {
          foreach ($a in $script:Touch["$($run[$i].Number)/$($run[$i].StoryId)"]) {
            foreach ($b in $script:Touch["$($run[$j].Number)/$($run[$j].StoryId)"]) {
              if (Test-ApPathOverlap $a $b) { $bad += "$a x $b" }
            }
          }
        }
      }
      $bad | Should -BeNullOrEmpty
    }
    It 'has no Runnable story overlapping the in-flight set' {
      $bad = @()
      foreach ($r in $script:Res.Runnable) {
        foreach ($a in $script:Touch["$($r.Number)/$($r.StoryId)"]) {
          foreach ($f in $script:Flight) { foreach ($b in $f.Touch) { if (Test-ApPathOverlap $a $b) { $bad += "$a x $b" } } }
        }
      }
      $bad | Should -BeNullOrEmpty
    }
  }
}
