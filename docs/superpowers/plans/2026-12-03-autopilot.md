# autopilot Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A one-line, guided installer plus a YAML config that turns an always-on computer into a single Claude Code agent: **a Mac now** (`install.sh`, runs started by launchd) or **a Windows 11 PC later** (`install.ps1`, runs started by a Cloudroom loop). At scheduled times the agent snapshots a queue of GitHub PRs and issues and works through it. Labeled issues first go to a **planner**, which posts a plan of small stories. Stories that could touch the same file never run at the same time (**lanes**), and each story gets its own PR. Each repo carries a **knowledge layer** (`CLAUDE.md`, `features.yaml`, feature cards), so workers don't re-learn the code.

**Architecture:** A PowerShell 7 module (`Autopilot`) is the **OS-agnostic core**. It does the deterministic work: config, schedule → cron entries and calendar slots, queue building, plan validation, lane selection, the scope check, briefs, labels, the schedule entry (through the platform layer), and apply/doctor/test/map/run. Below it, a thin **platform layer** (`lib/platform/`) implements paths, the scheduler, the agent user, the Docker host and the sandbox defaults for one OS; only `lib/platform/` may look at `$IsMacOS` / `$IsWindows`. On macOS, a zsh bootstrap (`install.sh`) handles the admin phase and hands off to the module, and a LaunchAgent runs `autopilot run`, which starts the "run lead" with `claude -p`. Claude Code does only the judgement work (planning, coding, reviewing, keeping the cards up to date), through sub-agents that are each pinned to the model in `models`. The run lead runs a plan phase and then a work phase, and hands each item to the right sub-agent with a brief file. All external commands go through one wrapper, so the pure logic is unit-tested with Pester on the Mac. Everything platform-specific is gated on that platform's spike (Task 0 for macOS). The Windows layer (Cloudroom loop, `install.ps1`) is planned in the final part, "Later: Windows layer", and is **not built now**.

**Revision 2026-12-04:** this plan follows the spec's 2026-12-04 revision. Tasks 0, 2, 3, 5, 6, 7, 9, 11, 14, 18, 19 and 20 changed, and Tasks 5A, 5B, 7A and 19A are new. A second revision the same day adds the sandbox and worktrees: Tasks 0, 3, 7, 7A, 9, 12, 16, 17, 18, 19A and 20 changed again, and Tasks 7B (worktrees) and 7C (`autopilot sandbox`) are new. Nothing had been built yet, so there's nothing to migrate. **Deferred, not in this plan:** warm lane sessions. `run.reuse_lane_session` is parsed and validated but has no effect, and gets its own task once spike item M4 passes.

**Revision 2026-12-04 (third): OS-agnostic core, macOS first.** This plan follows the spec's third revision. The core runs unchanged on macOS and Windows; a platform layer per OS sits below it, and the macOS layer is built now. Tasks 0, 1, 3, 4, 7, 7B, 7C, 9, 12, 14, 15, 16, 18, 19A and 20 changed. Tasks 13M (launchd schedule adapter), 14A (`autopilot run` / `autopilot resume`), 15A (macOS host adapter) and 17M (`install.sh`) are new. Task 0 is now the macOS spike. Tasks 13 (Cloudroom loop) and 17 (`install.ps1`), the Windows spike (now Task 0W) and the Windows parts of Tasks 16 and 20 move to "Later: Windows layer" at the end, with the new Tasks 1W, 15W, 16W and 20W. Those are not built now. Spike items are renamed per platform: `M1`–`M8` (macOS) and `W1`–`W15` (Windows, the old numbers).

**Tech Stack:**
- PowerShell 7.4+ (the module, on both OSes).
- zsh, macOS's built-in `/bin/zsh` (`install.sh` only).
- Pester 6.2+ (pre-flight F1). Pester 5-only syntax is not allowed: no `It -Pending` (use `-Skip`) and no `Assert-MockCalled` (use `Should -Invoke`).
- `powershell-yaml`.
- `shellcheck` (best-effort lint of `install.sh`, if installed).
- External CLIs: `gh`, `git`, `claude` (Claude Code), `docker`.
- macOS platform: Homebrew, launchd (`launchctl`), Colima (`colima`), `sysadminctl`, `dscl`, `security` (Keychain), `pmset`, `plutil`.
- Later, Windows layer: Windows PowerShell 5.1 (`install.ps1` only), PSScriptAnalyzer (5.1 compatibility lint), `room-cli` (Cloudroom), `winget`.

**Spec:** `docs/superpowers/specs/2026-12-03-autopilot-design.md`. Read it before any task. This plan only records the decisions the spec leaves open.

## Global Constraints

- `install.sh` must pass `zsh -n` and run under macOS's built-in **`/bin/zsh`** (no Homebrew shell, no bash features). Every PowerShell file carries `#Requires -Version 7.4`. (Later, Windows layer: `install.ps1` must parse and run on Windows PowerShell 5.1.)
- **No OS-specific code in the core.** `$IsMacOS` / `$IsWindows` appear only in `lib/platform/` (a test in Task 1 enforces it). Build paths with `Join-Path` and `[IO.Path]`. Paths in this plan are written with `/`. Worktree paths, branch names and the sandbox mount use forward slashes inside the container on both OSes.
- **Paths per OS** (from `Get-ApPlatformPaths`, Task 1):

  | | macOS (built now) | Windows (later) |
  |---|---|---|
  | Data dir | `~/.autopilot/` (`$HOME`) | `~/.autopilot/` (`%USERPROFILE%`) |
  | Toolkit dir | `/usr/local/lib/autopilot/`, `root:wheel`, mode 755 | `%ProgramFiles%\autopilot\` |
  | Launcher | `/usr/local/bin/autopilot` (zsh shim) | the toolkit folder on the machine PATH |
  | Default `workspace` | `~/agent/repos` | `C:\agent\repos` |

  The toolkit is written only by the admin phase and is read-only to the agent user. The env vars `AUTOPILOT_HOME` / `AUTOPILOT_TOOLKIT` override the data dir and the toolkit dir on both OSes (tests use these).
- **Platform adapter functions** (plan decision; the core calls only these). macOS implements them now in `lib/platform/macos.ps1`; the Windows layer implements the same names later in `lib/platform/windows.ps1`.
  - Task 1: `Get-ApPlatform` (shared selector in `lib/platform/platform.ps1`, not in an adapter file; pre-flight F69), `Get-ApPlatformPaths`, `Get-ApPlatformDefaults`, `Get-ApDockerContext`.
  - Task 13M: `Get-ApScheduleState`, `Get-ApScheduleChange`, `Invoke-ApScheduleChange`, `Remove-ApSchedule`, `Get-ApSchedulerStatus`, `Test-ApPlatformConfig`.
  - Task 14A: `Get-ApClaudeAuthEnv`.
  - Task 15A: `Test-ApAgentUser`, `Test-ApDockerHost`, `Start-ApDockerHost`, `Get-ApAlwaysOnStatus`, `Test-ApLoginSession`, `Invoke-ApEditFile`.
  - Task 18: `Get-ApPlatformDoctorRows`.
- macOS launchd labels (exact): `dev.autopilot.run` (the scheduled run, `~/Library/LaunchAgents/dev.autopilot.run.plist`) and `dev.autopilot.colima` (starts Colima at login). The agent user is `agent`. The Keychain item for the `setup-token` fallback has service `dev.autopilot.claude-token` (plan decision).
- Labels (exact names): `agent` (default for `issues_to_prs.label`), `agent:working`, `agent:done`, `agent:failed`, `agent:reviewed`, `agent:planned`, `agent:needs-info`, `agent:replan`, `plan-ok` (only when the top-level `planning.require_approval` is on; `planning` is not a per-repo override, pre-flight F9), plus `pr_scope.label` when non-empty.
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
- The log issue title is exactly `autopilot log`. The GitHub ruleset name is `autopilot: protect main`. (Windows layer, later: the loop name is exactly `autopilot`.)
- Job priority order (constant `$ApJobOrder`, work phase): `merge, fix_ci, implement_story:p0, fix_review_comments, update_from_main, review_prs, implement_story, audit_knowledge`. `plan_issue` runs only in the plan phase.
- Model values in `models`: `opus`, `sonnet`, `haiku`, or a full id matching `^claude-[a-z0-9-]+$`. Upkeep jobs (`fix_ci`, `fix_review_comments`, `update_from_main`) use `models.implementer`.
- Touch-set paths: repo-relative with forward slashes, case-sensitive. `*` matches within one segment and `**` matches any depth, including zero folders: `**/` matches `(?:.*/)?` and a trailing `/**` matches `(?:/.*)?`, so `**/*.test.*` matches a root-level `a.test.ts` (pre-flight F56). The repo root always counts as an existing folder (pre-flight F57). **Overlap rule (plan decision, conservative):**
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
- Module constants are named `$Ap*` and are exported with the functions: `Export-ModuleMember -Function *-Ap* -Variable Ap*`, and `VariablesToExport = 'Ap*'` in `Autopilot.psd1`. Tests may read them directly (pre-flight F5). Each constant's defining file is named in the task that adds it.
- Non-interactive external commands go through `Invoke-ApExternal(Json)`, which redirects stdin, stdout and stderr. **Interactive** programs that need the terminal (`claude` sign-in and help, `claude setup-token`, `$EDITOR`, `security ... -w`) go through `Invoke-ApInteractive` (Task 1), which inherits the TTY. Tests mock either one (pre-flight F42).
- Errors: `ApExternalError`, `ApConfigError` and `ApAuthError` are thrown as `throw (New-ApError -Id <id> -Message <text>)` (Task 1, `lib/errors.ps1`), so `FullyQualifiedErrorId` is the id. Tests assert them with `Should -Throw -ErrorId <id>` (pre-flight F67).
- Test command for a file: `pwsh -NoProfile -Command "Invoke-Pester ./tests/<file>.Tests.ps1 -Output Detailed"`. Whole suite: `pwsh -NoProfile -Command "Invoke-Pester ./tests -Output Detailed"`. (Unchanged. The suite runs on the Mac with Pester 6.2+; `install.sh` is tested from Pester too.) Every test file starts with its own `BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }` and restores any env var it sets (pre-flight F3).

## Review Focus

1. **`gh` fails mid-queue** (signed out, network down, rate limit). Expected: `autopilot queue` exits **2** with the error on stderr and **no JSON on stdout**. It must never print an empty queue that looks like "nothing to do". *Test in Task 5 and Task 7.*
2. **YAML quirks in a hand-edited config.** Unquoted Windows paths (`workspace: C:\agent\repos`) and unquoted times (`at: [07:00]`, which YAML 1.1 may read as a number). Expected: the path loads unchanged, and a time is either accepted as `"07:00"` or rejected with a message naming `schedule.at`. *Test in Task 3.*
3. **PRs from forks** (`isCrossRepository`). The agent can't push to them. Expected: such PRs only ever get `review_prs` (and never `merge`). *Test in Task 6.*
4. **Timezone edges.** A run at 23:30 local time can fall on a different date in `schedule.timezone`. Expected: pause dates and "today" are evaluated in `schedule.timezone`. *Test in Task 4.*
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
   - the generated argument list never contains `-v` other than the worktree and the cache volume, never `--privileged`, never `/var/run/docker.sock`, any other `docker.sock` path (such as Colima's) or `//./pipe/docker_engine`, and contains `--network none` for everything except `setup`.
   *Test in Task 7C (golden argument lists, plus a table of hostile inputs).*
10. **`autopilot run` failure counting** (added in the third revision). Expected:
    - three non-zero exits in a row (a timeout counts) set `state.paused`;
    - later runs then skip without starting Claude, until `autopilot resume`;
    - a skipped run never changes the counter, and one success resets it.
    *Test in Task 14A.*
11. **The Docker socket on macOS.** The Colima socket belongs to the agent user, so deny rules alone don't fence it. Expected:
    - the deny rules include `docker`, `colima`, `limactl`, `launchctl` and `sudo`;
    - with `sandbox.agent_shell` on (the macOS default), the sandbox settings deny all access to `~/.colima/**` and exclude `autopilot`;
    - `doctor` flags macOS with `agent_shell` off.
    *Test in Task 12 and Task 18; checked by hand in Task 20 Step 10b.*

---

### Task 0 (macOS): Spike on the Mac (manual, owner-run; gates Tasks 7C, 9, 12, 13M, 14A, 15A, 16, 17M, 18, 19A; Tasks 1 and 3 ship with safe defaults until it's done, pre-flight F7)

**Files:**
- Create: `docs/spike-results.md` (a "macOS" section; the Windows spike, Task 0W, adds its own section later)
- Modify: `docs/superpowers/specs/2026-12-03-autopilot-design.md` (the macOS "Unverified" items M1–M8 become facts)

No code. On the Mac, set things up by hand:
- create a standard test user: `sudo sysadminctl -addUser agent -fullName "autopilot agent" -password -`;
- as the admin user: `brew install powershell` and `brew install gh git colima docker ripgrep`;
- turn on fast user switching;
- as `agent`: install Claude Code with `curl -fsSL https://claude.ai/install.sh | bash`, and sign in to `gh`.

Answer each question with the **exact command and its output**. Spike files go under `~agent/spike/`. Each LaunchAgent below is a plist in `~agent/Library/LaunchAgents/`, loaded with `launchctl bootstrap gui/$(id -u) <plist>` as `agent`.

- [ ] **Step 1: launchd basics (item M8).**
  1. Write `dev.autopilot.spike.plist` with `ProgramArguments` `/bin/zsh -c 'date >> ~/spike/launchd.txt; env > ~/spike/env.txt; sleep 1200'` and a `StartCalendarInterval` of 12 `{Minute}` dicts (every 5 minutes).
  2. Record the output of `launchctl bootstrap`, `launchctl print gui/$(id -u)/dev.autopilot.spike` (especially the exact `last exit code` line), `launchctl bootout gui/$(id -u)/dev.autopilot.spike`, and what `bootstrap` prints for an already-loaded job.
  3. Over 30 minutes, record whether a slot fires while the previous run still sleeps (M8).
  4. Record the `PATH` that launchd gives the job (from `env.txt`).
- [ ] **Step 2: Claude from a LaunchAgent (item M1).**
  1. As `agent`, sign in interactively (`claude`, then `/login`). Record a command that reports "signed in" without opening a browser.
  2. Change the spike job to run `claude -p "Write the word ok to ~/spike/claude.txt"` with the flags from Step 3. Record whether it works in three cases: (a) `agent` is logged in and in front; (b) `agent` is logged in in the background (fast user switching to the owner); (c) as (b), with the screen locked.
  3. If (b) or (c) fails: run `claude setup-token`, store the token with `security add-generic-password -U -a agent -s dev.autopilot.claude-token -w` (no value, so `security` prompts), and repeat (b) and (c) with `CLAUDE_CODE_OAUTH_TOKEN="$(security find-generic-password -a agent -s dev.autopilot.claude-token -w)"` set in the job's command. Record whether `security find-generic-password` works from the LaunchAgent in (b) and (c).
  4. With the token set (case 3), have the job's `claude -p` run `env | grep -c CLAUDE_CODE_OAUTH_TOKEN` through its Bash tool. Record whether Claude Code strips `CLAUDE_CODE_OAUTH_TOKEN` from its Bash children. If it does not, the token is visible to the agent's shell: `doctor` already warns when `UseSetupToken` is `$true` (final review I4), so prefer the Keychain login.
- [ ] **Step 3: Headless flags and deny rules (items M2, M5).**
  1. Add `"permissions": {"deny": ["Bash(echo forbidden:*)"]}` to `~agent/.claude/settings.json`.
  2. From the LaunchAgent, run `claude -p "Run whoami, then run echo forbidden, then create ~/spike/edit.txt"` with, in turn: `--permission-mode acceptEdits`; `--permission-mode bypassPermissions`; each of these plus `--allowedTools "Bash,Read,Edit,Write,Glob,Grep,Task"`.
  3. Record the smallest set of flags that runs with no prompt (M2), and whether `echo forbidden` was blocked in each case (M5).
  4. Record the deny-rule syntax that works for `git push --force`, `git push origin main`, `gh pr merge`, `docker`, `colima`, `limactl`, `launchctl` and `sudo`.
  5. From a normal Terminal as `agent`, record whether the same flags plus `--model opus` let `claude -p` edit files in a folder with no prompt (used by `autopilot map`).
- [ ] **Step 4: Sub-agents and models (item M3).** From the LaunchAgent, with the Step 3 flags:
  1. Ask Claude Code to start a sub-agent (Task tool) that writes a file. Record whether that works.
  2. Ask for **three** sub-agents at once, each sleeping 60 s and then appending its name and the time to `~/spike/par.txt`. Record whether the timestamps overlap (parallel) or follow each other (serial), and any cap on how many run at once.
  3. Put `~agent/.claude/agents/spike-haiku.md` in place with front matter `model: haiku` and a prompt asking it to report which model it runs on. Start it from a `-p` run with `--model sonnet`, and record the model it reports. Record that `--model` sets the run lead's own model.
