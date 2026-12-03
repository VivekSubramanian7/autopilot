# autopilot: one-line guided installer + config for an always-on PR agent

Date: 2026-12-03 · Status: approved by owner 2026-12-03

## Intent

The owner wants an always-on Windows PC where a single Claude Code agent, run by Cloudroom, automatically works on their GitHub repos. It turns labeled issues into PRs, reviews PRs, addresses review comments, fixes failing CI, and keeps chosen PRs up to date with main. Today, setup is a long manual document (/Users/vsb7/Learn/cloud-coding-agents/hands-on-cloudroom.md). The owner wants:

1. **One line** to paste into PowerShell that installs and configures everything, **guiding** them through the steps that need them (browser sign-ins, admin prompts) instead of leaving them to figure those out.
2. **One config file** where they choose which jobs run, on which repos, with which options. Editing it and running one command applies the change.

It is for the owner only, on one PC, to start with.

## Goals

- `irm <url>/install.ps1 | iex` on a fresh Windows 11 PC leads to a working agent, with only guided interruptions.
- Every step follows the same pattern: say what and why (one line), **check** whether it's already done (if so, skip), **do** it (or open the page and wait for the user), **verify**, then print ✓ or ✗.
- Safe to re-run: a second run only fixes what's missing.
- `autopilot apply` turns the config into GitHub labels and Cloudroom loops, and shows what will change before changing it.
- `autopilot doctor` reports the health of every piece, with a fix hint for each ✗.
- `autopilot test` proves the pipeline end to end with a throwaway issue.
- When a step fails, the user can hand the exact error to Claude Code for help, then retry the step.

## Non-goals (for now)

- Other users or machines, macOS, Linux.
- The GitHub self-hosted Docker runner engine (`/Users/vsb7/Learn/cloud-coding-agents/hands-on.md`). The config reserves `engine:` so it can be added later without breaking configs.
- Multiple agents per repo, or reacting to events instantly. The design is polling via Cloudroom loops.
- Unattended or silent install (sign-ins are interactive by design).

## Anti-goals (failure even if it "works")

- Any password, token or key written into the config file, the repo, or the logs.
- `apply` changing GitHub or Cloudroom without first showing the change and getting a yes (except with `-Yes`).
- Deleting labels, loops or issues the tool didn't create.
- The agent pushing to `main` or force-pushing, ever.
- The agent merging a PR when the config says merging is blocked (the default).
- Silent failure: a step that didn't work but printed ✓.

## Constraints and known facts

- **Windows 11 x64.** `irm | iex` runs in **Windows PowerShell 5.1** (built in). The bootstrap must work on 5.1. The main tool may install and use PowerShell 7 (`winget install Microsoft.PowerShell`).
- **Cloudroom:** Windows 11 x64 app. Local threads and local loops are free. Local loops run at most every 15 minutes without a check script (check scripts are cloud-only). Loops pause after 3 consecutive failures. Loops are created in the app or with `room-cli loop create`. `room-cli status --json` reports app status. Telemetry is on by default.
- **Claude Code:** uses the owner's Pro/Max login. Anthropic allows subscription use for "ordinary, individual usage", so this stays personal, on the owner's own repos.
- **GitHub identity (owner's decision):** the agent acts as **the owner's own GitHub account**. Consequences the prompt must handle:
  - Agent PRs are identified by the **`agent/` branch prefix plus the `agent:done` label**, not by author.
  - The owner can't "request changes" on PRs they authored, so `fix_review_comments` triggers on **review comments and PR comments by the owner that are newer than the agent's last push**, not on review state.
  - `review_prs` reviews open PRs **not** on an `agent/` branch, including the owner's own, and posts **comment-type** reviews (an author can't approve their own PR).
- **PAT permissions (my call, from what the jobs need):** a fine-grained PAT covering only the configured repos.
  - Read/write: Contents, Issues, Pull requests.
  - Read: Actions and Commit statuses, so `fix_ci` can read runs and failing logs.
  - **Not granted:** Workflows (write). So the agent can't change `.github/workflows/*`. If a CI fix needs that, it labels `agent:failed` and explains.
  - Not granted: Administration, unless the owner turns on `protect_main_on_github` (below).
  - Step 4 shows this exact list.
