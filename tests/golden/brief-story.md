# o/r#12/s1: Round totals once

## Jobs

- implement_story

Model: opus

## Story

- priority: p1
- size: s
- features: billing, tax
- touch:
  - src/billing/total.ts
- root_cause: Totals are rounded per line, then summed.
- approach: Sum first, round once.
- test: Add a failing case for 0.1 + 0.2 in total.test.ts first.
- done_when: The new test passes.

## Description

Order 1042 shows 10.01 instead of 10.00.

## Conversation

### maria (comment) at 2026-12-03T08:30:00Z

Seen on EUR orders only.

## Earlier agent notes

### agent-bot (comment) at 2026-12-03T10:00:00Z

<!-- autopilot:note story=s1 result=failed -->
The first attempt rounded in the wrong place.

## Workspace

Worktree: /ws/o__r/.wt/agent-issue-12-s1

Run code only through the sandbox:

- autopilot sandbox run --item 20261204-120000/2 -- setup
- autopilot sandbox run --item 20261204-120000/2 -- test

## Knowledge

Paths are relative to the worktree. Read only what you need.

- CLAUDE.md
- README.md
- docs/features/billing.md
- docs/features/tax.md
