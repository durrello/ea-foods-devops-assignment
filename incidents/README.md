# Incident process

Use this when an alarm fires or a user reports a problem. Severity definitions and first steps per alarm are in [RUNBOOK.md](../RUNBOOK.md).

## 1. Declare

Open a GitHub issue with the **Incident** template. The person who opens it is the incident lead until they hand over.

| Severity | Declare when | Status page | Updates | Review |
|---|---|---|---|---|
| P1 | Customers cannot use a service | Within 15 minutes | Every 30 minutes | Required, within 5 working days |
| P2 | Degraded, customers partly affected | Within 30 minutes | Every hour | Required, within 5 working days |
| P3 | No customer impact yet | Not needed | In the issue | Optional |
| P4 | Information only | Not needed | Not needed | Not needed |

## 2. Roles

- **Incident lead**: decides, delegates, owns the timeline. Does not debug alone.
- **Communications**: posts status page and stakeholder updates using `templates/status-updates.md`.
- **Scribe**: keeps the incident log (`templates/incident-log.md`) in the issue.

In a small team one person can hold two roles, but say so in the issue.

## 3. Communicate

Post to the status page by adding an entry to `status/incidents.json` in a pull request and merging it. The status workflow republishes the page on merge.

```json
{
  "id": "2026-12-01-orders-5xx",
  "title": "Errors loading orders",
  "severity": "P1",
  "state": "investigating",
  "started": "2026-12-01T18:40Z",
  "updates": [
    {"at": "2026-12-01T18:45Z", "status": "Investigating", "message": "We are investigating errors when loading orders."}
  ]
}
```

States: `investigating`, `identified`, `monitoring`, `resolved`. Never put customer data, internal hostnames or credentials on the status page.

## 4. Fix

Prefer the fastest safe action: roll back (RUNBOOK section 6) before debugging forward. Record every action with a time in the incident log.

## 5. Close and review

Resolve when the alarm is OK and the smoke test passes. Set the incident to `resolved` on the status page. For P1 and P2, write a blameless review with `templates/post-incident-review.md` and link it from the issue.
