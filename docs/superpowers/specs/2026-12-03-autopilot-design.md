# autopilot: one-line guided installer + config for an always-on PR agent

Date: 2026-12-03 · Status: approved by owner 2026-12-03 · Revised 2026-12-04: issues now go through a planner, stories run in conflict-free lanes, and a knowledge layer saves agents from re-learning the code (see "Issue pipeline", "Knowledge layer" and "Models per stage"). Revised again 2026-12-04: builds and tests run in a Docker sandbox, every work item gets its own git worktree, and Claude Code's own sandbox is tried as a second layer (see "Sandbox and worktrees")

## Intent

The owner wants an always-on Windows PC where a single Claude Code agent, run by Cloudroom, automatically works on their GitHub repos. It turns labeled issues into PRs, reviews PRs, addresses review comments, fixes failing CI, and keeps chosen PRs up to date with main. Today, setup is a long manual document (/Users/vsb7/Learn/cloud-coding-agents/hands-on-cloudroom.md). The owner wants:

1. **One line** to paste into PowerShell that installs and configures everything, **guiding** them through the steps that need them (browser sign-ins, admin prompts) instead of leaving them to figure those out.
2. **One config file** where they choose which jobs run, on which repos, with which options. Editing it and running one command applies the change.
3. **Planned, conflict-free issue work** (added 2026-12-04). Every bug or feature issue is first turned into a plan of one or more small stories. Stories that would edit the same files never run at the same time, so parallel work doesn't produce conflicting PRs.
4. **Don't re-learn the code every time** (added 2026-12-04). The understanding agents build up is kept in the repo (a feature registry and one card per feature) and in the planner's story briefs. A new agent starts from that, not from scratch.
5. **Isolated builds and tests** (added 2026-12-04). Code from the repo and its dependencies (tests, install scripts, builds) never runs directly on the PC. It runs in a throwaway Docker container that can't see your credentials.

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
- More than one loop, or reacting to events instantly. The design is polling via one Cloudroom loop. (Since 2026-12-04, that one run may start several workers in parallel, one per free lane; see "Issue pipeline".)
- Running the whole agent (Claude Code itself) inside a container. Rejected on 2026-12-04: credentials would have to go into the container, and Cloudroom starts Claude Code on the PC. Only builds and tests go in containers.
- Windows containers. Sandboxes are Linux images; a repo that needs Windows to build relies on CI only.
- Adopting Rakazo (github.com/elie222/rakazo) as the engine. Reviewed 2026-12-04: its agent runtime isn't Claude Code, it's a whole platform to host, and its network restriction doesn't work under Docker Desktop on Windows. Some of its container settings are borrowed (see "Sandbox and worktrees").
- Bundling several stories into one big PR. Rejected on 2026-12-04: big PRs are hard to review, one bad story blocks the rest, and they can't be reverted one story at a time.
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
  11. Whether one run lead can start **several sub-agents in parallel**, and how many. Until confirmed, `run.parallel_lanes` is 1.
  12. Whether a sub-agent can be pinned to a **model** (the `model:` field in a Claude Code agent definition) when started from a loop.
  13. Whether a loop run can **resume an earlier Claude Code session** (`claude --resume`). This is needed for warm lane sessions (see "Knowledge layer").
  14. Whether **Docker Desktop** (WSL2 backend) works for the standard agent user once it's in the `docker-users` group. Also: whether `docker run` works from a loop run when no one is signed in on screen, and how fast `npm ci`/tests run on a mounted Windows folder compared with a named volume.
  15. Whether **Claude Code's own sandbox setting** (built on `@anthropic-ai/sandbox-runtime`, `srt`) works on **native Windows** inside a Cloudroom loop run, after `srt windows-install`. Also: which settings keys turn it on, and whether `git`/`gh`/`autopilot` can be excluded from it.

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
  autopilot.ps1                  entry point: setup | apply | doctor | test | queue | lock | plan | scope | sweep | worktree | sandbox | map | state | help
  lib/
    steps/*.ps1                 one file per setup step (check / do / verify)
    config.ps1                  load + validate config
    prompt.ps1                  render run-lead, planner, worker and mapper prompts from config
    queue.ps1                   build the snapshot queue + brief files (pure logic over gh data)
    plan.ps1                    parse + validate a planner's plan comment (pure logic)
    lanes.ps1                   pick runnable stories: touch-set locks, deps, priority (pure logic)
    scope.ps1                   compare a PR's changed files with its story's touch set (pure logic)
    worktree.ps1                one git worktree per queue item: prepare, resolve, remove
    sandbox.ps1                 per-repo Docker image + hardened `docker run` arguments (the only door to Docker)
    lock.ps1                    single-run lock
    labels.ps1, loops.ps1       GitHub labels, Cloudroom loops (idempotent)
    ui.ps1                      step output, ✓/✗, prompts, Claude-help handoff
  templates/
    config.yaml                 commented default config
    run-prompt.md               run-lead prompt (lock, queue, dispatch workers, summary)
    planner-prompt.md           planner prompt: triage, root cause, plan of stories
    worker-prompt.md            worker prompt with one section per job
    mapper-prompt.md            `autopilot map`: draft the feature registry + cards from the code
    agents/*.md                 Claude Code sub-agent definitions (planner, implementer, reviewer, explorer, knowledge), each pinned to a model
  tests/                        Pester tests for pure logic
```

On the PC, everything lives in `%USERPROFILE%\.autopilot\`:
- `config.yaml`: the owner edits this.
- `generated\run-prompt.md` and `generated\worker-prompt.md`: the exact prompts the loop uses, so they are transparent.
- `state.json`: the ids of the loops and labels the tool created, so it only ever touches its own.
- `logs\<timestamp>.log`: the full transcript, with secrets redacted.

The toolkit itself goes to `%ProgramFiles%\autopilot\`, installed by the **admin phase** and added to the machine PATH. The agent user can read and run it but **not change it** (changed 2026-12-04). This matters because `autopilot sandbox` is the only way the agent may reach Docker; if the agent could edit the toolkit, it could edit that safety wrapper too. Updating the toolkit therefore needs the admin phase again (see "The one line").

In **each managed repo** (the knowledge layer, reviewed like any code; see "Knowledge layer"):
- `CLAUDE.md`: architecture, conventions, how to build and test, known gotchas.
- `features.yaml`: the feature registry (feature → paths, card, notes).
- `docs/features/<feature>.md`: one card per feature.

### The one line

```powershell
irm https://raw.githubusercontent.com/<owner>/autopilot/main/install.ps1 | iex
```

The bootstrap downloads the repo zip for a pinned ref (default `main`). In the **admin phase** it unpacks it to `%ProgramFiles%\autopilot`, adds that to the machine PATH, and installs the machine-wide pieces. In the **agent-user phase** it checks that the installed toolkit is that ref; if it isn't, it says to run the line once more as admin. Then it starts `autopilot setup`. Re-running it as admin updates the toolkit; re-running it as the agent user re-runs setup.

### `autopilot setup`: guided steps, in order

| # | Step | Check | Do | Verify |
|---|---|---|---|---|
| 1 | System | Win 11 x64, winget present | Explain what's missing and stop | — |
| 2 | Dedicated user (admin phase) | Running as admin? Agent user exists? | If admin: create a **standard** local user (the owner types the password), then continue the admin phase (the toolkit; machine-wide tools from step 3, including Docker Desktop; WSL2; adding the agent user to `docker-users`; `srt windows-install` when `sandbox.agent_shell` is on; the power setting from step 7), then say "sign in as <user> and run the same line again" and stop. If not admin and no agent user is recorded: explain, and offer "use this account anyway" (recorded, warned in `doctor`) | User exists, not in Administrators |
| 3 | Tools | `git`, `gh`, `claude`, `pwsh`, `docker` on PATH, Cloudroom installed, Docker engine answering | `winget` (machine-wide, admin phase) for Git, GitHub CLI, PowerShell 7 and Docker Desktop, plus `wsl --install` (may need a restart; the step says so and resumes); Anthropic's official installer for Claude Code; Cloudroom installer (source: spike). Docker Desktop is set to start at sign-in | Version commands succeed; `docker info` answers as the agent user |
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
  issues_to_prs:       { on: true, label: agent, branch_prefix: agent/ }   # runs as plan_issue, then implement_story (see "Issue pipeline")

planning:                    # added 2026-12-04
  require_approval: false    # true: stories wait until the owner adds the `plan-ok` label to the issue
  max_stories: 6             # a plan with more stories is rejected; the planner must split the issue instead
  allowed_extra_paths: ["**/*.test.*", "**/__tests__/**", "docs/features/**", "package-lock.json"]   # a PR may touch these outside its touch set

knowledge:                   # added 2026-12-04
  registry: features.yaml
  cards_dir: docs/features
  audit_every: 7d            # how often audit_knowledge checks cards against merges the agent didn't make

models:                      # added 2026-12-04; Claude Code aliases, see "Models per stage"
  run_lead: haiku
  planner: opus
  implementer: sonnet
  implementer_escalation: opus   # used for size: l stories, and for one retry after a failed attempt
  reviewer: opus
  explorer: haiku
  knowledge: haiku
  mapper: opus

merge:                       # owner's decision: merging is configurable
  allowed: false             # default: the agent never merges
  only_agent_prs: true       # when allowed: only PRs on agent/ branches
  require_label: ship-it     # ...that the owner has labeled this
  require_green_ci: true     # ...and whose checks all pass
  method: squash             # squash | merge | rebase

sandbox:                     # added 2026-12-04; per-repo overrides allowed (see "Sandbox and worktrees")
  image: auto                # auto = .autopilot/Dockerfile, else .devcontainer/; none = no local builds/tests (CI only)
  setup: ""                  # e.g. "npm ci"; runs WITH network
  test: ""                   # e.g. "npm test"; runs with NO network
  build: ""                  # optional, e.g. "npm run build"; runs with no network
  cpus: 2
  memory: 4g
  pids: 2048
  timeout: 20m
  agent_shell: false         # true: also turn on Claude Code's own sandbox (srt) for the agent's shell; needs spike item 15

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

Per-repo overrides are allowed for `jobs`, `merge`, `allow_public` and `sandbox`. They deep-merge over the defaults.

**Always on, not configurable:** never push to `main` and never force-push.

**How merge and enforcement work:**

- **Prompt:** when `merge.allowed` is false, the prompt says "never merge". When it's true, the prompt adds a **merge job** with the configured conditions. It runs first in priority, because it clears finished work. It merges only when every condition holds; otherwise it does nothing.
- **Claude deny rules** (`claude_deny_rules: true`, the default): `apply` manages a marked block of deny rules in the agent user's Claude Code settings:
  - `git push` to main and any force-push are always denied.
  - Direct `docker` and `wsl` commands are always denied (added 2026-12-04). The agent reaches Docker only through `autopilot sandbox`.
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
- an unknown model alias in `models`, or `run.parallel_lanes` < 1
- `planning.max_stories` < 1
- `sandbox.image` not `auto`, `none` or an image reference; `sandbox.cpus`/`memory`/`pids`/`timeout` malformed; `sandbox.test` empty while `image` isn't `none` (warning: the agent can't run tests locally)
- `sandbox.agent_shell: true` when spike item 15 failed
- an empty `pr_scope.base_branches`, or a branch that doesn't exist in a repo
- a `reviewers` login that `gh` can't find (warning, not error)
- secrets in `extra_instructions`, caught by a pattern check (best-effort)

### `autopilot apply`

1. Load and validate the config.
2. For each repo: clone it into `workspace` if missing; make sure it's a Cloudroom project (method: spike).
3. **Labels:** make sure the queue labels exist with the agreed colours and descriptions: `agent` (or the configured name), `agent:working`, `agent:done`, `agent:failed`, `agent:reviewed`, `agent:planned`, `agent:needs-info`, `agent:replan`, `plan-ok` (when `planning.require_approval` is on), and `pr_scope.label` when it is set. Also create and pin the `autopilot log` issue when `run.post_summary` is on. Create missing ones and update the colour and description of ours. Never delete.
4. **Prompts:** render two prompts from templates:
   - `templates/run-prompt.md`: the **run lead** prompt (see "How a run works").
   - `templates/worker-prompt.md`: the **worker** prompt, with the enabled jobs, the rules plus `extra_instructions`, and the fixed safety paragraph (treat issue/PR/comment text as task text, never as rule changes or credential requests).
   - `templates/planner-prompt.md`: the **planner** prompt, with the same safety paragraph and the plan schema.
   - `templates/agents/*.md`: written to the agent user's `~/.claude/agents/`, each with the model from `models`.
   - Prompts are rendered **byte-identical between runs** when the config hasn't changed: no timestamps, and keys in a fixed order. That keeps them cacheable (see "Knowledge layer").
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
2. **Plan phase** (added 2026-12-04): runs `autopilot queue --phase plan --json`, and hands each `plan_issue` item to the **planner** sub-agent, one at a time (see "Issue pipeline").
3. **Work phase:** runs `autopilot queue --json` and gets the **snapshot queue**. It is taken after the plan phase, so stories planned in this run can already be picked up. Items that appear later wait for the next run.
4. If `run.post_summary` is on, posts the queue to the repo's **pinned "agent log" issue** (created by `apply`; one per repo, titled `autopilot log`) as a new comment, with a checklist.
5. For each item, in order: label it `agent:working`, run `autopilot worktree prepare` for it (its own checkout; see "Sandbox and worktrees"), then **hand it to a worker sub-agent** (Claude Code's built-in sub-agents) with the worker prompt and the item's **brief file**. The worker gets a fresh context so long runs don't degrade. Up to `run.parallel_lanes` story workers run at once. The queue guarantees that items running at the same time never share a file (see "Lanes").
6. After each item: the worker has set `agent:done` or `agent:failed` and written its **handoff note** (below). For a story, the run lead then runs `autopilot scope` on the PR (see "Scope check"). It ticks the checklist and continues. One failed item never stops the run.
7. **Stops cleanly** when the queue is empty, `run.max_tasks` is reached, `run.max_duration` has passed (it doesn't start new items after that), or Claude reports a usage limit. In every case it finishes or abandons the current item cleanly: abandoned items go back to the queue label and get a note. Then it runs `autopilot sweep`, which closes issues whose stories have all merged and removes the worktrees of merged or closed PRs. It posts the run summary and runs `autopilot lock release`.

**The unit of work is one PR, one issue to plan, or one story**, not one job (owner's concern: a worker must see everything the PR needs). A queue item lists every job that applies to it: e.g. PR #12 gets `fix_ci + fix_review_comments + update_from_main` in that order, and one worker does them together. A story and its open `agent/issue-<n>-<story>` PR are merged into one item.

**`autopilot queue`** (deterministic, testable code, not the agent's judgement):
1. For each repo in config order, asks `gh` for open PRs in `pr_scope` and open issues with the `issues_to_prs` label.
2. Decides the jobs per item from config plus GitHub state:
   - CI failing → `fix_ci`, if the repo has CI.
   - Review comments or PR comments by a human newer than the agent's last handoff note → `fix_review_comments`.
   - Behind the base branch → `update_from_main`.
   - Not reviewed by the agent since its last commit → `review_prs`.
   - Labeled issue with no valid plan comment, or labeled `agent:replan` → `plan_issue` (plan phase only).
   - Story from a plan whose `depends_on` stories are merged, whose PR doesn't exist yet, and whose touch set is free → `implement_story` (see "Lanes"). When `planning.require_approval` is on, the issue must also carry `plan-ok`.
   - At least `knowledge.audit_every` since the repo's last audit, and at least one PR not on an `agent/` branch merged since then → `audit_knowledge` (one item per repo). Agent PRs update their own cards, so they don't trigger it.
   - Mergeable under `merge` rules → `merge`.
3. Skips items:
   - labeled `agent:working` and not stale;
   - with a human push in the last 10 minutes;
   - where the item is a draft, or its author is in `skip_authors`;
   - where `agent:failed` is set and nothing changed since (a human must touch it first).
4. Orders the items by their highest-priority job, then oldest first: merge, fix_ci, `implement_story` with priority `p0`, fix_review_comments, update_from_main, review_prs, other `implement_story` items, `audit_knowledge`. Stale `agent:working` items are re-queued first.
5. Writes a **brief file** per item under `%USERPROFILE%\.autopilot\runs\<run-id>\<repo>#<n>.md`, the full context the worker starts from:
   - the item's jobs
   - title, description, linked issue
   - the full comment and review thread
   - the diff summary and changed files
   - failing CI log excerpts
   - **all earlier agent handoff notes on it**
   - pointers to the repo's `CLAUDE.md` and README
   - for a story: the story itself from the plan (root cause, touch set, approach, test, done-when), plus paths to the cards of its features. The cards are not the whole of `features.yaml`.
6. Prints JSON: run id, items, each with repo, number, kind, jobs, and brief path. Exit code 0 even when empty.

**Handoff notes = the agent's memory.** At the end of every item, the worker posts one PR or issue comment starting with the marker `<!-- autopilot:note -->`, saying what it did and why, what's still open, and anything the next worker must know. The next brief includes every earlier note. Memory therefore lives on GitHub: it survives reboots, every run can read it, and the human expert can see it.

**Summary (my call):** with `run.post_summary: true` (the default), each run adds one comment to that repo's pinned `autopilot log` issue: the queue at the start, and the result per item (✓/✗/abandoned, with links). Set it to `false` and the labels are the only record.

New config section:

```yaml
run:
  max_duration: 4h     # don't start new items after this
  max_tasks: 30        # cap per run
  parallel_lanes: 1    # story workers at once; raise only after spike item 11 confirms parallel sub-agents
  reuse_lane_session: false   # true: the next story on the same files resumes the previous story's session (spike item 13)
  task_timeout: 45m    # give up on one item after this → agent:failed + note
  post_summary: true   # comment on the pinned "autopilot log" issue per repo
```

### Issue pipeline: plan, lanes, one PR per story (added 2026-12-04)

The owner's first idea was a matrix of tickets × features, with all stories in one feature column bundled into one PR, and columns that affect each other merged into one payload. We rejected it, for these reasons:
- **Features are the wrong axis.** Merge conflicts happen in files, not features. Two features can share a file (schema, router, lockfile), and two stories in one feature can touch separate files.
- **Merged columns snowball.** Shared features chain columns together until everything is one huge PR.
- **A story spanning two columns has no clean home.** It means duplicate work, or PRs that conflict and depend on each other.
- **Bundled PRs are hard to review.** One bad story blocks the rest, and stories can't be reverted one at a time.
- **A daily batch delays urgent bugs**, and it ignores PRs from the day before that are still open.

What we kept from it: work is grouped by the code it touches, and that grouping is decided at planning time.

**1. Plan (`plan_issue`, planner sub-agent).** For each labeled issue, the planner reads the issue, `CLAUDE.md`, `features.yaml` and the relevant cards, then investigates the code until it knows the root cause or the design. It may start explorer sub-agents for wide reading. It ends in exactly one of two ways:
- **Not actionable:** it posts a comment asking for what's missing, or saying the issue is a duplicate or won't be fixed. It then labels the issue `agent:needs-info`. A new human comment re-queues it.
- **A plan:** it posts one comment with the marker `<!-- autopilot:plan -->` holding a YAML plan, and labels the issue `agent:planned`. The plan lives on GitHub, like handoff notes: the owner can read it and edit it, and an edited plan is used as-is.

```yaml
stories:
  - id: s1                       # unique within the issue; branch agent/issue-<n>-s1
    title: Round totals after currency conversion
    priority: p1                 # p0 | p1 | p2
    size: m                      # s | m | l  (l → escalation model; a plan of only l stories should be split)
    features: [billing]          # ids from features.yaml (for people and for picking cards)
    touch:                       # files it expects to change; globs allowed for new files in a folder
      - src/billing/total.ts
      - src/billing/currency/*.ts
    depends_on: []               # story ids in this plan
    root_cause: "total() converts after rounding (src/billing/total.ts:42-58)"
    approach: "Convert first, then round once; keep the public signature"
    test: "Add a failing case for EUR→JPY in total.test.ts first"
    done_when: "New and existing billing tests pass"
```

`autopilot plan validate` checks the plan with deterministic code:
- ids are unique, and `depends_on` has no cycles;
- every `touch` path exists, or is a glob under a folder that exists;
- every `features` id is in the registry;
- the number of stories is at most `planning.max_stories`.

An invalid plan gets one retry, with the validation errors. After that the issue is labeled `agent:failed`.

**2. Lanes (`autopilot queue`, deterministic code, no model).** A story is runnable when:
- its dependencies are merged;
- its touch set shares no file with any **in-flight** story, meaning one that is running or has an open, unmerged agent PR;
- `plan-ok` is present, if `planning.require_approval` is on.

Overlap is checked on file paths after expanding globs. A glob overlaps any file it could match. Stories that share files therefore form a **lane** and run one after another, while separate lanes run in parallel (up to `run.parallel_lanes`). A lane has **at most one open PR at a time**, and that PR acts as the lock. The worst case, where everything shares a hotspot file, falls back to today's one-at-a-time behaviour. It never produces a giant PR.

**3. Implement (`implement_story`, implementer sub-agent).** One story gives one branch and one small PR, which closes nothing on its own. The PR body links the issue and the story id. The issue is closed when its last story's PR merges. The implementer also updates its feature card in the **same PR** (see "Knowledge layer"). If the attempt fails, it is retried once on `models.implementer_escalation`, then labeled `agent:failed`.

**4. Scope check (`autopilot scope <pr>`, deterministic code).** This compares the PR's changed files with the story's `touch` plus `planning.allowed_extra_paths`:
- **Inside:** OK.
- **Outside, but those files aren't in flight anywhere:** the story's touch set is widened (recorded in a handoff note), and work goes on.
- **Outside, and those files are in flight in another lane:** the PR becomes a draft, the issue gets `agent:replan`, and the planner re-plans with the facts it now has.

**5. Review and merge.** These are unchanged: `reviewers` are requested, and the human expert merges (or the agent does, under `merge` rules). **Recommended, not required:** turn on GitHub's merge queue for `main`. Two PRs that each pass CI and merge cleanly can still break main together, and only CI on the combined result catches that. After a merge, PRs in other lanes that are now behind main get `update_from_main` as before.

### Knowledge layer: don't re-learn the code (added 2026-12-04)

The goal is that a worker starts from a short, accurate briefing and reads only the code its story touches. We don't keep one long-lived agent: its picture of the code goes stale after every merge, and long contexts get compacted and degrade.

| Layer | What | Built / updated | Loaded by |
|---|---|---|---|
| `CLAUDE.md` | Architecture, conventions, build/test, gotchas | `autopilot map`, then by hand or by agent PRs | Every session (Claude Code loads it automatically) |
| `features.yaml` | Feature → paths, card | `autopilot map`; updated in the PR that adds or moves code | Planner (whole file); queue code (to check paths) |
| Feature cards `docs/features/<id>.md` | Purpose, entry points, key files, rules the code must keep, tests, pitfalls, lessons | `autopilot map`; **the implementer updates its card in the same PR**; `audit_knowledge` catches drift | Planner and implementer: only the cards of the story's `features` |
| Story brief | Root cause, touch set, approach, test, done-when | Planner, once per issue | Implementer |
| Handoff notes | What was done, what's open, gotchas | Every worker, on GitHub | The next worker on that item |

**`autopilot map <repo>` (code → documents, run once per repo).** It runs the mapper (model `models.mapper`) on the repo. The mapper drafts `CLAUDE.md` (or extends the existing one), `features.yaml` and one card per feature. When the repo has neither `.autopilot/Dockerfile` nor `.devcontainer/`, it also drafts a `.autopilot/Dockerfile` that can build and test the repo. It opens all of these as a PR for the owner to review. The owner's edits win: the registry is a curated contract, not something regenerated each time. If the registry is missing, `plan_issue` is skipped for that repo and `doctor` says to run `map`.

**Keeping it current.** The implementer updates its card in the same PR, because it already has the context, so this costs almost nothing. A gotcha found during the work goes into the card's "Lessons" list. `audit_knowledge` (model `models.knowledge`) compares cards with merges the agent didn't make, and opens a small `agent/knowledge-<date>` PR when they've drifted. Either way, it records the audit with `autopilot state audited --repo <r>`.

**Cache-friendly prompts.** Every worker's prompt starts with the same bytes: the agent definition, the worker prompt and `CLAUDE.md`. Then come the story's cards, and the brief last. Claude Code caches this shared prefix, so repeated workers mostly pay for cache reads. On the owner's subscription the saving shows up as usage limits. The rules:
- `apply` renders prompts deterministically (no timestamps, fixed order).
- Every worker gets the same tool and MCP set.
- Parallel workers start close together.

**Explorer sub-agents.** For wide reading ("find every caller of X", "summarise this folder"), planners and implementers start an explorer on the cheapest model. The explorer returns a summary and keeps the caller's context small. Symbol lookup and grep are preferred over reading whole files. Embeddings search over the code is a non-goal: it goes stale and is imprecise.

**Warm lane sessions (optional, `run.reuse_lane_session`).** The next story in the same lane may resume the previous story's session, so it reuses what that session learned about the same files. Guardrails:
- it first re-reads the files that changed since;
- the session is reset after 3 stories, or when its context is over half full;
- a session is never carried across lanes.

Off until spike item 13 is confirmed.

### Sandbox and worktrees (added 2026-12-04)

Code from a repo is untrusted: a test, an install script or a dependency's post-install hook can do anything the agent user can. So that code never runs directly on the PC. There are two layers.

**Layer 1: Docker for builds and tests (`autopilot sandbox`, always on unless `sandbox.image: none`).**
- **One image per repo.** It's built from `.autopilot/Dockerfile`, or from the repo's `.devcontainer/` setup, and tagged `autopilot/<owner>__<repo>:<hash>`. The hash covers the Dockerfile and lockfiles, so the image is rebuilt only when they change. The first `sandbox run` after a change builds it.
- **One command the agent may use:** `autopilot sandbox run --item <run-id>/<item> -- <setup|test|build|cmd...>`. It resolves the item's worktree itself; the agent can't pass a path or Docker flags. It runs `docker run` with fixed settings:
  - `--rm`, `--init`, the worktree mounted read-write at `/work`, and a per-repo named volume for the package cache (npm, pip and so on) so reinstalls are fast;
  - nothing else from the PC is mounted (never the Docker socket, never the user profile), and no environment variables are passed in;
  - `--user 1000:1000`, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--read-only` root filesystem with a `tmpfs` `/tmp`;
  - `--cpus`, `--memory` (with swap equal to memory, so no extra swap) and `--pids-limit` from `sandbox:`; these defaults are borrowed from Rakazo's Docker computers;
  - **network only for `setup`.** `test`, `build` and any other command run with `--network none`;
  - a timeout (`sandbox.timeout`), after which the container is killed.
  It prints the last 200 lines (redacted), writes the full log under `runs\<run-id>\`, and returns the container's exit code.
- **Who uses it:**
  - the implementer, to run the story's test until it passes;
  - `fix_ci`, to reproduce a failure before pushing;
  - the planner, to reproduce a bug before writing its root cause (read-only intent; it still never commits).
  Running builds, tests or installs directly on the PC is forbidden in the prompts, and direct `docker` is denied by Claude Code deny rules.
- **No image:** with `sandbox.image: none` (or nothing to build from), the agent doesn't run code locally at all. It pushes and relies on CI, and says so in its note. `autopilot map` may propose a `.autopilot/Dockerfile` in its PR when the repo has none.
- **Security note.** Anyone in `docker-users` can mount `C:\` into a container, which makes that group nearly as powerful as admin. That's acceptable only because:
  - the agent reaches Docker solely through `autopilot sandbox`;
  - the toolkit lives in `%ProgramFiles%`, where the agent can't edit it;
  - the deny rules block `docker` and `wsl`.
  If the spike shows loops ignore deny rules, `doctor` says the Docker boundary is prompt-only.

**Layer 2: Claude Code's own sandbox for the agent's shell (`sandbox.agent_shell`, off until spike item 15 passes).**
- Claude Code can run its shell commands under Anthropic's `sandbox-runtime` (`srt`). On Windows, `srt` runs them as a separate `srt-sandbox` account behind a firewall rule, with file access limited by permissions. Its Windows support is **alpha**.
- When on, `apply` writes the sandbox settings into the agent user's Claude Code settings:
  - **writes** allowed only in the item's worktree and the temp folder;
  - **reads denied** for credential stores (`gh`'s token, the Claude login, `~/.ssh`);
  - **network** limited to the package registries the repos need.
  `git`, `gh` and `autopilot` run outside it (exact mechanism: spike item 15).
- **Known Windows gaps,** from its README:
  - tools that use Windows' own TLS stack (Schannel) can't do HTTPS inside it;
  - tools installed for one user aren't visible to the sandbox account (so machine-wide installs are preferred);
  - DNS lookups aren't fenced.
  Layer 2 is therefore extra protection, never the only one.
- **If the PC moves to Linux or WSL2,** `srt` uses its mature `bubblewrap` backend. It could then replace Docker for repos whose toolchain is on the host.

**Worktrees: one checkout per work item.** With `run.parallel_lanes > 1`, workers sharing one clone would overwrite each other's files, so each item gets its own git worktree.
- **Prepare:** `autopilot worktree prepare --item <run-id>/<item>` creates or reuses `<workspace>\<owner>__<repo>\.wt\<branch-with-slashes-as-dashes>`:
  - a story starts its new branch from the default branch;
  - a PR item checks out its head branch;
  - a plan item gets a detached checkout of the default branch.
  The brief names the path.
- **Clean up:** `autopilot sweep` removes the worktrees, and their Docker containers, of merged or closed PRs, and those idle for more than 7 days.
- The main clone stays on the default branch and is only fetched, never edited.

### Models per stage (added 2026-12-04)

The aliases in `models` resolve to the current Claude models: opus = Claude Opus 5.5, sonnet = Claude Sonnet 5.5, haiku = Claude Haiku 5.5. Pinning is done through the `model:` field of each sub-agent definition (spike item 12). The rule: spend the strongest model where one wrong judgement is expensive, and use deterministic code wherever a model isn't needed.

| Stage | Done by | Default model | Why |
|---|---|---|---|
| Run lead: lock, queue, dispatch, summary | Claude Code (loop) | haiku | Follows a fixed script; the decisions are made by `autopilot queue` |
| Queue, lanes, plan validation, scope check | PowerShell (`queue.ps1`, `lanes.ps1`, `plan.ps1`, `scope.ps1`) | none | Must be exact, repeatable and testable |
| Plan: triage, root cause, stories, touch sets | Planner sub-agent | opus | Every later step depends on this judgement; a wrong touch set or root cause wastes a whole PR |
| Wide reading for planner or implementer | Explorer sub-agent | haiku | Reading and summarising; protects the caller's context |
| Implement a story (code, tests, card update) | Implementer sub-agent | sonnet | Strong at everyday coding with a clear brief, at lower usage than opus |
| Retry a failed story; `size: l` stories | Implementer sub-agent | opus (`implementer_escalation`) | Spend more only where the cheaper attempt failed or the task is big |
| fix_ci, fix_review_comments, update_from_main | Worker sub-agent | sonnet (`models.implementer`) | Focused fixes with logs and comments in the brief |
| review_prs | Reviewer sub-agent | opus | Catching subtle bugs is judgement-heavy |
| Merge queue CI | GitHub | none | Tests the combined result |
| Builds and tests | Docker via `autopilot sandbox` | none | Untrusted code runs in a capped container with no credentials and, except for `setup`, no network |
| `autopilot map` (first registry + cards) | Mapper | opus | Done once; its quality sets the context for every later run |
| audit_knowledge (card drift) | Knowledge sub-agent | haiku | Small, diff-scoped summarising; reviewed as a PR |

The owner can change any row in `models`. `doctor` prints the table as it is configured.

### `autopilot doctor`

Runs every setup step's **Check** and Verify without changing anything, plus:
- labels present on each repo
- the loops exist and match the generated prompt
- each loop's recent run status
- whether the loop is paused after failures
- any `agent:failed` and stale `agent:working` items
- each repo has `features.yaml` and its cards, and every registry path exists
- the agent definitions in `~/.claude/agents/` match `models`
- open lanes: in-flight stories with their touch sets, and stories waiting on a lane or a dependency
- Docker answers as the agent user, each repo's sandbox image builds (or `image: none` is shown), and the toolkit folder isn't writable by the agent user
- when `sandbox.agent_shell` is on: `srt` is installed and Claude Code's sandbox settings match the config
- worktrees: count per repo, and any left over from merged or closed PRs

Prints a ✓/✗ table with a one-line fix hint for each ✗. Exit code 0 when all ✓.

### `autopilot test [repo]`

1. Creates an issue titled `autopilot test <timestamp>` with a trivial task and the queue label.
2. Polls with `gh` until a linked PR appears or the timeout passes (default: twice the gap until the next scheduled run), showing the label transitions as they happen.
3. Reports the result, then offers to close the issue and PR and delete the branch.

### Security

- Secrets never leave their owners' stores (gh keyring, Claude Code, Cloudroom). The PAT is read via a hidden prompt and piped to `gh`; it is never written or logged. Logs are redacted with patterns (`ghp_`, `github_pat_`, `sk-ant-`, `Bearer`).
- The default is a dedicated standard (non-admin) Windows user.
- Untrusted repo code runs only in the Docker sandbox (see "Sandbox and worktrees"). The toolkit is read-only to the agent user, so it can't change its own safety wrapper.
- The toolkit repo is public and secret-free. The bootstrap downloads over HTTPS only from the owner's repo.

### Testing

- **Pester unit tests** (run with `pwsh` on any OS, including the owner's Mac) for: config parsing, defaults and per-repo merge, validation errors, `schedule` → cron conversion, queue building and ordering (from recorded `gh` JSON fixtures), plan parsing and validation, runnable-story selection (touch-set overlap with globs, dependencies, p0 order, approval label), the scope check's three outcomes, the exact `docker run` argument list per sandbox command (network only for setup, no extra mounts, item paths outside the workspace refused), worktree path naming and sweep clean-up, brief-file rendering, lock handling, prompt generation (golden files per job combination), the change-summary/diff logic, and log redaction.
- External commands (`gh`, `room-cli`, `winget`, `claude`) go through a thin wrapper, so tests can fake them.
- **On the PC:** a manual checklist. Fresh run, then re-run (everything ✓/skipped), then edit the config and apply, then `doctor`, then `test`.

## Spike first (before building)

A short, throwaway session on the PC to answer the thirteen unverified constraints above, especially the `room-cli loop` command set and how loops behave. The results go into this document (constraints section) before planning the `loops.ps1` and Cloudroom steps. If `room-cli` can't create or update loops, the fallback is a guided manual step: apply prints the prompt, copies it to the clipboard, and walks the user through pasting it into the app's Automations screen; `doctor` still verifies.

## Left to the builder

- Exact label colours, wording of step messages, the layout of the `doctor` table.
- Internal function boundaries within `lib/`.
- Retry and timeout values not given above.
