# autopilot Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A one-line, guided PowerShell installer plus a YAML config that turns an always-on Windows 11 PC into a single Claude Code agent (run by a Cloudroom loop). At scheduled times the agent snapshots a queue of GitHub PRs and issues and works through it.

**Architecture:** A PowerShell 7 module (`Autopilot`) does the deterministic work: config, schedule → cron, queue building, briefs, labels, loop management, and apply/doctor/test. A Windows PowerShell 5.1 bootstrap (`install.ps1`) handles the admin phase and hands off to the module. Claude Code only does the actual repo work. The Cloudroom loop starts a "run lead" that calls `autopilot queue` and hands each item to a worker sub-agent with a brief file. All external commands go through one wrapper, so the pure logic is unit-tested with Pester on the Mac. Everything Cloudroom-specific is gated on the spike (Task 0).

**Tech Stack:**
- PowerShell 7.4+ (module).
- Windows PowerShell 5.1 (`install.ps1` only).
- Pester 5.5+.
- `powershell-yaml`.
- PSScriptAnalyzer (5.1 compatibility lint).
- External CLIs: `gh`, `git`, `room-cli` (Cloudroom), `claude` (Claude Code), `winget`.

**Spec:** `docs/superpowers/specs/2026-12-03-autopilot-design.md`. Read it before any task. This plan only records the decisions the spec leaves open.

## Global Constraints

