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
| IPN/facade sequence notifications plus blocking native wait | Replaces status construction and JSON transfer every 2 seconds with change events and one 300-second watchdog | About 99.3% fewer watchdog status snapshots while unchanged; the longer watchdog is 80% fewer fixed wakeups than the previous 60-second interval |
| Deduplicated reduced common-event status | Avoids cross-process IPC and UI observation when backend state, peers, IPs, and exit node are unchanged | 100% of unchanged periodic status IPC; workload-dependent overall |
| Blocking TUN poll plus wake pipe | Removes the 250 ms timeout formerly used to notice fd replacement and close | Removes 240 timeout wakeups per minute per blocked read, effectively about 99% of adapter-generated idle read wakeups |
| TUN batch size 16 | Drains queued packets in one device call and lets wireguard-go process batches | Up to 93.75% fewer read calls for a full 16-packet burst; typically 20-70% under bursty traffic and no idle benefit |
| Log redaction, duplicate suppression, and routine cap | Prevents repeated control/netmap diagnostics from continually writing system logs | Commonly 70-95% fewer log writes during noisy reconnect or map updates; critical errors remain available |
| VPN generation queue and exponential retry | Prevents a newer router/DNS snapshot from being lost during `VpnConnection` replacement; retries from 1 second up to 60 seconds | No steady-state wakeup; prolonged failures settle at at most one retry per minute |
| Event-driven physical-network monitor | Rebinds upstream control, DERP, and magicsock only after HarmonyOS reports availability, loss, or a material property change | No steady-state polling; eliminates all periodic underlay probes and bounds a resume burst to one coalesced event |
| Offline retry suspension | Cancels VPN reconstruction and stabilization timers while no non-VPN Internet network exists | 100% of adapter-owned VPN retry wakeups during confirmed offline/suspend periods |
| Invalid-TUN recovery wait | Keeps wireguard-go's reader alive while HarmonyOS has invalidated the old fd and drops writes until a replacement arrives | Prevents a permanent engine failure and avoids an unbounded per-packet error loop; no normal-idle overhead |
| Zero-read and false-readiness guard | Treats a successful zero-byte TUN read as EOF and treats three consecutive readable/EAGAIN cycles as a stale fd | Eliminates the observed 100-140% CPU failure mode; no timer or normal-traffic overhead |
| Semantic ArkTS logging and status dedupe | Logs state only when state/IP changes and DNS only when its snapshot changes | Eliminates unchanged once-per-watchdog state lines; while idle, the diagnostic summary remains at most once per watchdog |

## Stability mechanisms

- Status sequence loading is ordered so a change during JSON construction
  causes another immediate wait result rather than being lost.
- `stopTailscale` cancels the IPN watcher and advances the sequence, waking a
  blocked native status wait before resources are closed.
- TUN replacement signals the wake pipe and uses a generation check before
  reading, preventing an old fd from being consumed after a rebuild.
- A TUN `POLLHUP`, `POLLERR`, or read/write failure marks only that fd
  generation invalid. The reader blocks on the wake pipe until ArkTS installs
  a replacement, so wireguard-go does not permanently close the engine.
- A successful zero-byte TUN read is EOF, not an empty packet. HarmonyOS can
  leave a destroyed VPN fd continuously readable while returning zero bytes.
  Three consecutive readable/EAGAIN results are also treated as an invalid fd,
  covering false readiness without reacting to one transient race.
- The recovery flag remains set until `ReplaceFD` succeeds. A recovery timer
  firing during another reconstruction cannot clear or lose the request.
- Invalid-fd recovery performs one replacement without recursively scheduling
  the initial-address stabilization pass. Repeating stabilization from every
  recovery creates a `VpnConnection` destroy/create chain and recurring wakeups.
- HarmonyOS `NetConnection` callbacks track Internet-capable non-VPN networks.
  A one-second coalescing window absorbs `lost`/`available` bursts, including
  the same network ID being reused after suspend.
- Each confirmed underlay transition updates the socket-binding network ID and
  injects an upstream major netmon event. This closes stale control sockets and
  rebinds magicsock and DERP without Linux route-netlink or periodic polling.
- When all physical underlays are unavailable, VPN retries and stabilization
  are suspended. Availability performs one TUN recovery using the latest
  router/DNS snapshot.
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

After the suspend/resume recovery changes, a second tray-only sample was taken
on 2026-08-22 with the same device and `CLK_TCK=100`:

| Process | 45-second CPU time | Single-core CPU | Context switches |
| --- | ---: | ---: | ---: |
| UI / status bar | 1 tick | 0.022% | 19 voluntary, 1 involuntary |
| VPN / Go core | 4 ticks | 0.089% | 21 voluntary, 0 involuntary |

Normalized against the earlier VPN sample, this observation is about 59% less
single-core CPU. It is a short idle sample, not a battery-life guarantee. A
20-second `power-shell suspend`/`wakeup` cycle retained both process IDs and the
assigned TUN address; MagicDNS responded immediately afterward and
`chatgpt.com:443` completed a TLS handshake. That cycle retained Wi-Fi and did
not exercise the separate `netLost` branch. A subsequent Wi-Fi off/on test did:
the physical network moved from ID 100 to offline and then ID 112. The same VPN
process rebound without a manual reconnect, ran one recovery plus its required
stabilization pass, and restored MagicDNS and the ChatGPT TLS path. A 45-second
sample taken immediately after that recovery used 19 VPN CPU ticks (0.422% of
one core, or about 0.047% of nine-core capacity), with 21 voluntary and zero
involuntary context switches. No further underlay or TUN rebuild logs occurred.

On 2026-08-23 a Huawei Music background-play workload captured a separate
failure before this guard existed. `vpn-tun` had disappeared while control and
magicsock remained alive; remote `tailscale ping` still succeeded but local
tailnet traffic failed. The VPN process averaged about 139% CPU over roughly
4.5 hours. A three-second `hiperf` sample attributed 95.6% of CPU-cycle samples
to the Go `poll` syscall reached from `harmonyTUN.Read`. HarmonyOS reported the
stale fd as readable and returned zero bytes, so the adapter immediately polled
again without setting `tunNeedsRecovery`. This incident is the regression case
for the zero-read liveness guard.

The 2026-08-24 quick regression run kept Huawei Music playing in the background
through the build, install, and tests. A successful zero-byte read triggered one
fd recovery; the recovery replacement did not recursively schedule another
stabilization pass, and the assigned `vpn-tun` remained present afterward. A
60-second sample while the control connection was still pending used 0.156% of
one core and added 28 voluntary and zero involuntary context switches. A second
60-second sample that included MagicDNS, App TLS, and bidirectional tailnet ping
used 0.876% of one core and added 27 voluntary and zero involuntary switches.
The Windows tailnet peer received four ordinary ICMP replies, `magic16` replied
to all three HarmonyOS pings, and `chatgpt.com:443` completed a TLS connection.
The final installed release candidate then used 0.113% of one core in a quiet
60-second connected sample, with 27 voluntary and zero involuntary switches;
no additional TUN rebuild occurred. Its final functional pass also established
TCP to `magic16:22`. These are short functional samples; the reporter owns the
longer battery and suspend/resume reproduction run.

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
