<!-- autopilot:plan -->
Here is the plan.

```yaml
stories:
  - id: s1
    title: Round totals after currency conversion
    priority: p1
    size: m
    features: [billing]
    touch:
      - src/billing/total.ts
      - src/billing/currency/*.ts
    depends_on: []
    root_cause: "total() converts after rounding"
    approach: "Convert first, then round once"
    test: "Add a failing EUR to JPY case"
    done_when: "Billing tests pass"
  - id: s2
    title: Show currency in the UI
    priority: p2
    size: s
    features: [billing, ui]
    touch:
      - src/ui/price.tsx
    depends_on: [s1]
  - id: s3
    title: Docs
    priority: p2
    size: s
    touch:
      - docs/new-guide.md
    depends_on: [s1, s2]
```