- `install.ps1` must parse and run on **Windows PowerShell 5.1**. Everything else carries `#Requires -Version 7.4`.
- Data dir: `%USERPROFILE%\.autopilot\`. Toolkit dir: `%LOCALAPPDATA%\autopilot\`. Both can be overridden by the env vars `AUTOPILOT_HOME` / `AUTOPILOT_TOOLKIT` (tests use these; on the Mac they default to `$HOME/.autopilot`).
- Labels (exact names): `agent` (default for `issues_to_prs.label`), `agent:working`, `agent:done`, `agent:failed`, `agent:reviewed`, plus `pr_scope.label` when non-empty.
- Markers (exact strings):
  - Handoff note: comment starting `<!-- autopilot:note -->`.
  - Agent review: review body starting `<!-- autopilot:review -->`.
  - Agent commits: message trailer `Autopilot-Run: <run-id>`.
  - Run summary comments: start `<!-- autopilot:summary -->`.
  - These are **plan decisions**, needed because the agent uses the owner's account. The "human push" and "agent review" rules depend on them.
- The log issue title is exactly `autopilot log`. The loop name is exactly `autopilot`. The GitHub ruleset name is `autopilot: protect main`.
- Job priority order (constant `$ApJobOrder`): `merge, fix_ci, fix_review_comments, update_from_main, review_prs, issues_to_prs`.
- The agent never pushes to `main`, never force-pushes, and never merges unless `merge.allowed: true`.
- `schedule.every` ≥ 15m. Human-push quiet window = 10 minutes. The lock is stale after `run.max_duration` + 30 minutes.
- Secret patterns (redaction and detection): `ghp_[A-Za-z0-9]{20,}`, `gho_[A-Za-z0-9]{20,}`, `ghs_[A-Za-z0-9]{20,}`, `github_pat_[A-Za-z0-9_]{20,}`, `sk-ant-[A-Za-z0-9_-]{20,}`, `Bearer\s+[A-Za-z0-9._-]{20,}`. Replacement text: `[REDACTED]`.
- No secret is ever written to config, state, generated files, briefs or logs.
- Exported functions use the `Ap` noun prefix (`Verb-ApNoun`).
- Test command for a file: `pwsh -NoProfile -Command "Invoke-Pester ./tests/<file>.Tests.ps1 -Output Detailed"`. Whole suite: `pwsh -NoProfile -Command "Invoke-Pester ./tests -Output Detailed"`.

## Review Focus

1. **`gh` fails mid-queue** (signed out, network down, rate limit). Expected: `autopilot queue` exits **2** with the error on stderr and **no JSON on stdout**. It must never print an empty queue that looks like "nothing to do". *Test in Task 5 and Task 7.*
2. **YAML quirks in a hand-edited config.** Unquoted Windows paths (`workspace: C:\agent\repos`) and unquoted times (`at: [07:00]`, which YAML 1.1 may read as a number). Expected: the path loads unchanged, and a time is either accepted as `"07:00"` or rejected with a message naming `schedule.at`. *Test in Task 3.*
3. **PRs from forks** (`isCrossRepository`). The agent can't push to them. Expected: such PRs only ever get `review_prs` (and never `merge`). *Test in Task 6.*
4. **Timezone edges.** A run at 23:30 PC time can fall on a different date in `schedule.timezone`. Expected: pause dates and "today" are evaluated in `schedule.timezone`. *Test in Task 4.*
5. **Re-running `apply` with nothing changed, and labels that differ only in case** (`Agent` vs `agent`; GitHub label names are case-insensitive). Expected: an empty change plan, no confirmation prompt, zero write calls, and an existing label updated rather than duplicated. *Test in Task 11 and Task 14.*

---

### Task 0: Spike on the Windows PC (manual, owner-run; gates Tasks 12, 13, 16, 17)

**Files:**
- Create: `docs/spike-results.md`
- Modify: `docs/superpowers/specs/2026-12-03-autopilot-design.md` (the "Unverified" list becomes facts)

No code. On the PC, signed in as a standard test user, with Cloudroom, Claude Code and `gh` installed by hand. Answer each question with the **exact command and its output**.

- [ ] **Step 1: Document the `room-cli` loop commands (spec item 1).**
  1. Run `room-cli --help`, `room-cli loop --help`, `room-cli loop create --help`, and the help for `list`/`update`/`delete` if they exist.
  2. Record:
     - the flags for name, project, harness, cron, timezone and prompt;
     - whether output can be JSON;
     - how loops are identified (by id or name);
     - whether a run's status or history can be read.
- [ ] **Step 2: Installer (item 2).** Find the Windows asset name on the Cloudroom GitHub releases page and its silent-install switch. Record the stable "latest" download URL pattern.
- [ ] **Step 3: Loop behaviour (items 3, 4, 8).** Create a loop on a project folder containing **two** clones, every 15 minutes. Prompt: "Append the current time and `Get-Location` to `C:\spike\loop.txt`, then run `Start-Sleep 1200`." Over the next hour, record:
  - whether runs happen with the app **closed** (item 3);
  - whether a run starts while the previous one sleeps (item 4);
  - whether both clones are reachable (item 8).
- [ ] **Step 4: Permissions and deny rules (items 5, 7).** Add `"permissions": {"deny": ["Bash(echo forbidden:*)"]}` to `~/.claude/settings.json`. Run a loop with the prompt "Run `whoami`, then run `echo forbidden`." Record whether it ran without approval prompts (item 5), and whether `echo forbidden` was blocked (item 7). Also note the exact deny-rule syntax that works for `git push --force`, `git push origin main` and `gh pr merge`.
- [ ] **Step 5: Claude sign-in and sub-agents (item 6, plus two new ones).**
  1. Record `claude --version`, the help for auth/sign-in, and a command that reports "signed in" without opening a browser.
  2. **New item 9:** in a loop run, ask Claude Code to start a sub-agent (Task tool) that writes a file. Record whether that works.
  3. **New item 10:** record any limit on how long a loop run may last.
- [ ] **Step 6: Startup and exclusions.** Record how to make Cloudroom start at sign-in (a Startup folder shortcut or an app setting), and whether loops support skipping specific dates.
- [ ] **Step 7: Write it up.** Fill in `docs/spike-results.md` with one section per item: the command, the output, and the conclusion. Copy the conclusions into the spec's Constraints section, adding items 9–10. If items 1 or 9 fail, stop and bring the result back to the owner before Task 13.
- [ ] **Step 8: Commit.**

```bash
git add docs/
git commit -m "docs: spike results for Cloudroom, Claude Code and loops"
```

---

### Task 1: Scaffold, module loader, external-command wrapper, paths

**Files:**
- Create: `Autopilot.psd1`, `Autopilot.psm1`, `autopilot.ps1`, `lib/exec.ps1`, `lib/paths.ps1`, `tests/exec.Tests.ps1`, `tests/paths.Tests.ps1`, `README.md`, `.gitignore`, `tools/dev-setup.ps1`

**Interfaces:**
- Produces:
  - `Invoke-ApExternal -Name <string> -Arguments <string[]> [-InputText <string>] [-WorkingDirectory <string>]` → `[pscustomobject]@{ ExitCode:int; StdOut:string; StdErr:string }`. Never throws on a non-zero exit.
  - `Invoke-ApExternalJson` (same parameters) → the parsed JSON. **Throws** `ApExternalError` (message: name, args, exit code, redacted stderr) when the exit code ≠ 0.
  - `Get-ApPaths` → `@{ Home; Config; State; Generated; Runs; Logs; Lock; Toolkit }`.
  - `Invoke-ApCli -Command <string> -Arguments <string[]>` → `[int]` exit code. `autopilot.ps1` calls it and does `exit` with the result.

- [ ] **Step 1: Dev setup.** `tools/dev-setup.ps1` installs, for the current user: Pester ≥ 5.5, powershell-yaml, and PSScriptAnalyzer. Run it with `pwsh tools/dev-setup.ps1`.
- [ ] **Step 2: Write the failing tests.**

```powershell
# tests/exec.Tests.ps1
BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }
Describe 'Invoke-ApExternal' {
  It 'returns exit code and stdout without throwing' {
    $r = Invoke-ApExternal -Name 'pwsh' -Arguments @('-NoProfile','-Command','Write-Output hi; exit 3')
    $r.ExitCode | Should -Be 3
    $r.StdOut.Trim() | Should -Be 'hi'
  }
}
Describe 'Invoke-ApExternalJson' {
  It 'throws on non-zero exit with redacted stderr' {
    { Invoke-ApExternalJson -Name 'pwsh' -Arguments @('-NoProfile','-Command','[Console]::Error.WriteLine("bad ghp_abcdefghijklmnopqrstuvwxyz1234"); exit 1') } |
      Should -Throw -ExpectedMessage '*[REDACTED]*'
  }
}
# tests/paths.Tests.ps1
Describe 'Get-ApPaths' {
  It 'honours AUTOPILOT_HOME' {
    $env:AUTOPILOT_HOME = 'TestDrive:/ap'
    (Get-ApPaths).Config | Should -Be (Join-Path 'TestDrive:/ap' 'config.yaml')
    (Get-ApPaths).Lock   | Should -Be (Join-Path 'TestDrive:/ap' 'run.lock')
  }
}
```

- [ ] **Step 3: Run the tests and see them fail.** Expected: FAIL (module not found).
- [ ] **Step 4: Implement.** `Autopilot.psm1` dot-sources `lib/*.ps1` and `lib/steps/*.ps1` and exports `*-Ap*`. `Invoke-ApExternal` uses `System.Diagnostics.Process` with redirected streams. Redaction calls `Protect-ApText` from Task 2: stub it now as an identity function, and Task 2 replaces it. `.gitignore`: `.autopilot/`, `*.log`.
- [ ] **Step 5: Run the tests.** Expected: PASS. (The redaction test passes after Task 2. Mark it `-Pending` until then.)
- [ ] **Step 6: Commit.** `git add -A && git commit -m "feat: module scaffold, external command wrapper, paths"`

---

### Task 2: Utilities (durations, deep merge, secret detection and redaction)

**Files:**
- Create: `lib/util.ps1`, `tests/util.Tests.ps1`

**Interfaces:**
- Produces:
  - `ConvertFrom-ApDuration <string>` → `[TimeSpan]`. Accepts `^\d+(m|h)$`; otherwise throws.
  - `Merge-ApHashtable -Base <hashtable> -Override <hashtable>` → a new hashtable. A deep merge: arrays and scalars in Override replace those in Base.
  - `Test-ApContainsSecret <string>` → `[bool]`.
  - `Protect-ApText <string>` → `[string]`.

- [ ] **Step 1: Write the failing tests.**

```powershell
It 'parses 15m and 2h' { ConvertFrom-ApDuration '15m' | Should -Be ([TimeSpan]::FromMinutes(15)); ConvertFrom-ApDuration '2h' | Should -Be ([TimeSpan]::FromHours(2)) }
It 'rejects 15 and 1d' { { ConvertFrom-ApDuration '15' } | Should -Throw; { ConvertFrom-ApDuration '1d' } | Should -Throw }
It 'deep merges nested jobs' {
  $m = Merge-ApHashtable -Base @{ jobs=@{ fix_ci=@{on=$true}; review_prs=@{on=$true} } } -Override @{ jobs=@{ review_prs=@{on=$false} } }
  $m.jobs.fix_ci.on | Should -BeTrue; $m.jobs.review_prs.on | Should -BeFalse
}
It 'replaces arrays' { (Merge-ApHashtable -Base @{a=@(1,2)} -Override @{a=@(3)}).a | Should -Be @(3) }
It 'detects and redacts every pattern' -ForEach @(
  'ghp_abcdefghijklmnopqrstuvwx','github_pat_11ABCDEFG0abcdefghijklmnop','sk-ant-api03-abcdefghijklmnopqrstu','Bearer abcdefghijklmnopqrstuvwxyz'
) { Test-ApContainsSecret "x $_ y" | Should -BeTrue; Protect-ApText "x $_ y" | Should -Be 'x [REDACTED] y' }
It 'leaves normal text alone' { Test-ApContainsSecret 'run npm test before pushing' | Should -BeFalse }
```

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement** using the patterns from Global Constraints.
- [ ] **Step 4: Run `util` and `exec` tests → PASS.** Un-pend the Task 1 redaction test.
- [ ] **Step 5: Commit.** `feat: duration parsing, deep merge, secret redaction`

---

### Task 3: Config: defaults, loading, per-repo view, offline validation

**Files:**
- Create: `lib/config.ps1`, `templates/config.yaml`, `tests/config.Tests.ps1`, `tests/fixtures/config/*.yaml`

**Interfaces:**
- Consumes: `ConvertFrom-ApDuration`, `Merge-ApHashtable`, `Test-ApContainsSecret`.
- Produces:
  - `Get-ApDefaultConfig` → a hashtable equal to the spec's config example and its `run:` section, with these exceptions: `repos` and `reviewers` are empty; `schedule.timezone` is `$null` (meaning the PC's zone); `schedule.days` is all seven days; `merge.require_label` is `'ship-it'`.
  - `Read-ApConfig -Path <string>` → a merged hashtable. It throws `ApConfigError` on YAML parse errors, naming the line.
  - `Get-ApRepoConfig -Config <hashtable> -Repo <string>` → the effective hashtable for one repo. Per-repo `jobs`, `merge` and `allow_public` are merged over the top level.
  - `Test-ApConfig -Config <hashtable>` → an array of `@{ Level='error'|'warning'; Path=<string>; Message=<string> }`. Offline rules only (the online checks are Task 10).

- [ ] **Step 1: Write the failing tests.** Each spec validation rule gets one fixture and one `It`, asserting the error `Path`:
  - unknown key → `foo`
  - missing version → `version`
  - `schedule.every: 10m` → `schedule.every`
  - `every` and `at` both set → `schedule`
  - `between: "20:00-08:00"` → `schedule.between`
  - `days: [funday]` → `schedule.days`
  - `at: ["25:00"]` → `schedule.at`
  - bad timezone `Mars/Base` → `schedule.timezone`
  - `merge.allowed: true` with `require_label: ""` and `require_green_ci: false` → `merge`
  - `issues_to_prs.label: ""` → `jobs.issues_to_prs.label`
  - `pr_scope.base_branches: []` → `pr_scope.base_branches`
  - `extra_instructions` containing `ghp_...` → `rules.extra_instructions`

  Plus:

```powershell
It 'loads the template with no errors' { Test-ApConfig (Read-ApConfig "$PSScriptRoot/../templates/config.yaml") | Where-Object Level -eq 'error' | Should -BeNullOrEmpty }
It 'keeps unquoted Windows paths' { (Read-ApConfig "$PSScriptRoot/fixtures/config/winpath.yaml").workspace | Should -Be 'C:\agent\repos' }
It 'handles unquoted at times' {   # Review Focus 2
  $c = Read-ApConfig "$PSScriptRoot/fixtures/config/unquoted-at.yaml"   # at: [07:00]
  $errs = Test-ApConfig $c | Where-Object Level -eq 'error'
  if ($errs) { $errs.Path | Should -Contain 'schedule.at' } else { $c.schedule.at | Should -Be @('07:00') }
}
It 'per-repo override wins' {
  $c = Read-ApConfig "$PSScriptRoot/fixtures/config/override.yaml"   # owner/my-api: jobs.review_prs.on=false
  (Get-ApRepoConfig $c 'owner/my-api').jobs.review_prs.on | Should -BeFalse
  (Get-ApRepoConfig $c 'owner/my-app').jobs.review_prs.on | Should -BeTrue
}
```

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.**
  - Parse with `ConvertFrom-Yaml -Ordered`.
  - Convert schedule times to strings. If YAML produced a number for `HH:MM`, convert it back only when that is unambiguous; otherwise report an error.
  - Validate timezones with `[TimeZoneInfo]::FindSystemTimeZoneById`, which accepts IANA ids on PS 7.4.
  - `between` must be whole hours (`HH:00-HH:00`), and `every` must be 15m, 20m, 30m, or 1h/2h/3h/4h/6h/8h/12h (so it maps to cron). Both are **plan decisions**; the error messages say so.
- [ ] **Step 4: Write `templates/config.yaml`:** the spec example plus the `run:` section, commented line by line, with `repos` holding one placeholder entry that validation flags as a warning.
- [ ] **Step 5: Run → PASS.**
- [ ] **Step 6: Commit.** `feat: config loading, defaults, per-repo view, validation`

---

### Task 4: Schedule: cron entries, pause dates, next-run gap

**Files:**
- Create: `lib/schedule.ps1`, `tests/schedule.Tests.ps1`

**Interfaces:**
- Produces:
  - `ConvertTo-ApCron -Schedule <hashtable>` → `[string[]]`.
  - `Test-ApPaused -Schedule <hashtable> -Now <DateTimeOffset>` → `[bool]`.
  - `Get-ApNextRunGap -Schedule <hashtable> -Now <DateTimeOffset>` → `[TimeSpan]` until the next scheduled run.
  - `Test-ApScheduledNow -Schedule <hashtable> -Now <DateTimeOffset>` → `[bool]`: true when `Now` is within 7 minutes after a scheduled time. Task 13 uses it only if the spike shows a loop takes a single cron.

- [ ] **Step 1: Write the failing tests.**

```powershell
It 'every 15m in window on weekdays' { ConvertTo-ApCron @{ every='15m'; between='08:00-20:00'; days=@('mon','tue','wed','thu','fri'); at=@() } | Should -Be @('*/15 8-19 * * 1,2,3,4,5') }
It 'every 2h all day every day'     { ConvertTo-ApCron @{ every='2h'; between=$null; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() } | Should -Be @('0 */2 * * *') }
It 'at times group by minute'       { ConvertTo-ApCron @{ every=$null; at=@('07:00','22:30','13:00'); days=@('sat','sun') } | Should -Be @('0 7,13 * * 0,6','30 22 * * 0,6') }
It 'pause uses schedule timezone' {   # Review Focus 4
  $s = @{ timezone='Asia/Tokyo'; pause=@('2026-12-25') }
  Test-ApPaused $s ([DateTimeOffset]'2026-12-24T16:00:00+00:00') | Should -BeTrue    # 01:00 on the 25th in Tokyo
  Test-ApPaused $s ([DateTimeOffset]'2026-12-24T14:00:00+00:00') | Should -BeFalse   # 23:00 on the 24th in Tokyo
}
It 'scheduled-now window' { $s = @{ timezone='UTC'; every=$null; at=@('22:00'); days=@('mon','tue','wed','thu','fri','sat','sun') }
  Test-ApScheduledNow $s ([DateTimeOffset]'2026-12-03T22:05:00+00:00') | Should -BeTrue
  Test-ApScheduledNow $s ([DateTimeOffset]'2026-12-03T22:20:00+00:00') | Should -BeFalse }
