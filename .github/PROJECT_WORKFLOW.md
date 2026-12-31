# Project workflow

Track one outcome per issue. Use the Project task form. For existing issues preserve the number, discussion and original title. Fill missing fields during triage. Explicit labels override the form when work moves.

| Focus | Label | Scope |
| --- | --- | --- |
| Security | `focus:1-security` | Access, privacy and data protection |
| Performance | `focus:2-performance` | Latency, memory, energy and throughput |
| Stability | `focus:3-zero-bugs` | Failures, regressions and reliability |
| Features | `focus:4-features` | New functionality and improvements |

Use one primary focus and one independent priority. Within each priority follow the focus order above. Never include private vulnerability details or credentials in tickets.

| Priority | Label | Decision |
| --- | --- | --- |
| P0 | `priority:p0` | Active incident, imminent data loss or complete outage. Address immediately. |
| P1 | `priority:p1` | Critical flow blocked or release blocker. Resolve before shipping. |
| P2 | `priority:p2` | Normal planned work. Schedule in a milestone. |
| P3 | `priority:p3` | Optional improvement. Revisit during backlog review. |

## Delivery

Move from Backlog to Planned, In progress, Review and Closed. Use Blocked when waiting and record the dependency and next check. Update Workflow in the issue or replace the previous status label with one of `status:backlog`, `status:planned`, `status:in-progress`, `status:review` or `status:blocked`. Keep device and other diagnostic labels separate. A milestone groups planned issues. Link PRs to issues and record checks. Closing an issue or merging a PR does not establish distribution.

## Releases

Platform keys for brain include `ios`, `watchos`, `macos`, `web`, `backend`, `mcp`.

After distribution is confirmed, publish a GitHub Release per platform and channel. Use a tag such as `ios/stable/v1.2.3+45`. The final part is the actual version with an optional build after +. For unversioned web and server deployments use the deployed short commit as the version. Channels are stable, testflight, internal and beta. Mark non-stable releases as prereleases. Never tag a development build as shipped.

Use the release body for the changelog. Start with user-facing changes, then fixes, known limitations, linked issues or PRs and verification evidence. Exclude credentials, private addresses and personal metrics. Keep the original release history intact. A correction or rollback must identify the live build. The dashboard reads published records by publication time, keeps channels separate and labels source versions independently.