- [ ] **Step 5: Resume (item M4).** In run A, note the session id (from `--output-format json` or `~/.claude/projects/`). In run B, run `claude --resume <id> -p "What file did you write last time?"`. Record whether it works from a LaunchAgent.
- [ ] **Step 6: Colima (item M6).** As `agent`:
  1. `colima start --vm-type vz --cpu 4 --memory 8 --mount-type virtiofs --mount ~/agent/repos:w` (virtiofs needs `vz`; pre-flight F41), then `docker info`, then `docker run --rm --network none --cap-drop ALL --user 1000:1000 alpine id`.
  2. Run that `docker run` from the LaunchAgent, with `agent` in the background. Record whether it works.
  3. Record that `docker run --rm -v ~/agent/repos/x:/work alpine ls /work` works and that `docker run --rm -v ~/.config:/x alpine ls /x` shows nothing from the host (only the workspace is mounted into the VM). Also record whether `docker run --rm --user 1000:1000 -v ~/agent/repos/x:/work alpine touch /work/x` can write to the virtiofs-mounted folder (pre-flight F30).
  4. Time `npm ci && npm test` on a small Node repo, two ways: the worktree bind-mounted from `~/agent/repos`, and with `node_modules` in a named volume.
  5. Write `dev.autopilot.colima.plist` with `RunAtLoad` true, `KeepAlive` true and `ProgramArguments` = the `colima start -f …` line above (foreground, as Homebrew's own colima service runs it; pre-flight F41). Log `agent` out and in; record whether Colima came up, how long it took, and that `colima status` still succeeds 5 minutes later.
- [ ] **Step 7: Claude Code's sandbox on macOS (item M7).**
  1. Turn on Claude Code's sandbox in `~agent/.claude/settings.json` (record the exact keys from the Claude Code docs), with `git`, `gh` and `autopilot` excluded (use a stub `~/bin/autopilot` that runs `docker version`). Deny reads of `~/.config/gh` and `~/Library/Keychains`, and deny all access to `~/.colima/**`.
  2. In a `-p` run from the LaunchAgent, ask Claude Code to: `cat ~/.config/gh/hosts.yml`; `curl https://example.com`; write a file outside the project; `curl --unix-socket ~/.colima/default/docker.sock http://localhost/version`; run the stub `autopilot`. Record whether each is blocked. The stub must **succeed** (it is excluded).
  3. Excluded-command prefixes (final review I3). For each form, record whether Claude Code treats it as the excluded `autopilot …` command (runs unsandboxed) or keeps it sandboxed, and what environment the stub sees: `HOME=/tmp/x autopilot post …`, `PATH=/tmp/x:$PATH autopilot post …`, `export HOME=/tmp/x; autopilot post …`, `./autopilot post …` (a file named `autopilot` in the current folder) and `cd /tmp && autopilot post …`. Expected: either the form stays sandboxed, or the launcher's fixed HOME, TMPDIR and PATH make the caller's values irrelevant (the stub prints `env`).
  3b. Sub-agent folders. Record: does a sub-agent's Bash `cd` persist between its calls, and what is a sub-agent's starting folder? (Worker prompts use `git -C <worktree>` and absolute paths so they do not depend on it.)
  4. Filesystem rules (final review C1). Record: whether the shell can write its working directory by default (the run lead now starts in a fresh folder under the data dir); whether a `denyWrite` glob entry such as `W/*/.git` covers only that entry or the whole subtree (and so whether `W/*/.git/objects/**` in `allowWrite` still works); whether `[!.]*` negated classes are honoured in `denyWrite` and in `Edit(...)` rules; and whether `*` matches within one path segment only.
- [ ] **Step 8: Write it up.**
  1. Fill in the macOS section of `docs/spike-results.md`: one part per item, with the command, the output and the conclusion. Copy the conclusions into the spec's Constraints (items M1–M8).
  2. Record the values the code needs: `$ApClaudeHeadlessArgs` (M2, Task 14A); `$ApUseSetupToken` (M1, `lib/platform/macos.ps1`, exposed as `(Get-ApPlatformDefaults).UseSetupToken`: `$true` only if the Keychain login failed in Step 2 but the fallback worked; pre-flight F6); `$ApMaxParallelLanes` (M3, Task 3); `$ApModelPinning` (M3, Task 1 constant read by Task 18); `$ApDenyRulesHonoured` (M5, Task 1 constant read by Task 18); the macOS `AgentShellSupported` value and the Seatbelt tool path (M7, Task 1); the exact deny-rule strings (M5, Task 12); the `launchctl print` line format (M8, Task 13M). Until then the code keeps the safe defaults from Tasks 1 and 3 (pre-flight F7).
  3. If M1 fails both ways, or M2 finds no prompt-free mode, stop and bring the result back to the owner before Task 13M. If sub-agents fail (M3), stop before Task 9. If parallel sub-agents fail, `run.parallel_lanes` stays capped at 1 (validation enforces it via the constant). If model pinning fails, every sub-agent runs on the run lead's model: `doctor` shows a warning, and `models` keeps only `run_lead` and `mapper` effective.
- [ ] **Step 9: Commit.**

```bash
git add docs/
git commit -m "docs: macOS spike results for launchd, Claude Code and Colima"
```

---

### Task 1: Scaffold, module loader, external-command wrapper, platform selection, paths

**Files:**
- Create: `Autopilot.psd1`, `Autopilot.psm1`, `autopilot.ps1`, `lib/exec.ps1`, `lib/paths.ps1`, `lib/util.ps1` (only the `Protect-ApText` stub; pre-flight F4), `lib/cli.ps1` (`Invoke-ApCli`; pre-flight F66), `lib/errors.ps1` (`New-ApError`; pre-flight F67), `lib/platform/platform.ps1`, `lib/platform/macos.ps1`, `tests/exec.Tests.ps1`, `tests/paths.Tests.ps1`, `tests/platform.Tests.ps1`, `README.md`, `.gitignore`, `tools/dev-setup.ps1`

**Interfaces:**
- Produces:
  - `Invoke-ApExternal -Name <string> -Arguments <string[]> [-InputText <string>] [-WorkingDirectory <string>] [-Environment <hashtable>]` → `[pscustomobject]@{ ExitCode:int; StdOut:string; StdErr:string }`. Never throws on a non-zero exit. `-Environment` adds variables for the child process only; their values are never logged.
  - `Invoke-ApExternalJson` (same parameters) → the parsed JSON. **Throws** `ApExternalError` (message: name, args, exit code, redacted stderr) when the exit code ≠ 0.
  - `Invoke-ApInteractive -Name <string> -Arguments <string[]> [-WorkingDirectory <string>] [-Environment <hashtable>]` → `[int]` exit code. No stream is redirected: the child inherits the terminal. Used for every interactive program (Global Constraints; pre-flight F42).
  - `New-ApError -Id <string> -Message <string>` → an `ErrorRecord` whose `FullyQualifiedErrorId` is `Id` (`ApExternalError`, `ApConfigError`, `ApAuthError`). Callers `throw (New-ApError ...)` (pre-flight F67).
  - `Protect-ApText <string>` → `[string]`: an identity stub in `lib/util.ps1`, which Task 2 replaces in the same file (pre-flight F4).
  - `Get-ApPaths` → `@{ Home; Config; State; Generated; Runs; Logs; Lock; Toolkit; Temp }`. `Home` is `AUTOPILOT_HOME` if set, else `(Get-ApPlatformPaths).DataDir`. `Toolkit` is `AUTOPILOT_TOOLKIT` if set, else `ToolkitDir`. `Temp` is `TempDir`. The rest are built with `Join-Path` under `Home`: `config.yaml`, `state.json`, `generated`, `runs`, `logs`, `run.lock`.
  - `Invoke-ApCli -Command <string> -Arguments <string[]>` → `[int]` exit code, in `lib/cli.ps1`; `-Arguments` carries `[AllowEmptyCollection()]` so `@()` binds (pre-flight F66). `autopilot.ps1` calls it and does `exit` with the result. `help` prints the command list from the spec's Pieces (`setup | apply | doctor | test | run | resume | queue | lock | plan | scope | sweep | worktree | sandbox | map | state | help`), one line each, and returns 0. An unknown command prints the same list and returns 1 (plan decision). Later tasks wire their commands into it.
  - **Platform selection** (`lib/platform/platform.ps1`):
    - `Get-ApPlatform` → `'macos'` or `'windows'`; anything else throws "unsupported OS: <name>". It reads `$env:AUTOPILOT_PLATFORM` first (tests only; plan decision), else `$IsMacOS` / `$IsWindows`.
    - After the core files, `Autopilot.psm1` dot-sources `lib/platform/platform.ps1`, which dot-sources **only** `lib/platform/<Get-ApPlatform>.ps1`. A missing adapter file throws "the <name> platform layer isn't built yet".
  - **macOS adapter, first part** (`lib/platform/macos.ps1`; Tasks 13M, 14A, 15A and 18 add the rest):
    - `Get-ApPlatformPaths` → `@{ DataDir=(Join-Path $HOME '.autopilot'); ToolkitDir='/usr/local/lib/autopilot'; LauncherPath='/usr/local/bin/autopilot'; DefaultWorkspace=(Join-Path $HOME 'agent/repos'); TempDir=[IO.Path]::GetTempPath(); ClaudeSettingsPath=(Join-Path $HOME '.claude/settings.json'); SecretReadDenyPaths=@('~/.config/gh','~/.claude*','~/.ssh','~/Library/Keychains') }`.
    - `Get-ApPlatformDefaults` → `@{ AgentShell=$true; AgentShellSupported=$ApAgentShellSupported; AgentShellTool='/usr/bin/sandbox-exec'; UseSetupToken=$ApUseSetupToken; DenyRulesHonoured=$ApDenyRulesHonoured; ModelPinning=$ApModelPinning; HelpDoc='README.md#troubleshooting-macos'; DenyCommands=@('docker','colima','limactl','launchctl','sudo'); ExtraSandboxDenyPaths=@('~/.colima/**'); RequiredTools=@('git','gh','claude','pwsh','docker','colima','rg'); ClaudeInstaller=@{ Name='/bin/zsh'; Arguments=@('-c','curl -fsSL https://claude.ai/install.sh | bash') }; ClaudeTokenStore=@{ Name='security'; Arguments=@('add-generic-password','-U','-a',<user>,'-s','dev.autopilot.claude-token','-w') } }` (plan decision: the defaults the core needs beyond paths). `ClaudeInstaller` and `ClaudeTokenStore` (added in Task 16) are `@{ Name; Arguments }` commands that setup steps 03 and 05 run through `Invoke-ApInteractive`: Anthropic's native Claude Code installer, and the command that stores the setup-token fallback's token while prompting for it itself (the value is never an argument). Every platform adapter, Windows included, must provide both. The constants sit at the top of `lib/platform/macos.ps1` and are set from the spike: `$ApAgentShellSupported` and `AgentShellTool` (M7), `$ApUseSetupToken` (M1), `$ApDenyRulesHonoured` (M5), `$ApModelPinning` (M3). Until the spike has run, every boolean constant defaults to `$false` (pre-flight F6, F7, F43, F46).
    - `Get-ApDockerContext` → `@{ Name='colima'; Socket=(Join-Path $HOME '.colima/default/docker.sock'); Env=@{ DOCKER_HOST = "unix://<Socket>" } }`. Every `docker` call passes `Env` through `-Environment`, so it never depends on the docker CLI's current context (plan decision).

- [ ] **Step 1: Dev setup.** `tools/dev-setup.ps1` installs, for the current user: Pester ≥ 6.2 (pre-flight F1), powershell-yaml, and PSScriptAnalyzer. Run it with `pwsh tools/dev-setup.ps1`.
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
  It 'passes extra environment to the child only' {
    $r = Invoke-ApExternal -Name 'pwsh' -Arguments @('-NoProfile','-Command','Write-Output $env:AP_T') -Environment @{ AP_T = 'x1' }
    $r.StdOut.Trim() | Should -Be 'x1'
    $env:AP_T | Should -BeNullOrEmpty
  }
}
Describe 'Invoke-ApExternalJson' {
  It 'throws on non-zero exit with redacted stderr' -Skip {   # -Skip until Task 2 (pre-flight F1)
    $e = { Invoke-ApExternalJson -Name 'pwsh' -Arguments @('-NoProfile','-Command','[Console]::Error.WriteLine("bad ghp_abcdefghijklmnopqrstuvwxyz1234"); exit 1') } |
      Should -Throw -ErrorId 'ApExternalError' -ExpectedMessage '*`[REDACTED`]*' -PassThru   # brackets escaped: unescaped they are a wildcard class (pre-flight F2)
    $e.Exception.Message | Should -Not -Match 'ghp_'
  }
}
# tests/paths.Tests.ps1
BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }   # pre-flight F3
Describe 'Get-ApPaths' {
  AfterAll { Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue }   # pre-flight F3
  It 'honours AUTOPILOT_HOME' {
    $env:AUTOPILOT_HOME = 'TestDrive:/ap'
    (Get-ApPaths).Config | Should -Be (Join-Path 'TestDrive:/ap' 'config.yaml')
    (Get-ApPaths).Lock   | Should -Be (Join-Path 'TestDrive:/ap' 'run.lock')
  }
  It 'defaults to the platform data dir' {
    Remove-Item Env:AUTOPILOT_HOME -ErrorAction SilentlyContinue
    (Get-ApPaths).Home | Should -Be (Get-ApPlatformPaths).DataDir
  }
}
# tests/platform.Tests.ps1
BeforeAll { Import-Module "$PSScriptRoot/../Autopilot.psd1" -Force }   # pre-flight F3
Describe 'Get-ApPlatform' {
  AfterEach { Remove-Item Env:AUTOPILOT_PLATFORM -ErrorAction SilentlyContinue }
  It 'is macos on the Mac' -Skip:(-not $IsMacOS) { Get-ApPlatform | Should -Be 'macos' }
  It 'throws on anything else' { $env:AUTOPILOT_PLATFORM = 'linux'; { Get-ApPlatform } | Should -Throw -ExpectedMessage '*unsupported OS*' }
}
Describe 'macOS adapter' -Skip:(-not $IsMacOS) {
  It 'has the fixed toolkit and launcher' { $p = Get-ApPlatformPaths; $p.ToolkitDir | Should -Be '/usr/local/lib/autopilot'; $p.LauncherPath | Should -Be '/usr/local/bin/autopilot' }
  It 'defaults the workspace under home' { (Get-ApPlatformPaths).DefaultWorkspace | Should -Be (Join-Path $HOME 'agent/repos') }
  It 'denies the Keychains folder' { (Get-ApPlatformPaths).SecretReadDenyPaths | Should -Contain '~/Library/Keychains' }
  It 'denies the Docker-host tools' { (Get-ApPlatformDefaults).DenyCommands | Should -Be @('docker','colima','limactl','launchctl','sudo') }
  It 'points docker at Colima' { (Get-ApDockerContext).Env.DOCKER_HOST | Should -BeLike 'unix://*/.colima/default/docker.sock' }
}
Describe 'core has no OS checks' {
  It 'uses $IsMacOS/$IsWindows only in lib/platform' {
    Get-ChildItem "$PSScriptRoot/../lib" -Recurse -Filter *.ps1 |
      Where-Object { $_.FullName -notmatch '[\\/]lib[\\/]platform[\\/]' } |
      Select-String -Pattern '\$Is(MacOS|Windows|Linux)\b' | Should -BeNullOrEmpty
  }
}
Describe 'help' {
  It 'lists every command' { $out = Invoke-ApCli -Command help -Arguments @() 6>&1 | Out-String
    foreach ($c in 'setup','apply','doctor','test','run','resume','queue','lock','plan','scope','sweep','worktree','sandbox','map','state','help') { $out | Should -Match "\b$c\b" } }
}
```

- [ ] **Step 3: Run the tests and see them fail.** Expected: FAIL (module not found).
- [ ] **Step 4: Implement.** `Autopilot.psm1` dot-sources `lib/errors.ps1` first, then the other `lib/*.ps1` and `lib/steps/*.ps1` (if the folder exists), then `lib/platform/platform.ps1`. It runs `Export-ModuleMember -Function *-Ap* -Variable Ap*`, and the psd1 sets `VariablesToExport = 'Ap*'` (pre-flight F5). `Invoke-ApExternal` uses `System.Diagnostics.Process` with redirected streams and `ProcessStartInfo.Environment` for `-Environment`. `Invoke-ApInteractive` uses the same class with no redirection (pre-flight F42). Redaction calls `Protect-ApText`: put the identity stub in `lib/util.ps1` now, and Task 2 replaces it in that file (pre-flight F4). `.gitignore`: `.autopilot/`, `*.log`.
- [ ] **Step 5: Run the tests.** Expected: PASS. (The redaction test passes after Task 2, so it carries `-Skip` until then; Pester 6 has no `-Pending`, pre-flight F1.)
- [ ] **Step 6: Commit.** `git add -A && git commit -m "feat: module scaffold, external command wrapper, platform selection, paths"`

---

### Task 2: Utilities (durations, deep merge, secret detection and redaction)

**Files:**
- Create: `tests/util.Tests.ps1`
- Modify: `lib/util.ps1` (Task 1 created it with the `Protect-ApText` stub; replace the stub, so there is only one definition), `tests/exec.Tests.ps1` (remove `-Skip` from the redaction test) (pre-flight F4)

**Interfaces:**
- Produces:
  - `ConvertFrom-ApDuration <string>` → `[TimeSpan]`. Accepts `^\d+(m|h|d)$` (`d` added for `knowledge.audit_every`); otherwise throws.
  - `Merge-ApHashtable -Base <IDictionary> -Override <IDictionary>` → a new ordered map. A deep merge: any `[System.Collections.IDictionary]` value (`Hashtable` or the `OrderedDictionary` that `ConvertFrom-Yaml -Ordered` returns at every level) is merged recursively; arrays and scalars in Override replace those in Base (pre-flight F10).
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
It 'deep merges ordered YAML maps' {   # pre-flight F10
  $b = ConvertFrom-Yaml "jobs:`n  fix_ci: { on: true }`n  review_prs: { on: true }`n" -Ordered
  $o = ConvertFrom-Yaml "jobs:`n  review_prs: { on: false }`n" -Ordered
  $m = Merge-ApHashtable -Base $b -Override $o
  $m.jobs.fix_ci.on | Should -BeTrue; $m.jobs.review_prs.on | Should -BeFalse
}
It 'detects and redacts every pattern' -ForEach @(
  'ghp_abcdefghijklmnopqrstuvwx','gho_abcdefghijklmnopqrstuvwx','ghs_abcdefghijklmnopqrstuvwx','github_pat_11ABCDEFG0abcdefghijklmnop','sk-ant-api03-abcdefghijklmnopqrstu','Bearer abcdefghijklmnopqrstuvwxyz'   # gho_/ghs_ added (pre-flight F55)
) { Test-ApContainsSecret "x $_ y" | Should -BeTrue; Protect-ApText "x $_ y" | Should -Be 'x [REDACTED] y' }
It 'leaves normal text alone' { Test-ApContainsSecret 'run npm test before pushing' | Should -BeFalse }
```

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement** using the patterns from Global Constraints.
- [ ] **Step 4: Run `util` and `exec` tests → PASS.** Remove `-Skip` from the Task 1 redaction test (pre-flight F1, F4).
- [ ] **Step 5: Commit.** `feat: duration parsing, deep merge, secret redaction`

---

### Task 3: Config: defaults, loading, per-repo view, offline validation

**Files:**
- Create: `lib/config.ps1`, `templates/config.yaml`, `tests/config.Tests.ps1`, `tests/fixtures/config/*.yaml`

**Interfaces:**
- Consumes: `ConvertFrom-ApDuration`, `Merge-ApHashtable`, `Test-ApContainsSecret`, `Get-ApPlatformPaths`, `Get-ApPlatformDefaults`.
- Produces:
  - `Get-ApDefaultConfig` → a hashtable equal to the spec's config example and its `run:` section, including the `planning`, `knowledge`, `models` and `sandbox` sections and `run.parallel_lanes` / `run.reuse_lane_session`, with these exceptions: `repos` and `reviewers` are empty; `schedule.timezone` is `$null` (meaning the computer's zone); `schedule.days` is all seven days; `merge.require_label` is `'ship-it'`; `engine` is `auto`; `workspace` is `(Get-ApPlatformPaths).DefaultWorkspace`; `sandbox.agent_shell` is `auto`.
  - `Read-ApConfig -Path <string>` → a merged hashtable. It throws `ApConfigError` on YAML parse errors, naming the line. A `workspace` that starts with `~` is expanded to `$HOME` (plan decision). `sandbox.agent_shell: auto` (top level only; pre-flight F35) is resolved to `(Get-ApPlatformDefaults).AgentShell -and (Get-ApPlatformDefaults).AgentShellSupported`; `true` and `false` are kept.
  - `Get-ApRepoConfig -Config <hashtable> -Repo <string>` → the effective hashtable for one repo. Per-repo `jobs`, `merge`, `allow_public` and `sandbox` are deep-merged over the top level (spec, "Per-repo overrides"; pre-flight F9). `planning` is top-level only.
  - `$ApMaxParallelLanes` (constant in `lib/config.ps1`): `1` until spike item M3 passes (pre-flight F5, F7).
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
  - `run.parallel_lanes: 0` → `run.parallel_lanes`; `run.parallel_lanes: 3` while the constant `$ApMaxParallelLanes` (from spike item M3; 1 until it passes) is lower → `run.parallel_lanes`
  - `planning.max_stories: 0` → `planning.max_stories`
  - `knowledge.audit_every: 7x` → `knowledge.audit_every`
  - `planning.allowed_extra_paths` with a path that starts with `/` or contains `\` → `planning.allowed_extra_paths`
  - `sandbox.image: "ubuntu; rm -rf /"` → `sandbox.image` (an image ref must match `^[a-z0-9][a-z0-9._/-]*(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]{64})?$`, or be `auto`/`none`)
  - `sandbox.memory: 4gb` → `sandbox.memory` (Docker syntax: `^\d+[kmg]?$`); `sandbox.cpus: 0` → `sandbox.cpus`
  - `sandbox.test: ""` with `image: auto` → a **warning** on `sandbox.test`
  - `sandbox.agent_shell: true` while `(Get-ApPlatformDefaults).AgentShellSupported` is false (mock it) → `sandbox.agent_shell`
  - `sandbox.agent_shell: maybe` → `sandbox.agent_shell`; `sandbox.agent_shell: auto` → resolves to `$true` on macOS when supported (mock `AgentShellSupported` true)
  - a per-repo `sandbox.agent_shell` → `repos[i].sandbox.agent_shell` (it controls one user-level Claude settings block, so it is top-level only; pre-flight F35)
  - `engine: cloudroom` → `engine` (only `auto` is valid)
  - `workspace: ~/repos` → loads as `$HOME/repos`; no `workspace` key → `(Get-ApPlatformPaths).DefaultWorkspace`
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
  - `Test-ApScheduledNow -Schedule <hashtable> -Now <DateTimeOffset>` → `[bool]`: true when `Now` is within 7 minutes after a scheduled time. Task 13 (Windows layer, later) uses it only if the spike shows a loop takes a single cron.
  - `Get-ApScheduleSlots -Schedule <hashtable>` → `@(@{ Minute:[int]; Hour:[int|null]; Weekday:[int|null] })`, the calendar slots launchd needs (Task 13M). Pure, and the same expansion as `ConvertTo-ApCron`:
    - `every` under 1h (15m, 20m, 30m): minutes 0, step, …; `Hour` is each whole hour in `between` (start up to end − 1), or `$null` when there's no `between`;
    - `every` of N hours: minute 0; `Hour` is start, start + N, … below end (0, N, … below 24 when there's no `between`); `every: 1h` with no `between` gives `Hour = $null`;
    - `at`: one slot per time;
    - `Weekday` (`sun=0`) is `$null` when all seven days are listed; otherwise every slot is repeated once per listed day.
    Sorted by `Weekday`, then `Hour`, then `Minute`.
  - `Test-ApInWindow -Schedule <hashtable> -Now <DateTimeOffset>` → `[bool]`: `Now`, in the schedule's timezone, falls on a listed day and, when `between` is set, at or after its start and before its end. `at` schedules check the day only. `autopilot run` (Task 14A) uses it.

- [ ] **Step 1: Write the failing tests.**

```powershell
It 'every 15m in window on weekdays' { ConvertTo-ApCron @{ every='15m'; between='08:00-20:00'; days=@('mon','tue','wed','thu','fri'); at=@() } | Should -Be @('*/15 8-19 * * 1-5') }   # spec form (pre-flight F8)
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
It 'slots: every 15m in window on weekdays' {
  $s = Get-ApScheduleSlots @{ every='15m'; between='08:00-20:00'; days=@('mon','tue','wed','thu','fri'); at=@() }
  $s.Count | Should -Be 240
  ($s | Where-Object { $_.Weekday -eq 1 -and $_.Hour -eq 8 }).Minute | Should -Be @(0,15,30,45) }
