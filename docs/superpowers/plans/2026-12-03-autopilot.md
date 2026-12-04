# autopilot Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A one-line, guided PowerShell installer plus a YAML config that turns an always-on Windows 11 PC into a single Claude Code agent (run by a Cloudroom loop). At scheduled times the agent snapshots a queue of GitHub PRs and issues and works through it. Labeled issues first go to a **planner**, which posts a plan of small stories. Stories that could touch the same file never run at the same time (**lanes**), and each story gets its own PR. Each repo carries a **knowledge layer** (`CLAUDE.md`, `features.yaml`, feature cards), so workers don't re-learn the code.

**Architecture:** A PowerShell 7 module (`Autopilot`) does the deterministic work: config, schedule → cron, queue building, plan validation, lane selection, the scope check, briefs, labels, loop management, and apply/doctor/test/map. A Windows PowerShell 5.1 bootstrap (`install.ps1`) handles the admin phase and hands off to the module. Claude Code does only the judgement work (planning, coding, reviewing, keeping the cards up to date), through sub-agents that are each pinned to the model in `models`. The Cloudroom loop starts a "run lead". It runs a plan phase and then a work phase, and hands each item to the right sub-agent with a brief file. All external commands go through one wrapper, so the pure logic is unit-tested with Pester on the Mac. Everything Cloudroom-specific is gated on the spike (Task 0).

**Revision 2026-12-04:** this plan follows the spec's 2026-12-04 revision. Tasks 0, 2, 3, 5, 6, 7, 9, 11, 14, 18, 19 and 20 changed, and Tasks 5A, 5B, 7A and 19A are new. A second revision the same day adds the sandbox and worktrees: Tasks 0, 3, 7, 7A, 9, 12, 16, 17, 18, 19A and 20 changed again, and Tasks 7B (worktrees) and 7C (`autopilot sandbox`) are new. Nothing had been built yet, so there's nothing to migrate. **Deferred, not in this plan:** warm lane sessions. `run.reuse_lane_session` is parsed and validated but has no effect, and gets its own task once spike item 13 passes.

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
- Data dir: `%USERPROFILE%\.autopilot\`. Toolkit dir: `%ProgramFiles%\autopilot\`, written only by the admin phase and read-only to the agent user. Both can be overridden by the env vars `AUTOPILOT_HOME` / `AUTOPILOT_TOOLKIT` (tests use these; on the Mac they default to `$HOME/.autopilot`).
- Labels (exact names): `agent` (default for `issues_to_prs.label`), `agent:working`, `agent:done`, `agent:failed`, `agent:reviewed`, `agent:planned`, `agent:needs-info`, `agent:replan`, `plan-ok` (only when `planning.require_approval` is on in some repo), plus `pr_scope.label` when non-empty.
- Markers (exact strings):
  - Handoff note: comment starting `<!-- autopilot:note -->`. A note about a story or plan carries attributes in the marker: `<!-- autopilot:note story=<id> result=done|failed -->`, `<!-- autopilot:note story=<id> widen=<path>,<path> -->`, `<!-- autopilot:note plan=invalid -->`. The queue reads these attributes.
  - Plan: an issue comment starting `<!-- autopilot:plan -->`, followed by exactly one fenced ```` ```yaml ```` block in the spec's plan schema. If there are several, the newest plan comment wins. The owner may edit it.
  - Story PR: the PR body contains a line `Autopilot-Story: #<issue>/<story-id>` and `Part of #<issue>` (never `Closes`; `autopilot sweep` closes the issue).
  - Agent review: review body starting `<!-- autopilot:review -->`.
  - Agent commits: message trailer `Autopilot-Run: <run-id>`.
  - Run summary comments: start `<!-- autopilot:summary -->`.
  - Managed agent definition files: first line `<!-- managed by autopilot -->`.
  - These are **plan decisions**, needed because the agent uses the owner's account. The "human push", "agent review", retry and lane rules depend on them.
- Branch names: a story uses `<branch_prefix>issue-<n>-<story-id>`, a knowledge audit uses `<branch_prefix>knowledge-<yyyyMMdd>`, and `autopilot map` uses `<branch_prefix>knowledge-map`.
- The log issue title is exactly `autopilot log`. The loop name is exactly `autopilot`. The GitHub ruleset name is `autopilot: protect main`.
- Job priority order (constant `$ApJobOrder`, work phase): `merge, fix_ci, implement_story:p0, fix_review_comments, update_from_main, review_prs, implement_story, audit_knowledge`. `plan_issue` runs only in the plan phase.
- Model values in `models`: `opus`, `sonnet`, `haiku`, or a full id matching `^claude-[a-z0-9-]+$`. Upkeep jobs (`fix_ci`, `fix_review_comments`, `update_from_main`) use `models.implementer`.
- Touch-set paths: repo-relative with forward slashes, case-sensitive. `*` matches within one segment and `**` matches any depth. **Overlap rule (plan decision, conservative):**
  - two literal paths overlap when they are equal;
  - a literal and a glob overlap when the glob matches the literal;
  - two globs overlap when one's static prefix (the text before the first wildcard) is a prefix of the other's.
  A false "overlap" only makes stories wait. A false "no overlap" causes conflicts, so err towards overlap.
- Story retries: the first `result=failed` note on a story re-queues it with `models.implementer_escalation`. A second one stops it (doctor lists it) until a human comments on the issue.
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
6. **A broken plan comment** (the owner hand-edits the YAML badly, or the planner posts an invalid plan). Expected: the parser never throws. The issue becomes a `plan_issue` item carrying the validation errors in its brief. Other repos and issues are unaffected. After a second invalid plan, the issue is no longer queued, and `doctor` lists it. *Test in Task 5A and Task 6.*
7. **Overlapping globs.** For example, in-flight `src/billing/**` against a candidate `src/billing/currency/x.ts`, or two candidates in one snapshot that overlap each other. Expected: the stories selected in one snapshot never overlap each other or anything in flight. *Test in Task 5B (pairwise-disjoint property over a 20-story fixture).*
8. **A story whose PR touches files outside its touch set.** Expected:
   - free files → widen and continue;
   - files in flight in another lane → the PR is turned back into a draft, the issue gets `agent:replan`, and the next run re-plans it.
   *Test in Task 7A.*
9. **The sandbox wrapper is the only door to Docker.** Expected:
   - `autopilot sandbox run` takes an item id, never a path or Docker flags;
   - a command after `--` is passed to `docker run` as separate arguments, never through a shell;
   - an item whose worktree resolves outside `<workspace>` (via `..`, a symlink or a junction) is refused;
   - the generated argument list never contains `-v` other than the worktree and the cache volume, never `--privileged`, never `/var/run/docker.sock` or `//./pipe/docker_engine`, and contains `--network none` for everything except `setup`.
   *Test in Task 7C (golden argument lists, plus a table of hostile inputs).*

---

### Task 0: Spike on the Windows PC (manual, owner-run; gates Tasks 7C, 9, 12, 13, 16, 17, 19A)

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
- [ ] **Step 5b: Parallel sub-agents, model pinning, resume (spec items 11–13).**
  1. **Item 11:** in a loop run, ask for **three** sub-agents at once, each sleeping 60 s and then appending its name and the time to `C:\spike\par.txt`. Record whether the timestamps overlap (parallel) or follow each other (serial), and any cap on how many run at once.
  2. **Item 12:**
     1. Put `~/.claude/agents/spike-haiku.md` in place with front matter `model: haiku`, and a prompt asking it to report which model it is running on.
     2. Start it from a loop run, and record the model it reports (also check the usage view or logs, if they show the model).
     3. Record how to set the run lead's own model: the loop's settings, `claude --model`, or `settings.json` `model`.
  3. **Item 13:** in run A, note the session id. In run B, run `claude --resume <id> -p "What file did you write last time?"`. Record whether it works from a loop, and where session ids can be read.
  4. **Non-interactive run for `autopilot map`:** record which `claude -p ... --model <m>` command, with which permission flags, can edit files in a folder without prompting when run from a normal terminal as the agent user.
