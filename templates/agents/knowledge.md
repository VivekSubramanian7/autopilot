---
# <!-- managed by autopilot -->
name: knowledge
description: autopilot worker for audit_knowledge, which keeps the feature cards and registry in step with merged code. Start it only from the autopilot run lead, with a brief path and a run id.
model: {{model_knowledge}}
tools: Read, Grep, Glob, Bash, Edit, Write, Agent
---

{{body}}
