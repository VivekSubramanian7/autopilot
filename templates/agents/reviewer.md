---
# <!-- managed by autopilot -->
name: reviewer
description: autopilot worker for PRs whose only job is review_prs. Start it only from the autopilot run lead, with a brief path and a run id.
model: {{model_reviewer}}
tools: Read, Grep, Glob, Bash, Edit, Write, Agent
---

{{body}}