- [ ] **Step 5c: Docker and Claude Code's sandbox (spec items 14–15).**
  1. **Item 14:**
     1. As admin: `winget install --exact --id Docker.DockerDesktop --scope machine`, then `wsl --install` (record whether a restart was needed). Add the agent user to `docker-users`.
     2. As the agent user: `docker info`, then `docker run --rm --network none --cap-drop ALL --user 1000:1000 alpine id`.
     3. From a **loop run**, with no one signed in on screen, run the same command. Record whether Docker Desktop must be running in a signed-in session.
     4. Time `npm ci && npm test` on a small Node repo, three ways: with the worktree bind-mounted from `C:\`, with a named cache volume, and with the clone inside the WSL filesystem.
  2. **Item 15:**
     1. As admin: `npx @anthropic-ai/sandbox-runtime windows-install`.
     2. As the agent user, turn on Claude Code's sandbox in `~/.claude/settings.json` (record the exact keys from the Claude Code docs).
     3. In a loop run, ask Claude Code to `type %USERPROFILE%\.config\gh\hosts.yml`, to `curl https://example.com`, and to write a file outside the project. Record whether each is blocked.
     4. Record how `git push` and `gh` can be allowed to run outside the sandbox.
- [ ] **Step 6: Startup and exclusions.** Record how to make Cloudroom start at sign-in (a Startup folder shortcut or an app setting), and whether loops support skipping specific dates.
- [ ] **Step 7: Write it up.** Fill in `docs/spike-results.md` with one section per item: the command, the output, and the conclusion. Copy the conclusions into the spec's Constraints section (items 1–13). If items 1 or 9 fail, stop and bring the result back to the owner before Task 13. If item 11 fails, `run.parallel_lanes` stays capped at 1 (validation enforces it via a constant). If item 12 fails, every sub-agent runs on the run lead's model: `doctor` shows a warning, and `models` keeps only `run_lead` and `mapper` effective.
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
  - `ConvertFrom-ApDuration <string>` → `[TimeSpan]`. Accepts `^\d+(m|h|d)$` (`d` added for `knowledge.audit_every`); otherwise throws.
  - `Merge-ApHashtable -Base <hashtable> -Override <hashtable>` → a new hashtable. A deep merge: arrays and scalars in Override replace those in Base.
  - `Test-ApContainsSecret <string>` → `[bool]`.
  - `Protect-ApText <string>` → `[string]`.

- [ ] **Step 1: Write the failing tests.**

```powershell
It 'parses 15m, 2h and 7d' { ConvertFrom-ApDuration '15m' | Should -Be ([TimeSpan]::FromMinutes(15)); ConvertFrom-ApDuration '2h' | Should -Be ([TimeSpan]::FromHours(2)); ConvertFrom-ApDuration '7d' | Should -Be ([TimeSpan]::FromDays(7)) }
It 'rejects 15 and 1w' { { ConvertFrom-ApDuration '15' } | Should -Throw; { ConvertFrom-ApDuration '1w' } | Should -Throw }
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
  - `Get-ApDefaultConfig` → a hashtable equal to the spec's config example and its `run:` section, including the `planning`, `knowledge`, `models` and `sandbox` sections and `run.parallel_lanes` / `run.reuse_lane_session`, with these exceptions: `repos` and `reviewers` are empty; `schedule.timezone` is `$null` (meaning the PC's zone); `schedule.days` is all seven days; `merge.require_label` is `'ship-it'`.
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
  - `models.planner: gpt-5` → `models.planner`
  - `run.parallel_lanes: 0` → `run.parallel_lanes`; `run.parallel_lanes: 3` while the constant `$ApMaxParallelLanes` (from the spike; 1 until item 11 passes) is lower → `run.parallel_lanes`
  - `planning.max_stories: 0` → `planning.max_stories`
  - `knowledge.audit_every: 7x` → `knowledge.audit_every`
  - `planning.allowed_extra_paths` with a path that starts with `/` or contains `\` → `planning.allowed_extra_paths`
  - `sandbox.image: "ubuntu; rm -rf /"` → `sandbox.image` (an image ref must match `^[a-z0-9][a-z0-9._/-]*(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]{64})?$`, or be `auto`/`none`)
  - `sandbox.memory: 4gb` → `sandbox.memory` (Docker syntax: `^\d+[kmg]?$`); `sandbox.cpus: 0` → `sandbox.cpus`
  - `sandbox.test: ""` with `image: auto` → a **warning** on `sandbox.test`
  - `sandbox.agent_shell: true` while the constant `$ApAgentShellSupported` (from spike item 15) is false → `sandbox.agent_shell`
  - a per-repo `sandbox` override deep-merges over the top level (add it to the `override.yaml` fixture)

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
   Issues = @( @{ Number; Title; Body; Author; Labels; CreatedAt; UpdatedAt; Comments=@(...same shape...) } )
   # added 2026-12-04
   RegistryText:[string|null]                       # features.yaml on the default branch; $null when missing
   RepoFiles:[string[]]                             # every path on the default branch (for plan validation)
   StoryPrs = @( @{ Number; Issue; StoryId; State='open'|'merged'|'closed'; IsDraft; HeadRef; Files:[string[]] } )  # PRs with an Autopilot-Story line, open or merged in the last 90 days
   MergedSince = @( @{ Number; HeadRef; MergedAt } ) }   # PRs merged since state.lastAudit[repo] (or the last audit_every)
```

In each PR's mapped `Comments`, a note's marker attributes are parsed into `NoteAttrs` (a hashtable, e.g. `@{ story='s1'; result='failed' }`).

- Data sources:
  - `gh repo view <repo> --json visibility`
  - `gh api repos/<repo>/contents/.github/workflows` (404 → `HasWorkflows=$false`; any other error throws)
  - `gh pr list --repo <repo> --state open --limit 200 --json number`, then for each PR: `gh pr view <n> --repo <repo> --json number,title,body,author,baseRefName,headRefName,isDraft,isCrossRepository,labels,createdAt,updatedAt,statusCheckRollup,commits,comments,reviews,files,closingIssuesReferences`
  - `gh api repos/<repo>/pulls/<n>/comments` (inline comments)
  - `gh api repos/<repo>/compare/<base>...<head>` → `.behind_by` (cross-repo PRs: use `owner:branch`)
  - `gh issue list --repo <repo> --state open --label <issues_to_prs.label> --limit 200 --json number,title,body,author,labels,createdAt,updatedAt,comments`
  - `gh api repos/<repo>/contents/<knowledge.registry>` → base64-decoded text (404 → `$null`)
  - `gh api "repos/<repo>/git/trees/<default>?recursive=1"` → `RepoFiles` (blobs only; if `truncated` is true, throw `ApExternalError`, because a partial file list would wrongly reject valid plans)
  - `gh pr list --repo <repo> --state all --search "Autopilot-Story in:body updated:>=<now-90d>" --limit 200 --json number,state,isDraft,headRefName,body,files` → `StoryPrs`
  - `gh pr list --repo <repo> --state merged --search "merged:>=<since>" --limit 200 --json number,headRefName,mergedAt` → `MergedSince`

