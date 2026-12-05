---
# <!-- managed by autopilot -->
name: planner
description: autopilot planner. Turns one GitHub issue into a validated plan comment, or asks for what is missing. Start it only from the autopilot run lead, with a brief path and a run id.
model: {{model_planner}}
tools: Read, Grep, Glob, Bash, Write, Agent
---

{{body}}