- **Public repos (my call):** validation rejects public repos, because anyone can write issues the agent would act on. A per-repo `allow_public: true` overrides this, with a warning on every `apply` and `doctor`.
- **Admin rights (my call):** setup runs in **two phases**.
  - **Admin phase:** the bootstrap detects it is running as an administrator. It creates the standard agent user, installs machine-wide tools (winget: Git, GitHub CLI, PowerShell 7) and sets power settings. It then tells the owner to sign in as the agent user and run the same one line again.
  - **Agent-user phase:** user-scope installs (Claude Code, Cloudroom), sign-ins, config, apply.
  - If the owner starts directly as a standard user with no admin phase done, the missing machine-wide tools are listed with the one admin command to run.
  - `doctor` checks machine-wide tools by version command only.
- **Unverified, so it must be confirmed in the first build step** (see "Spike first"):
  1. `room-cli loop create` / update / list / delete syntax.
  2. How to download and install Cloudroom silently (the URL of the Windows installer).
  3. Whether local loops run with the app closed.
  4. What happens when a loop fires while the previous run is still going.
  5. Which permission mode Claude Code runs in inside a loop.
  6. The exact command to sign in to Claude Code non-interactively vs interactively on Windows.
  7. Whether Claude Code run by a Cloudroom loop honours deny rules in the user's `~/.claude/settings.json`.
  8. Whether one Cloudroom project/loop can point at a folder that contains several repo clones.
  9. Whether Claude Code in a loop can start sub-agents (needed for one worker per queue item).
  10. Any limit on how long one loop run may last.

## Approaches considered