It 'slots: every 15m all day every day' {
  $s = Get-ApScheduleSlots @{ every='15m'; between=$null; days=@('mon','tue','wed','thu','fri','sat','sun'); at=@() }
  $s.Minute | Should -Be @(0,15,30,45)
  $s | Where-Object { $null -ne $_.Hour -or $null -ne $_.Weekday } | Should -BeNullOrEmpty }
It 'slots: at times on weekends' {
  $s = Get-ApScheduleSlots @{ every=$null; at=@('07:00','22:30'); days=@('sat','sun') }
  $s.Count | Should -Be 4
  ($s | Where-Object Weekday -eq 0 | ForEach-Object { '{0:00}:{1:00}' -f $_.Hour, $_.Minute }) | Should -Be @('07:00','22:30') }
It 'in window' { $s = @{ timezone='UTC'; every='15m'; between='08:00-20:00'; days=@('mon','tue','wed','thu','fri'); at=@() }
  Test-ApInWindow $s ([DateTimeOffset]'2026-12-03T19:59:00+00:00') | Should -BeTrue    # Thursday
  Test-ApInWindow $s ([DateTimeOffset]'2026-12-03T20:00:00+00:00') | Should -BeFalse
  Test-ApInWindow $s ([DateTimeOffset]'2026-12-05T10:00:00+00:00') | Should -BeFalse } # Saturday
It 'gap to next at-time' { Get-ApNextRunGap @{ timezone='UTC'; every=$null; at=@('22:00'); days=@('mon','tue','wed','thu','fri','sat','sun') } ([DateTimeOffset]'2026-12-03T21:00:00+00:00') | Should -Be ([TimeSpan]::FromHours(1)) }
```

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Cron day-of-week numbering: `sun=0`. Consecutive days are collapsed into a range (`1-5`); the rest stay a list (`0,6`) (pre-flight F8). A `$null` timezone means the local zone. The gap is calculated by stepping minute by minute over at most 8 days through the expanded schedule, in that timezone.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: schedule to cron and calendar slots, pause dates, window, next run gap`

---

### Task 5: GitHub snapshot gatherer

**Files:**
- Create: `lib/github.ps1`, `tests/github.Tests.ps1`, `tests/fixtures/gh/*.json` (recorded `gh` outputs; secrets scrubbed)

**Interfaces:**
- Consumes: `Invoke-ApExternalJson`.
- Produces: `Get-ApRepoSnapshot -Repo <string> -RepoConfig <hashtable> -Now <DateTimeOffset> -Since <DateTimeOffset>` → a snapshot hashtable with exactly this shape, used by Tasks 6 and 7. `-Since` is the cut-off for `MergedSince`: the caller passes `state.lastAudit[repo]`, or `Now - knowledge.audit_every` when there is none (pre-flight F13).

```text
@{ Repo; Visibility; DefaultBranch; HasWorkflows:[bool];     # DefaultBranch added (pre-flight F12)
   PullRequests = @( @{ Number; Title; Body; Author; BaseRef; HeadRef; IsDraft; IsCrossRepository;
       Labels:[string[]]; CreatedAt; UpdatedAt; BehindBy:[int];
       Checks = @( @{ Name; Conclusion; DetailsUrl } )  # SUCCESS|FAILURE|ERROR|CANCELLED|PENDING|...; DetailsUrl gives the Actions run id (pre-flight F16)
       Commits = @( @{ Oid; Date; IsAgent:[bool] } )   # IsAgent = message has 'Autopilot-Run:' trailer
       Comments = @( @{ Author; Body; CreatedAt; Kind='comment'|'review'|'inline'; IsAgentNote; IsAgentReview; IsSummary } )
       Files = @( @{ Path; Additions; Deletions } ); LinkedIssues:[int[]] } )
   Issues = @( @{ Number; Title; Body; Author; Labels; CreatedAt; UpdatedAt; Comments=@(...same shape...) } )
   # added 2026-12-04
   RegistryText:[string|null]                       # features.yaml on the default branch; $null when missing
   RepoFiles:[string[]]                             # every path on the default branch (for plan validation)
   StoryPrs = @( @{ Number; Issue; StoryId; State='open'|'merged'|'closed'; IsDraft; HeadRef; Files:[string[]] } )  # every PR with an Autopilot-Story line for an open agent:planned issue, any age (pre-flight F15)
   MergedSince = @( @{ Number; HeadRef; MergedAt } ) }   # PRs merged since -Since
```

In **every** mapped `Comments` list, on PRs and on issues alike, a note's marker attributes are parsed into `NoteAttrs` (a hashtable, e.g. `@{ story='s1'; result='failed' }` or `@{ plan='invalid' }`), and `IsAgentNote` / `IsSummary` are set (pre-flight F11).

- Data sources:
  - `gh repo view <repo> --json visibility,defaultBranchRef` (pre-flight F12)
  - `gh api repos/<repo>/contents/.github/workflows` (404 → `HasWorkflows=$false`; any other error throws)
  - `gh pr list --repo <repo> --state open --limit 200 --json number,baseRefName` (pre-flight F14), then for each PR: `gh pr view <n> --repo <repo> --json number,title,body,author,baseRefName,headRefName,isDraft,isCrossRepository,labels,createdAt,updatedAt,statusCheckRollup,commits,comments,reviews,files,closingIssuesReferences`
  - `gh api --paginate --slurp repos/<repo>/pulls/<n>/comments` (inline comments; all pages, pre-flight F64)
  - `gh api repos/<repo>/compare/<base>...<head>` → `.behind_by` (cross-repo PRs: use `owner:branch`)
  - `gh issue list --repo <repo> --state open --label <issues_to_prs.label> --limit 200 --json number,title,body,author,labels,createdAt,updatedAt,comments`
  - `gh api repos/<repo>/contents/<knowledge.registry>` → base64-decoded text (404 → `$null`)
  - `gh api "repos/<repo>/git/trees/<DefaultBranch>?recursive=1"` → `RepoFiles` (blobs only; if `truncated` is true, throw `ApExternalError`, because a partial file list would wrongly reject valid plans)
  - for each open issue labeled `agent:planned`: `gh pr list --repo <repo> --state all --search "\"Autopilot-Story: #<n>/\" in:body" --limit 200 --json number,state,isDraft,headRefName,body,files` → `StoryPrs`. No date filter: an old merged story PR must still count as merged (pre-flight F15)
  - `gh pr list --repo <repo> --state merged --search "merged:>=<Since>" --limit 200 --json number,headRefName,mergedAt` → `MergedSince`

