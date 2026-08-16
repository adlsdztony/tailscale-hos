# Power and stability

## P0 contract

Low power consumption and stability are P0 requirements. Power work must not
weaken authentication, automatic connection, peer discovery, MagicDNS, Apps,
exit-node selection, VPN/TUN routing, startup, or status-bar lifecycle. A
regression in either area blocks release.

The application relies on the system-managed `VpnExtensionAbility` and status
bar item for lifetime. It does not use polling to keep itself alive, request a
system-only keep-alive permission, or run a foreground animation while hidden.

## Implemented optimizations

The estimates below describe each mechanism in isolation and must not be added
together. They are engineering estimates, not battery-life claims.

| Change | Idle or workload effect | Estimated reduction |
| --- | --- | --- |
| IPN/facade sequence notifications plus blocking native wait | Replaces status construction and JSON transfer every 2 seconds with change events and one 60-second watchdog | About 96.7% fewer watchdog status snapshots while unchanged; commonly 96-99% less status-path work |
| Deduplicated reduced common-event status | Avoids cross-process IPC and UI observation when backend state, peers, IPs, and exit node are unchanged | 100% of unchanged periodic status IPC; workload-dependent overall |
| Blocking TUN poll plus wake pipe | Removes the 250 ms timeout formerly used to notice fd replacement and close | Removes 240 timeout wakeups per minute per blocked read, effectively about 99% of adapter-generated idle read wakeups |
| TUN batch size 16 | Drains queued packets in one device call and lets wireguard-go process batches | Up to 93.75% fewer read calls for a full 16-packet burst; typically 20-70% under bursty traffic and no idle benefit |
| Log redaction, duplicate suppression, and routine cap | Prevents repeated control/netmap diagnostics from continually writing system logs | Commonly 70-95% fewer log writes during noisy reconnect or map updates; critical errors remain available |
| VPN generation queue and exponential retry | Prevents a newer router/DNS snapshot from being lost during `VpnConnection` replacement; retries from 1 second up to 60 seconds | No steady-state wakeup; prolonged failures settle at at most one retry per minute |
| Semantic ArkTS logging and status dedupe | Logs state only when state/IP changes and DNS only when its snapshot changes | Eliminates unchanged once-per-watchdog state lines; while idle, the diagnostic summary remains at most once per watchdog |

## Stability mechanisms

- Status sequence loading is ordered so a change during JSON construction
  causes another immediate wait result rather than being lost.
- `stopTailscale` cancels the IPN watcher and advances the sequence, waking a
  blocked native status wait before resources are closed.
- TUN replacement signals the wake pipe and uses a generation check before
  reading, preventing an old fd from being consumed after a rebuild.
- A router/DNS generation received during platform VPN reconstruction is kept
  as the pending generation and applied immediately afterward.
- Failed VPN reconstruction uses exponential backoff capped at 60 seconds. A
  same-generation retry is allowed because the stabilization pass may have
  destroyed the working interface before replacement creation failed.
- Ability destruction marks the lifecycle as stopped before awaiting any VPN
  operation. An in-flight probe or replacement connection is destroyed when
  its await completes, preventing a late `vpn-tun` from surviving shutdown.
- Common events never contain the thousands of App Connector routes, avoiding
  event truncation and UI JSON parse failures.

## Physical-device result

Measured on 2026-08-16 on the API 26 ARM64 test PC, with the main window hidden,
VPN connected, no synthetic traffic, and Linux `CLK_TCK=100`:

| Process | 60-second CPU time | Single-core CPU | Context switches | RSS at sample end |
| --- | ---: | ---: | ---: | ---: |
| UI / status bar | 1 tick | 0.017% | 27 voluntary, 1 involuntary | 167,088 KiB |
| VPN / Go core | 13 ticks | 0.217% | 31 voluntary, 2 involuntary | 154,040 KiB |

The PC reported 9 logical CPUs, so the VPN sample corresponds to approximately
0.024% of total machine CPU capacity. RSS includes the Harmony runtime, Go
runtime, Tailscale netstack, peer state, and about 1,772 platform routes; it is
not an incremental-memory measurement.

During the same tray-only test, `vpn-tun` remained present, `magic16` resolved
and responded, and `chatgpt.com` completed TLS through the configured App
Connector. The user separately verified SSH and ChatGPT traffic. Exit-node
selection changed the platform route count from 1,772 to 1,775; disabling it
returned to 1,772 and Apps continued to work.

## Release validation

Repeat the measurement after changes to status propagation, logging, TUN I/O,
netstack, lifecycle, or VPN reconstruction. Record at least:

1. PIDs before and after the sample to detect process restarts.
2. `/proc/<pid>/stat` user plus system ticks over 60 seconds.
3. Voluntary and involuntary context-switch deltas.
4. `hilog` output for recurring errors or unchanged status spam.
5. `vpn-tun`, MagicDNS, Apps, exit-node on/off, and tray-only connectivity.

CPU percentages vary with control-plane activity, DERP path, peer count, and
tailnet route count. Compare like-for-like samples and retain functionality as
the deciding constraint.