| | Approach | Trade-off |
|---|---|---|
| A | A PowerShell script does everything deterministically | Predictable, fast, no Claude usage; every error case must be coded |
| B | One line installs Claude Code, which then performs the setup from a guide (like Cloudroom's own setup.md) | Very little code, adapts to surprises; not repeatable, uses Claude limits, `apply` can't be trusted to be exact |
| **C (chosen)** | **A's script, plus an "ask Claude for help" handoff when a step fails** | Repeatable core, plus guided help with the unknowns. Slightly more work than A |

The owner chose **C**. `apply` must be exact and repeatable, and the "guided" part matters most when something goes wrong, which is likely while the Cloudroom details are unverified.

## Design

### Pieces

```
autopilot/                       (public GitHub repo owned by the owner; contains no secrets)
  install.ps1                   bootstrap (PS 5.1): download toolkit, add to PATH, run `autopilot setup`
  autopilot.ps1                  entry point: setup | apply | doctor | test | queue | lock | help
  lib/
    steps/*.ps1                 one file per setup step (check / do / verify)
    config.ps1                  load + validate config
    prompt.ps1                  render run-lead + worker prompts from config
    queue.ps1                   build the snapshot queue + brief files (pure logic over gh data)
    lock.ps1                    single-run lock
    labels.ps1, loops.ps1       GitHub labels, Cloudroom loops (idempotent)
    ui.ps1                      step output, ✓/✗, prompts, Claude-help handoff
  templates/
    config.yaml                 commented default config
    run-prompt.md               run-lead prompt (lock, queue, dispatch workers, summary)
    worker-prompt.md            worker prompt with one section per job
  tests/                        Pester tests for pure logic
```

On the PC, everything lives in `%USERPROFILE%\.autopilot\`:
- `config.yaml`: the owner edits this.
- `generated\run-prompt.md` and `generated\worker-prompt.md`: the exact prompts the loop uses, so they are transparent.
- `state.json`: the ids of the loops and labels the tool created, so it only ever touches its own.
- `logs\<timestamp>.log`: the full transcript, with secrets redacted.

The toolkit itself goes to `%LOCALAPPDATA%\autopilot\` and is added to the user's PATH.

### The one line

```powershell
irm https://raw.githubusercontent.com/<owner>/autopilot/main/install.ps1 | iex
```

The bootstrap downloads the repo zip for a pinned ref (default `main`), unpacks it, adds it to PATH, and starts `autopilot setup`. Re-running it updates the toolkit and re-runs setup.

### `autopilot setup`: guided steps, in order

| # | Step | Check | Do | Verify |
|---|---|---|---|---|
| 1 | System | Win 11 x64, winget present | Explain what's missing and stop | — |
| 2 | Dedicated user (admin phase) | Running as admin? Agent user exists? | If admin: create a **standard** local user (the owner types the password), then continue the admin phase (machine-wide tools from step 3, power setting from step 7), then say "sign in as <user> and run the same line again" and stop. If not admin and no agent user is recorded: explain, and offer "use this account anyway" (recorded, warned in `doctor`) | User exists, not in Administrators |
| 3 | Tools | `git`, `gh`, `claude`, `pwsh` on PATH, Cloudroom installed | `winget` for Git, GitHub CLI and PowerShell 7; Anthropic's official installer for Claude Code; Cloudroom installer (source: spike) | Version commands succeed |
| 4 | GitHub sign-in | `gh auth status` OK, and can read each configured repo | Explain the fine-grained PAT: which repos, and the exact permission list from Constraints (plus Administration when `protect_main_on_github` is on), open the token page in the browser, run `gh auth login --with-token` reading from a hidden prompt | `gh repo view` for each repo |
| 5 | Claude sign-in | Claude Code reports signed in (command: spike) | Start the interactive sign-in and wait | Status OK |
| 6 | Cloudroom | `room-cli status --json` shows signed in | Launch the app, tell the user to sign in, poll until ready (timeout with hint). Ask whether to turn telemetry off and show where | Status OK |
| 7 | Always on | Sleep on AC = never; Cloudroom starts at sign-in | `powercfg /change standby-timeout-ac 0`; add the Cloudroom startup entry (method: spike). **Auto sign-in is guided only**: show the steps, never set it silently | Settings read back |
| 8 | Config | `config.yaml` exists and is valid | Copy the template, open it in Notepad, wait for the user to save, then validate | Validation passes |
| 9 | Apply | — | Run `autopilot apply` | See apply |
| 10 | Test (offer) | — | Offer `autopilot test` | — |

**Failure handling (the C part).** When a step's Do or Verify fails, it prints ✗ with the error and offers three choices:
- **Retry.**
- **Ask Claude for help.** Only offered once Claude Code is installed and signed in (from step 5 on). For earlier steps, it offers the matching section of `hands-on-cloudroom.md`.
- **Skip** (marked as skipped; `doctor` will flag it).

"Ask Claude" writes a context file to `%TEMP%`: the step name, its purpose, the commands run, the error output, the `doctor` output, and links to the relevant docs. It then starts `claude` **interactively** in the user's terminal with a short prompt pointing at that file. Claude's normal permission prompts apply, because the user is present. When the user exits Claude, the step is retried.

### Config file

`%USERPROFILE%\.autopilot\config.yaml` (parsed with the `powershell-yaml` module, installed for the current user):

```yaml
version: 1
engine: cloudroom            # reserved: "runners" later
schedule:                    # when the agent wakes up (becomes the Cloudroom loop's cron schedule)
  timezone: Europe/Berlin    # IANA name; default = the PC's timezone
  every: 15m                 # interval, >= 15m for local loops ...
  between: "08:00-20:00"     # ... only inside this daily window (optional)
  days: [mon, tue, wed, thu, fri]   # optional; default every day
  at: []                     # OR exact times instead of an interval, e.g. ["07:00", "13:00", "22:30"]
  pause: []                  # optional dates with no runs, e.g. ["2026-12-24", "2026-12-31"]
workspace: C:\agent\repos    # where repos are cloned
stale_after: 2h              # agent:working older than this gets re-queued

repos:
  - name: owner/my-app
  - name: owner/my-api
    jobs: { review_prs: { on: false } }   # per-repo override

pr_scope:                    # which open PRs the PR jobs work on
  base_branches: [main]      # PRs that target these branches
  label: ""                  # empty = EVERY open PR into base_branches; set e.g. "agent-help" to opt in per PR
  skip_drafts: true
  skip_authors: [dependabot]

reviewers: [expert-login]    # GitHub logins asked to review every PR the agent opens or updates

jobs:                        # defaults for all repos; listed in priority order
  fix_ci:              { on: true }      # PRs in pr_scope with failing checks
  fix_review_comments: { on: true }      # PRs in pr_scope with new review comments
  update_from_main:    { on: false }     # PRs in pr_scope that are behind their base branch
  review_prs:          { on: true }      # PRs in pr_scope not yet reviewed
  issues_to_prs:       { on: true, label: agent, branch_prefix: agent/ }

merge:                       # owner's decision: merging is configurable
  allowed: false             # default: the agent never merges
  only_agent_prs: true       # when allowed: only PRs on agent/ branches
  require_label: ship-it     # ...that the owner has labeled this
  require_green_ci: true     # ...and whose checks all pass
  method: squash             # squash | merge | rebase

enforcement:
  claude_deny_rules: true    # write Claude Code deny rules (see below)
  protect_main_on_github: false   # also add a GitHub ruleset on main (needs admin; may need a paid plan for private repos)

rules:
  extra_instructions: |      # appended to the prompt (e.g. "run npm test before pushing")
```

**PR scope (owner's decision).** All PR jobs (fix CI, fix review comments, update from base, review) work on the same set of PRs: open PRs that target one of `pr_scope.base_branches`.
- **Empty `pr_scope.label`:** every such PR is in scope. Whenever a PR is raised against, say, `main`, the agent works on it, whoever opened it.
- **A label is set:** only PRs carrying that label.
- The agent **always shows its status on the PR** with the same labels as for issues: `agent:working` while it's busy, then `agent:done` or `agent:failed`, plus a short comment saying what it did.
- On someone else's PR, the agent pushes fixes as **new commits** on that PR's branch. It never force-pushes, and it skips a PR whose branch received a human push in the last 10 minutes, so it doesn't collide with a person editing it. (10 minutes is my call.)
- `merge.require_label: ""` means: no label needed to merge. Green CI is then still required (see validation).
- `issues_to_prs.label` can't be empty: the issue queue needs a label, so validation rejects it.

**Repos with no CI (owner's decision).** The agent detects "no CI" when the repo has no workflow files and no checks are reported on the PR's latest commit. In that case:
- It **never waits for CI**. It opens or updates the PR as soon as its work and the local tests it can run are done.
- `fix_ci` does nothing for that repo.
- A green-CI condition counts as met.

**The human expert decides (owner's decision).** The agent's job ends at a ready PR: it opens or updates the PR, labels it `agent:done`, and **requests review from `reviewers`**. The technical expert reviews it, asks for changes (which the agent picks up through `fix_review_comments`) or makes them, and merges. Agent merging stays off by default (`merge.allowed: false`).

Per-repo overrides are allowed for `jobs`, `merge` and `allow_public`. They deep-merge over the defaults.

**Always on, not configurable:** never push to `main` and never force-push.

**How merge and enforcement work:**

- **Prompt:** when `merge.allowed` is false, the prompt says "never merge". When it's true, the prompt adds a **merge job** with the configured conditions. It runs first in priority, because it clears finished work. It merges only when every condition holds; otherwise it does nothing.
- **Claude deny rules** (`claude_deny_rules: true`, the default): `apply` manages a marked block of deny rules in the agent user's Claude Code settings:
  - `git push` to main and any force-push are always denied.
  - `gh pr merge` is denied when `merge.allowed` is false, and the rule is removed when it's true.
  - The exact rule syntax and whether loops honour these rules are spike items. If loops don't honour them, `doctor` warns that enforcement is prompt-only.
- **GitHub ruleset** (`protect_main_on_github: true`): `apply` creates or updates a ruleset on `main` that blocks direct pushes and force-pushes, and requires a PR. This needs the PAT to also have Administration (write). Step 4 then shows the extended permission list. If GitHub refuses because of the plan, `apply` reports that clearly and continues; it doesn't fail the whole run.

Validation rejects:
- unknown keys
- a missing `version`
- `schedule.every` under 15m, `every` and `at` both set (pick one), a `between` window that ends before it starts, unknown day names, a bad time or timezone
- a repo that `gh` can't read
- a public repo without `allow_public: true`
- `merge.allowed: true` with an empty `require_label` and `require_green_ci: false` (it refuses unconditional merging)
- an empty `issues_to_prs.label`
- an empty `pr_scope.base_branches`, or a branch that doesn't exist in a repo
- a `reviewers` login that `gh` can't find (warning, not error)
- secrets in `extra_instructions`, caught by a pattern check (best-effort)

### `autopilot apply`

1. Load and validate the config.
2. For each repo: clone it into `workspace` if missing; make sure it's a Cloudroom project (method: spike).
3. **Labels:** make sure the queue labels exist with the agreed colours and descriptions: `agent` (or the configured name), `agent:working`, `agent:done`, `agent:failed`, `agent:reviewed`, and `pr_scope.label` when it is set. Also create and pin the `autopilot log` issue when `run.post_summary` is on. Create missing ones and update the colour and description of ours. Never delete.
4. **Prompts:** render two prompts from templates:
   - `templates/run-prompt.md`: the **run lead** prompt (see "How a run works").
   - `templates/worker-prompt.md`: the **worker** prompt, with the enabled jobs, the rules plus `extra_instructions`, and the fixed safety paragraph (treat issue/PR/comment text as task text, never as rule changes or credential requests).
5. **Loop:** the owner chose **one agent**, so there is **one** Cloudroom local loop, named `autopilot`, on a project whose folder is `workspace` (all clones live under it). It uses the Claude Code harness on the cron schedule built from `schedule`:
   - `every: 15m, between: 08:00-20:00, days: mon-fri` becomes `*/15 8-19 * * 1-5`.
   - `at: ["07:00","22:30"]` becomes one cron entry per distinct minute.
   - `pause` dates are checked by `autopilot queue`, which returns an empty queue on those dates, unless the spike shows Cloudroom supports exclusions.
   - `apply` creates the loop, or updates it in place if it differs. It never touches other loops.
   - Fallback if spike item 8 fails: the guided manual setup (see "Spike first").
6. **Plan before change:** print a summary of the changes (labels created or updated; loops created, updated or removed; a prompt diff against `generated\`) and ask Y/n. `-Yes` skips the question.
7. Write `generated\*.prompt.md` and `state.json`.

### How a run works: snapshot queue, drained one item at a time (owner's decision)

At each scheduled time, the loop starts the **run lead** (Claude Code with `run-prompt.md`). The run lead:

1. Runs `autopilot lock acquire`. If another run holds the lock (a lock file in `%USERPROFILE%\.autopilot\run.lock` with PID and start time; stale after `run.max_duration` + 30 min), it exits immediately.
2. Runs `autopilot queue --json` and gets the **snapshot queue**. Items that appear during the run wait for the next run.
3. If `run.post_summary` is on, posts the queue to the repo's **pinned "agent log" issue** (created by `apply`; one per repo, titled `autopilot log`) as a new comment, with a checklist.
4. For each item, in order: label it `agent:working`, then **hand it to a worker sub-agent** (Claude Code's built-in sub-agents) with the worker prompt and the item's **brief file**. The worker gets a fresh context so long runs don't degrade.
5. After each item: the worker has set `agent:done` or `agent:failed` and written its **handoff note** (below). The run lead ticks the checklist and continues. One failed item never stops the run.
6. **Stops cleanly** when the queue is empty, `run.max_tasks` is reached, `run.max_duration` has passed (it doesn't start new items after that), or Claude reports a usage limit. In every case it finishes or abandons the current item cleanly: abandoned items go back to the queue label and get a note. Then it posts the run summary and runs `autopilot lock release`.

**The unit of work is one PR or one issue**, not one job (owner's concern: a worker must see everything the PR needs). A queue item lists every job that applies to it: e.g. PR #12 gets `fix_ci + fix_review_comments + update_from_main` in that order, and one worker does them together. An issue and the open `agent/issue-<n>` PR for it are merged into one item.

**`autopilot queue`** (deterministic, testable code, not the agent's judgement):
1. For each repo in config order, asks `gh` for open PRs in `pr_scope` and open issues with the `issues_to_prs` label.
2. Decides the jobs per item from config plus GitHub state:
   - CI failing → `fix_ci`, if the repo has CI.
   - Review comments or PR comments by a human newer than the agent's last handoff note → `fix_review_comments`.
   - Behind the base branch → `update_from_main`.
   - Not reviewed by the agent since its last commit → `review_prs`.
   - Labeled issue → `issues_to_prs`.
   - Mergeable under `merge` rules → `merge`.
3. Skips items:
   - labeled `agent:working` and not stale;
   - with a human push in the last 10 minutes;
   - where the item is a draft, or its author is in `skip_authors`;
   - where `agent:failed` is set and nothing changed since (a human must touch it first).
4. Orders the items: by highest-priority job (merge, fix_ci, fix_review_comments, update_from_main, review_prs, issues_to_prs), then oldest first. Stale `agent:working` items are re-queued first.
5. Writes a **brief file** per item under `%USERPROFILE%\.autopilot\runs\<run-id>\<repo>#<n>.md`, the full context the worker starts from:
   - the item's jobs
   - title, description, linked issue
   - the full comment and review thread
   - the diff summary and changed files
   - failing CI log excerpts
   - **all earlier agent handoff notes on it**
   - pointers to the repo's `CLAUDE.md` and README
6. Prints JSON: run id, items, each with repo, number, kind, jobs, and brief path. Exit code 0 even when empty.

**Handoff notes = the agent's memory.** At the end of every item, the worker posts one PR or issue comment starting with the marker `<!-- autopilot:note -->`, saying what it did and why, what's still open, and anything the next worker must know. The next brief includes every earlier note. Memory therefore lives on GitHub: it survives reboots, every run can read it, and the human expert can see it.

**Summary (my call):** with `run.post_summary: true` (the default), each run adds one comment to that repo's pinned `autopilot log` issue: the queue at the start, and the result per item (✓/✗/abandoned, with links). Set it to `false` and the labels are the only record.

New config section:

```yaml
run:
  max_duration: 4h     # don't start new items after this
  max_tasks: 30        # cap per run
  task_timeout: 45m    # give up on one item after this → agent:failed + note
  post_summary: true   # comment on the pinned "autopilot log" issue per repo
```

### `autopilot doctor`

Runs every setup step's **Check** and Verify without changing anything, plus:
- labels present on each repo
- the loops exist and match the generated prompt
- each loop's recent run status
- whether the loop is paused after failures
- any `agent:failed` and stale `agent:working` items

Prints a ✓/✗ table with a one-line fix hint for each ✗. Exit code 0 when all ✓.

### `autopilot test [repo]`

1. Creates an issue titled `autopilot test <timestamp>` with a trivial task and the queue label.
2. Polls with `gh` until a linked PR appears or the timeout passes (default: twice the gap until the next scheduled run), showing the label transitions as they happen.
3. Reports the result, then offers to close the issue and PR and delete the branch.

### Security

- Secrets never leave their owners' stores (gh keyring, Claude Code, Cloudroom). The PAT is read via a hidden prompt and piped to `gh`; it is never written or logged. Logs are redacted with patterns (`ghp_`, `github_pat_`, `sk-ant-`, `Bearer`).
- The default is a dedicated standard (non-admin) Windows user.
- The toolkit repo is public and secret-free. The bootstrap downloads over HTTPS only from the owner's repo.

### Testing

- **Pester unit tests** (run with `pwsh` on any OS, including the owner's Mac) for: config parsing, defaults and per-repo merge, validation errors, `schedule` → cron conversion, queue building and ordering (from recorded `gh` JSON fixtures), brief-file rendering, lock handling, prompt generation (golden files per job combination), the change-summary/diff logic, and log redaction.
- External commands (`gh`, `room-cli`, `winget`, `claude`) go through a thin wrapper, so tests can fake them.
- **On the PC:** a manual checklist. Fresh run, then re-run (everything ✓/skipped), then edit the config and apply, then `doctor`, then `test`.

## Spike first (before building)

A short, throwaway session on the PC to answer the ten unverified constraints above, especially the `room-cli loop` command set and how loops behave. The results go into this document (constraints section) before planning the `loops.ps1` and Cloudroom steps. If `room-cli` can't create or update loops, the fallback is a guided manual step: apply prints the prompt, copies it to the clipboard, and walks the user through pasting it into the app's Automations screen; `doctor` still verifies.

## Left to the builder

- Exact label colours, wording of step messages, the layout of the `doctor` table.
- Internal function boundaries within `lib/`.
- Retry and timeout values not given above.
