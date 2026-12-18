# Service level objectives

Each SLO is defined as recording rules in `kubernetes/base/observability/slo-rules.yaml`, and the alerts use multi-window, multi-burn-rate rules (Google SRE Workbook, ch. 5).

## Orders API

| SLI | Target (30 days) | Error budget |
|---|---|---|
| Availability: non-5xx responses / all responses | 99.9% | about 43 minutes of full outage, or 0.1% of requests |
| Latency: share of requests under 300 ms | 99% | 1% of requests may be slower |

Requests that fail with 4xx (bad token, forbidden, validation) count as **good** events. They are working as intended and say nothing about reliability.

### Burn-rate alerts (availability)

| Alert | Long window | Short window | Burn rate | Budget used before firing | Severity |
|---|---|---|---|---|---|
| Fast burn | 1h | 5m | 14.4× | 2% | page |
| Fast burn | 6h | 30m | 6× | 5% | page |
| Slow burn | 1d | 2h | 3× | 10% | ticket |
| Slow burn | 3d | 6h | 1× | 10% | ticket |

The short window makes the alert resolve quickly once the problem is fixed. The long window keeps short blips from paging anyone.

## Platform signals (alerted on, not SLOs)

These signals are monitored but not budgeted. Each has a fixed threshold in `security-alerts.yaml`.

- VPN login success ratio (`radius:auth_success_ratio:rate30m`). A ratio of 0 for 10 minutes while logins are being attempted pages the on-call.
- Vault unsealed node count and active leader.
- Keycloak availability (`up`) and login error rate.
- On-prem agent heartbeat. Losing it means the tunnel, Alloy or the Gateway is broken, and all on-prem security alerting is blind.

## Error budget policy

- **Budget above 50%:** ship normally.
- **Budget between 0% and 50%:** each release needs a rollback plan, and SRE reviews any risky change.
- **Budget exhausted:** feature releases stop until the 30-day window recovers. Only reliability fixes and security patches ship.