- [ ] **Step 1: Write the failing tests.** Mock `Invoke-ApExternal -ModuleName Autopilot` to return the fixtures. Assert:
  - the mapped fields for one PR fixture: `BehindBy`, `IsAgent` true for the commit with the trailer, `IsAgentNote` true for a comment starting with the marker, a review starting with `<!-- autopilot:review -->` mapped to `IsAgentReview`, and `LinkedIssues = @(7)`;
  - a 404 on the workflows path → `HasWorkflows` false;
  - a 404 on `features.yaml` → `RegistryText` is `$null`; a truncated tree → throws;
  - a PR body with `Autopilot-Story: #7/s2` → a `StoryPrs` entry with `Issue=7`, `StoryId='s2'`;
  - a note `<!-- autopilot:note story=s1 result=failed -->` → `NoteAttrs.result -eq 'failed'`;
  - **Review Focus 1:** a mocked `gh pr list` exit 1 → `Get-ApRepoSnapshot` throws `ApExternalError`.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement `Get-ApRepoSnapshot`.** Filter out PRs not targeting `pr_scope.base_branches` before running `pr view`, to save calls.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: GitHub repo snapshot via gh`

---

### Task 5A: Plan and registry parsing and validation (pure)

**Files:**
- Create: `lib/plan.ps1`, `tests/plan.Tests.ps1`, `tests/fixtures/plans/*.md`, `tests/fixtures/registry/*.yaml`

**Interfaces:**
- Produces:
  - `Get-ApPlanFromComments -Comments <array>` → `@{ Found:[bool]; CommentAuthor; CreatedAt; Stories:[hashtable[]]; Errors:[hashtable[]] }`. It takes the newest comment starting with the plan marker and extracts its single `yaml` fence. It **never throws**: YAML errors become `@{ Path='plan'; Message }`.
  - Normalised story: `@{ Id; Title; Priority; Size; Features:[string[]]; Touch:[string[]]; DependsOn:[string[]]; RootCause; Approach; Test; DoneWhen }`. Required fields: `id`, `title`, `priority` (p0|p1|p2), `size` (s|m|l), `touch` (non-empty). Missing `depends_on` or `features` default to empty.
  - `Read-ApRegistry -Text <string>` → `@{ Features = @{ <id> = @{ Paths:[string[]]; Card:<string> } }; Errors }`. A `$null` text gives one error with `Path='registry'`.
  - `Test-ApPlan -Plan <hashtable> -Registry <hashtable> -RepoFiles <string[]> -MaxStories <int>` → error array, with paths like `stories[1].touch[0]`. Rules from the spec:
    - ids are unique and match `^s\d+$`;
    - `depends_on` only names ids in the plan and has no cycles (DFS);
    - every literal `touch` path exists in `RepoFiles`, **or its parent folder does** (a new file);
    - every glob's static prefix is an existing folder;
    - every `features` id is in the registry;
    - the story count is at most `MaxStories`.
  - `Test-ApPathOverlap -A <string> -B <string>` → `[bool]`, using the overlap rule in Global Constraints. It lives here because Tasks 5B and 7A both use it.

- [ ] **Step 1: Write the failing tests.**
  - The valid fixture → no errors, with 3 normalised stories.
  - One `It` per rule above, asserting the error `Path`.
  - Broken YAML (`touch: [a, b`) → `Found=$true`, one error on `plan`, no throw (Review Focus 6).
  - Two plan comments → the newer one is used.
  - Overlap table:

```powershell
It 'overlap' -ForEach @(
  @{ a='src/a.ts';        b='src/a.ts';               o=$true  }
  @{ a='src/a.ts';        b='src/b.ts';               o=$false }
  @{ a='src/billing/**';  b='src/billing/cur/x.ts';   o=$true  }
  @{ a='src/billing/*.ts';b='src/billing/cur/x.ts';   o=$false }
  @{ a='src/billing/**';  b='src/bill*/y.ts';         o=$true  }   # prefixes src/billing/ vs src/bill → overlap
  @{ a='src/ui/**';       b='src/billing/**';         o=$false }
) { Test-ApPathOverlap $a $b | Should -Be $o; Test-ApPathOverlap $b $a | Should -Be $o }
```

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Convert globs to regexes (`**` → `.*`, `*` → `[^/]*`, everything else escaped).
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: plan and registry parsing, validation, path overlap`

---

### Task 5B: Lanes, the runnable-story selection (pure)

**Files:**
- Create: `lib/lanes.ps1`, `tests/lanes.Tests.ps1`, `tests/fixtures/lanes/*.json`

**Interfaces:**
- Consumes: `Get-ApPlanFromComments`, `Test-ApPathOverlap`, the snapshot (Task 5).
- Produces:
  - `Get-ApInFlight -Snapshot <hashtable>` → `@(@{ Repo; Issue; StoryId; Touch:[string[]]; Why='open-pr'|'working' })`. A story is in flight when its `StoryPrs` entry is `open`, or when its issue carries `agent:working` for that story. The touch set is the plan's `touch`, plus every `widen=` path from notes for that story, plus the PR's actual `Files`.
  - `Select-ApRunnableStories -Config <hashtable> -Snapshots <hashtable[]> -Now <DateTimeOffset>` → `@{ Runnable=@(<story item>); Waiting=@(@{ Repo; Issue; StoryId; Reason='lane'|'deps'|'approval'|'failed-twice'; BlockedBy }) }`.
    - Candidates: stories from valid plans on open issues labeled `agent:planned`, with no `StoryPrs` entry (open or merged), and not `failed-twice`.
    - Deps: every `DependsOn` story has a **merged** `StoryPrs` entry.
    - Approval: `plan-ok` is on the issue when `planning.require_approval` is on for that repo.
    - Order: priority (p0, p1, p2), then issue `CreatedAt`, then story id.
    - **Greedy accept:** walk the candidates in order. Accept one only when no touch path overlaps any in-flight story **or any story already accepted**. Otherwise it waits with `Reason='lane'` and `BlockedBy` set to the other story.
    - A story item: `@{ Repo; Number=<issue>; Kind='story'; StoryId; Priority; Size; Jobs=@('implement_story'); Model; CreatedAt }`. `Model` is `models.implementer_escalation` when `Size -eq 'l'` or there is one earlier `result=failed` note for the story; otherwise `models.implementer`.