It 'gap to next at-time' { Get-ApNextRunGap @{ timezone='UTC'; every=$null; at=@('22:00'); days=@('mon','tue','wed','thu','fri','sat','sun') } ([DateTimeOffset]'2026-12-03T21:00:00+00:00') | Should -Be ([TimeSpan]::FromHours(1)) }
```

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Cron day-of-week numbering: `sun=0`. A `$null` timezone means the local zone. The gap is calculated by stepping minute by minute over at most 8 days through the expanded schedule, in that timezone.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: schedule to cron, pause dates, next run gap`

---

### Task 5: GitHub snapshot gatherer

**Files:**
- Create: `lib/github.ps1`, `tests/github.Tests.ps1`, `tests/fixtures/gh/*.json` (recorded `gh` outputs; secrets scrubbed)

**Interfaces:**
- Consumes: `Invoke-ApExternalJson`.
- Produces: `Get-ApRepoSnapshot -Repo <string> -RepoConfig <hashtable> -Now <DateTimeOffset>` → a snapshot hashtable with exactly this shape, used by Tasks 6 and 7:

```text
@{ Repo; Visibility; HasWorkflows:[bool];
   PullRequests = @( @{ Number; Title; Body; Author; BaseRef; HeadRef; IsDraft; IsCrossRepository;
       Labels:[string[]]; CreatedAt; UpdatedAt; BehindBy:[int];
       Checks = @( @{ Name; Conclusion } )            # SUCCESS|FAILURE|ERROR|CANCELLED|PENDING|...
       Commits = @( @{ Oid; Date; IsAgent:[bool] } )   # IsAgent = message has 'Autopilot-Run:' trailer
       Comments = @( @{ Author; Body; CreatedAt; Kind='comment'|'review'|'inline'; IsAgentNote; IsAgentReview; IsSummary } )
       Files = @( @{ Path; Additions; Deletions } ); LinkedIssues:[int[]] } )
   Issues = @( @{ Number; Title; Body; Author; Labels; CreatedAt; UpdatedAt; Comments=@(...same shape...) } ) }
```

