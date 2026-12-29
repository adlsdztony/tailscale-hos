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

## HarmonyOS system-update regression (2026-10-20)

On HarmonyOS 7.0.0.111(SP7C00E101R9P2), the old implementation repeatedly
failed replacement with `tun set iff error: 16` (EBUSY). The Go duplicate kept
the old kernel TUN alive until `ReplaceFD`, but creation of that replacement
required the old interface to be released first. System logs showed each retry
destroying/recreating the VPN and clearing all DNS caches. Remote TSMP ping
worked while ordinary ICMP and App Connector HTTPS failed.

The beta.3 release detaches Go's fd and drains its active blocking poll before
the platform destroy/create sequence. Packet reads remain blocked on the wake
pipe and writes drop until attachment; no periodic work was added. Failed
operations now identify their stage and platform error code.

The signed ARM64 release HAP was built and installed on the same device:

- Version: `1.0.0-beta.3`, versionCode `1000002`, packaged `debug=false`.
- Size: 23,770,433 bytes.
- SHA-256: `C7A12DD2609D83D6B898D9999E4712C86B9213A2641A70408A492B0FC7890D3C`.
- Upstream core remains stable `1.102.2-teb67e5dcb`.

The quick physical-device pass verified:

- Initial connection applied 1,943 routes successfully. No EBUSY or repeated
  failed reconstruction occurred in either tested VPN process.
- Selecting `hiserver` applied 1,946 routes. A request to
  `https://1.1.1.1/cdn-cgi/trace` with the appropriate TLS hostname returned
  HTTP 200 and reported a Canadian exit location.
- Restoring None returned to 1,943 routes. `chatgpt.com/cdn-cgi/trace` returned
  HTTP 200 with the Korean App Connector egress, including after reconnecting
  and hiding the main window.
- MagicDNS resolved `magic16`; ordinary ICMP to that peer and the Windows
  development peer succeeded, and Windows ordinary ICMP to HarmonyOS also
  succeeded. TCP port 22 was reachable by the MagicDNS name; no authenticated
  SSH session was performed by the agent.
- Without an exit node, ordinary Baidu and Bilibili IPv4 TLS probes completed
  in approximately 0.33 and 0.26 seconds, including HDC overhead. The standalone
  OpenSSL CLI had no configured CA trust bundle; its issuer warning does not
  represent a VPN transport failure. Application/browser trust was unchanged.
- Disconnect removed the VPN process/interface; reconnect retained identity
  and restored routes, MagicDNS, Apps, and peer connectivity. Closing the title
  bar left both application and VPN processes alive with a working TUN.
- A 45.20-second tray-only process CPU sample advanced `/proc/<pid>/stat`
  user+system time by 34 ticks at `CLK_TCK=100`: approximately 0.75% of one
  core. No additional TUN configurations occurred during the idle observation.
  This is a short observation, not a battery-life or long-suspend guarantee.

The host zero-read/liveness tests passed. The new Linux adapter lifecycle
tests cross-compiled for ARM64, but this retail device rejected standalone
unsigned executables uploaded through HDC. They were not executed there;
see the Linux host command in `maintenance.md`. Long suspend/resume and
multi-hour battery reproduction were not repeated in this quick pass.

## PC beta.4 core upgrade

The signed ARM64 release build uses Tailscale v1.106.7 and patched Go 1.27.5.
On MOR-W52 7.0.0.136(SP7C00E101R10P2), API 26, the VPN process reported
`1.106.7-td2641f8fb`. The final 24,492,488-byte HAP has SHA-256
`E8D16AA2835262E52D126B9A2406EECC947A0A715CC5910351B938382961E6F9`.

- The first build resolved peer FQDNs but failed to resolve short names.
  The scoped search-domain adapter restored short-name lookups on the final
  build. Full-MTU IPv4 ping (1252 bytes of ICMP payload) succeeded 3/3, and
  an SSH server banner was received by short name. No SSH login was attempted.
- Selecting an exit node changed 2,246 routes to 2,249 and an HTTPS trace
  reported Canada. Disabling it restored 2,246 routes and the configured Apps
  domain returned HTTP 200 via Korea. Ordinary website TLS also connected.
- Disconnect removed the process and interface. Reconnect retained identity.
  A DNS lookup during initial TUN reconstruction failed transiently after the
  backend had already reported Running. After stabilization, short names and
  Apps worked in tray mode. Windows-originated ICMP occasionally timed out
  on the first packet with a three-second timeout. The next six probes passed.
- The VPN process used 39 ticks at 100 Hz in 59.22 seconds (0.66% of one CPU)
  while hidden, without additional TUN rebuilds. Extended sleep, network
  changes, battery life and fresh interactive authentication remain untested
  for this build.
- The TUN socket-pair tests ran 20 times under Linux/amd64 via WSL. The
  ARM64 test executable was cross-compiled only. ARM64 assembler tests,
  the host short-name scope test and module verification passed.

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