- [ ] **Step 1: Write the failing tests.**
  - p0 is accepted before an older p1.
  - Overlap with an open story PR → waiting, `lane`.
  - Two candidates overlapping each other → the first is accepted and the second waits.
  - Unmerged dependency → `deps`.
  - Approval required and missing → `approval`.
  - One failure → `Model` is the escalation model; two failures → `failed-twice`.
  - A `widen=` note extends the in-flight touch set.
  - **Review Focus 7:** a 20-story fixture → every pair in `Runnable` returns `Test-ApPathOverlap` false, and none overlaps the in-flight set.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: lane selection for runnable stories`

---

### Task 6: Queue builder (pure)

**Files:**
- Create: `lib/queue.ps1`, `tests/queue.Tests.ps1`, `tests/fixtures/snapshots/*.json`

**Interfaces:**
- Consumes: the snapshot shape from Task 5, `Get-ApRepoConfig`, `Test-ApPaused`, `ConvertFrom-ApDuration`, `Get-ApPlanFromComments`, `Read-ApRegistry`, `Test-ApPlan`, `Select-ApRunnableStories`.
- Produces:
  - `$ApJobOrder` (Global Constraints).
  - `Build-ApQueue -Config <hashtable> -Snapshots <hashtable[]> -State <hashtable> -Now <DateTimeOffset> -Phase 'plan'|'work'` → an ordered array of items: `@{ Repo; Number; Kind='pr'|'issue'|'story'; Jobs:[string[]]; StoryId:[string|null]; Model; PlanErrors:[array]; Stale:[bool]; CreatedAt }`. At most `run.max_tasks` items. Empty when paused.
  - Every item gets `Model`: `models.planner` for `plan_issue`, `models.reviewer` for a PR whose only job is `review_prs`, `models.knowledge` for `audit_knowledge`, Task 5B's value for stories, and `models.implementer` otherwise.

Rules, from the spec's "`autopilot queue`" section (exact):
- **In scope:** PRs whose base is in `pr_scope.base_branches`, and which carry `pr_scope.label` when it is non-empty. Drafts are skipped if `skip_drafts`; authors in `skip_authors` are skipped. Issues carry the `issues_to_prs.label`.
- **Agent's last activity** = the newest of: an agent note, an agent review, an agent commit.
- **Jobs:**
  - `fix_ci`: `HasWorkflows`, and any check has conclusion FAILURE/ERROR/TIMED_OUT/CANCELLED.
  - `fix_review_comments`: any non-agent comment (not a note, review or summary) newer than the agent's last note.
  - `update_from_main`: `BehindBy > 0`.
  - `review_prs`: head not starting with `branch_prefix`, and no agent review newer than the newest commit.
  - `merge`: `merge.allowed`; not a draft; (`only_agent_prs` → head starts with `branch_prefix`); (`require_label` empty or present); (`require_green_ci` → no CI, or all checks SUCCESS/SKIPPED/NEUTRAL).
  - **Plan phase only**, `plan_issue` (when `issues_to_prs.on`, and `RegistryText` is not `$null`). One of:
    - an issue with no plan comment, not labeled `agent:needs-info` or `agent:failed`;
    - an issue with `agent:needs-info` and a non-agent comment newer than the agent's last note;
    - an issue with `agent:replan`;
    - an issue whose plan fails `Test-ApPlan`, with `PlanErrors` set. Only if there is no earlier `plan=invalid` note since the last plan comment; otherwise it is skipped (Review Focus 6).
  - **Work phase**, `implement_story`: the `Runnable` items from `Select-ApRunnableStories`. The job is ranked as `implement_story:p0` for p0 stories.
  - **Work phase**, `audit_knowledge`: one item per repo (`Kind='issue'`, `Number=0`) when `Now - State.lastAudit[repo] ≥ knowledge.audit_every` (a missing entry counts as due) and `MergedSince` has a PR whose head doesn't start with `branch_prefix`.
  - A story's PR is a normal PR item (fix_ci, comments, …) with `StoryId` set from its `Autopilot-Story` line. The old issue-to-PR merging rule is gone.
  - Jobs whose `on` is false for the repo are removed. The item's jobs are sorted by `$ApJobOrder`. Items with no jobs are dropped.
- **Forks** (`IsCrossRepository`): jobs limited to `review_prs` (Review Focus 3).
- **Skips:**
  - `agent:working` and `UpdatedAt` newer than `Now - stale_after`. If older, the item is kept with `Stale=$true`.
  - The newest non-agent commit is less than 10 minutes old.
  - `agent:failed`, with no non-agent comment or commit newer than the agent's last note.
- **Order:** `Stale` first, then the index of the item's first job in `$ApJobOrder`, then `CreatedAt` ascending, then repo config order.

- [ ] **Step 1: Write the failing tests.** One snapshot fixture and one `It` per rule above, with exact expected `Jobs` arrays. For example:

```powershell
It 'collects all jobs for one PR in priority order' { (Build-ApQueue $cfg @($snapBusyPr) $state $now -Phase work)[0].Jobs | Should -Be @('fix_ci','fix_review_comments','update_from_main') }
It 'fork PR only gets review'      { (Build-ApQueue $cfgMergeOn @($snapFork) $state $now -Phase work)[0].Jobs | Should -Be @('review_prs') }
It 'no CI means no fix_ci and green-ci merge allowed' { (Build-ApQueue $cfgMergeOn @($snapNoCi) $state $now -Phase work)[0].Jobs | Should -Contain 'merge' }
It 'skips PR with human push 5 minutes ago' { Build-ApQueue $cfg @($snapFreshPush) $state $now -Phase work | Should -BeNullOrEmpty }
It 'stale working item comes first' { (Build-ApQueue $cfg @($snapMixed) $state $now -Phase work)[0].Stale | Should -BeTrue }
It 'unplanned issue is a plan item in plan phase only' {
  (Build-ApQueue $cfg @($snapNewIssue) $state $now -Phase plan)[0].Jobs | Should -Be @('plan_issue')
  Build-ApQueue $cfg @($snapNewIssue) $state $now -Phase work | Should -BeNullOrEmpty }
It 'no registry means no planning' { Build-ApQueue $cfg @($snapNoRegistry) $state $now -Phase plan | Should -BeNullOrEmpty }
It 'invalid plan re-planned once with errors' {
  $q = Build-ApQueue $cfg @($snapBadPlan) $state $now -Phase plan; $q[0].PlanErrors | Should -Not -BeNullOrEmpty
  Build-ApQueue $cfg @($snapBadPlanTwice) $state $now -Phase plan | Should -BeNullOrEmpty }
It 'p0 story ranks above review comments' { (Build-ApQueue $cfg @($snapP0AndComments) $state $now -Phase work)[0].Kind | Should -Be 'story' }
It 'story PR carries StoryId'   { (Build-ApQueue $cfg @($snapStoryPrFailingCi) $state $now -Phase work)[0].StoryId | Should -Be 's1' }
It 'audit only after human merges' {
  Build-ApQueue $cfg @($snapOnlyAgentMerges) $stateAuditDue $now -Phase work | Should -BeNullOrEmpty
  (Build-ApQueue $cfg @($snapHumanMerge) $stateAuditDue $now -Phase work)[0].Jobs | Should -Be @('audit_knowledge') }
It 'empty when paused' { Build-ApQueue $cfgPausedToday @($snapBusyPr) $state $now -Phase work | Should -BeNullOrEmpty }
It 'caps at max_tasks' { (Build-ApQueue $cfgMax2 @($snapMany) $state $now -Phase work).Count | Should -Be 2 }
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
  - `Invoke-ApQueueCommand [-Json] [-Phase plan|work] -Now <DateTimeOffset>` → exit code. The phase defaults to `work`. It writes briefs to `Runs\<run-id>\<owner>__<repo>#<n>[-<story>].md`. `run-id` = `yyyyMMdd-HHmmss` in the schedule timezone; the plan phase creates it and the work phase reuses it via `Runs\current`. It prints JSON `{ runId, phase, items:[{index, repo, number, kind, storyId, jobs, model, stale, brief, worktree}] }`, and writes the same JSON to `Runs\<run-id>\queue-<phase>.json`. Tasks 7B and 7C resolve `--item <run-id>/<index>` from that file, so the agent never passes paths. `worktree` is `Get-ApWorktreePath` for the item, which `autopilot worktree prepare` will create.
- Brief sections, in this order. Section order never varies, and absent sections are omitted. The brief is the **last** thing in a worker's prompt, so everything before it stays cacheable.
  1. `# <repo>#<n>: <title>` (story: `# <repo>#<n>/<story-id>: <story title>`)
  2. `## Jobs` (and `Model: <model>`)
  3. `## Story` (story items only: priority, size, touch, depends_on, root_cause, approach, test, done_when, verbatim from the plan)
  4. `## Plan errors` (plan items with `PlanErrors` only)
  5. `## Description`
  6. `## Linked issue` (story PRs: the issue, plus a link to its plan comment)
  7. `## Conversation` (chronological, every comment, review and inline comment, with author and time)
  8. `## Earlier agent notes` (all notes, oldest first)
  9. `## Changed files`
  10. `## Failing CI` (excerpt from `gh run view --log-failed`, last 200 lines, redacted; only when `fix_ci` is in Jobs)
  11. `## Workspace` (the item's worktree path, and the exact `autopilot sandbox run --item <id> -- setup|test|build` lines that apply to this repo; or "No sandbox: don't run code locally, rely on CI" when `image: none`)
  12. `## Knowledge` (paths, not contents:
      - `CLAUDE.md`, and `README.md` if present;
      - plan items: the registry;
      - story items and story PRs: **only** the cards of the story's `features`;
      - `audit_knowledge`: the registry, every card, and the `MergedSince` PRs not made by the agent.)

- [ ] **Step 1: Write the failing tests.**
  - Golden-file comparisons for a PR brief, a plan brief (with errors), a story brief and an audit brief.
  - A story brief lists only the cards of its features.
  - Two renders of the same item are byte-identical.
  - A brief containing a token in a comment comes out redacted.
  - `Invoke-ApQueueCommand -Json` with a mocked empty queue prints `"items":[]` and returns 0.
  - **Review Focus 1:** when `Get-ApRepoSnapshot` throws, the command returns **2**, writes to stderr, and writes **nothing** to stdout.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Wire `queue` into `Invoke-ApCli`.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: brief files and autopilot queue`

---

### Task 7A: `autopilot plan validate`, `autopilot scope`, `autopilot sweep`

**Files:**
- Create: `lib/scope.ps1`, `lib/cmd-plan.ps1`, `lib/cmd-scope.ps1`, `lib/cmd-sweep.ps1`, `tests/scope.Tests.ps1`, `tests/cmd-scope.Tests.ps1`, `tests/cmd-sweep.Tests.ps1`

**Interfaces:**
- Consumes: Tasks 5, 5A, 5B, `Invoke-ApExternal(Json)`.
- Produces:
  - `autopilot plan validate --repo <r> --file <path>`: the planner runs it on its YAML **before** posting. It reads the registry and file list via Task 5's functions and prints the errors. Exit codes: 0 valid, 1 invalid.
  - `Test-ApScope -ChangedFiles <string[]> -Touch <string[]> -AllowedExtra <string[]> -InFlight <array>` → `@{ Result='ok'|'widen'|'clash'; Outside:[string[]]; ClashWith:[array] }`. It is pure:
    - outside = changed files matching neither `Touch` nor `AllowedExtra`;
    - clash = any outside path that overlaps an in-flight story **other than this one**.
  - `autopilot scope --repo <r> --pr <n>`:
    - `ok` → exit 0, nothing posted;
    - `widen` → posts the note `<!-- autopilot:note story=<id> widen=<paths> -->`, exit 0;
    - `clash` → runs `gh pr ready --undo <n>`, adds `agent:replan` to the issue, posts a note naming the clashing story, exit **4**.
  - `autopilot sweep [--repo <r>]` (deterministic, run at the end of every run). For each open issue labeled `agent:planned` whose valid plan's stories **all** have merged `StoryPrs`, it comments "All stories merged: #a, #b", removes `agent:planned`, and closes the issue. It also removes `agent:replan` from issues whose newest plan comment is newer than that label's event. Finally it calls `Remove-ApWorktrees` (Task 7B) for worktrees of merged or closed PRs and those idle for more than 7 days. Exit 0.

- [ ] **Step 1: Write the failing tests.**
  - `Test-ApScope`:
    - inside → ok;
    - a test file outside the touch set but in `AllowedExtra` → ok;
    - a free outside file → widen;
    - an outside file overlapping another story's in-flight glob → clash (Review Focus 8).
  - `cmd-scope` with a mocked `gh`: clash → the exact `gh pr ready --undo` and label calls, exit 4; widen → one note with the marker attributes.
  - `cmd-sweep`:
    - 2 of 2 stories merged → close;
    - 1 of 2 → untouched;
    - an invalid plan → untouched.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `plan`, `scope` and `sweep` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: plan validate, scope check, sweep commands`

---

### Task 7B: Worktrees, one checkout per work item

**Files:**
- Create: `lib/worktree.ps1`, `lib/cmd-worktree.ps1`, `tests/worktree.Tests.ps1`

**Interfaces:**
- Consumes: `Get-ApPaths`, `Invoke-ApExternal`, the run's queue JSON (`Runs\<run-id>\queue.json`, which Task 7 now also writes).
- Produces:
  - `Get-ApWorktreePath -Workspace <string> -Repo <string> -Branch <string>` → `<workspace>\<owner>__<repo>\.wt\<branch with / and \ replaced by ->`. Pure. It throws on `..`, absolute or empty branch names.
  - `Get-ApItemBranch -Item <hashtable> -Config <hashtable>` → a story: `<branch_prefix>issue-<n>-<id>`; a PR: its head ref; a plan or audit item: `$null` (detached on the default branch, folder `_detached-<run-id>-<n>`).
  - `autopilot worktree prepare --item <run-id>/<index>` → prints the path. In the main clone it runs `git fetch --prune`, then one of:
    - `git worktree add -b <branch> <path> origin/<default>` for a new story;
    - `git worktree add <path> <branch>` for a PR;
    - `git worktree add --detach <path> origin/<default>` for a plan or audit item.
    An existing worktree for the branch is reused after `git -C <path> reset --hard origin/<branch>`, but only if it has **no** uncommitted changes. Otherwise it fails with exit 5, and the run lead marks the item `agent:failed` with a note.
  - `Resolve-ApItemWorktree -RunId -Index` → the path. Used by Task 7C. It verifies the resolved real path is under `<workspace>` (resolving junctions and symlinks).
  - `Remove-ApWorktrees -Snapshot <hashtable> -Now <DateTimeOffset>` → removes, with `git worktree remove --force` and then `git worktree prune`:
    - worktrees whose branch's PR is merged or closed;
    - detached ones older than 1 day;
    - any untouched for more than 7 days.
    It also runs `docker rm -f` on containers labeled `autopilot.item=<that item>`.

- [ ] **Step 1: Write the failing tests** with mocked `git`:
  - path naming (`agent/issue-12-s1` → `...\.wt\agent-issue-12-s1`);
  - `..` is refused;
  - new story, PR and detached commands are exact;
  - a dirty existing worktree → exit 5, and no reset;
  - a resolved path outside the workspace → throws;
  - sweep removes merged ones and keeps open ones.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `worktree` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: per-item git worktrees`

---

### Task 7C: `autopilot sandbox` (Docker builds and tests)

**Files:**
- Create: `lib/sandbox.ps1`, `lib/cmd-sandbox.ps1`, `tests/sandbox.Tests.ps1`, `tests/golden/sandbox-args-*.txt`

**Interfaces:**
- Consumes: `Get-ApRepoConfig`, `Resolve-ApItemWorktree`, `Protect-ApText`, `Invoke-ApExternal`.
- Produces:
  - `Get-ApSandboxSource -WorktreePath` → `@{ Kind='dockerfile'|'devcontainer'|'none'; Path }`. It prefers `.autopilot/Dockerfile`. A `.devcontainer/devcontainer.json` with `image` uses that image; with `build.dockerfile` it uses that Dockerfile. Anything else (features, compose) → `none`, with a reason.
  - `Get-ApSandboxImageTag -Repo -WorktreePath` → `autopilot/<owner>__<repo>:<first 12 hex of SHA-256 over the Dockerfile + every lockfile present>`. Lockfiles: package-lock.json, pnpm-lock.yaml, yarn.lock, poetry.lock, requirements*.txt, Cargo.lock, go.sum, Gemfile.lock.
  - `Get-ApSandboxRunArgs -Item -Repo -WorktreePath -Image -Phase 'setup'|'test'|'build'|'cmd' -Command <string[]> -Sandbox <hashtable>` → `[string[]]`, the **exact** `docker` arguments. Pure:
    - `run --rm --init --label autopilot.item=<id>`;
    - `--user 1000:1000 --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp:rw,exec,size=1g`;
    - `--cpus <cpus> --memory <memory> --memory-swap <memory> --pids-limit <pids>`;
    - `--network none` unless the phase is `setup` (which gets the default bridge);
    - `-v <worktree>:/work -v autopilot-cache-<owner>__<repo>:/cache -e HOME=/tmp -e npm_config_cache=/cache/npm -e PIP_CACHE_DIR=/cache/pip -w /work`;
    - then `<image> sh -c <setup|test|build string from config>`, or for `cmd`, the argv as given (no shell).
  - `autopilot sandbox build --item <id>` → builds the image if the tag is missing (`docker build -t <tag> -f <dockerfile> <worktree>`), and prints the tag.
  - `autopilot sandbox run --item <id> -- setup|test|build|<argv...>`:
    1. Builds if needed.
    2. Runs `docker` with those arguments and a kill at `sandbox.timeout`.
    3. Tees redacted output to `Runs\<run-id>\sandbox-<index>-<phase>.log` and prints the last 200 lines.
    4. Exits with the container's code: 124 on timeout, 6 for `image: none` ("No sandbox for this repo: rely on CI").
- Plan decision: `cmd` (an arbitrary argv) is allowed so agents can run one test file or a repro script. It always runs with `--network none`.

- [ ] **Step 1: Write the failing tests.**
  - Golden argument lists for setup, test and cmd.
  - Source detection for: a Dockerfile, a devcontainer with `image`, a devcontainer with `build.dockerfile`, a devcontainer with only features → `none`.
  - The tag changes when the lockfile changes and not when `src/` changes.
  - Review Focus 9, a table of hostile inputs, each refused or rendered safe:
    - an item whose worktree is a junction to `C:\`;
    - a `cmd` argv containing `-v C:\:/host` (it stays an argument to the container's program, after the image name);
    - a config `test: "x; docker ps"` (it runs inside `sh -c` in the container, with no socket);
    - `--privileged` never appears.
  - A timeout → exit 124 and the container is removed.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `sandbox` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot sandbox runs builds and tests in Docker`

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

### Task 9: Prompt templates, agent definitions and renderer (agent `model:` field needs Task 0 Step 5b)

**Files:**
- Create: `templates/run-prompt.md`, `templates/planner-prompt.md`, `templates/worker-prompt.md`, `templates/mapper-prompt.md`, `templates/agents/{planner,implementer,implementer-escalation,reviewer,explorer,knowledge}.md`, `lib/prompt.ps1`, `tests/prompt.Tests.ps1`, `tests/golden/prompt-*.md`, `tests/golden/agents-*/`

**Interfaces:**
- Consumes: the config (`Get-ApRepoConfig` for each repo).
- Produces: `New-ApPrompts -Config <hashtable>` → `@{ Run; Planner; Worker; Mapper; Agents=@{ <name> = <file text> } }`.
  - **Deterministic:** no dates, no machine names. Hashtable keys are iterated sorted. The same config renders byte-identical output (needed for caching).
  - **Agent definition files:**
    - each starts with the managed marker, then front matter `name`, `description`, `model` (from `models`) and `tools`;
    - the body is the matching prompt: planner → `Planner`; implementer, implementer-escalation and reviewer → `Worker`; knowledge → `Worker`; explorer → a short read-only prompt;
    - the explorer's `tools` exclude Edit and Write.
  - Which agent the run lead starts for an item: `plan_issue` → planner; a story with `Model == implementer_escalation` → implementer-escalation; a PR with only `review_prs` → reviewer; `audit_knowledge` → knowledge; otherwise → implementer.
  - The worker prompt includes a job section when that job is `on` in **any** repo. The brief's Jobs list restricts the work per item.
  - Job sections in the template are delimited by `<!-- job:<name> -->` … `<!-- /job -->`.
  - Placeholders: `{{branch_prefix}}`, `{{reviewers}}`, `{{merge_method}}`, `{{extra_instructions}}`, `{{stale_after}}`, `{{max_duration}}`, `{{task_timeout}}`.

**The run prompt must instruct, in order:**
1. `autopilot lock acquire`. Exit code 3 → stop.
2. **Plan phase:** `autopilot queue --phase plan --json`. Exit 2 → post nothing, run `autopilot lock release`, stop. For each item, one at a time:
   - add `agent:working`;
   - run `autopilot worktree prepare --item <run-id>/<index>`;
   - start the **planner** agent with the brief path and the run id;
   - remove `agent:working` when it returns.
3. **Work phase:** `autopilot queue --json`, with the same exit-2 handling.
4. If `post_summary`: comment the queue checklist (starting `<!-- autopilot:summary -->`) on each affected repo's `autopilot log` issue.
5. For each item, in order, keeping up to `{{parallel_lanes}}` story items running at once (other items run alone):
   - add `agent:working`;
   - run `autopilot worktree prepare --item <run-id>/<index>`. Exit 5 (a dirty worktree) → `agent:failed` plus a note, and move on;
   - start **the agent the mapping above names**, with the brief path and the run id;
   - wait up to `{{task_timeout}}`, then record the result;
   - for a story, run `autopilot scope --repo <r> --pr <n>` on its new PR. Exit 4 → record "re-plan".
6. Stop starting new items after `{{max_duration}}` or on a usage-limit error. Abandoned items get their label back plus a note.
7. `autopilot sweep`.
8. Update the summary.
9. `autopilot lock release`.

**The planner prompt must contain:**
- Read, in this order: the brief, `CLAUDE.md`, the registry, then **only** the cards of the features the issue concerns.
- Start the `explorer` agent for wide reading ("find all callers", "summarise this folder"). Prefer grep and symbol search over reading whole files.
- Find the root cause, or the design, **before** writing stories. Never edit code. Never push.
- If the issue can't be acted on: one comment saying what's missing (or that it's a duplicate or won't be fixed), the label `agent:needs-info`, and a note. Stop.
- Otherwise:
  1. Write the plan YAML (the spec schema, at most `{{max_stories}}` stories, the smallest touch sets that are honest).
  2. Run `autopilot plan validate --repo <r> --file <tmp>` and fix any errors.
  3. Post it as the plan comment (marker + yaml fence).
  4. Add `agent:planned`, and remove `agent:replan` and `agent:needs-info`.
  5. Post a note.
- If the brief has `## Plan errors`, fix exactly those. If validation still fails, post `<!-- autopilot:note plan=invalid -->` and add `agent:failed`.
- The safety paragraph and `{{extra_instructions}}`.