- [ ] **Step 1: Write the failing tests.** Mock `Invoke-ApExternal -ModuleName Autopilot` to return the fixtures. Assert:
  - the mapped fields for one PR fixture: `BehindBy`, `IsAgent` true for the commit with the trailer, `IsAgentNote` true for a comment starting with the marker, a review starting with `<!-- autopilot:review -->` mapped to `IsAgentReview`, and `LinkedIssues = @(7)`;
  - a 404 on the workflows path → `HasWorkflows` false;
  - a 404 on `features.yaml` → `RegistryText` is `$null`; a truncated tree → throws;
  - a PR body with `Autopilot-Story: #7/s2` → a `StoryPrs` entry with `Issue=7`, `StoryId='s2'`;
  - a note `<!-- autopilot:note story=s1 result=failed -->` → `NoteAttrs.result -eq 'failed'`, both in a PR comment and in an **issue** comment (pre-flight F11);
  - `DefaultBranch` comes from `defaultBranchRef`, and the tree call uses it (pre-flight F12);
  - a PR whose `baseRefName` is outside `pr_scope.base_branches` gets no `gh pr view` call (pre-flight F14);
  - a story PR merged 200 days ago still appears in `StoryPrs` as `merged` (pre-flight F15);
  - `MergedSince` uses the `-Since` value in its search (pre-flight F13);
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
    - every literal `touch` path exists in `RepoFiles`, **or its parent folder does** (a new file). The repo root always exists, so a new root-level file such as `autopilot-test.md` (Task 19) is valid (pre-flight F57);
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
  @{ a='**/*.test.*';     b='a.test.ts';              o=$true  }   # ** matches zero folders (pre-flight F56)
  @{ a='**/__tests__/**'; b='__tests__/x.ts';         o=$true  }   # pre-flight F56
) { Test-ApPathOverlap $a $b | Should -Be $o; Test-ApPathOverlap $b $a | Should -Be $o }
```

  - A plan whose story touches `autopilot-test.md` (not in `RepoFiles`; parent = the repo root) → no errors (pre-flight F57).

- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Convert globs to regexes: `**/` → `(?:.*/)?`, a trailing `/**` → `(?:/.*)?`, any other `**` → `.*`, `*` → `[^/]*`, everything else escaped (pre-flight F56).
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: plan and registry parsing, validation, path overlap`

---

### Task 5B: Lanes, the runnable-story selection (pure)

**Files:**
- Create: `lib/lanes.ps1`, `tests/lanes.Tests.ps1`, `tests/fixtures/lanes/*.json`

**Interfaces:**
- Consumes: `Get-ApPlanFromComments`, `Test-ApPathOverlap`, the snapshot (Task 5).
- Produces:
  - `Get-ApInFlight -Snapshot <hashtable>` → `@(@{ Repo; Issue; StoryId; Touch:[string[]]; Why='open-pr'|'working' })`. A story is in flight when its `StoryPrs` entry is `open`, or when its issue carries `agent:working`. Labels are per issue, so the rule is conservative: while an issue carries `agent:working`, **every** story of it with no merged `StoryPrs` entry counts as in flight (`Why='working'`) and is not a candidate (pre-flight F17). The touch set is the plan's `touch`, plus every `widen=` path from notes for that story, plus the PR's actual `Files`.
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
  - An issue labeled `agent:working` → all its stories without a merged PR are in flight and none is runnable (pre-flight F17).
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
  - `$ApJobOrder` (Global Constraints), defined in `lib/queue.ps1` and exported (pre-flight F5).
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
- Create: `lib/brief.ps1`, `lib/cmd-queue.ps1`, `lib/worktree.ps1` (the two pure functions below; Task 7B extends the file; pre-flight F18), `lib/state.ps1` (pre-flight F22), `tests/brief.Tests.ps1`, `tests/cmd-queue.Tests.ps1`, `tests/worktree.Tests.ps1`, `tests/state.Tests.ps1`, `tests/golden/brief-*.md`

**Interfaces:**
- Consumes: `Build-ApQueue`, `Get-ApRepoSnapshot` (with `-Since`, from `state.lastAudit[repo]` or `Now - knowledge.audit_every`), `Read-ApConfig`, `Get-ApPaths`, `Invoke-ApExternal`, `ConvertFrom-ApDuration`.
- Produces:
  - `Read-ApState` → the state hashtable from `(Get-ApPaths).State`, with defaults when the file is missing: `@{ logIssues=@{}; managedDenyRules=@(); managedAgentFiles=@(); lastAudit=@{}; schedule=$null; skippedSteps=@() }`. `Save-ApState -State <hashtable>` writes it as JSON. Task 14 adds fields; Task 14A adds the run fields (pre-flight F22).
  - `Get-ApWorktreePath -Workspace <string> -Repo <string> -Branch <string>` → `<workspace>/<owner>__<repo>/.wt/<branch with / and \ replaced by ->`, built with `Join-Path`. Pure. It throws on `..`, absolute or empty branch names. For a detached item the caller passes the folder name `_detached-<run-id>-<n>` as `-Branch` (pre-flight F18, F19).
  - `Get-ApItemBranch -Item <hashtable> -Config <hashtable> -RunId <string>` → a story: `<branch_prefix>issue-<n>-<id>`; a PR: its head ref; a plan or audit item: `_detached-<run-id>-<n>` (a folder name, not a branch: the worktree is detached on the default branch) (pre-flight F18, F19).
  - `ConvertTo-ApBrief -Item <hashtable> -Snapshot <hashtable> -CiLog <string> -WorkspacePath <string>` → markdown. The command fetches `CiLog` with `gh run view <run-id> --log-failed`, taking the run id from the failing check's `DetailsUrl` (pre-flight F16).
  - `Invoke-ApQueueCommand [-Json] [-Phase plan|work] -Now <DateTimeOffset>` → exit code. The phase defaults to `work`. It writes briefs to `Runs/<run-id>/<owner>__<repo>#<n>[-<story>].md`. `run-id` = `yyyyMMdd-HHmmss` in the schedule timezone; `autopilot lock acquire` (Task 8) creates it and writes `Runs/current`, and both phases reuse it. If `Runs/current` is missing (a manual run without the lock), the queue command creates it the same way (pre-flight F59). It prints JSON `{ runId, phase, items:[{index, repo, number, kind, storyId, jobs, model, stale, brief, worktree}] }`, and writes the same JSON to `Runs/<run-id>/queue-<phase>.json`. `index` is unique within a run: the plan phase numbers from 1, and the work phase continues after the plan phase's highest index (plan decision), so an item id never names two items. Tasks 7B and 7C resolve `--item <run-id>/<index>` from those files, so the agent never passes paths. `worktree` is `Get-ApWorktreePath -Branch (Get-ApItemBranch ...)` for the item (both above), which `autopilot worktree prepare` (Task 7B) will create. The JSON is written with `ConvertTo-Json -Depth 10 -Compress` (pre-flight F58).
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
  - `Invoke-ApQueueCommand -Json` with a mocked empty queue returns 0, and its stdout parsed with `ConvertFrom-Json` has `items.Count -eq 0` (assert on parsed JSON, not on the string; pre-flight F58).
  - With `Runs/current` present, both phases reuse its run id; with it missing, the command creates one (pre-flight F59).
  - `Get-ApWorktreePath`: `agent/issue-12-s1` → `.../owner__repo/.wt/agent-issue-12-s1`; `..`, an absolute path or an empty branch throws; a plan item gets `.wt/_detached-<run-id>-<n>` (pre-flight F18, F19).
  - `Read-ApState` with no file → the defaults; `Save-ApState` then `Read-ApState` round-trips `lastAudit` (pre-flight F22).
  - A failing check with `DetailsUrl` `.../actions/runs/123/job/4` → `gh run view 123 --log-failed` (pre-flight F16).
  - **Review Focus 1:** when `Get-ApRepoSnapshot` throws, the command returns **2**, writes to stderr, and writes **nothing** to stdout.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Wire `queue` into `Invoke-ApCli`.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: brief files and autopilot queue`

---

### Task 7A: `autopilot plan validate`, `autopilot scope`, `autopilot sweep`

**Files:**
- Create: `lib/scope.ps1`, `lib/cmd-plan.ps1`, `lib/cmd-scope.ps1`, `lib/cmd-sweep.ps1`, `tests/scope.Tests.ps1`, `tests/cmd-plan.Tests.ps1` (pre-flight F61), `tests/cmd-scope.Tests.ps1`, `tests/cmd-sweep.Tests.ps1`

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
  - `autopilot sweep [--repo <r>]` (deterministic, run at the end of every run). For each open issue labeled `agent:planned` whose valid plan's stories **all** have merged `StoryPrs`, it comments "All stories merged: #a, #b", removes `agent:planned`, and closes the issue. It does **not** touch `agent:replan`; the planner removes that label when it posts the new plan (Task 9; pre-flight F21). It closes (`gh pr close <n>`, with a note) every **draft** story PR whose issue has a plan comment newer than the PR and whose newest plan no longer has that story id, or has it with a different `touch`, so a re-planned story stops holding its lane (pre-flight F60). Exit 0. (Task 7B adds the worktree clean-up to this command; pre-flight F20.)

- [ ] **Step 1: Write the failing tests.**
  - `Test-ApScope`:
    - inside → ok;
    - a test file outside the touch set but in `AllowedExtra` → ok;
    - a free outside file → widen;
    - an outside file overlapping another story's in-flight glob → clash (Review Focus 8).
  - `cmd-scope` with a mocked `gh`: clash → the exact `gh pr ready --undo` and label calls, exit 4; widen → one note with the marker attributes.
  - `cmd-plan` (pre-flight F61): a valid plan file → exit 0, nothing printed on stderr; an invalid one → exit 1, with each error's path printed.
  - `cmd-sweep`:
    - 2 of 2 stories merged → close;
    - 1 of 2 → untouched;
    - an invalid plan → untouched;
    - a draft story PR for `s2`, and a newer plan without `s2` → `gh pr close` on that PR; the same draft with `s2` unchanged in the newer plan → untouched (pre-flight F60);
    - no `gh issue edit --remove-label agent:replan` call is ever made (pre-flight F21).
- [ ] **Step 2: FAIL → Step 3: implement** (wire `plan`, `scope` and `sweep` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: plan validate, scope check, sweep commands`

---

### Task 7B: Worktrees, one checkout per work item

**Files:**
- Create: `lib/cmd-worktree.ps1`
- Modify: `lib/worktree.ps1` and `tests/worktree.Tests.ps1` (Task 7 created them with `Get-ApWorktreePath` and `Get-ApItemBranch`; pre-flight F18), `lib/cmd-sweep.ps1` and `tests/cmd-sweep.Tests.ps1` (add the worktree clean-up to `autopilot sweep`; pre-flight F20)

**Interfaces:**
- Consumes: `Get-ApPaths`, `Invoke-ApExternal`, `Get-ApWorktreePath` and `Get-ApItemBranch` (Task 7), `Get-ApDockerContext`, the run's queue JSON (`Runs/<run-id>/queue-<phase>.json`, which Task 7 writes; `--item <run-id>/<index>` looks in `queue-work.json`, then `queue-plan.json`).
- Produces:
  - `autopilot worktree prepare --item <run-id>/<index>` → prints the path. In the main clone it runs `git fetch --prune`, then one of:
    - `git worktree add -b <branch> <path> origin/<default>` for a new story;
    - `git worktree add <path> <branch>` for a PR from the same repo;
    - for a fork PR (`IsCrossRepository`), whose head isn't on `origin`: `git fetch origin pull/<n>/head`, then `git worktree add --detach <path> FETCH_HEAD` (pre-flight F25);
    - `git worktree add --detach <path> origin/<default>` for a plan or audit item (folder `_detached-<run-id>-<n>`, from `Get-ApItemBranch`; pre-flight F19).
    An existing worktree for the branch is reused, but only if it has **no** uncommitted changes. It is then reset with `git -C <path> reset --hard origin/<branch>` when `origin/<branch>` exists (`git rev-parse --verify --quiet origin/<branch>`); a story branch that was never pushed is kept as it is (pre-flight F26). A dirty worktree fails with exit 5, and the run lead marks the item `agent:failed` with a note.
  - `Resolve-ApItemWorktree -RunId -Index` → the path. Used by Task 7C. It resolves **both** `<workspace>` and the worktree path to real paths with `/bin/realpath` (via `Invoke-ApExternal`; present on macOS 13+), or by resolving each path component on other OSes, and verifies the second is under the first. On macOS, `/var` and `/tmp` are symlinks, and TestDrive and `TMPDIR` live under them (pre-flight F27).
  - `Remove-ApWorktrees -Snapshot <hashtable> -Now <DateTimeOffset>` → removes, with `git worktree remove --force` and then `git worktree prune`:
    - worktrees whose branch's PR is merged or closed;
    - detached ones older than 1 day;
    - any untouched for more than 7 days.
    It also removes that worktree's containers: `docker ps -aq --filter label=autopilot.worktree=<worktree folder name>`, then `docker rm -f <ids>` (when there are any), both with `-Environment (Get-ApDockerContext).Env`. Task 7C puts that label on every container (pre-flight F24).
  - `autopilot sweep` (Task 7A) now ends by calling `Remove-ApWorktrees` for each repo's snapshot (pre-flight F20).

- [ ] **Step 1: Write the failing tests** with mocked `git`:
  - new story, PR, fork PR (`fetch origin pull/<n>/head` + `--detach ... FETCH_HEAD`) and detached commands are exact (pre-flight F25);
  - a dirty existing worktree → exit 5, and no reset;
  - a clean reused story worktree with no `origin/<branch>` → no reset call (pre-flight F26);
  - a resolved path outside the workspace → throws; a workspace inside `TestDrive:` (under the `/var` symlink on macOS) with a worktree inside it → accepted (pre-flight F27);
  - sweep removes merged ones and keeps open ones, and removes the containers found by `docker ps -aq --filter label=autopilot.worktree=<folder>` (pre-flight F24);
  - `autopilot sweep` calls `Remove-ApWorktrees` (pre-flight F20).
- [ ] **Step 2: FAIL → Step 3: implement** (wire `worktree` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: per-item git worktrees`

---

### Task 7C: `autopilot sandbox` (Docker builds and tests; the host behaviour needs Task 0 item M6)

**Files:**
- Create: `lib/sandbox.ps1`, `lib/cmd-sandbox.ps1`, `tests/sandbox.Tests.ps1`, `tests/exec-streaming.Tests.ps1`, `tests/golden/sandbox-args-*.txt`
- Modify: `lib/exec.ps1` (add `Invoke-ApExternalStreaming`, moved here from Task 14A so the timeout, kill and redacted-log logic exists once; pre-flight F28)

**Interfaces:**
- Consumes: `Get-ApRepoConfig`, `Resolve-ApItemWorktree`, `Protect-ApText`, `Invoke-ApExternal`, `Get-ApDockerContext` (Task 1).
- Produces:
  - `Invoke-ApExternalStreaming -Name <string> -Arguments <string[]> [-WorkingDirectory <string>] [-Environment <hashtable>] -Timeout <TimeSpan> -LogPath <string> [-TailLines <int>]` → `@{ ExitCode:int; TimedOut:[bool] }` (in `lib/exec.ps1`). Every stdout and stderr line goes through `Protect-ApText`, then is appended to `LogPath`. Without `-TailLines`, each line is also written to the console; with it, only the last `TailLines` lines are printed at the end. On timeout it kills the whole process tree (`Process.Kill($true)`) and returns `ExitCode=124, TimedOut=$true`. Tasks 14A and 19A use it too (pre-flight F28).
  - `Get-ApSandboxSource -WorktreePath` → `@{ Kind='dockerfile'|'image'|'none'; Path; Image }`. It prefers `.autopilot/Dockerfile`. A `.devcontainer/devcontainer.json` with `build.dockerfile` → `dockerfile` with that path; with only `image` → `Kind='image'` and `Image` = that ref, which is run as it is, with no tag and no build (pre-flight F31). Anything else (features, compose) → `none`, with a reason.
  - `Get-ApSandboxImageTag -Repo -WorktreePath` (Dockerfile sources only) → `autopilot/<owner>__<repo>:<first 12 hex of SHA-256 over the Dockerfile + every lockfile present>`, with `<owner>__<repo>` **lowercased**, because Docker image names must be lowercase (pre-flight F29). Lockfiles: package-lock.json, pnpm-lock.yaml, yarn.lock, poetry.lock, requirements*.txt, Cargo.lock, go.sum, Gemfile.lock.
  - `Invoke-ApSandboxBuild -Repo <string> -WorktreePath <string>` → the image to run (the tag, or the devcontainer `Image`). It builds a Dockerfile source when the tag is missing (`docker build -t <tag> -f <dockerfile> <worktree>`), and makes sure the cache volume exists and is writable by the container user: on first use it runs the fixed argument list `run --rm --network none -v autopilot-cache-<owner>__<repo>:/cache <image> chown 1000:1000 /cache` (no host mount, no socket; golden-tested). Volume names may keep upper case. The CLI below and `autopilot map` (Task 19A) call it; it takes a path, so it is never exposed on the command line (pre-flight F30, F50).
  - `Get-ApSandboxRunArgs -Item -Repo -WorktreePath -Image -Phase 'setup'|'test'|'build'|'cmd' -Command <string[]> -Sandbox <hashtable>` → `[string[]]`, the **exact** `docker` arguments. Pure:
    - `run --rm --init --label autopilot.item=<id> --label autopilot.worktree=<worktree folder name>` (the second label lets `Remove-ApWorktrees`, Task 7B, find a worktree's containers; pre-flight F24);
    - `--user 1000:1000 --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp:rw,exec,size=1g`;
    - `--cpus <cpus> --memory <memory> --memory-swap <memory> --pids-limit <pids>`;
    - `--network none` unless the phase is `setup` (which gets the default bridge);
    - `-v <worktree>:/work -v autopilot-cache-<owner>__<repo>:/cache -e HOME=/tmp -e npm_config_cache=/cache/npm -e PIP_CACHE_DIR=/cache/pip -w /work`;
    - then `<image> sh -c <setup|test|build string from config>`, or for `cmd`, the argv as given (no shell).
  - `autopilot sandbox build --item <id>` → resolves the item's worktree, calls `Invoke-ApSandboxBuild`, and prints the image.
  - `autopilot sandbox run --item <id> -- setup|test|build|<argv...>`:
    1. Builds if needed (`Invoke-ApSandboxBuild`).
    2. Runs `docker` with those arguments through `Invoke-ApExternalStreaming -Timeout <sandbox.timeout> -TailLines 200`.
    3. Tees redacted output to `Runs/<run-id>/sandbox-<index>-<phase>.log` and prints the last 200 lines (both done by `Invoke-ApExternalStreaming`).
    4. Exits with the container's code: 124 on timeout, 6 for `image: none` ("No sandbox for this repo: rely on CI").
- Plan decision: `cmd` (an arbitrary argv) is allowed so agents can run one test file or a repro script. It always runs with `--network none`.
- Every `docker` call (build, run, rm) passes `-Environment (Get-ApDockerContext).Env`, so it reaches Colima on macOS (Docker Desktop on Windows, later). The argument lists are the same on both OSes.

- [ ] **Step 1: Write the failing tests.**
  - Golden argument lists for setup, test and cmd (each with both labels; pre-flight F24), and for the cache-volume `chown` run (pre-flight F30).
  - Source detection for: a Dockerfile, a devcontainer with `image` (→ `Kind='image'`, no build call; pre-flight F31), a devcontainer with `build.dockerfile`, a devcontainer with only features → `none`.
  - The tag changes when the lockfile changes and not when `src/` changes. Repo `Owner/My-App` → tag `autopilot/owner__my-app:<hash>` (pre-flight F29).
  - `tests/exec-streaming.Tests.ps1`, with no mocks (moved from Task 14A; pre-flight F28): `Invoke-ApExternalStreaming` on `pwsh -NoProfile -Command "Write-Output ghp_abcdefghijklmnopqrstuvwxyz12; exit 2"` → `ExitCode` 2 and `[REDACTED]` in the log file; on `Start-Sleep 5` with a 1 s timeout → 124 and `TimedOut`; with `-TailLines 2` on 5 lines → only the last 2 are printed.
  - Review Focus 9, a table of hostile inputs, each refused or rendered safe:
    - an item whose worktree is a symlink to `/` (on Windows, a junction to `C:\`);
    - a `cmd` argv containing `-v /:/host` or `-v C:\:/host` (it stays an argument to the container's program, after the image name);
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
- Consumes: `Read-ApConfig` (schedule timezone), `Get-ApPaths` (`Lock`, `Runs`) (pre-flight F59).
- Produces:
  - `Enter-ApRunLock -Path <string> -MaxAge <TimeSpan> -Now <DateTimeOffset> -RunId <string>` → `[bool]`.
  - `Exit-ApRunLock -Path <string>`.
  - CLI: `autopilot lock acquire` exits **0** if acquired, **3** if held. On success it creates the run id (`yyyyMMdd-HHmmss` in the schedule timezone), records it in the lock file, and writes it to `Runs/current`, which both `autopilot queue` phases (Task 7) reuse (pre-flight F59). `autopilot lock release` exits 0.
  - Lock file JSON: `{ runId, startedAt, pid }`. `MaxAge` = `run.max_duration` + 30m.

- [ ] **Step 1: Write the failing tests.**
  - Acquire on a free path → true.
  - Second acquire → false.
  - Acquire when the existing lock's `startedAt` is older than MaxAge → true, and the file now holds the new runId.
  - Release removes the file.
  - A corrupt lock file counts as stale.
  - `autopilot lock acquire` writes `Runs/current` with the same run id it puts in the lock file (pre-flight F59).
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Create the file with `FileMode.CreateNew` so acquiring is atomic.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: single-run lock`

---

### Task 9: Prompt templates, agent definitions and renderer (sub-agents and the agent `model:` field need Task 0 item M3)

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
  4. Add `agent:planned`, and remove `agent:replan` and `agent:needs-info` (only the planner removes `agent:replan`; pre-flight F21).
  - When re-planning, keep the id and `touch` of every story whose PR is still valid; give changed or new stories new ids. `autopilot sweep` closes draft story PRs whose story was dropped or changed (pre-flight F60).
  5. Post a note.
- If the brief has `## Plan errors`, fix exactly those. If validation still fails, post `<!-- autopilot:note plan=invalid -->` and add `agent:failed`.
- The safety paragraph and `{{extra_instructions}}`.

**The mapper prompt (`autopilot map`) must contain:**
- Draft `CLAUDE.md` (or extend the existing one without removing anything), `features.yaml`, and one card per feature under `{{cards_dir}}`. Use the card sections from the spec: purpose, entry points, key files, rules the code must keep, tests, pitfalls, lessons.
- Features are user-visible capabilities or clear modules, 5–25 per repo. Every registry path must exist.
- When the repo has neither `.autopilot/Dockerfile` nor `.devcontainer/`, also draft `.autopilot/Dockerfile` that can install, build and test the repo (spec, "Knowledge layer"; pre-flight F32).
- Don't change code. Don't commit. `autopilot map` validates and commits.

**The worker prompt must contain:**
- "Do exactly the jobs listed in the brief, in that order".
- Work **only** in the worktree named under `## Workspace`. Never touch the main clone or another worktree.
- **Never run builds, tests, installs or repo scripts directly.** Use the `autopilot sandbox run` lines in the brief (`setup` once, then `test`/`build`, or `-- <argv>` for one test file or a repro). Never call `docker`, `colima`, `limactl`, `wsl`, `launchctl` or `sudo` (plan decision: one list on every OS, so the rendered prompt doesn't depend on the platform). With "No sandbox", don't run repo code at all: push and rely on CI, and say so in the note.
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
  - The mapper prompt contains `.autopilot/Dockerfile` (pre-flight F32).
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
- Create: `lib/labels.ps1`, `lib/change.ps1` (the `Invoke-ApChange` dispatcher; Tasks 12 and 14 extend it; pre-flight F23), `tests/labels.Tests.ps1`

**Interfaces:**
- Produces:
  - `Get-ApRequiredLabels -RepoConfig <hashtable>` → `@(@{Name; Color; Description})`. Colours per hands-on-cloudroom.md: agent `0E8A16`, working `FBCA04`, done `5319E7`, failed `B60205`, reviewed `C5DEF5`, scope label `1D76DB`, planned `0052CC`, needs-info `D876E3`, replan `E99695`, plan-ok `2EA44F` (the last four are **plan decisions**).
  - `Get-ApLabelChanges -Repo <string> -Existing <array> -Required <array>` → `@(@{ Area='label'; Action='create'|'update'; Repo; Name; From; To })`. Name comparison is case-insensitive. Never `delete`.
  - `Get-ApLogIssueChange -Repo <string> -State <hashtable> -PostSummary <bool>` → `$null` or `@{ Area='log-issue'; Action='create'; Repo }`.
  - `Invoke-ApChange -Change <hashtable>` (in `lib/change.ps1`) dispatches label and log-issue changes to `gh label create|edit` and `gh issue create` + `gh issue pin`. Every area returns the same shape, `@{ Result; Finding }`: `Result` is the area's output (here, the created issue number), and `Finding` is `$null` or a finding in the `Test-ApConfig` shape. It doesn't write state: `Invoke-ApApply` (Task 14) stores the number in `state.logIssues` (pre-flight F22, F23).

- [ ] **Step 1: Write the failing tests.**
  - A missing label → create.
  - A wrong colour → update.
  - **Review Focus 5:** existing `Agent` vs required `agent` → **update**, not create.
  - Identical labels → no changes.
  - An existing extra label → no delete.
  - A log issue already in state → `$null`.
  - `Invoke-ApChange` on a log-issue change → `@{ Result=<number>; Finding=$null }` (pre-flight F23).
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: label and log issue change planning`

---

### Task 12: Enforcement: Claude deny rules, the agent-shell sandbox and the GitHub ruleset (needs Task 0 items M5, M7)

**Files:**
- Create: `lib/enforcement.ps1`, `tests/enforcement.Tests.ps1`, `tests/golden/claude-sandbox-macos.json`
- Modify: `lib/change.ps1` (add the `claude-deny`, `claude-sandbox` and `ruleset` areas to `Invoke-ApChange`; pre-flight F23)

**Interfaces:**
- Consumes: `Get-ApPlatformPaths`, `Get-ApPlatformDefaults`, `Get-ApRepoConfig`.
- Produces:
  - `Get-ApDenyRules -Config <hashtable>` → `[string[]]`. It always includes the push-to-main and force-push rules, and one rule per entry of `(Get-ApPlatformDefaults).DenyCommands`: on macOS `Bash(docker:*)`, `Bash(colima:*)`, `Bash(limactl:*)`, `Bash(launchctl:*)`, `Bash(sudo:*)`; on Windows (later) `docker` and `wsl`. It includes the `gh pr merge` rule unless `merge.allowed` is true in at least one repo; the queue still controls per-repo merging. The **exact rule strings come from `docs/spike-results.md`** (item M5).
  - `Get-ApDenyRuleChanges -SettingsJson <string> -Managed <string[]> -Desired <string[]>` → a change list (`Area='claude-deny'`). It only adds and removes strings listed in state `managedDenyRules`.
  - `Get-ApRulesetPayload` → a hashtable for `POST repos/<r>/rulesets`: name `autopilot: protect main`, target branch `main` (the repo's default branch), with rules `deletion`, `non_fast_forward`, `pull_request` (0 approvals).
  - `Get-ApAgentShellSandboxSettings -Config` → `$null` when the top-level `sandbox.agent_shell` resolves to off. It is top-level only, because it controls one user-level settings block (pre-flight F35). On macOS it resolves to **on** by default (`auto`, Task 3). Otherwise it returns the Claude Code sandbox settings block (exact keys and `excludedCommands` from spike item M7):
    - writes allowed in `<workspace>/**/.wt/**` (every worktree, not only the current item's: there is one user-level settings file, and `autopilot scope` still catches stray files at PR time; spec, "Sandbox and worktrees"; pre-flight F34) and `(Get-ApPlatformPaths).TempDir`;
    - reads denied for every `(Get-ApPlatformPaths).SecretReadDenyPaths` entry (macOS: `~/.config/gh`, `~/.claude*`, `~/.ssh`, `~/Library/Keychains`);
    - all access (read, write, connect) denied for every `(Get-ApPlatformDefaults).ExtraSandboxDenyPaths` entry (macOS: `~/.colima/**`, which holds the Docker socket);
    - every path is written `~`-expanded and as a **real path** (macOS: `/var/folders/...` becomes `/private/var/folders/...`, because Seatbelt matches canonical paths; spike M7 confirms it) (pre-flight F36);
    - the network allowlist is the constant `$ApSandboxRegistries` = `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org` (in `lib/enforcement.ps1`; plan decision: there is no config key, because validation rejects unknown keys; pre-flight F33);
    - `git`, `gh` and `autopilot` are excluded, so `autopilot sandbox` stays the only door to Docker.
    It is applied as change `Area='claude-sandbox'`, managing only those keys.
  - `Invoke-ApChange` (in `lib/change.ps1`, from Task 11) handles `claude-deny` (rewrites `permissions.deny` in `(Get-ApPlatformPaths).ClaudeSettingsPath`, keeping other keys), `claude-sandbox` (same file) and `ruleset` (create or update by name). It returns `@{ Result; Finding }` like every area: a 403/422 response becomes a **warning** in `Finding`; it never throws (pre-flight F23).

- [ ] **Step 1: Write the failing tests.**
  - Merge off → the rules include the merge rule.
  - Merge on in one repo → they don't.
  - The user's own deny rules are untouched when ours change.
  - An identical state produces no changes.
  - **Review Focus 11:** on macOS, the deny rules include `Bash(docker:*)`, `Bash(colima:*)`, `Bash(limactl:*)`, `Bash(launchctl:*)` and `Bash(sudo:*)`.
  - `agent_shell: false` → no `claude-sandbox` change.
  - **Review Focus 11:** `agent_shell: auto` on macOS → a `claude-sandbox` change whose block matches `tests/golden/claude-sandbox-macos.json`: it denies all access to `~/.colima/**`, denies reads of `~/Library/Keychains`, and excludes `autopilot`. Unrelated keys in `settings.json` are untouched.
  - The ruleset payload matches the spec.
  - A mocked 403 → `@{ Result=$null; Finding=<warning> }` and no throw (pre-flight F23).
  - On macOS, the real `TempDir` (under the `/var` symlink) appears in the settings in its `/private/var/...` form (pre-flight F36).
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: Claude deny rules, agent-shell sandbox, optional main ruleset`

---

### Task 13M: launchd schedule adapter (macOS; needs Task 0 item M8)

Replaces Task 13 (Cloudroom loop) for now. Task 13 moves to "Later: Windows layer" and implements the same functions for Windows.

**Files:**
- Modify: `lib/platform/macos.ps1`
- Create: `tests/platform-macos.Tests.ps1`, `tests/golden/launchd-run-weekdays.plist`, `tests/golden/launchd-run-at.plist`, `tests/fixtures/macos/launchctl-print-*.txt` (recorded in the spike)

**Interfaces:**
- Consumes: `Get-ApScheduleSlots` (Task 4), `Get-ApPaths`, `Get-ApPlatformPaths`, `Invoke-ApExternal`.
- Produces (the scheduler part of the adapter contract, in `lib/platform/macos.ps1`):
  - `ConvertTo-ApLaunchdPlist -Label <string> -ProgramArguments <string[]> [-Slots <array>] -StdOut <string> -StdErr <string> -Environment <hashtable> [-RunAtLoad]` → the plist XML as a string. Pure and deterministic: keys in a fixed order (`Label`, `ProgramArguments`, `EnvironmentVariables`, `StartCalendarInterval`, `RunAtLoad`, `StandardOutPath`, `StandardErrorPath`); slots in `Get-ApScheduleSlots` order; a slot's `Weekday` and `Hour` keys are left out when `$null`; LF line endings; UTF-8 without BOM, and the declaration reads `<?xml version="1.0" encoding="UTF-8"?>`. An `XmlWriter` over a `StringWriter` declares `utf-16`, which `plutil` rejects, so write through an `XmlWriter` on a `MemoryStream` with `[Text.UTF8Encoding]::new($false)` and decode the bytes (pre-flight F37). Optional `-KeepAlive` adds `KeepAlive` true after `RunAtLoad` (Task 15A, pre-flight F41). Task 15A reuses it for Colima.
  - `Invoke-ApLaunchdReload -Label <string> -PlistPath <string>` → nothing; throws `ApExternalError`. When the job is loaded, it runs `launchctl bootout gui/<uid>/<label>` (exit code ignored), then polls `launchctl print gui/<uid>/<label>` every 0.5 s for up to 10 s until it fails (bootout is asynchronous). Then it runs `launchctl bootstrap gui/<uid> <PlistPath>`, retrying once after 1 s on exit 5 ("Input/output error"); any other non-zero exit, or a second 5, throws. `Invoke-ApScheduleChange` and Task 15A's `Start-ApDockerHost` both use it (pre-flight F39).
  - `Get-ApRunPlistText -Config <hashtable>` → the plist for `dev.autopilot.run`:
    - `ProgramArguments` = `(Get-ApPlatformPaths).LauncherPath`, `run` (that is, `/usr/local/bin/autopilot run`);
    - `StartCalendarInterval` from `Get-ApScheduleSlots $Config.schedule`;
    - `StandardOutPath` / `StandardErrorPath` = `launchd.out` / `launchd.err` under `(Get-ApPaths).Logs`, as absolute paths;
    - `EnvironmentVariables.PATH` = `/usr/local/bin:/opt/homebrew/bin:<home>/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin` (plan decision: launchd gives jobs a minimal `PATH`, Homebrew lives in `/opt/homebrew/bin` on Apple silicon, and Claude Code's native installer uses `~/.local/bin`). Keep it as the constant `$ApMacJobPath`, with `<home>` expanded.
  - `Get-ApLaunchAgentsDir` → `Join-Path $HOME 'Library/LaunchAgents'`. Tests mock it to a `TestDrive:` folder.
  - `Get-ApScheduleState` → `@{ Registered:[bool]; PlistPath; PlistText:[string|null]; Loaded:[bool] }`. It reads `<LaunchAgentsDir>/dev.autopilot.run.plist`, and runs `launchctl print gui/<uid>/dev.autopilot.run` (exit 0 → `Loaded`). `<uid>` comes from `id -u`.
  - `Get-ApScheduleChange -Config <hashtable>` → `$null` when the file text equals `Get-ApRunPlistText` and the job is loaded; otherwise `@{ Area='schedule'; Action='create'|'update'; Id='dev.autopilot.run'; PlistPath; Text; Diff }`. `Diff` is a line diff of the old and new plist (empty for `create`).
  - `Invoke-ApScheduleChange -Change <hashtable>` → `@{ Platform='macos'; Id='dev.autopilot.run' }` (Task 14 records it in state `schedule`). It:
    1. creates the LaunchAgents folder if needed and writes `Text` to `PlistPath`;
    2. calls `Invoke-ApLaunchdReload -Label dev.autopilot.run -PlistPath <PlistPath>` (bootout when loaded, wait for it to finish, bootstrap with one retry on exit 5; pre-flight F39).
    Because bootout kills a run in progress, `Invoke-ApApply` (Task 14) skips this change, with a warning, while `run.lock` is held and not stale (pre-flight F39).
  - `Remove-ApSchedule` → bootout, then delete `dev.autopilot.run.plist`. It never touches any other plist.
  - `Get-ApSchedulerStatus -State <hashtable>` → `@{ Registered; Loaded; LastExitStatus:[int|null]; Paused:[bool] }`. `LastExitStatus` is parsed from the `launchctl print` line format recorded in the spike (`$null` if the job never ran). `Paused` is `State.paused` (kept by `autopilot run`, Task 14A).
  - `Test-ApPlatformConfig -Config <hashtable>` → findings in the `Test-ApConfig` shape. macOS: an **error** on `schedule.timezone` when it is set and isn't the Mac's own zone. `Get-ApLocalTimeZoneId` (mockable) returns the IANA id from the `/etc/localtime` link target (`readlink /etc/localtime`, the part after `zoneinfo/`), because `[TimeZoneInfo]::Local.Id` can return an alias (`Atlantic/Jan_Mayen` for `Europe/Berlin`). The configured zone is accepted when its id equals that id **or** `[TimeZoneInfo]::FindSystemTimeZoneById(<configured>).HasSameRules([TimeZoneInfo]::Local)` (pre-flight F38). Message: "launchd runs in the Mac's timezone (<id>); set schedule.timezone to it or leave it empty". Plan decision: launchd has no timezone setting, and converting times would break at daylight-saving changes.

- [ ] **Step 1: Write the failing tests.**
  - Golden plists: (a) `every: 15m, between: 08:00-20:00, days: mon-fri` → `launchd-run-weekdays.plist` (240 slots, each with `Weekday`, `Hour` and `Minute`); (b) `at: ['07:00','22:30']`, every day → `launchd-run-at.plist` (2 slots, no `Weekday`). The tests set `HOME=/Users/agent` and `AUTOPILOT_HOME=/Users/agent/.autopilot` (restored afterwards), so the paths in the golden files don't depend on the machine (pre-flight F40).
  - `plutil -lint` accepts both golden files, and the rendered text (written as UTF-8) starts with `<?xml version="1.0" encoding="UTF-8"?>` (pre-flight F37).
  - Rendering the same config twice gives identical text.
  - With mocked `launchctl`, `id` and `Get-ApLaunchAgentsDir`:
    - no plist → `create`;
    - same text and loaded → `$null`;
    - same text but not loaded → `update`;
    - a changed schedule → `update` with a non-empty `Diff`;
    - `Invoke-ApScheduleChange` on a loaded job calls exactly `launchctl bootout gui/501/dev.autopilot.run`, then `launchctl print` until it fails, then `launchctl bootstrap gui/501 <path>` (pre-flight F39);
    - a bootstrap exit 5 followed by 0 → no throw, two bootstrap calls; exit 5 twice → throws; exit 1 → throws at once (pre-flight F39);
    - `Remove-ApSchedule` leaves `com.example.other.plist` in the same folder untouched.
  - `Get-ApSchedulerStatus` reads `LastExitStatus = 1` from a recorded `launchctl print` fixture, and `Paused` from the state passed in.
  - `Test-ApPlatformConfig`: `schedule.timezone: Asia/Tokyo` with `Get-ApLocalTimeZoneId` mocked to `Europe/Berlin` → an error on `schedule.timezone`; `$null` or `Europe/Berlin` → no finding. `Get-ApLocalTimeZoneId` with `readlink` mocked to `/var/db/timezone/zoneinfo/Europe/Berlin` → `Europe/Berlin`, whatever `[TimeZoneInfo]::Local.Id` says (on the build Mac it says `Atlantic/Jan_Mayen`) (pre-flight F38).
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Build the plist with an XML writer on a UTF-8 `MemoryStream` (not string concatenation, not a `StringWriter`; pre-flight F37), and escape every value.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: launchd schedule adapter for macOS`

---

### Task 14: State, apply plan, confirm, execute (`autopilot apply`)

**Files:**
- Create: `lib/apply.ps1`, `tests/apply.Tests.ps1`
- Modify: `lib/state.ps1` (created in Task 7; pre-flight F22), `lib/change.ps1` (add the `clone`, `agent-def` and `schedule` areas to `Invoke-ApChange`; pre-flight F23)

**Interfaces:**
- Consumes: Tasks 3, 7 (`Read-ApState`/`Save-ApState`), 8 (`run.lock`), 9, 10, 11, 12, 13M (the platform's scheduler functions; Task 13 on Windows, later).
- Produces:
  - `Read-ApState` / `Save-ApState -State <hashtable>` (from Task 7; this task completes the defaults). Shape: `{ agentUser, useCurrentAccount, logIssues:{repo:number}, managedDenyRules:[], managedAgentFiles:[], lastAudit:{repo:iso-date}, schedule:{platform, id}, skippedSteps:[] }`. `schedule` replaces the old `loopName`; it holds what `Invoke-ApScheduleChange` returned. Task 14A adds the run fields.
  - `autopilot state audited --repo <r>`, which sets `lastAudit[repo]` to now (used by `audit_knowledge`, Task 9).
  - `autopilot state set <key> <value>` (moved here from the old Task 17; `install.sh` uses it). Only `useCurrentAccount` (`true`/`false`) may be set; any other key exits 1 (plan decision).
  - `Get-ApApplyPlan -Config <hashtable> -State <hashtable>` → `@{ Findings; Changes; PromptDiffs }`. It also includes the clone step (`Area='clone'`) for repos missing from `workspace`, the findings of `Test-ApPlatformConfig`, and the schedule change from `Get-ApScheduleChange -Config` (`Area='schedule'`). A clone goes to `<workspace>/<owner>__<repo>` (the folder `Get-ApWorktreePath` assumes), and the clone step appends `.wt/` to that clone's `.git/info/exclude` (pre-flight F65).
  - `Invoke-ApApply [-Yes]` → exit code. It validates (offline and online); any error → print and exit 1. It prints the plan. With no changes and no prompt diffs, it prints "Nothing to change" and exits 0 **without asking**. Otherwise it asks Y/n (skipped by `-Yes`), executes the changes in order (clone, labels, log issues, prompts written to `Generated/{run,planner,worker,mapper}-prompt.md`, agent definitions, deny rules, agent-shell sandbox, ruleset, schedule), and saves state. Every `Invoke-ApChange` call returns `@{ Result; Finding }`: findings are printed, and `Invoke-ApApply` stores a log issue's `Result` in `state.logIssues[repo]` (pre-flight F22, F23). `Invoke-ApChange` sends `Area='schedule'` to `Invoke-ApScheduleChange`, and `Invoke-ApApply` stores its `Result` in state `schedule`. While `run.lock` is held and not stale, the schedule change is skipped with a warning ("a run is in progress; re-run `autopilot apply` after it"), because reloading the LaunchAgent would kill the run (pre-flight F39).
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
  - A `schedule` change (mocked `Get-ApScheduleChange`) runs last, through a mocked `Invoke-ApScheduleChange`, and its result lands in state `schedule`.
  - A `Test-ApPlatformConfig` error → exit 1 and no changes.
  - A log-issue change whose `Invoke-ApChange` returns `@{ Result=42 }` → `state.logIssues[repo] = 42` (pre-flight F22, F23).
  - A held, fresh `run.lock` → no `Invoke-ApScheduleChange` call, and a warning (pre-flight F39).
  - A clone goes to `<workspace>/owner__repo`, and `.wt/` is added to its `.git/info/exclude` (pre-flight F65).
  - `autopilot state set useCurrentAccount true` writes it; `autopilot state set paused false` → exit 1.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `apply` and `state` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot apply with plan and confirmation`

---

### Task 14A: `autopilot run` and `autopilot resume` (core; needs Task 0 items M1, M2)

New core command, OS-agnostic. On macOS the LaunchAgent from Task 13M calls it. It comes after Task 14 because it uses `Read-ApState` / `Save-ApState`.

**Files:**
- Create: `lib/run.ps1`, `tests/run.Tests.ps1`
- Modify: `lib/platform/macos.ps1` (`Get-ApClaudeAuthEnv`), `lib/state.ps1` (run fields)

**Interfaces:**
- Consumes: `Read-ApConfig`, `Get-ApPaths`, `Read-ApState`, `Save-ApState`, `Test-ApPaused`, `Test-ApInWindow` (Task 4), `ConvertFrom-ApDuration`, `Protect-ApText`, `Invoke-ApExternalStreaming` (Task 7C, `lib/exec.ps1`: `-Name -Arguments [-WorkingDirectory] [-Environment] -Timeout -LogPath [-TailLines]` → `@{ ExitCode; TimedOut }`, redacted, kills the process tree on timeout with exit 124; pre-flight F28), `Get-ApPlatformDefaults` (`UseSetupToken`).
- Produces:
  - `$ApClaudeHeadlessArgs` (`[string[]]`, in `lib/run.ps1`; exported like every `$Ap*` constant, pre-flight F5): the permission flags from spike item M2, for example `@('--permission-mode','<mode>')`, plus `--allowedTools …` if M2 says it's needed. Task 19A uses it too.
  - `Get-ApClaudeAuthEnv` (adapter function; macOS in `lib/platform/macos.ps1`) → the extra environment for a headless Claude process.
    - When `(Get-ApPlatformDefaults).UseSetupToken` (the macOS constant `$ApUseSetupToken`, spike M1; pre-flight F6) is `$false`: `@{}`; the Keychain login is used as is.
    - When it is `$true`: runs `security find-generic-password -a <user> -s dev.autopilot.claude-token -w` and returns `@{ CLAUDE_CODE_OAUTH_TOKEN = <output> }`. A missing item throws `ApAuthError` "no Claude token in the Keychain; run `autopilot setup` (step 5)". The value is never logged or written to a file.
  - State fields (add to `Read-ApState` defaults): `paused:[bool]` (false), `consecutiveFailures:int` (0), `pausedAt`, `lastRun:{ at; exitCode; log }`.
  - `Invoke-ApRun [-Force] -Now <DateTimeOffset>` → exit code. In order:
    1. Read the config and state. Every invocation appends one line to `Logs/runs.log`: the time, then `skipped:<reason>`, `exit <code>` or `timeout`, then the log path (plan decision).
    2. `state.paused` → skip with reason `paused` (print "paused after 3 failures; run `autopilot resume`"), exit 0.
    3. Unless `-Force`: `Test-ApPaused` → skip (`pause-date`); not `Test-ApInWindow` → skip (`outside-window`). Exit 0. A skip never changes the counters.
    4. `Generated/run-prompt.md` missing → print "run `autopilot apply` first", exit 1. This does not count as a failure (plan decision: it's a setup error, not a failed run; `doctor` flags it).
    5. Run `Invoke-ApExternalStreaming -Name claude -Arguments (@('-p', <text of run-prompt.md>, '--model', $Config.models.run_lead) + $ApClaudeHeadlessArgs) -WorkingDirectory <workspace> -Environment (Get-ApClaudeAuthEnv) -Timeout (<run.max_duration> + 30m) -LogPath Logs/<yyyyMMdd-HHmmss>.log`. The timestamp is in the schedule's timezone, like the run id.
    6. Exit 0 → `consecutiveFailures = 0`. Any other exit (124 on timeout included) → `consecutiveFailures += 1`; when it reaches **3**, set `paused = true` and `pausedAt = Now`, and print why. Save `lastRun` and the state.
    7. Return Claude's exit code.
  - `Invoke-ApResume` → sets `paused = false` and `consecutiveFailures = 0`, saves state, prints "resumed", exit 0.
  - CLI: `autopilot run [--force]` and `autopilot resume`. Plan decision: `--force` ignores the window and pause dates (for manual runs and Task 20), but never `state.paused`.
  - The lock stays with the run prompt (Task 9 Step 1); `autopilot run` doesn't take it.

- [ ] **Step 1: Write the failing tests.** Mock `Invoke-ApExternalStreaming`, `Get-ApClaudeAuthEnv`, `Read-ApState` and `Save-ApState` with `-ModuleName Autopilot`, unless stated.
  - `state.paused` → no `claude` call, exit 0, and `runs.log` has `skipped:paused`.
  - A pause date → no call; outside the window → no call; `-Force` outside the window → one call.
  - The happy path: arguments exactly `@('-p', <prompt text>, '--model', 'haiku') + $ApClaudeHeadlessArgs`; `WorkingDirectory` = the config's `workspace`; `Timeout` = 4h30m for the default config.
  - Exit 0 after two failures → `consecutiveFailures` 0.
  - **Review Focus 10:** three failing runs in a row → `paused` true after the third; a fourth invocation makes no call; a skipped run in between doesn't change the counter; a timeout (`ExitCode=124, TimedOut=$true`) counts as a failure.
  - `Invoke-ApResume` clears both fields.
  - (The no-mock tests of `Invoke-ApExternalStreaming` itself live in Task 7C; pre-flight F28.)
  - The auth value never reaches the log. This test does **not** mock `Invoke-ApExternalStreaming`: it puts a fake `claude` script first on `PATH` that prints `$env:CLAUDE_CODE_OAUTH_TOKEN` and exits 0, and mocks `Get-ApClaudeAuthEnv` to return `@{ CLAUDE_CODE_OAUTH_TOKEN = 'sk-ant-oat01-abcdefghijklmnopqrstuvwxyz' }`. The run log contains `[REDACTED]`, does not contain `sk-ant-`, and passes `Test-ApContainsSecret` = false (pre-flight F51).
  - `Get-ApClaudeAuthEnv` with `Get-ApPlatformDefaults` mocked to `UseSetupToken=$true` and a mocked `security` exit 44 → throws `ApAuthError` (`Should -Throw -ErrorId 'ApAuthError'`).
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement** (wire `run` and `resume` into `Invoke-ApCli`).
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot run and resume`

---

### Task 15: Step runner, UI and the Claude help handoff

**Files:**
- Create: `lib/ui.ps1`, `lib/steps.ps1`, `tests/steps.Tests.ps1`

**Interfaces:**
- Produces:
  - Step object: `@{ Id; Number; Title; Why; Check=[scriptblock]; Do=[scriptblock]; Verify=[scriptblock]; HelpSection=<string>; NeedsClaude=[bool]; Platforms=[string[]] }`. `Platforms` defaults to `@('macos','windows')`. `Check` and `Verify` return `[bool]`; `Do` returns nothing and may throw.
  - `Invoke-ApStep -Step <hashtable> [-ClaudeAvailable]` → `'done'|'skipped-already'|'skipped-by-user'|'failed'`.
  - `New-ApHelpContext -Step <hashtable> -ErrorText <string> -DoctorText <string>` → the path of a redacted markdown file in `(Get-ApPaths).Temp` (the platform's `TempDir`).
  - `Invoke-ApStep` offers "Ask Claude" only when the caller passes `-ClaudeAvailable`; `Invoke-ApSetup` (Task 16) passes it once step 05 has finished `done` or `skipped-already` (pre-flight F68).
  - `Invoke-ApClaudeHelp -ContextPath <string>` runs `claude` interactively, through `Invoke-ApInteractive` (it needs the terminal; pre-flight F42), with: "Read <path>. Help me fix this autopilot setup step on this computer (<Get-ApPlatform>). Explain before running commands."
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

### Task 15A: macOS host adapter: agent user, Colima, always-on, editor (needs Task 0 items M1, M6)

**Files:**
- Modify: `lib/platform/macos.ps1`
- Create: `tests/platform-macos-host.Tests.ps1`, `tests/golden/launchd-colima.plist`, `tests/fixtures/macos/{pmset-g-ok,pmset-g-sleep10,dscl-agent,colima-status-running,colima-status-stopped}.txt`

**Interfaces:**
- Consumes: `Invoke-ApExternal`, `Invoke-ApInteractive` (Task 1), `ConvertTo-ApLaunchdPlist`, `Invoke-ApLaunchdReload`, `Get-ApLaunchAgentsDir` and `$ApMacJobPath` (Task 13M), `Get-ApDockerContext`, `Get-ApPaths`.
- Produces (adapter functions, macOS):
  - `Test-ApAgentUser [-Name 'agent']` → `@{ Exists:[bool]; IsAdmin:[bool]; IsCurrent:[bool] }`. `Exists`: `dscl . -read /Users/<name>` exits 0. `IsAdmin`: `dseditgroup -o checkmember -m <name> admin` exits 0. `IsCurrent`: `id -un` equals the name. `doctor` uses it (Task 18; pre-flight F63).
  - `Test-ApLoginSession` → `[bool]`: `launchctl print gui/<uid>` exits 0 for the agent user.
  - `Get-ApColimaPlistText -Workspace <string> [-ColimaPath <string>]` → the plist for `dev.autopilot.colima`, built with `ConvertTo-ApLaunchdPlist`. `-ColimaPath` defaults to `<brew prefix>/bin/colima` (`$(brew --prefix)`: `/opt/homebrew` on Apple silicon, `/usr/local` on Intel); tests pass it explicitly so the golden file doesn't depend on the machine (pre-flight F40):
    - `ProgramArguments` = `<ColimaPath>`, `start`, `-f`, `--vm-type`, `vz`, `--cpu`, `4`, `--memory`, `8`, `--mount-type`, `virtiofs`, `--mount`, `<workspace>:w`;
    - `RunAtLoad` true and `KeepAlive` true (`-KeepAlive`). Plan decision: `colima start -f` stays in the foreground, the way Homebrew's own colima service runs it. Otherwise launchd kills the job's process group when `colima start` exits, which can take the VM down. `virtiofs` needs `--vm-type vz` (pre-flight F41);
    - output to `colima.out` / `colima.err` under `(Get-ApPaths).Logs`; `EnvironmentVariables.PATH` = `$ApMacJobPath`.
    Plan decision: `--mount <workspace>:w` is added to the spec's `colima start` flags, so the VM sees only the workspace (spike M6 confirms it).
  - `Test-ApDockerHost` → `@{ Ok:[bool]; AutoStart:[bool]; Detail:[string] }`: `Ok` when `colima status` exits 0 and `docker info --format '{{.ServerVersion}}'` with `-Environment (Get-ApDockerContext).Env` exits 0. `AutoStart` when `launchctl print gui/<uid>/dev.autopilot.colima` exits 0, so core step 06 never names the job (pre-flight F43). `Detail` names the first thing that failed.
  - `Start-ApDockerHost -Workspace <string>` → nothing; throws on failure. It first creates `<Workspace>` if it is missing (Colima can't mount a folder that doesn't exist, and step 06 runs before `apply` clones anything; pre-flight F41). It writes `<LaunchAgentsDir>/dev.autopilot.colima.plist` when the text differs and calls `Invoke-ApLaunchdReload -Label dev.autopilot.colima` (Task 13M: bootout, wait, bootstrap with one retry on exit 5; pre-flight F39). Then it polls `Test-ApDockerHost` every 5 s for up to 5 minutes (plan decision). On timeout it throws with the last `colima status` output.
  - `Get-ApAlwaysOnStatus` → `@{ SleepNever:[bool]; AutoRestart:[bool]; FastUserSwitching:[bool]; AdminCommand:[string]; GuideText:[string] }`. From `pmset -g` (`sleep 0`, `autorestart 1`) and `defaults read /Library/Preferences/.GlobalPreferences MultipleSessionEnabled` (`1`). `AdminCommand` = `sudo pmset -a sleep 0 disksleep 0 autorestart 1 && sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool true`. `GuideText` = the guided steps for staying logged in (fast user switching: switch back to your own account without logging `agent` out) and for automatic login after a restart (System Settings → Users & Groups; not possible with FileVault on), so core step 07 carries no macOS text (pre-flight F43). "All on" means the three `[bool]` fields only (pre-flight F44).
  - `Invoke-ApEditFile -Path <string>` → nothing. With `$env:EDITOR` set, it runs that editor through `Invoke-ApInteractive` (it needs the terminal; pre-flight F42) and waits. Otherwise it prints "Save, then quit TextEdit (⌘Q) to continue." and runs `open -W -n -e <path>` (a new TextEdit instance; `-W` returns when it quits). Plan decision.

- [ ] **Step 1: Write the failing tests** with mocked externals:
  - `Get-ApColimaPlistText -Workspace /Users/agent/agent/repos -ColimaPath /opt/homebrew/bin/colima`, with `AUTOPILOT_HOME=/Users/agent/.autopilot` (restored afterwards), matches `launchd-colima.plist` (which holds `start -f --vm-type vz` and `KeepAlive`), and `plutil -lint` accepts it (pre-flight F40, F41).
  - `Start-ApDockerHost` with a missing workspace folder creates it before the bootstrap (pre-flight F41).
  - `Test-ApDockerHost`: `launchctl print .../dev.autopilot.colima` exit 113 → `AutoStart` false (pre-flight F43).
  - `Get-ApAlwaysOnStatus` returns a non-empty `GuideText` (pre-flight F43).
  - `Invoke-ApEditFile` with `EDITOR=vi` → one `Invoke-ApInteractive -Name vi` call and no `Invoke-ApExternal` call (pre-flight F42).
  - `Test-ApAgentUser`: `dscl` exit 0 and `dseditgroup` exit 67 → `Exists` true, `IsAdmin` false.
  - `Get-ApAlwaysOnStatus`: the `pmset-g-ok` fixture → `SleepNever` and `AutoRestart` true; `pmset-g-sleep10` → `SleepNever` false.
  - `Test-ApDockerHost`: `colima status` exit 1 → `Ok` false, `Detail` mentions colima; both OK → `Ok` true; the `docker` call received `DOCKER_HOST` through `-Environment`.
  - `Start-ApDockerHost`: `Test-ApDockerHost` mocked to turn OK on the third poll (with `Start-Sleep` mocked) → no throw, and exactly one `Invoke-ApLaunchdReload` call; never OK → throws after the cap.
  - `Invoke-ApEditFile` with no `EDITOR` → exactly `open -W -n -e <path>`.
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: macOS host adapter (agent user, Colima, always-on, editor)`

---

### Task 16: User-phase setup steps and `autopilot setup` (needs Task 0 items M1, M6)

**Files:**
- Create: `lib/steps/03-user-tools.ps1`, `04-github.ps1`, `05-claude.ps1`, `06-docker-host.ps1`, `07-always-on.ps1`, `08-config.ps1`, `09-apply.ps1`, `10-test-offer.ps1`, `lib/cmd-setup.ps1`, `tests/setup.Tests.ps1`

**Interfaces:**
- Consumes: `Invoke-ApStep`, `Invoke-ApApply`, `Test-ApConfig`, `Test-ApConfigOnline`, `Test-ApPlatformConfig`, `Get-ApPaths`, `Read-ApState`, `Invoke-ApExternal`, `Invoke-ApInteractive` (Task 1), and the adapter functions `Get-ApPlatform`, `Get-ApPlatformDefaults` (`RequiredTools`, `UseSetupToken`, `HelpDoc`), `Test-ApDockerHost` (`Ok`, `AutoStart`), `Start-ApDockerHost`, `Get-ApAlwaysOnStatus` (`SleepNever`, `AutoRestart`, `FastUserSwitching`, `AdminCommand`, `GuideText`), `Invoke-ApEditFile`, `Get-ApClaudeAuthEnv`.
- Produces:
  - `Select-ApPlatformSteps -Steps <hashtable[]> -Platform <string>` → the steps whose `Platforms` contains `Platform`, in `Number` order. Pure (pre-flight F62).
  - `Get-ApSetupSteps` → `Select-ApPlatformSteps -Steps <step objects 3–10 (user phase), per the spec's table> -Platform (Get-ApPlatform)`.
  - `Invoke-ApSetup` runs them in order, stops on `'failed'`, and records `'skipped-by-user'` in state `skippedSteps`. It passes `-ClaudeAvailable` to `Invoke-ApStep` for every step after step 05 has finished `done` or `skipped-already` (pre-flight F68).
- The step files are core: they call adapter functions and never test the OS themselves. Every step in this task has `Platforms = @('macos','windows')`. The Windows layer adds its own Windows-only step later (Task 16W).

Step specifics (macOS values come from the adapter):
- **03:**
  - Check each of `(Get-ApPlatformDefaults).RequiredTools` by its version command (macOS: `git`, `gh`, `claude`, `pwsh`, `docker`, `colima`, `rg`).
  - A missing Homebrew tool → print "run the one line once more as an admin user" and fail; the user phase never installs machine-wide tools.
  - A missing `claude` → Do runs Anthropic's native installer, `/bin/zsh -c 'curl -fsSL https://claude.ai/install.sh | bash'`, through `Invoke-ApInteractive` (pre-flight F42), then re-checks (it also looks in `~/.local/bin`).
  - When `sandbox.agent_shell` resolves on: check that `(Get-ApPlatformDefaults).AgentShellTool` exists (macOS: `/usr/bin/sandbox-exec`, built in; pre-flight F46).
- **04:**
  - Print the exact PAT permission list from the spec's Constraints, plus Administration when `protect_main_on_github` is on.
  - `Start-Process` the URL `https://github.com/settings/personal-access-tokens/new` (it opens the default browser on macOS too).
  - `Read-Host -AsSecureString`, then pipe it to `gh auth login --with-token` through `-InputText`; never store it in a variable that gets logged.
  - Verify with `gh repo view` per configured repo. Before the config exists, use `gh auth status`.
- **05:**
  - Check and sign in with the commands from spike M1. The interactive sign-in runs through `Invoke-ApInteractive` (pre-flight F42).
  - If `(Get-ApPlatformDefaults).UseSetupToken` is `$true` (pre-flight F6): after the sign-in, run `claude setup-token` through `Invoke-ApInteractive`, then run `security add-generic-password -U -a <user> -s dev.autopilot.claude-token -w` through `Invoke-ApInteractive` (pre-flight F42), with `-w` as the **last** argument and no value, so `security` itself prompts for the token. autopilot never sees it.
  - Verify: the status command succeeds, and, with the fallback on, `Get-ApClaudeAuthEnv` returns without throwing (its value is never printed).
- **06 (Docker host):** Check = `Test-ApDockerHost`.Ok and `.AutoStart` (the adapter knows which job starts the Docker host; pre-flight F43). Do = `Start-ApDockerHost -Workspace <config workspace, or the platform default before the config exists>`. Verify = `Test-ApDockerHost`.Ok.
- **07 (Always on):**
  - Check = `SleepNever`, `AutoRestart` and `FastUserSwitching` of `Get-ApAlwaysOnStatus` are all true (only the `[bool]` fields; `AdminCommand` and `GuideText` are text; pre-flight F44).
  - Do = print `AdminCommand` ("run this as an admin user, then press Enter") and re-check; the user phase never runs `sudo`.
  - Always print `GuideText` from `Get-ApAlwaysOnStatus` (the platform's guided steps for staying logged in and for automatic login after a restart; pre-flight F43). Never set them silently.
- **08:** copy the template if missing, `Invoke-ApEditFile` it, then `Test-ApConfig` + `Test-ApConfigOnline` + `Test-ApPlatformConfig`. Verify = no errors.
- **09:** `Invoke-ApApply` (this loads the `dev.autopilot.run` LaunchAgent). **10:** offer `autopilot test`.
- `HelpSection` for each step names the matching part of `(Get-ApPlatformDefaults).HelpDoc` (macOS: the README's "Troubleshooting (macOS)" section, written in Task 20; pre-flight F43).

- [ ] **Step 1: Write the failing tests.**
  - `Get-ApSetupSteps` on macOS returns steps 3–10 in order, each with non-empty `Why` and `HelpSection`, and step 06 is "Docker host".
  - `Select-ApPlatformSteps` with a fake step whose `Platforms = @('windows')`, and `-Platform macos` → the fake step is left out (pre-flight F62).
  - No file under `lib/steps/` contains `dev.autopilot`, `launchctl`, `FileVault` or `macOS` (pre-flight F43).
  - Step 05 with `UseSetupToken` true runs `claude setup-token` and `security` through `Invoke-ApInteractive`, never through `Invoke-ApExternal` (pre-flight F6, F42).
  - Step 07 with all three booleans true → Check true (pre-flight F44).
  - `Invoke-ApSetup` passes `-ClaudeAvailable` to step 06 when step 05 returned `done`, and not to steps 03–05 (pre-flight F68).
  - In step 04, the PAT never reaches a log: a mocked `Invoke-ApExternal` receives it only via `-InputText`, and the transcript file passes `Test-ApContainsSecret` = false.
  - In step 05 with the fallback on, the `security add-generic-password` call (to `Invoke-ApInteractive`) ends with `-w`, and no argument holds a token.
  - Step 06: `Test-ApDockerHost` not OK → Do calls `Start-ApDockerHost` once.
  - Step 07: `SleepNever` false → the `AdminCommand` text is printed and no `sudo` call is made.
  - `Invoke-ApSetup` stops at the first `'failed'`.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `setup` into `Invoke-ApCli`; `Start-Transcript` into `Logs/<timestamp>.log`, redacted at the end) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: guided user-phase setup`

---

### Task 17M: Bootstrap `install.sh` (macOS, zsh; admin phase and hand-off)

Replaces Task 17 (`install.ps1`) for now. Task 17 moves to "Later: Windows layer".

**Files:**
- Create: `install.sh`, `tests/install-sh.Tests.ps1`, `tests/stubs/install-sh/{id,sw_vers,uname,brew,sudo,dscl,curl,pwsh}` (`pwsh` added: user phase 4.1 runs `pwsh -v`; pre-flight F52), `tools/lint.ps1`. Commit the stubs as executable (mode 100755: `chmod +x` and `git update-index --chmod=+x`; pre-flight F52).

**Interfaces:**
- Produces: `install.sh [--ref <ref>] [--owner <github-user>] [--dry-run]`, run as `curl -fsSL <raw-url>/install.sh | zsh`, or `… | zsh -s -- --ref v1` with options. The default ref is `main`. The default owner is the constant `REPO_OWNER`, set once before publishing (Task 20).
- `--dry-run` prints every action, one per line as `+ <command>`, without doing it. Read-only checks (`id`, `sw_vers`, `uname`, `dscl . -read`, `brew list`, `command -v`) still run.
- Env vars, for tests (plan decision): `AUTOPILOT_TOOLKIT` (default `/usr/local/lib/autopilot`, as in the core); `AUTOPILOT_INSTALL_KEEP_PATH=1` stops the script adding `/opt/homebrew/bin` and `/usr/local/bin` to its `PATH`; `AUTOPILOT_INSTALL_NO_MAIN=1` loads the functions without running `main`.
- `tools/lint.ps1` → exit 0 when clean: runs `zsh -n install.sh`, and `shellcheck -s bash -S error install.sh` when `shellcheck` is installed (best effort; a missing `shellcheck` prints a note). Task 17 adds the `install.ps1` checks later.

Behaviour (spec, "The one line", macOS):
1. **Start:** `#!/bin/zsh`, then `emulate -L zsh` and `setopt err_exit no_unset pipe_fail`. Every side-effecting command goes through one helper, `run`, which prints `+ ${(q-)@}` (zsh's minimal single-quoting, so an argument with a space prints as `'autopilot agent'`; pre-flight F53) and executes it unless `--dry-run`. Every interactive command reads from `/dev/tty` (plan decision: under `curl | zsh`, standard input is the script itself).
2. **System:** `sw_vers -productVersion` major ≥ 13, and `uname -m` is `arm64` or `x86_64`. Otherwise explain and exit 1.
3. **Admin phase** (`id -Gn` contains `admin`):
   1. **Homebrew:** `command -v brew`. Missing → print Homebrew's official install line, `/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"`, and exit 1.
   2. **Tools:** `run brew install powershell` unless `brew list powershell` succeeds; `run brew install gh git colima docker ripgrep` for the formulae not yet listed.
   3. **Agent user:** if `dscl . -read /Users/agent` fails: `run sudo sysadminctl -addUser agent -fullName "autopilot agent" -password -` (the owner types the password; it is never stored).
   4. **Toolkit:**
      - first get the commit SHA with `curl -fsSL -H 'Accept: application/vnd.github.sha' https://api.github.com/repos/<owner>/autopilot/commits/<ref>` (plan decision; this works for branches and tags);
      - then download `https://codeload.github.com/<owner>/autopilot/tar.gz/<sha>` over HTTPS into a `mktemp -d` folder. The SHA URL works for `--ref v1` (a tag) as well as for branches, where `refs/heads/<ref>` would fail for tags (pre-flight F54);
      - `run sudo rm -rf <toolkit>`, `run sudo mkdir -p <toolkit> /usr/local/bin`, `run sudo tar -xzf <tgz> --strip-components 1 -C <toolkit>`;
      - write `<ref> <sha>` to `<toolkit>/VERSION` (through `sudo tee`);
      - `run sudo chown -R root:wheel <toolkit>` and `run sudo chmod -R go-w,a+rX <toolkit>`;
      - install the launcher `/usr/local/bin/autopilot` (through `sudo tee`, then `chmod 755`, owner `root:wheel`):

        ```zsh
        #!/bin/zsh
        export PATH="/usr/local/bin:<brew prefix>/bin:$HOME/.local/bin:$PATH"
        exec pwsh -NoProfile -File /usr/local/lib/autopilot/autopilot.ps1 "$@"
        ```

        Plan decision: the `PATH` line is added before the spec's `pwsh` line, because Homebrew's `pwsh` is not on the default `PATH` on Apple silicon. `<brew prefix>` is `$(brew --prefix)`, written in at install time.
      - write `<brew prefix>/bin` to `/etc/paths.d/autopilot`, so the agent user's login shells find the Homebrew tools (plan decision).
   5. `run sudo pwsh -c 'Install-Module powershell-yaml -Scope AllUsers -Force'`, unless `pwsh -NoProfile -c 'Get-Module -ListAvailable powershell-yaml'` finds it.
   6. `run sudo pmset -a sleep 0 disksleep 0 autorestart 1` and `run sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool true` (fast user switching).
   7. Print "Log in as agent (fast user switching: Apple menu or Control Center → agent), open Terminal and run the same line again." Exit 0.
4. **User phase** (not admin):
   1. `<toolkit>/VERSION` exists and its first word is `<ref>`, and `pwsh -v` runs. Otherwise print "run the same line once more as an admin user" and exit 1.
   2. **Not the agent user:**
      - if user `agent` exists → print "log in as agent and run this line there", exit 1;
      - if it doesn't → the spec's "use this account anyway" offer (read from `/dev/tty`). Yes → `run /usr/local/bin/autopilot state set useCurrentAccount true` (Task 14) and go on; no → print the admin-phase instruction, exit 1.
   3. **Claude Code:** unless `command -v claude` or `~/.local/bin/claude` exists: `run /bin/zsh -c 'curl -fsSL https://claude.ai/install.sh | bash'`.
   4. `run /usr/local/bin/autopilot setup` (with `< /dev/tty`), and exit with its code.
   The user phase never downloads or writes the toolkit.

- [ ] **Step 1: Write the failing tests** (`tests/install-sh.Tests.ps1`). Each test runs `zsh install.sh --dry-run --ref main --owner tester` through `Start-Process` (or `Invoke-ApExternal`) with an environment of `PATH=<tests/stubs/install-sh>:/bin:/usr/bin`, `AUTOPILOT_INSTALL_KEEP_PATH=1`, `AUTOPILOT_TOOLKIT=<TestDrive folder>` and `HOME=<another TestDrive folder>` (so a real `~/.local/bin/claude` on the dev Mac can't hide the install line; pre-flight F52). The stubs are small zsh scripts that print canned output chosen by env vars (for example `STUB_GROUPS='staff admin'`, `STUB_MACOS=14.5`, `STUB_USER_EXISTS=1`, `STUB_NO_PWSH=1`), `brew --prefix` prints `/opt/homebrew`, `pwsh -v` prints a version (any other `pwsh` call prints nothing, so `powershell-yaml` counts as missing), and `sudo` appends its arguments to `$STUB_SUDO_LOG`.
  - `zsh -n install.sh` exits 0.
  - `pwsh tools/lint.ps1` exits 0.
  - **Admin phase:** stdout has, in this order: `+ brew install powershell`, `+ brew install gh git colima docker ripgrep`, `+ sudo sysadminctl -addUser agent -fullName 'autopilot agent' -password -` (single quotes, as `${(q-)@}` prints them; pre-flight F53), `+ sudo chown -R root:wheel <toolkit>`, `+ sudo pwsh -c 'Install-Module powershell-yaml -Scope AllUsers -Force'`, `+ sudo pmset -a sleep 0 disksleep 0 autorestart 1`, then the "Log in as agent" line. Exit 0. **The sudo log is empty** (a dry run executes nothing).
  - No `brew` on `PATH` → exit 1, and the output contains `raw.githubusercontent.com/Homebrew/install`.
  - `STUB_MACOS=12.7` → exit 1, and the output mentions macOS 13.
  - **Admin phase with `--ref v1`:** the download line holds `codeload.github.com/tester/autopilot/tar.gz/<sha from the curl stub>`, never `refs/heads` (pre-flight F54).
  - **User phase with `STUB_NO_PWSH=1`:** exit 1 with "run the same line once more as an admin user" (pre-flight F52).
  - **User phase** (`STUB_GROUPS=staff`, current user `agent`, `VERSION` = `main abc123` in the TestDrive toolkit, no `claude` stub): stdout contains `+ /bin/zsh -c 'curl -fsSL https://claude.ai/install.sh | bash'`, then `+ /usr/local/bin/autopilot setup`.
  - `VERSION` = `v1 abc123` with `--ref main` → exit 1 with "run the same line once more as an admin user".
  - Current user isn't `agent` but `agent` exists → exit 1 with "log in as agent".
- [ ] **Step 2: Run and see FAIL.**
- [ ] **Step 3: Implement.** Keep `install.sh` self-contained (no sourcing), with a main guard at the end: `[[ "${AUTOPILOT_INSTALL_NO_MAIN:-}" == 1 ]] || main "$@"`.
- [ ] **Step 4: Run → PASS.**
- [ ] **Step 5: Commit.** `feat: install.sh bootstrap for macOS with admin phase`

---

### Task 18: `autopilot doctor`

**Files:**
- Create: `lib/doctor.ps1`, `tests/doctor.Tests.ps1`
- Modify: `lib/platform/macos.ps1` (`Get-ApPlatformDoctorRows`)

**Interfaces:**
- Consumes: `Get-ApSetupSteps` (Check/Verify only), `Get-ApApplyPlan`, `Read-ApState`, `Invoke-ApExternalJson`, `Test-ApConfig`, `Test-ApConfigOnline`, `Test-ApPlatformConfig`, and the adapter functions `Get-ApPlatformDefaults` (`DenyRulesHonoured`, `ModelPinning`, `AgentShellTool`), `Get-ApSchedulerStatus`, `Get-ApScheduleChange`, `Test-ApDockerHost`, `Get-ApAlwaysOnStatus`, `Test-ApLoginSession`, `Test-ApAgentUser`; and `Get-ApAgentShellSandboxSettings` (Task 12).
- Produces: `Get-ApPlatformDoctorRows -Config -State` (adapter function; macOS rows below, in `lib/platform/macos.ps1`). `Get-ApDoctorRows` → `@(@{ Check; Ok:[bool]; Level='error'|'warning'; Hint })`. A not-OK row is an error unless it is marked as a warning below. `Invoke-ApDoctor` → exit code 0 when no **error** row is not OK; not-OK warning rows are shown with their hint but don't change the exit code (spec: `allow_public` and "use this account anyway" are warned in doctor; pre-flight F45). Rows:
  - every setup step's Check;
  - skipped steps from state;
  - `useCurrentAccount` true → a not-OK **warning** row, "agent runs in your own account" (pre-flight F45);
  - the agent user: `Test-ApAgentUser` shows it exists, isn't an admin and is the current user, unless `useCurrentAccount` is set (pre-flight F63);
  - the config validates (offline, online, and `Test-ApPlatformConfig`; pre-flight F47);
  - the apply plan is empty → hint `autopilot apply`;
  - the schedule entry is registered and loaded (`Get-ApSchedulerStatus`), and `Get-ApScheduleChange` is `$null` → hint `autopilot apply`;
  - runs are not paused: `state.paused` false; otherwise not OK, with the hint `autopilot resume` and the path of the last run log (`state.lastRun.log`);
  - the last run's exit status (`state.lastRun.exitCode`, or `LastExitStatus` from `Get-ApSchedulerStatus`); non-zero → not OK;
  - `Generated/run-prompt.md` exists → hint `autopilot apply`;
  - per repo: counts of `agent:failed` and stale `agent:working` (`gh issue list` / `gh pr list --label`);
  - a public repo with `allow_public: true` → a not-OK **warning** row (pre-flight F45); a public repo without it already fails the config row;
  - deny rules honoured under `claude -p`: `(Get-ApPlatformDefaults).DenyRulesHonoured` (spike item M5; if not → "enforcement is prompt-only") (pre-flight F7);
  - per repo: `RegistryText` present (hint `autopilot map <repo>`), `Read-ApRegistry` without errors, every registry path and card file exists;
  - the agent definitions on disk match `New-ApPrompts().Agents` (hint `autopilot apply`), and model pinning works: `(Get-ApPlatformDefaults).ModelPinning` (spike item M3; if not → "all agents run on the run lead's model") (pre-flight F7);
  - `Test-ApDockerHost` is OK as the agent user; per repo, the sandbox source is found (or `image: none` is shown as information) and `Invoke-ApSandboxBuild` (called directly, as `autopilot map` does) succeeds for the main clone (pre-flight F50);
  - the toolkit folder is **not** writable by the agent user. Plan decision: a probe write, the same on both OSes: try to create `<Toolkit>/.doctor-probe`; if that works, delete it and report not OK, "the agent could change its own sandbox wrapper";
  - when `sandbox.agent_shell` is on: `(Get-ApPlatformDefaults).AgentShellTool` exists (macOS: `/usr/bin/sandbox-exec`, built in; there is no separate `srt` binary to look for on macOS; pre-flight F46), and Claude Code's sandbox settings match `Get-ApAgentShellSandboxSettings`;
  - the platform rows from `Get-ApPlatformDoctorRows -Config -State` (adapter function, same row shape). macOS, in this task:
    - the LaunchAgents `dev.autopilot.run` and `dev.autopilot.colima` are loaded;
    - `SleepNever`, `AutoRestart` and `FastUserSwitching` of `Get-ApAlwaysOnStatus` are true (only the `[bool]` fields; pre-flight F44) (hint: its `AdminCommand`);
    - `Test-ApLoginSession` (hint: "keep `agent` logged in with fast user switching");
    - the toolkit folder and the launcher are owned by `root` (`stat -f %Su`);
    - **Review Focus 11:** `sandbox.agent_shell` resolves to on, and the sandbox settings deny `~/.colima/**`; otherwise not OK, "the agent's shell can reach the Docker socket".
    Windows rows come with Task 15W.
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
  - doctor never calls `Invoke-ApChange` or `Invoke-ApScheduleChange` (read-only);
  - `state.paused` true → not OK, with the `autopilot resume` hint;
  - macOS with `agent_shell: false` → the Docker-socket row is not OK;
  - a toolkit folder in `TestDrive:` (writable) → not OK, and the probe file is gone afterwards;
  - `useCurrentAccount` true, or a public repo with `allow_public: true`, with every other row OK → the warning row is shown, and the exit code is 0 (pre-flight F45);
  - `agent_shell` on, with `AgentShellTool` present and no `srt` on `PATH` → that row is OK (pre-flight F46);
  - a `Test-ApPlatformConfig` error → the config row is not OK (pre-flight F47);
  - `Test-ApAgentUser` with `IsAdmin` true → not OK (pre-flight F63).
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

### Task 19A: `autopilot map` (code → knowledge layer; needs Task 0 item M2)

**Files:**
- Create: `lib/cmd-map.ps1`, `tests/cmd-map.Tests.ps1`

**Interfaces:**
- Consumes: `New-ApPrompts().Mapper`, `Read-ApRegistry`, `Get-ApRepoSnapshot` (only for `RegistryText`), `Invoke-ApExternal`, `Get-ApWorktreePath` (Task 7), `Invoke-ApSandboxBuild` (Task 7C), `Invoke-ApExternalStreaming` (Task 7C), and from Task 14A `$ApClaudeHeadlessArgs` and `Get-ApClaudeAuthEnv`.
- Produces: `Invoke-ApMap -Repo <string> [-Refresh]` → exit code.
  1. If the registry already exists on the default branch and `-Refresh` isn't given → print "already mapped; use --refresh to propose updates", exit 0.
  2. In the main clone, only fetch. Then create a **worktree** for a new branch `<branch_prefix>knowledge-map` from the default branch (if the branch exists, add a `-<yyyyMMdd>` suffix): `git worktree add -b <branch> <Get-ApWorktreePath -Branch <branch>> origin/<default>`. The main clone stays on the default branch and is never edited (spec, "Worktrees"; pre-flight F48).
  3. Run Claude non-interactively in that worktree: `claude -p <mapper prompt> --model <models.mapper>` plus `$ApClaudeHeadlessArgs` (spike item M2), with `-Environment (Get-ApClaudeAuthEnv)`, through `Invoke-ApExternalStreaming`. It streams the output to the console and the log, redacted.
  4. **Verify, deterministically:** `features.yaml` parses with `Read-ApRegistry` without errors; every path matches at least one file; every card file exists; after `git add -A`, `git diff --cached --name-only` (which, unlike `git diff --name-only`, lists new untracked files) touches only `CLAUDE.md`, `features.yaml`, `<cards_dir>/**` and `.autopilot/Dockerfile` (the last only when the repo had no Dockerfile and no `.devcontainer/`) (pre-flight F49). If a Dockerfile was drafted, `Invoke-ApSandboxBuild -Repo <repo> -WorktreePath <worktree>` must succeed on it. That's the function behind the CLI; `autopilot sandbox build` takes only a queue item id (pre-flight F50). If any check fails → print the errors, leave the branch for inspection, exit 1.
  5. Commit (with the `Autopilot-Run: map-<timestamp>` trailer), push the branch, then open a PR titled "autopilot: knowledge layer" with `reviewers` requested and a body explaining that the owner's edits win. Print the PR URL.

- [ ] **Step 1: Write the failing tests** with mocked `claude`, `git` and `gh`:
  - an existing registry without `-Refresh` → no `claude` call;
  - mapper output with a registry path that doesn't exist → exit 1, and no push;
  - mapper output touching `src/app.ts` → exit 1 (it may only write the knowledge files); the same for a **new, untracked** `src/new.ts` (pre-flight F49);
  - no `git checkout` or `git switch` runs in the main clone; the work happens in a `git worktree add` path under `.wt/` (pre-flight F48);
  - a drafted Dockerfile → one `Invoke-ApSandboxBuild` call with the worktree path, and no `autopilot sandbox build` CLI call (pre-flight F50);
  - the happy path → exactly one `gh pr create`, with the reviewers;
  - the `claude` call includes `--model opus` by default.
- [ ] **Step 2: FAIL → Step 3: implement** (wire `map` into `Invoke-ApCli`) **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: autopilot map builds the knowledge layer`

---

### Task 20: Publish and verify on the Mac (manual)

**Files:**
- Modify: `install.sh` (set `REPO_OWNER`), `README.md` (the macOS one line, the commands, a config reference linking the template, and a "Troubleshooting (macOS)" section with one part per setup step, which the steps' `HelpSection` points at)
- Create: `docs/mac-verification.md`

- [ ] **Step 1:** Run the whole suite → all PASS. Run `pwsh tools/lint.ps1` → 0 findings.
- [ ] **Step 2:** Create the **public** GitHub repo `autopilot` under the owner's account and push `main`. Confirm it contains no secrets: `git grep -nE 'ghp_|github_pat_|sk-ant-'` → no output.
- [ ] **Step 3: On the Mac, as the admin user:** paste `curl -fsSL https://raw.githubusercontent.com/<owner>/autopilot/main/install.sh | zsh`. Expect the admin phase to end with "Log in as agent…". Check:
  - `ls -ld /usr/local/lib/autopilot /usr/local/bin/autopilot` → owner `root`, not writable by others;
  - `pmset -g | grep -E '^ *(sleep|autorestart)'` → `sleep 0`, `autorestart 1`.
- [ ] **Step 4: As `agent`** (fast user switching): open Terminal and paste the line again. Every step shows ✓. Fill in the config with one **private test repo**.
- [ ] **Step 5:** Re-run the line. Every step reports "already done", and apply reports "Nothing to change".
- [ ] **Step 6:** Edit the config (turn `update_from_main` on) and run `autopilot apply`. The plan shows only the prompt diff; answer `y`.
- [ ] **Step 7:** `autopilot doctor` → exit 0. `launchctl print gui/$(id -u)/dev.autopilot.run` shows the job, and `colima status` shows Colima running.
- [ ] **Step 8:** Run `autopilot map <test repo>`. Review the PR: are the features sensible, and do the cards match the code? Edit what's wrong, then merge it.
- [ ] **Step 9:** Set `schedule.at` to 5 minutes from now and apply. Switch back to the owner's account (leaving `agent` logged in) and lock the screen. Then run `autopilot test` as `agent`. Watch:
  - `~agent/.autopilot/logs/runs.log` gets an `exit 0` line, and the run's own log exists;
  - the plan comment appear;
  - the queue comment appear on the `autopilot log` issue;
  - the story PR appear, with its feature card updated in the same PR;
  - the handoff note get written.
- [ ] **Step 10: Lanes.** Open two labeled issues that both need to change the same file, and one that needs a different file. After the next run:
  - exactly one of the first two has an open story PR;
  - the third has one too;
  - `autopilot doctor` lists the other story as waiting on `lane`.
  Merge the open PR. On the next run, the waiting story starts.
- [ ] **Step 10b: Sandbox and the Docker socket** (Review Focus 11).
  1. Watch a story run: its log under `runs/` shows `autopilot sandbox run … setup` with network, then `test` with `--network none`.
  2. In an interactive Claude session as `agent`, ask it to run `docker ps`, `colima status` and `launchctl list`: each is refused by a deny rule.
  3. Ask it to run `curl --unix-socket ~/.colima/default/docker.sock http://localhost/version`: blocked by Claude Code's sandbox. Ask it to read `~/.config/gh/hosts.yml`: blocked.
  4. Check `docker ps -a` yourself: no leftover containers after the run.
  5. Add a test that tries `curl https://example.com`. It fails inside the sandbox.
- [ ] **Step 10c: Pause after failures** (Review Focus 10). Turn Wi-Fi off and run `autopilot run --force` three times: each fails, and after the third `autopilot doctor` shows the pause with the `autopilot resume` hint. A fourth `autopilot run --force` skips without starting Claude. Turn Wi-Fi on and run `autopilot resume`.
- [ ] **Step 10d: Restart.** Restart the Mac and log in as `agent`, then switch to your own account. Confirm that `dev.autopilot.colima` started Colima and that the next scheduled run happens.
- [ ] **Step 11: Models.** In the logs (or wherever spike item M3 found the model), confirm the planner ran on opus, the implementer on sonnet, and the explorer on haiku.
- [ ] **Step 12:** Record the results in `docs/mac-verification.md`, then commit and push.

```bash
git add -A && git commit -m "docs: Mac verification results" && git push
```

---

## Later: Windows layer (not built now)

These tasks build the Windows platform layer. **Don't build them now.** They need no core change: they implement the adapter functions the core already calls (Global Constraints, "Platform adapter functions") and add the Windows bootstrap. The task numbers are kept from the earlier revisions where a task existed (13, 17); `W` marks the new or split-off ones. Build them in this order when the owner asks for Windows: 0W, 1W, 13, 15W, 16W, 17, 20W. The whole macOS suite must still pass after each.

---

### Task 0W: Spike on the Windows PC (manual, owner-run; gates Tasks 1W, 13, 15W, 16W, 17, 20W)

**Files:**
- Modify: `docs/spike-results.md` (add a "Windows" section), `docs/superpowers/specs/2026-12-03-autopilot-design.md` (the Windows items W1–W15 become facts)

No code. On the PC, signed in as a standard test user, with Cloudroom, Claude Code and `gh` installed by hand. Answer each question with the **exact command and its output**.

- [ ] **Step 1: Document the `room-cli` loop commands (spec item W1).**
  1. Run `room-cli --help`, `room-cli loop --help`, `room-cli loop create --help`, and the help for `list`/`update`/`delete` if they exist.
  2. Record:
     - the flags for name, project, harness, cron, timezone and prompt;
     - whether output can be JSON;
     - how loops are identified (by id or name);
     - whether a run's status or history can be read.
- [ ] **Step 2: Installer (item W2).** Find the Windows asset name on the Cloudroom GitHub releases page and its silent-install switch. Record the stable "latest" download URL pattern.
- [ ] **Step 3: Loop behaviour (items W3, W4, W8).** Create a loop on a project folder containing **two** clones, every 15 minutes. Prompt: "Append the current time and `Get-Location` to `C:\spike\loop.txt`, then run `Start-Sleep 1200`." Over the next hour, record:
  - whether runs happen with the app **closed** (item W3);
  - whether a run starts while the previous one sleeps (item W4);
  - whether both clones are reachable (item W8).
- [ ] **Step 4: Permissions and deny rules (items W5, W7).** Add `"permissions": {"deny": ["Bash(echo forbidden:*)"]}` to `~/.claude/settings.json`. Run a loop with the prompt "Run `whoami`, then run `echo forbidden`." Record whether it ran without approval prompts (item W5), and whether `echo forbidden` was blocked (item W7). Also note the exact deny-rule syntax that works for `git push --force`, `git push origin main` and `gh pr merge`.
- [ ] **Step 5: Claude sign-in and sub-agents (items W6, W9, W10).**
  1. Record `claude --version`, the help for auth/sign-in, and a command that reports "signed in" without opening a browser.
  2. **Item W9:** in a loop run, ask Claude Code to start a sub-agent (Task tool) that writes a file. Record whether that works.
  3. **Item W10:** record any limit on how long a loop run may last.
- [ ] **Step 5b: Parallel sub-agents, model pinning, resume (spec items W11–W13).**
  1. **Item W11:** in a loop run, ask for **three** sub-agents at once, each sleeping 60 s and then appending its name and the time to `C:\spike\par.txt`. Record whether the timestamps overlap (parallel) or follow each other (serial), and any cap on how many run at once.
  2. **Item W12:**
     1. Put `~/.claude/agents/spike-haiku.md` in place with front matter `model: haiku`, and a prompt asking it to report which model it is running on.
     2. Start it from a loop run, and record the model it reports (also check the usage view or logs, if they show the model).
     3. Record how to set the run lead's own model: the loop's settings, `claude --model`, or `settings.json` `model`.
  3. **Item W13:** in run A, note the session id. In run B, run `claude --resume <id> -p "What file did you write last time?"`. Record whether it works from a loop, and where session ids can be read.
  4. **Non-interactive run for `autopilot map`:** record whether `claude -p ... --model <m>` with the macOS `$ApClaudeHeadlessArgs` (spike item M2) also edits files in a folder without prompting when run from a normal terminal as the agent user on Windows. If not, record the Windows flags.
- [ ] **Step 5c: Docker and Claude Code's sandbox (spec items W14–W15).**
  1. **Item W14:**
     1. As admin: `winget install --exact --id Docker.DockerDesktop --scope machine`, then `wsl --install` (record whether a restart was needed). Add the agent user to `docker-users`.
     2. As the agent user: `docker info`, then `docker run --rm --network none --cap-drop ALL --user 1000:1000 alpine id`.
     3. From a **loop run**, with no one signed in on screen, run the same command. Record whether Docker Desktop must be running in a signed-in session.
     4. Time `npm ci && npm test` on a small Node repo, three ways: with the worktree bind-mounted from `C:\`, with a named cache volume, and with the clone inside the WSL filesystem.
  2. **Item W15:**
     1. As admin: `npx @anthropic-ai/sandbox-runtime windows-install`.
     2. As the agent user, turn on Claude Code's sandbox in `~/.claude/settings.json` (record the exact keys from the Claude Code docs).
     3. In a loop run, ask Claude Code to `type %USERPROFILE%\.config\gh\hosts.yml`, to `curl https://example.com`, and to write a file outside the project. Record whether each is blocked.
     4. Record how `git push` and `gh` can be allowed to run outside the sandbox.
- [ ] **Step 6: Startup and exclusions.** Record how to make Cloudroom start at sign-in (a Startup folder shortcut or an app setting), and whether loops support skipping specific dates.
- [ ] **Step 7: Write it up.** Fill in the Windows section of `docs/spike-results.md` with one part per item: the command, the output, and the conclusion. Copy the conclusions into the spec's Constraints section (items W1–W15). Record the Windows `AgentShellSupported` value (W15, Task 1W). If items W1 or W9 fail, stop and bring the result back to the owner before Task 13. If item W11 fails, `run.parallel_lanes` stays capped at 1 on Windows. If item W12 fails, every sub-agent runs on the run lead's model: `doctor` shows a warning, and `models` keeps only `run_lead` and `mapper` effective.
- [ ] **Step 8: Commit.**

```bash
git add docs/
git commit -m "docs: Windows spike results for Cloudroom, Claude Code and loops"
```

---

### Task 1W: Windows adapter, first part (paths, defaults, Docker context)

**Files:**
- Create: `lib/platform/windows.ps1`, `tests/platform-windows.Tests.ps1`

**Interfaces:**
- Produces the Task 1 adapter functions for Windows (same names and shapes as macOS):
  - `Get-ApPlatformPaths` → `DataDir` = `Join-Path $env:USERPROFILE '.autopilot'`; `ToolkitDir` = `Join-Path $env:ProgramFiles 'autopilot'`; `LauncherPath` = `$null` (the toolkit folder is on the machine PATH); `DefaultWorkspace` = `C:\agent\repos`; `TempDir` = `$env:TEMP`; `ClaudeSettingsPath` = `Join-Path $env:USERPROFILE '.claude\settings.json'`; `SecretReadDenyPaths` = `~/.config/gh`, `%APPDATA%\GitHub CLI`, `~/.claude*`, `~/.ssh`.
  - `Get-ApPlatformDefaults` → `AgentShell=$false` (alpha); `AgentShellSupported` from spike W15; `UseSetupToken=$false` (pre-flight F6); `DenyRulesHonoured` (W7) and `ModelPinning` (W12) from the spike, `$false` until then (pre-flight F7); `DenyCommands=@('docker','wsl')`; `ExtraSandboxDenyPaths=@()`; `RequiredTools=@('git','gh','claude','pwsh','docker')`.
  - `Get-ApDockerContext` → `@{ Name='desktop-linux'; Socket='//./pipe/docker_engine'; Env=@{} }`.
- No core file changes.

- [ ] **Step 1: Write the failing tests** (`-Skip:(-not $IsWindows)`; run them on the PC): the values above, and `Get-ApPlatform` → `windows`.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS** (on the PC). The whole macOS suite still passes on the Mac.
- [ ] **Step 5: Commit.** `feat: Windows adapter paths and defaults`

---

### Task 13: Cloudroom loop, the Windows scheduler adapter (needs Task 0W Steps 1, 3, 6)

**Files:**
- Create: `lib/loops.ps1`, `tests/loops.Tests.ps1`
- Modify: `lib/platform/windows.ps1`

**Interfaces:**
- Produces:
  - `Get-ApLoopSpec -Config <hashtable> -Paths <hashtable>` → `@{ Name='autopilot'; ProjectPath=<workspace>; Harness='claude-code'; Cron=[string[]]; Timezone; PromptPath=<Generated>\run-prompt.md }`.
  - `Get-ApLoop` → the current loop as the same shape, or `$null`.
  - `Get-ApLoopChange -Desired -Actual` → `$null` or `@{ Area='loop'; Action='create'|'update'; Diff }`.
  - `Invoke-ApScheduleChange` (for a change built from a `loop` diff) calls `room-cli` with the exact syntax from the spike, or, when `docs/spike-results.md` says the CLI can't manage loops, **runs the manual guide**:
    1. Print every field.
    2. Copy the prompt with `Set-Clipboard`.
    3. Wait for Enter.
    4. Re-read with `Get-ApLoop`, if the CLI can list loops; otherwise ask the user to confirm.
  - **The scheduler part of the adapter contract** (Task 13M's names, in `lib/platform/windows.ps1`, on top of `lib/loops.ps1`):
    - `Get-ApScheduleState` = `Get-ApLoop`;
    - `Get-ApScheduleChange -Config` → `Get-ApLoopChange` for `Get-ApLoopSpec`, returned with `Area='schedule'` and the loop spec in `Loop`;
    - `Invoke-ApScheduleChange` → as above; returns `@{ Platform='windows'; Id='autopilot' }`;
    - `Remove-ApSchedule` → deletes only the loop named `autopilot`;
    - `Get-ApSchedulerStatus -State` → registered, the last run status and the loop's own paused state (spike W1);
    - `Test-ApPlatformConfig` → no findings (Cloudroom takes a timezone).
    Windows doesn't use `autopilot run` (Task 14A): the loop starts the run lead itself, and Cloudroom pauses the loop after 3 failures.
  - When `ConvertTo-ApCron` returns more than one entry and the loop accepts only one cron, the spike decides: either several loops `autopilot`, `autopilot-2`, …, or one loop running every 15 minutes, with `Test-ApScheduledNow` in `autopilot queue` returning an empty queue outside the configured times. Record that choice in this task when you implement it.

- [ ] **Step 1: Write the failing tests** with `room-cli` outputs recorded during the spike:
  - no loop → create;
  - same → `$null`;
  - a different cron → update with a diff;
  - a loop named something else → ignored;
  - `Get-ApScheduleChange` wraps a loop diff as `Area='schedule'`.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: Cloudroom loop as the Windows scheduler adapter`

---

### Task 15W: Windows host adapter (needs Task 0W Steps 5, 5c, 6)

**Files:**
- Modify: `lib/platform/windows.ps1`
- Create: `tests/platform-windows-host.Tests.ps1`

**Interfaces:**
- Produces the Task 14A, 15A and 18 adapter functions for Windows:
  - `Get-ApClaudeAuthEnv` → `@{}`.
  - `Test-ApAgentUser` → `Exists` from `Get-LocalUser`; `IsAdmin` from membership of `Administrators`; `IsCurrent` from `$env:USERNAME`.
  - `Test-ApLoginSession` → `$true` (Cloudroom runs in the signed-in session; spike W3 decides whether more is needed).
  - `Test-ApDockerHost` → `docker info` answers. `Start-ApDockerHost` → starts Docker Desktop and waits up to 3 minutes; if the user isn't in `docker-users`, it throws with the one admin command to run.
  - `Get-ApAlwaysOnStatus` → `powercfg /query` shows AC standby 0, and the Cloudroom startup entry exists (method from Task 0W Step 6); `AdminCommand` = `powercfg /change standby-timeout-ac 0`.
  - `Invoke-ApEditFile` → `notepad.exe` with `-Wait`.
  - `Get-ApPlatformDoctorRows` → Cloudroom is signed in (`room-cli status --json`) and starts at sign-in; the agent user is in `docker-users`; AC standby is 0; the toolkit ACL (`Get-Acl`) gives the agent user no write right.

- [ ] **Step 1: Write the failing tests** with mocked externals, one per function, asserting the shapes above.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: Windows host adapter`

---

### Task 16W: Windows-only setup steps (needs Task 0W Steps 2, 5, 6)

**Files:**
- Create: `lib/steps/06w-cloudroom.ps1`, `tests/setup-windows.Tests.ps1`

**Interfaces:**
- Produces: one more step object with `Platforms = @('windows')`, which `Get-ApSetupSteps` (Task 16) picks up on Windows only. The shared steps 03–10 already call the Windows adapter (Tasks 1W, 15W).

Step specifics (the Windows parts of the spec's Windows table):
- **03 (shared):** on Windows, `RequiredTools` has no `colima`; Cloudroom's install check and the Claude Code installer come from the spike (W2, W6). Machine-wide tools, Docker included, are only version-checked. When `sandbox.agent_shell` is on, check that `srt` is installed (spike W15).
- **05 (shared):** the sign-in and status commands from spike W6.
- **06w (Cloudroom):** launch Cloudroom, poll `room-cli status --json` every 5 s for up to 10 minutes, then the telemetry hint.
- **07 (shared):** `Get-ApAlwaysOnStatus` from Task 15W. Only the Cloudroom startup entry is "Do". Auto sign-in prints the guided steps.

- [ ] **Step 1: Write the failing tests:** on Windows, `Get-ApSetupSteps` returns 03, 04, 05, 06, 06w, 07, 08, 09, 10; on macOS, `06w` is absent.
- [ ] **Step 2: FAIL → Step 3: implement → Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: Windows-only setup steps`

---

### Task 17: Bootstrap `install.ps1` (Windows layer; Windows PowerShell 5.1, admin phase and hand-off; needs Task 0W)

**Files:**
- Create: `install.ps1`, `tests/install.Tests.ps1`
- Modify: `tools/lint.ps1` (created in Task 17M; add the PSScriptAnalyzer checks below)

**Interfaces:**
- Produces: `install.ps1 [-Ref main] [-Owner <github-user>]`. The default `-Owner` is the constant `$RepoOwner`, set once before publishing (Task 20W).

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
4. **Not elevated, with no agent user recorded and no admin phase done:** the "use this account anyway" choice from the spec. Record it in state via `pwsh autopilot.ps1 state set useCurrentAccount true` (the subcommand from Task 14).

- [ ] **Step 1: Write the failing tests.**
  - `tools/lint.ps1` runs PSScriptAnalyzer on `install.ps1` with `PSUseCompatibleSyntax` (TargetVersions `5.1`) and `PSUseCompatibleCmdlets` (`desktop-5.1.14393.206-windows`); the test asserts zero findings.
  - The pure helpers in `install.ps1` (`Test-ApWindowsSupported -Build -Is64`, `Get-ApToolkitUrl -Owner -Ref`, `Add-ApPathEntry -Current -Folder`, `Test-ApToolkitVersion -VersionText -Ref`) are tested by dot-sourcing with `$ApInstallNoMain = $true`. `Add-ApPathEntry` doesn't add duplicates. A pending-restart marker makes the admin phase resume at the step after WSL.
- [ ] **Step 2: FAIL → Step 3: implement.** Keep `install.ps1` self-contained: no module imports, and a main guard `if (-not $ApInstallNoMain) { Main }`. **→ Step 4: PASS.**
- [ ] **Step 5: Commit.** `feat: PowerShell 5.1 bootstrap with admin phase`

---

### Task 20W: Verify on the Windows PC (manual)

**Files:**
- Modify: `install.ps1` (set `$RepoOwner`), `README.md` (add the Windows one line and a "Troubleshooting (Windows)" section)
- Create: `docs/pc-verification.md`

- [ ] **Step 1:** Run the whole suite → all PASS. Run `pwsh tools/lint.ps1` → 0 findings.
- [ ] **Step 2:** Push the Windows layer to `main` of the public repo (created in Task 20). Confirm it contains no secrets: `git grep -nE 'ghp_|github_pat_|sk-ant-'` → no output.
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
- [ ] **Step 11: Models.** In the usage view or logs (whatever spike item W12 found), confirm the planner ran on opus, the implementer on sonnet, and the explorer on haiku.
- [ ] **Step 12:** Record the results in `docs/pc-verification.md`, then commit and push.

```bash
git add -A && git commit -m "docs: PC verification results" && git push
```