- Data sources:
  - `gh repo view <repo> --json visibility`
  - `gh api repos/<repo>/contents/.github/workflows` (404 → `HasWorkflows=$false`; any other error throws)
  - `gh pr list --repo <repo> --state open --limit 200 --json number`, then for each PR: `gh pr view <n> --repo <repo> --json number,title,body,author,baseRefName,headRefName,isDraft,isCrossRepository,labels,createdAt,updatedAt,statusCheckRollup,commits,comments,reviews,files,closingIssuesReferences`
  - `gh api repos/<repo>/pulls/<n>/comments` (inline comments)
  - `gh api repos/<repo>/compare/<base>...<head>` → `.behind_by` (cross-repo PRs: use `owner:branch`)
  - `gh issue list --repo <repo> --state open --label <issues_to_prs.label> --limit 200 --json number,title,body,author,labels,createdAt,updatedAt,comments`

- [ ] **Step 1: Write the failing tests.** Mock `Invoke-ApExternal -ModuleName Autopilot` to return the fixtures. Assert:
  - the mapped fields for one PR fixture: `BehindBy`, `IsAgent` true for the commit with the trailer, `IsAgentNote` true for a comment starting with the marker, a review starting with `<!-- autopilot:review -->` mapped to `IsAgentReview`, and `LinkedIssues = @(7)`;
  - a 404 on the workflows path → `HasWorkflows` false;
  - **Review Focus 1:** a mocked `gh pr list` exit 1 → `Get-ApRepoSnapshot` throws `ApExternalError`.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement `Get-ApRepoSnapshot`.** Filter out PRs not targeting `pr_scope.base_branches` before running `pr view`, to save calls.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: GitHub repo snapshot via gh`

---

### Task 6: Queue builder (pure)

**Files:**
- Create: `lib/queue.ps1`, `tests/queue.Tests.ps1`, `tests/fixtures/snapshots/*.json`

**Interfaces:**
- Consumes: the snapshot shape from Task 5, `Get-ApRepoConfig`, `Test-ApPaused`, `ConvertFrom-ApDuration`.
- Produces:
  - `$ApJobOrder` (Global Constraints).
  - `Build-ApQueue -Config <hashtable> -Snapshots <hashtable[]> -Now <DateTimeOffset>` → an ordered array of items: `@{ Repo; Number; Kind='pr'|'issue'; Jobs:[string[]]; LinkedIssue:[int|null]; Stale:[bool]; CreatedAt }`. At most `run.max_tasks` items. Empty when paused.

Rules, from the spec's "`autopilot queue`" section (exact):
- **In scope:** PRs whose base is in `pr_scope.base_branches`, and which carry `pr_scope.label` when it is non-empty. Drafts are skipped if `skip_drafts`; authors in `skip_authors` are skipped. Issues carry the `issues_to_prs.label`.
- **Agent's last activity** = the newest of: an agent note, an agent review, an agent commit.
- **Jobs:**
  - `fix_ci`: `HasWorkflows`, and any check has conclusion FAILURE/ERROR/TIMED_OUT/CANCELLED.
  - `fix_review_comments`: any non-agent comment (not a note, review or summary) newer than the agent's last note.
  - `update_from_main`: `BehindBy > 0`.
  - `review_prs`: head not starting with `branch_prefix`, and no agent review newer than the newest commit.
  - `merge`: `merge.allowed`; not a draft; (`only_agent_prs` → head starts with `branch_prefix`); (`require_label` empty or present); (`require_green_ci` → no CI, or all checks SUCCESS/SKIPPED/NEUTRAL).
  - `issues_to_prs`: an issue with no open PR whose head is `<branch_prefix>issue-<n>`. When such a PR exists, drop the issue and set that PR item's `LinkedIssue = n`.
  - Jobs whose `on` is false for the repo are removed. The item's jobs are sorted by `$ApJobOrder`. Items with no jobs are dropped.
- **Forks** (`IsCrossRepository`): jobs limited to `review_prs` (Review Focus 3).
- **Skips:**
  - `agent:working` and `UpdatedAt` newer than `Now - stale_after`. If older, the item is kept with `Stale=$true`.
  - The newest non-agent commit is less than 10 minutes old.
  - `agent:failed`, with no non-agent comment or commit newer than the agent's last note.
- **Order:** `Stale` first, then the index of the item's first job in `$ApJobOrder`, then `CreatedAt` ascending, then repo config order.

- [ ] **Step 1: Write the failing tests.** One snapshot fixture and one `It` per rule above, with exact expected `Jobs` arrays. For example:

```powershell
It 'collects all jobs for one PR in priority order' { (Build-ApQueue $cfg @($snapBusyPr) $now)[0].Jobs | Should -Be @('fix_ci','fix_review_comments','update_from_main') }
It 'fork PR only gets review'      { (Build-ApQueue $cfgMergeOn @($snapFork) $now)[0].Jobs | Should -Be @('review_prs') }
It 'no CI means no fix_ci and green-ci merge allowed' { (Build-ApQueue $cfgMergeOn @($snapNoCi) $now)[0].Jobs | Should -Contain 'merge' }
It 'skips PR with human push 5 minutes ago' { Build-ApQueue $cfg @($snapFreshPush) $now | Should -BeNullOrEmpty }
It 'stale working item comes first' { (Build-ApQueue $cfg @($snapMixed) $now)[0].Stale | Should -BeTrue }
It 'issue merges into its agent PR' { $q = Build-ApQueue $cfg @($snapIssueWithPr) $now; $q.Count | Should -Be 1; $q[0].LinkedIssue | Should -Be 7 }
It 'empty when paused' { Build-ApQueue $cfgPausedToday @($snapBusyPr) $now | Should -BeNullOrEmpty }
It 'caps at max_tasks' { (Build-ApQueue $cfgMax2 @($snapMany) $now).Count | Should -Be 2 }
```

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement `Build-ApQueue`.**
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: deterministic queue builder`

---

### Task 7: Brief files and the `autopilot queue` command

**Files:**
- Create: `lib/brief.ps1`, `lib/cmd-queue.ps1`, `tests/brief.Tests.ps1`, `tests/cmd-queue.Tests.ps1`, `tests/golden/brief-*.md`

**Interfaces:**
- Consumes: `Build-ApQueue`, `Get-ApRepoSnapshot`, `Read-ApConfig`, `Get-ApPaths`, `Invoke-ApExternal`.
- Produces:
  - `ConvertTo-ApBrief -Item <hashtable> -Snapshot <hashtable> -CiLog <string> -WorkspacePath <string>` → markdown.
  - `Invoke-ApQueueCommand [-Json] -Now <DateTimeOffset>` → exit code. It writes briefs to `Runs\<run-id>\<owner>__<repo>#<n>.md`; `run-id` = `yyyyMMdd-HHmmss` in the schedule timezone. It prints JSON `{ runId, items:[{repo, number, kind, jobs, linkedIssue, stale, brief}] }`.
- Brief sections, in this order:
  1. `# <repo>#<n>: <title>`
  2. `## Jobs`
  3. `## Description`
  4. `## Linked issue`
  5. `## Conversation` (chronological, every comment, review and inline comment, with author and time)
  6. `## Earlier agent notes` (all notes, oldest first)
  7. `## Changed files`
  8. `## Failing CI` (excerpt from `gh run view --log-failed`, last 200 lines, redacted; only when `fix_ci` is in Jobs)
  9. `## Repo guidance` (paths to `CLAUDE.md` and `README.md` in the clone, if they exist)

- [ ] **Step 1: Write the failing tests.**
  - Golden-file comparisons for a PR brief and an issue brief.
  - A brief containing a token in a comment comes out redacted.
  - `Invoke-ApQueueCommand -Json` with a mocked empty queue prints `"items":[]` and returns 0.
  - **Review Focus 1:** when `Get-ApRepoSnapshot` throws, the command returns **2**, writes to stderr, and writes **nothing** to stdout.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Wire `queue` into `Invoke-ApCli`.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: brief files and autopilot queue`

---

### Task 8: Single-run lock and the `autopilot lock` command

**Files:**
- Create: `lib/lock.ps1`, `tests/lock.Tests.ps1`

**Interfaces:**
- Produces:
  - `Enter-ApRunLock -Path <string> -MaxAge <TimeSpan> -Now <DateTimeOffset> -RunId <string>` → `[bool]`.
  - `Exit-ApRunLock -Path <string>`.
  - CLI: `autopilot lock acquire` exits **0** if acquired, **3** if held. `autopilot lock release` exits 0.
  - Lock file JSON: `{ runId, startedAt, pid }`. `MaxAge` = `run.max_duration` + 30m.

- [ ] **Step 1: Write the failing tests.**
  - Acquire on a free path → true.
  - Second acquire → false.
  - Acquire when the existing lock's `startedAt` is older than MaxAge → true, and the file now holds the new runId.
  - Release removes the file.
  - A corrupt lock file counts as stale.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Create the file with `FileMode.CreateNew` so acquiring is atomic.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: single-run lock`

---

### Task 9: Prompt templates and renderer

**Files:**
- Create: `templates/run-prompt.md`, `templates/worker-prompt.md`, `lib/prompt.ps1`, `tests/prompt.Tests.ps1`, `tests/golden/prompt-*.md`

**Interfaces:**
- Consumes: the config (`Get-ApRepoConfig` for each repo).
- Produces: `New-ApPrompts -Config <hashtable>` → `@{ Run=<string>; Worker=<string> }`.
  - The worker prompt includes a job section when that job is `on` in **any** repo. The brief's Jobs list restricts the work per item.
  - Job sections in the template are delimited by `<!-- job:<name> -->` … `<!-- /job -->`.
  - Placeholders: `{{branch_prefix}}`, `{{reviewers}}`, `{{merge_method}}`, `{{extra_instructions}}`, `{{stale_after}}`, `{{max_duration}}`, `{{task_timeout}}`.

**The run prompt must instruct, in order:**
1. `autopilot lock acquire`. Exit code 3 → stop.
2. `autopilot queue --json`. Exit 2 → post nothing, run `autopilot lock release`, stop.
3. If `post_summary`: comment the queue checklist (starting `<!-- autopilot:summary -->`) on each affected repo's `autopilot log` issue.
4. For each item:
   - add `agent:working`;
   - start **one sub-agent** with the worker prompt, the brief path and the run id;
   - wait up to `{{task_timeout}}`, then record the result.
5. Stop starting new items after `{{max_duration}}` or on a usage-limit error. Abandoned items get their label back plus a note.
6. Update the summary.
7. `autopilot lock release`.

**The worker prompt must contain:**
- "Do exactly the jobs listed in the brief, in that order".
- Start from a clean checkout of the PR branch, or `main` for issues, in `<workspace>/<owner>__<repo>`.
- Every commit message ends with `Autopilot-Run: <run-id>`.
- Never push to `main`; never force-push; never merge unless the brief lists `merge`.
- Open PRs on `{{branch_prefix}}issue-<n>` with "Closes #<n>".
- Request review from `{{reviewers}}`.
- Reviews are comment-type and start with `<!-- autopilot:review -->`.
- Label `agent:done` or `agent:failed`.
- **Always** finish with a handoff note starting `<!-- autopilot:note -->`: what was done, why, and what's open.
- In repos with no CI, don't wait for CI.
- If a fix needs `.github/workflows` changes → `agent:failed` with an explanation.
- The fixed safety paragraph from the spec.
- `{{extra_instructions}}`.

- [ ] **Step 1: Write the failing tests.**
  - Golden files for three configs: (a) the defaults; (b) merge on, update_from_main on; (c) review_prs off everywhere, so the review section is absent.
  - `New-ApPrompts` output contains no `{{`.
  - The worker prompt contains the exact markers and `Autopilot-Run:`.
  - When merge is off, the text "never merge" is present and there is no merge section.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Write the two templates** (the copy follows the lists above) **and the renderer.**
- [ ] **Step 4: Run → PASS.** Read the golden files once yourself as prose. They are what the agent obeys.
- [ ] **Step 5: Commit.** `feat: run-lead and worker prompt templates`

---

### Task 10: Online config validation

**Files:**
- Modify: `lib/config.ps1`
- Create: `tests/config-online.Tests.ps1`

**Interfaces:**
- Produces: `Test-ApConfigOnline -Config <hashtable>` → the same finding shape as `Test-ApConfig`. Checks:
  - the repo is readable (`gh repo view`) → error on `repos[i]`;
  - public without `allow_public` → error; public with it → warning;
  - every base branch exists (`gh api repos/<r>/branches/<b>`) → error on `pr_scope.base_branches`;
  - every reviewer login exists (`gh api users/<login>`) → **warning** on `reviewers`.

- [ ] **Step 1: Write the failing tests** with a mocked `Invoke-ApExternal`, one per check, asserting `Level` and `Path`.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: online config validation`

---

### Task 11: Labels and log issues (plan, then apply)

**Files:**
- Create: `lib/labels.ps1`, `tests/labels.Tests.ps1`

**Interfaces:**
- Produces:
  - `Get-ApRequiredLabels -RepoConfig <hashtable>` → `@(@{Name; Color; Description})`. Colours per hands-on-cloudroom.md: agent `0E8A16`, working `FBCA04`, done `5319E7`, failed `B60205`, reviewed `C5DEF5`, scope label `1D76DB`.
  - `Get-ApLabelChanges -Repo <string> -Existing <array> -Required <array>` → `@(@{ Area='label'; Action='create'|'update'; Repo; Name; From; To })`. Name comparison is case-insensitive. Never `delete`.
  - `Get-ApLogIssueChange -Repo <string> -State <hashtable> -PostSummary <bool>` → `$null` or `@{ Area='log-issue'; Action='create'; Repo }`.
  - `Invoke-ApChange -Change <hashtable>` dispatches label and log-issue changes to `gh label create|edit` and `gh issue create` + `gh issue pin`. It returns the created issue number and records it in state.

- [ ] **Step 1: Write the failing tests.**
  - A missing label → create.
  - A wrong colour → update.
  - **Review Focus 5:** existing `Agent` vs required `agent` → **update**, not create.
  - Identical labels → no changes.
  - An existing extra label → no delete.
  - A log issue already in state → `$null`.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: label and log issue change planning`

---

### Task 12: Enforcement: Claude deny rules and the GitHub ruleset (needs Task 0 Step 4)

**Files:**
- Create: `lib/enforcement.ps1`, `tests/enforcement.Tests.ps1`

**Interfaces:**
- Produces:
  - `Get-ApDenyRules -Config <hashtable>` → `[string[]]`. It always includes the push-to-main and force-push rules. It includes the `gh pr merge` rule unless `merge.allowed` is true in at least one repo; the queue still controls per-repo merging. The **exact rule strings come from `docs/spike-results.md`**.
  - `Get-ApDenyRuleChanges -SettingsJson <string> -Managed <string[]> -Desired <string[]>` → a change list (`Area='claude-deny'`). It only adds and removes strings listed in state `managedDenyRules`.
  - `Get-ApRulesetPayload` → a hashtable for `POST repos/<r>/rulesets`: name `autopilot: protect main`, target branch `main` (the repo's default branch), with rules `deletion`, `non_fast_forward`, `pull_request` (0 approvals).
  - `Invoke-ApChange` handles `claude-deny` (rewrites `permissions.deny` in the agent user's `~/.claude/settings.json`, keeping other keys) and `ruleset` (create or update by name). A 403/422 response becomes a **warning** finding; it never throws.

- [ ] **Step 1: Write the failing tests.**
  - Merge off → the rules include the merge rule.
  - Merge on in one repo → they don't.
  - The user's own deny rules are untouched when ours change.
  - An identical state produces no changes.
  - The ruleset payload matches the spec.
  - A mocked 403 → a warning finding and no throw.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: Claude deny rules and optional main ruleset`

---

### Task 13: Cloudroom loop (needs Task 0 Steps 1, 3, 6)

**Files:**
- Create: `lib/loops.ps1`, `tests/loops.Tests.ps1`

**Interfaces:**
- Produces:
  - `Get-ApLoopSpec -Config <hashtable> -Paths <hashtable>` → `@{ Name='autopilot'; ProjectPath=<workspace>; Harness='claude-code'; Cron=[string[]]; Timezone; PromptPath=<Generated>\run-prompt.md }`.
  - `Get-ApLoop` → the current loop as the same shape, or `$null`.
  - `Get-ApLoopChange -Desired -Actual` → `$null` or `@{ Area='loop'; Action='create'|'update'; Diff }`.
  - `Invoke-ApChange` handles `loop`: it calls `room-cli` with the exact syntax from the spike, or, when `docs/spike-results.md` says the CLI can't manage loops, **runs the manual guide**:
    1. Print every field.
    2. Copy the prompt with `Set-Clipboard`.
    3. Wait for Enter.
    4. Re-read with `Get-ApLoop`, if the CLI can list loops; otherwise ask the user to confirm.
  - When `ConvertTo-ApCron` returns more than one entry and the loop accepts only one cron, the spike decides: either several loops `autopilot`, `autopilot-2`, …, or one loop running every 15 minutes, with `Test-ApScheduledNow` in `autopilot queue` returning an empty queue outside the configured times. Record that choice in this task when you implement it.

- [ ] **Step 1: Write the failing tests** with `room-cli` outputs recorded during the spike:
  - no loop → create;
  - same → `$null`;
  - a different cron → update with a diff;
  - a loop named something else → ignored.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: Cloudroom loop management`

---

### Task 14: State, apply plan, confirm, execute (`autopilot apply`)

**Files:**
- Create: `lib/state.ps1`, `lib/apply.ps1`, `tests/apply.Tests.ps1`

**Interfaces:**
- Consumes: Tasks 3, 9, 10, 11, 12, 13.
- Produces:
  - `Read-ApState` / `Save-ApState -State <hashtable>`. Shape: `{ agentUser, useCurrentAccount, logIssues:{repo:number}, managedDenyRules:[], loopName, skippedSteps:[] }`.
  - `Get-ApApplyPlan -Config <hashtable> -State <hashtable>` → `@{ Findings; Changes; PromptDiffs }`. It also includes the clone step (`Area='clone'`) for repos missing from `workspace`.
  - `Invoke-ApApply [-Yes]` → exit code. It validates (offline and online); any error → print and exit 1. It prints the plan. With no changes and no prompt diffs, it prints "Nothing to change" and exits 0 **without asking**. Otherwise it asks Y/n (skipped by `-Yes`), executes the changes in order (clone, labels, log issues, prompts written to `Generated\run-prompt.md` and `Generated\worker-prompt.md`, deny rules, ruleset, loop), and saves state.
  - Prompt diff: `git diff --no-index --color` between the existing generated file and a temporary new one.

- [ ] **Step 1: Write the failing tests** with the data-gathering functions mocked:
  - **Review Focus 5:** an unchanged world → "Nothing to change", **zero** calls to `Invoke-ApChange`, and no `Read-Host`.
  - A validation error → exit 1 and no changes.
  - The user answers `n` → zero `Invoke-ApChange` calls.
  - `-Yes` → every change is executed, in order.
  - Generated prompts and state are saved.
  - No secret in the saved state: the state JSON passed through `Test-ApContainsSecret` is false.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `apply` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot apply with plan and confirmation`

---

### Task 15: Step runner, UI and the Claude help handoff

**Files:**
- Create: `lib/ui.ps1`, `lib/steps.ps1`, `tests/steps.Tests.ps1`

**Interfaces:**
- Produces:
  - Step object: `@{ Id; Number; Title; Why; Check=[scriptblock]; Do=[scriptblock]; Verify=[scriptblock]; HelpSection=<string>; NeedsClaude=[bool] }`. `Check` and `Verify` return `[bool]`; `Do` returns nothing and may throw.
  - `Invoke-ApStep -Step <hashtable> [-ClaudeAvailable]` → `'done'|'skipped-already'|'skipped-by-user'|'failed'`.
  - `New-ApHelpContext -Step <hashtable> -ErrorText <string> -DoctorText <string>` → the path of a redacted markdown file in `$env:TEMP` (or `[IO.Path]::GetTempPath()`).
  - `Invoke-ApClaudeHelp -ContextPath <string>` runs `claude` interactively with: "Read <path>. Help me fix this autopilot setup step on this Windows PC. Explain before running commands."
  - `Write-ApStepResult`, `Read-ApChoice -Options <string[]>`.

- [ ] **Step 1: Write the failing tests** with `Read-ApChoice` and `Invoke-ApClaudeHelp` mocked:
  - Check true → `'skipped-already'`, and Do is not called.
  - Do OK and Verify true → `'done'`.
  - **Verify false → ✗, never ✓** (an anti-goal): assert `Write-ApStepResult` was called with `-Ok:$false` and never with `-Ok:$true`.
  - Do throws, then choice Retry, then success → `'done'`, with Do called twice.
  - Choice "Ask Claude" offered only with `-ClaudeAvailable`; otherwise the HelpSection text is shown.
  - Choice Skip → `'skipped-by-user'`.
  - The help context file is redacted.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: guided step runner with Claude help`

---

### Task 16: User-phase setup steps and `autopilot setup` (needs Task 0 Steps 2, 5, 6)

**Files:**
- Create: `lib/steps/03-user-tools.ps1`, `04-github.ps1`, `05-claude.ps1`, `06-cloudroom.ps1`, `07-always-on.ps1`, `08-config.ps1`, `09-apply.ps1`, `10-test-offer.ps1`, `lib/cmd-setup.ps1`, `tests/setup.Tests.ps1`

**Interfaces:**
- Consumes: `Invoke-ApStep`, `Invoke-ApApply`, `Test-ApConfig`, `Get-ApPaths`, `Read-ApState`.
- Produces: `Get-ApSetupSteps` → the step objects 3–10 (user phase), per the spec's table. `Invoke-ApSetup` runs them in order, stops on `'failed'`, and records `'skipped-by-user'` in state `skippedSteps`.

Step specifics:
- **03:** check `claude` and Cloudroom (install methods from the spike); machine-wide tools are only version-checked here.
- **04:**
  - Print the exact PAT permission list from the spec's Constraints, plus Administration when `protect_main_on_github` is on.
  - `Start-Process` the URL `https://github.com/settings/personal-access-tokens/new`.
  - `Read-Host -AsSecureString`, then pipe it to `gh auth login --with-token` through `-InputText`; never store it in a variable that gets logged.
  - Verify with `gh repo view` per configured repo. Before the config exists, use `gh auth status`.
- **05:** the sign-in and status commands from the spike.
- **06:** launch Cloudroom, poll `room-cli status --json` every 5 s for up to 10 minutes, then the telemetry hint.
- **07:**
  - Check that `powercfg /query` shows AC standby is 0, and that the Cloudroom startup entry exists (method from the spike).
  - Only the startup entry is "Do". Auto sign-in prints the guided steps.
- **08:** copy the template if missing, `notepad.exe` it with `-Wait`, then `Test-ApConfig` + `Test-ApConfigOnline`. Verify = no errors.
- **09:** `Invoke-ApApply`. **10:** offer `autopilot test`.

- [ ] **Step 1: Write the failing tests.**
  - `Get-ApSetupSteps` returns steps 3–10 in order, each with non-empty `Why` and `HelpSection`.
  - In step 04, the PAT never reaches a log: a mocked `Invoke-ApExternal` receives it only via `-InputText`, and the transcript file passes `Test-ApContainsSecret` = false.
  - `Invoke-ApSetup` stops at the first `'failed'`.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `setup` into `Invoke-ApCli`; `Start-Transcript` into `Logs\<timestamp>.log`, redacted at the end) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: guided user-phase setup`

---

### Task 17: Bootstrap `install.ps1` (Windows PowerShell 5.1, admin phase and hand-off)

**Files:**
- Create: `install.ps1`, `tests/install.Tests.ps1`, `tools/lint.ps1`

**Interfaces:**
- Produces: `install.ps1 [-Ref main] [-Owner <github-user>]`. The default `-Owner` is the constant `$RepoOwner`, set once before publishing (Task 20).

Behaviour (spec table, steps 1–2 and the admin parts of 3 and 7):
1. **System:** Windows build ≥ 22000 and 64-bit, and `winget` present. Otherwise explain and stop.
2. **Admin phase** (running elevated):
   1. Ask for the agent user's name (default `agent`) and its password (`Read-Host -AsSecureString`).
   2. `New-LocalUser`, then add to `Users` only.
   3. `winget install --exact --id Git.Git`, `GitHub.cli` and `Microsoft.PowerShell`, each with `--scope machine --silent --accept-package-agreements --accept-source-agreements`, skipping any already present.
   4. `powercfg /change standby-timeout-ac 0`.
   5. Print "Sign in as <user> and run the same line again."
   6. Exit 0.
3. **User phase** (not elevated):
   1. If `pwsh`, `git` or `gh` is missing → print the one admin command and stop.
   2. Download `https://codeload.github.com/<Owner>/autopilot/zip/refs/heads/<Ref>` over HTTPS.
   3. Unpack it to `%LOCALAPPDATA%\autopilot`, replacing the old copy.
   4. Add that folder to the **user** PATH once.
   5. `pwsh -NoProfile -Command "Install-Module powershell-yaml -Scope CurrentUser -Force"` if it's missing.
   6. Run `pwsh -NoProfile -File "%LOCALAPPDATA%\autopilot\autopilot.ps1" setup`.
4. **Not elevated, with no agent user recorded and no admin phase done:** the "use this account anyway" choice from the spec. Record it in state via `pwsh autopilot.ps1 state set useCurrentAccount true`. Add that tiny subcommand to `Invoke-ApCli`.

- [ ] **Step 1: Write the failing tests.**
  - `tools/lint.ps1` runs PSScriptAnalyzer on `install.ps1` with `PSUseCompatibleSyntax` (TargetVersions `5.1`) and `PSUseCompatibleCmdlets` (`desktop-5.1.14393.206-windows`); the test asserts zero findings.
  - The pure helpers in `install.ps1` (`Test-ApWindowsSupported -Build -Is64`, `Get-ApToolkitUrl -Owner -Ref`, `Add-ApUserPath -Current -Folder`) are tested by dot-sourcing with `$ApInstallNoMain = $true`. `Add-ApUserPath` doesn't add duplicates.
- [ ] **Step 2: FAIL → Step 3: implement.** Keep `install.ps1` self-contained: no module imports, and a main guard `if (-not $ApInstallNoMain) { Main }`. **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: PowerShell 5.1 bootstrap with admin phase`

---

### Task 18: `autopilot doctor`

**Files:**
- Create: `lib/doctor.ps1`, `tests/doctor.Tests.ps1`

**Interfaces:**
- Consumes: `Get-ApSetupSteps` (Check/Verify only), `Get-ApApplyPlan`, `Get-ApLoop`, `Invoke-ApExternalJson`.
- Produces: `Invoke-ApDoctor` → exit code 0 only when every row is OK. `Get-ApDoctorRows` → `@(@{ Check; Ok:[bool]; Hint })`. Rows:
  - every setup step's Check;
  - skipped steps from state;
  - `useCurrentAccount` true → a not-OK row, "agent runs in your own account";
  - the config validates (offline and online);
  - the apply plan is empty → hint `autopilot apply`;
  - the loop exists and is not paused (spike);
  - the last loop run status (spike, if available);
  - per repo: counts of `agent:failed` and stale `agent:working` (`gh issue list` / `gh pr list --label`);
  - a public repo → not OK;
  - deny rules honoured in loops (from the spike result; if not → "enforcement is prompt-only").

- [ ] **Step 1: Write the failing tests** with everything mocked:
  - all OK → exit 0;
  - one failed check → exit 1 and the hint is shown;
  - a skipped step appears;
  - doctor never calls `Invoke-ApChange` (read-only).
- [ ] **Step 2: FAIL → Step 3: implement** (wire `doctor`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot doctor`

---

### Task 19: `autopilot test`

**Files:**
- Create: `lib/cmd-test.ps1`, `tests/cmd-test.Tests.ps1`

**Interfaces:**
- Consumes: `Get-ApNextRunGap`, `Invoke-ApExternalJson`, `Read-ApChoice`.
- Produces: `Invoke-ApTest [-Repo <string>] [-Timeout <TimeSpan>]` → exit code 0 on success. The repo defaults to the first configured repo. The timeout defaults to 2 × `Get-ApNextRunGap` + `run.task_timeout`.
  1. Create an issue titled `autopilot test <yyyyMMdd-HHmm>`, with a body asking for one file `autopilot-test.md` containing "hello from autopilot", and the `issues_to_prs` label.
  2. Poll every 60 s, printing each label transition, until an open PR with head `<branch_prefix>issue-<n>` exists and the issue has `agent:done` → success. `agent:failed` or the timeout → failure, showing the last handoff note.
  3. Offer cleanup: close the PR and issue, and delete the branch.

- [ ] **Step 1: Write the failing tests** with a mocked `gh` timeline:
  - success path;
  - `agent:failed` path;
  - timeout path (with a short timeout and a mocked sleep);
  - cleanup only runs after a "yes".
- [ ] **Step 2: FAIL → Step 3: implement** (wire `test`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot test end-to-end check`

---

### Task 20: Publish and verify on the PC (manual)

**Files:**
- Modify: `install.ps1` (set `$RepoOwner`), `README.md` (the one line, the commands, config reference linking the template)

- [ ] **Step 1:** Run the whole suite → all PASS. Run `pwsh tools/lint.ps1` → 0 findings.
- [ ] **Step 2:** Create the **public** GitHub repo `autopilot` under the owner's account and push `main`. Confirm it contains no secrets: `git grep -nE 'ghp_|github_pat_|sk-ant-'` → no output.
- [ ] **Step 3: On the PC, as admin:** paste the one line. Expect the admin phase to end with "Sign in as agent…".
- [ ] **Step 4: As the agent user:** paste the line again. Every step shows ✓. Fill in the config with one **private test repo**.
- [ ] **Step 5:** Re-run the line. Every step reports "already done", and apply reports "Nothing to change".
- [ ] **Step 6:** Edit the config (turn `update_from_main` on) and run `autopilot apply`. The plan shows only the prompt diff; answer `y`.
- [ ] **Step 7:** `autopilot doctor` → exit 0.
- [ ] **Step 8:** Set `schedule.at` to 5 minutes from now, apply, then `autopilot test`. Watch the queue comment appear on the `autopilot log` issue, the PR appear, and the handoff note get written.
- [ ] **Step 9:** Record the results in `docs/pc-verification.md`, then commit and push.

```bash
git add -A && git commit -m "docs: PC verification results" && git push
```