**The mapper prompt (`autopilot map`) must contain:**
- Draft `CLAUDE.md` (or extend the existing one without removing anything), `features.yaml`, and one card per feature under `{{cards_dir}}`. Use the card sections from the spec: purpose, entry points, key files, rules the code must keep, tests, pitfalls, lessons.
- Features are user-visible capabilities or clear modules, 5–25 per repo. Every registry path must exist.
- Don't change code. Don't commit. `autopilot map` validates and commits.

**The worker prompt must contain:**
- "Do exactly the jobs listed in the brief, in that order".
- Work **only** in the worktree named under `## Workspace`. Never touch the main clone or another worktree.
- **Never run builds, tests, installs or repo scripts directly.** Use the `autopilot sandbox run` lines in the brief (`setup` once, then `test`/`build`, or `-- <argv>` for one test file or a repro). Never call `docker` or `wsl`. With "No sandbox", don't run repo code at all: push and rely on CI, and say so in the note.
- Every commit message ends with `Autopilot-Run: <run-id>`.
- Never push to `main`; never force-push; never merge unless the brief lists `merge`.
- **`implement_story` section:**
  - Start from the `## Story` section, checking it against the code. Don't re-investigate what it already states.
  - Stay inside `touch`. If you must go outside it, say so in the note; `autopilot scope` decides what happens.
  - Write the story's test first.
  - Update the cards of the story's features **in the same PR** (key files, rules, and a "Lessons" line for any gotcha found).
  - Branch `{{branch_prefix}}issue-<n>-<story-id>`. PR body: `Autopilot-Story: #<n>/<story-id>` and `Part of #<n>`. Never "Closes".
  - The final note carries `story=<id> result=done|failed`.
- **`audit_knowledge` section:**
  - Compare the cards and the registry with the listed human-merged PRs.
  - Fix what's out of date on `{{branch_prefix}}knowledge-<yyyyMMdd>`, open a PR, and request `{{reviewers}}`.
  - Record the audit, even when nothing had drifted, by running `autopilot state audited --repo <r>`. That command writes `state.lastAudit[repo] = now`, so the agent never edits `state.json` itself.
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
  - Golden agent definition folders for (a), and for (d) `models.implementer: opus`, which changes only `implementer.md`.
  - Rendering the same config twice → identical bytes, and no `\d{4}-\d{2}-\d{2}` in the output.
  - The explorer's `tools` contain neither `Edit` nor `Write`.
  - The planner prompt contains "Never edit code" and the plan marker. The worker prompt contains `Autopilot-Story:` and "Part of #", and never "Closes #".
  - `New-ApPrompts` output contains no `{{`.
  - The worker prompt contains the exact markers and `Autopilot-Run:`.
  - When merge is off, the text "never merge" is present and there is no merge section.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Write the templates** (the copy follows the lists above) **and the renderer.** Add the placeholders `{{parallel_lanes}}`, `{{max_stories}}` and `{{cards_dir}}`.
- [ ] **Step 4: Run → PASS.** Read the golden files once yourself as prose. They are what the agents obey.
- [ ] **Step 5: Commit.** `feat: run-lead, planner, worker, mapper prompts and agent definitions`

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
  - `Get-ApRequiredLabels -RepoConfig <hashtable>` → `@(@{Name; Color; Description})`. Colours per hands-on-cloudroom.md: agent `0E8A16`, working `FBCA04`, done `5319E7`, failed `B60205`, reviewed `C5DEF5`, scope label `1D76DB`, planned `0052CC`, needs-info `D876E3`, replan `E99695`, plan-ok `2EA44F` (the last four are **plan decisions**).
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
  - `Get-ApDenyRules -Config <hashtable>` → `[string[]]`. It always includes the push-to-main and force-push rules, and rules denying direct `docker` and `wsl` commands. It includes the `gh pr merge` rule unless `merge.allowed` is true in at least one repo; the queue still controls per-repo merging. The **exact rule strings come from `docs/spike-results.md`**.
  - `Get-ApDenyRuleChanges -SettingsJson <string> -Managed <string[]> -Desired <string[]>` → a change list (`Area='claude-deny'`). It only adds and removes strings listed in state `managedDenyRules`.
  - `Get-ApRulesetPayload` → a hashtable for `POST repos/<r>/rulesets`: name `autopilot: protect main`, target branch `main` (the repo's default branch), with rules `deletion`, `non_fast_forward`, `pull_request` (0 approvals).
  - `Get-ApAgentShellSandboxSettings -Config` → `$null` when `sandbox.agent_shell` is off. Otherwise it returns the Claude Code sandbox settings block (exact keys from spike item 15): writes allowed in `<workspace>/**/.wt/**` and the temp folder; reads denied for `~/.config/gh`, `%APPDATA%\GitHub CLI`, `~/.claude*`, `~/.ssh`; the network allowlist is the union of the per-repo registries (default `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org`); `git`, `gh` and `autopilot` are excluded. It is applied as change `Area='claude-sandbox'`, managing only those keys.
  - `Invoke-ApChange` handles `claude-deny` (rewrites `permissions.deny` in the agent user's `~/.claude/settings.json`, keeping other keys) and `ruleset` (create or update by name). A 403/422 response becomes a **warning** finding; it never throws.

- [ ] **Step 1: Write the failing tests.**
  - Merge off → the rules include the merge rule.
  - Merge on in one repo → they don't.
  - The user's own deny rules are untouched when ours change.
  - An identical state produces no changes.
  - The deny rules include `docker` and `wsl`.
  - `agent_shell` off → no `claude-sandbox` change; on → the block matches a golden file, and unrelated keys in `settings.json` are untouched.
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
  - `Read-ApState` / `Save-ApState -State <hashtable>`. Shape: `{ agentUser, useCurrentAccount, logIssues:{repo:number}, managedDenyRules:[], managedAgentFiles:[], lastAudit:{repo:iso-date}, loopName, skippedSteps:[] }`. Also `autopilot state audited --repo <r>`, which sets `lastAudit[repo]` to now (used by `audit_knowledge`, Task 9).
  - `Get-ApApplyPlan -Config <hashtable> -State <hashtable>` → `@{ Findings; Changes; PromptDiffs }`. It also includes the clone step (`Area='clone'`) for repos missing from `workspace`.
  - `Invoke-ApApply [-Yes]` → exit code. It validates (offline and online); any error → print and exit 1. It prints the plan. With no changes and no prompt diffs, it prints "Nothing to change" and exits 0 **without asking**. Otherwise it asks Y/n (skipped by `-Yes`), executes the changes in order (clone, labels, log issues, prompts written to `Generated\{run,planner,worker,mapper}-prompt.md`, agent definitions, deny rules, ruleset, loop), and saves state.
  - **Agent definitions** (`Area='agent-def'`): write each `Agents` file to the agent user's `~/.claude/agents/<name>.md` when it differs. Only files listed in state `managedAgentFiles`, or new names that don't exist yet, are written. A file with our name but **without** the managed marker is left alone, and becomes an error finding ("rename your agent `<name>`").
  - Prompt diff: `git diff --no-index --color` between the existing generated file and a temporary new one.

- [ ] **Step 1: Write the failing tests** with the data-gathering functions mocked:
  - **Review Focus 5:** an unchanged world → "Nothing to change", **zero** calls to `Invoke-ApChange`, and no `Read-Host`.
  - A validation error → exit 1 and no changes.
  - The user answers `n` → zero `Invoke-ApChange` calls.
  - `-Yes` → every change is executed, in order.
  - Generated prompts and state are saved.
  - Agent definitions: a changed `models.implementer` → exactly one `agent-def` change; an existing unmanaged `planner.md` → an error finding and no overwrite.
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
- **03:** check `claude` and Cloudroom (install methods from the spike). Machine-wide tools, Docker included, are only version-checked here. Also check that `docker info` answers as the agent user. If it doesn't, the Do step starts Docker Desktop and waits up to 3 minutes; if the user isn't in `docker-users`, it prints the one admin command. When `sandbox.agent_shell` is on, check that `srt` is installed (spike item 15).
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
   3. `winget install --exact --id Git.Git`, `GitHub.cli`, `Microsoft.PowerShell` and `Docker.DockerDesktop`, each with `--scope machine --silent --accept-package-agreements --accept-source-agreements`, skipping any already present.
   4. `wsl --install --no-distribution` if WSL isn't present. If it reports a restart is needed, record that in `HKLM\SOFTWARE\autopilot\PendingRestart`, tell the owner to restart and run the line again as admin, and exit 0. The next run continues from here.
   5. `Add-LocalGroupMember -Group docker-users -Member <user>` (create the group if Docker Desktop hasn't yet).
   6. **Toolkit, machine-wide:** download `https://codeload.github.com/<Owner>/autopilot/zip/refs/heads/<Ref>` over HTTPS, unpack it to `%ProgramFiles%\autopilot` (replacing the old copy), write `<Ref>` and the commit SHA to `%ProgramFiles%\autopilot\VERSION`, and add the folder to the **machine** PATH once. The ACL is inherited from Program Files (the agent user can read and execute, not write); verify that with `Get-Acl`.
   7. `Install-Module powershell-yaml -Scope AllUsers -Force` via `pwsh` if it's missing.
   8. If the agent user's config has `sandbox.agent_shell: true` (or the owner answers yes to "Turn on Claude Code's sandbox for the agent's shell? (alpha on Windows)"): `npx @anthropic-ai/sandbox-runtime windows-install --skip-profile-grant`.
   9. `powercfg /change standby-timeout-ac 0`.
   10. Print "Sign in as <user> and run the same line again."
   11. Exit 0.
3. **User phase** (not elevated):
   1. If `pwsh`, `git`, `gh` or `docker` is missing, or `%ProgramFiles%\autopilot\VERSION` is missing or names a different ref → print "run the same line once more as admin" and stop.
   2. Run `pwsh -NoProfile -File "%ProgramFiles%\autopilot\autopilot.ps1" setup`.
   The user phase never downloads or writes the toolkit.
4. **Not elevated, with no agent user recorded and no admin phase done:** the "use this account anyway" choice from the spec. Record it in state via `pwsh autopilot.ps1 state set useCurrentAccount true`. Add that tiny subcommand to `Invoke-ApCli`.

- [ ] **Step 1: Write the failing tests.**
  - `tools/lint.ps1` runs PSScriptAnalyzer on `install.ps1` with `PSUseCompatibleSyntax` (TargetVersions `5.1`) and `PSUseCompatibleCmdlets` (`desktop-5.1.14393.206-windows`); the test asserts zero findings.
  - The pure helpers in `install.ps1` (`Test-ApWindowsSupported -Build -Is64`, `Get-ApToolkitUrl -Owner -Ref`, `Add-ApPathEntry -Current -Folder`, `Test-ApToolkitVersion -VersionText -Ref`) are tested by dot-sourcing with `$ApInstallNoMain = $true`. `Add-ApPathEntry` doesn't add duplicates. A pending-restart marker makes the admin phase resume at the step after WSL.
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
  - deny rules honoured in loops (from the spike result; if not → "enforcement is prompt-only");
  - per repo: `RegistryText` present (hint `autopilot map <repo>`), `Read-ApRegistry` without errors, every registry path and card file exists;
  - the agent definitions on disk match `New-ApPrompts().Agents` (hint `autopilot apply`), and model pinning works (spike item 12; if not → "all agents run on the run lead's model");
  - `docker info` answers as the agent user; per repo, the sandbox source is found (or `image: none` is shown as information) and `autopilot sandbox build` succeeds for the main clone;
  - the toolkit folder is **not** writable by the agent user (`Get-Acl`); if it is → not OK, "the agent could change its own sandbox wrapper";
  - when `sandbox.agent_shell` is on: `srt` is installed and Claude Code's sandbox settings match the config;
  - worktrees left over from merged or closed PRs → not OK, hint `autopilot sweep`;
  - issues stopped after two invalid plans, and stories stopped after two failures (`Waiting.Reason='failed-twice'`) → not OK, with links.
  - Two printed tables, information only (they don't affect the exit code):
    - **Models:** stage → configured model.
    - **Lanes:** in-flight stories with their touch sets, and `Waiting` stories with their reason and `BlockedBy`.

- [ ] **Step 1: Write the failing tests** with everything mocked:
  - all OK → exit 0;
  - one failed check → exit 1 and the hint is shown;
  - a skipped step appears;
  - a missing registry → not OK with the map hint;
  - the lanes table lists a story waiting on another story;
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
  0. Precondition: the repo has a registry. Otherwise print "run `autopilot map <repo>` first" and exit 1.
  1. Create an issue titled `autopilot test <yyyyMMdd-HHmm>`, with a body asking for one file `autopilot-test.md` containing "hello from autopilot", and the `issues_to_prs` label.
  2. Poll every 60 s, printing each transition: plan comment posted → `agent:planned` → a story PR with head `<branch_prefix>issue-<n>-s1` opened → a note with `result=done`. That means success, and the plan YAML is printed too. `agent:needs-info`, `agent:failed`, or the timeout → failure, showing the last handoff note.
  3. Offer cleanup: close the PR(s) and the issue, and delete the branch(es).

- [ ] **Step 1: Write the failing tests** with a mocked `gh` timeline:
  - no registry → exit 1 with the hint, and no issue created;
  - success path (plan, then story PR, then done note);
  - `agent:failed` path;
  - timeout path (with a short timeout and a mocked sleep);
  - cleanup only runs after a "yes".
- [ ] **Step 2: FAIL → Step 3: implement** (wire `test`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot test end-to-end check`

---

### Task 19A: `autopilot map` (code → knowledge layer; needs Task 0 Step 5b item 4)

**Files:**
- Create: `lib/cmd-map.ps1`, `tests/cmd-map.Tests.ps1`

**Interfaces:**
- Consumes: `New-ApPrompts().Mapper`, `Read-ApRegistry`, `Get-ApRepoSnapshot` (only for `RegistryText`), `Invoke-ApExternal`.
- Produces: `Invoke-ApMap -Repo <string> [-Refresh]` → exit code.
  1. If the registry already exists on the default branch and `-Refresh` isn't given → print "already mapped; use --refresh to propose updates", exit 0.
  2. In the clone: fetch, then check out a new `<branch_prefix>knowledge-map` from the default branch (if the branch exists, add a `-<yyyyMMdd>` suffix).
  3. Run Claude non-interactively, with the mapper prompt and `--model <models.mapper>`, in the clone. Use the exact command and permission flags from spike Step 5b item 4. Stream its output to the console and the log, redacted.
  4. **Verify, deterministically:** `features.yaml` parses with `Read-ApRegistry` without errors; every path matches at least one file; every card file exists; `git diff --name-only` touches only `CLAUDE.md`, `features.yaml`, `<cards_dir>/**` and `.autopilot/Dockerfile` (the last only when the repo had no Dockerfile and no `.devcontainer/`). If a Dockerfile was drafted, `autopilot sandbox build` must succeed on it. If any check fails → print the errors, leave the branch for inspection, exit 1.
  5. Commit (with the `Autopilot-Run: map-<timestamp>` trailer), push the branch, then open a PR titled "autopilot: knowledge layer" with `reviewers` requested and a body explaining that the owner's edits win. Print the PR URL.

- [ ] **Step 1: Write the failing tests** with mocked `claude`, `git` and `gh`:
  - an existing registry without `-Refresh` → no `claude` call;
  - mapper output with a registry path that doesn't exist → exit 1, and no push;
  - mapper output touching `src/app.ts` → exit 1 (it may only write the knowledge files);
  - the happy path → exactly one `gh pr create`, with the reviewers;
  - the `claude` call includes `--model opus` by default.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `map` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot map builds the knowledge layer`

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
- [ ] **Step 8:** Run `autopilot map <test repo>`. Review the PR: are the features sensible, and do the cards match the code? Edit what's wrong, then merge it.
- [ ] **Step 9:** Set `schedule.at` to 5 minutes from now, apply, then `autopilot test`. Watch:
  - the plan comment appear;
  - the queue comment appear on the `autopilot log` issue;
  - the story PR appear, with its feature card updated in the same PR;
  - the handoff note get written.
- [ ] **Step 10: Lanes.** Open two labeled issues that both need to change the same file, and one that needs a different file. After the next run:
  - exactly one of the first two has an open story PR;
  - the third has one too;
  - `autopilot doctor` lists the other story as waiting on `lane`.
  Merge the open PR. On the next run, the waiting story starts.
- [ ] **Step 10b: Sandbox.**
  1. Watch a story run: its log under `runs\` shows `autopilot sandbox run … setup` with network, then `test` with `--network none`.
  2. In an interactive Claude session as the agent user, ask it to run `docker ps`: it is refused by the deny rule.
  3. Check `docker ps -a`: no leftover containers after the run.
  4. Add a test that tries `curl https://example.com`. It fails inside the sandbox.
  5. If `sandbox.agent_shell` is on: ask the agent to read `gh`'s `hosts.yml`. It is blocked.
- [ ] **Step 11: Models.** In the usage view or logs (whatever spike item 12 found), confirm the planner ran on opus, the implementer on sonnet, and the explorer on haiku.
- [ ] **Step 12:** Record the results in `docs/pc-verification.md`, then commit and push.

```bash
git add -A && git commit -m "docs: PC verification results" && git push
```
