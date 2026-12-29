# HarmonyOS phone preview

The existing entry module targets both `phone` and `2in1`. The first phone
smoke test used an ARM64 HarmonyOS 7 device on API 26 with Tailscale 1.106.7.
Both targets share the VPN extension, Go engine, router, DNS manager and TUN
adapter. PC startup management, window hiding and the desktop status bar stay
on the PC path. The phone relies on the system VPN extension for background
operation.

## Build and install

1. Follow the [toolchain instructions](patched-go-toolchain.md) and rebuild
   the Go shared library. The fifth argument to `HosTailscaleStart` carries the
   hostname. Keep the generated header, N-API bridge and shared library together.
2. In DevEco Studio select the phone and refresh the local development signing
   profile. A working PC profile may omit the phone. Keep credentials local.
3. Follow [the release build instructions](build-and-release.md). Check that
   the HAP contains both device types and the ARM64 bridge and core.
4. Select the device explicitly. Switch off the VPN in the app first. On the
   test phone the interface outlived the VPN process by several seconds. Wait
   for both to disappear before updating. Preserve the saved login with `-r`.

```powershell
hdc list targets -v
$target = Read-Host 'Phone target'
hdc -t $target shell ps -ef | Select-String 'com\.tailscale\.hos:vpn'
hdc -t $target shell ifconfig vpn-tun
# Continue only when the extension has exited and vpn-tun is gone.
hdc -t $target install -r .\entry\build\default\outputs\default\entry-default-signed.hap
hdc -t $target shell aa start -a EntryAbility -b com.tailscale.hos
```

## Behavior worth preserving

- The kernel can return `localhost`. Before starting the backend, the extension
  reads the device name from system settings, falling back to the public
  market name, product model or a generic phone label. The chosen name is
  sent to Tailscale. The assigned DNS label may differ. PC passes an empty
  override to retain its existing behavior.
- Browser authorization can register a peer before the phone receives its
  network map. Check the local TUN address. The probe address alone means
  setup is incomplete. Returning to the app requests a package-scoped status
  replay and a fresh snapshot during login. Sequence numbers guard against
  stale replies. A recreated page allows 400 ms for an existing extension to
  answer before auto-start. No periodic foreground timer is needed.
- Wi-Fi and cellular can coexist. Only accept a default network observed by
  the physical INTERNET + NOT_VPN monitor. Callback arrival order alone
  cannot identify the preferred network. On a direct change between known
  networks, rebind the transport sockets and keep the applied TUN when its
  configuration is current. Replacing it twice on each handover interrupted
  browser navigation with error -21. Preserve the separate recovery paths
  for invalid fds, new route generations and return from a complete outage.
- The ArkUI CARD group on the test phone supplied only 4 vp of inner space.
  Rows add 16 vp per side. Title, search and card edges align. The list and
  Navigation use match-parent sizing and ignore only the bottom layout safe
  area. A trailing scroll offset keeps the final row above the gesture bar.

## Regression checks

Test fresh authorization, returning from the browser, reconnect after an
in-place upgrade and the VPN switch. Compare the phone's address with the
peer seen on another node. Check both device details and the exit picker.
Scroll to the final device and check the gesture area in both themes.

```powershell
hdc -t $target shell ifconfig vpn-tun
$peer = Read-Host 'Phone tailnet address or DNS name'
tailscale ping --c 3 $peer
tailscale ping --tsmp --c 3 $peer
```

Record TUN counters before and after using a regular phone app. On this
phone HDC shell ping and DNS requests timed out even when a browser loaded
an Apps site and peer TSMP worked. Some shell probes produced no increase in
TUN TX. Verify SSH by IP and by short name in a phone terminal. Check the
actual egress location or connector logs separately to prove Apps routing.
Peer ping and aggregate TUN counters cannot establish which connector served
a specific site. Also test exit selection and removal, screen-off idle,
Wi-Fi to cellular handover and reconnection after a prolonged outage.
Never publish login URLs, auth keys, device IDs or raw network maps.

For a handover smoke test, record the TUN byte counters, move between Wi-Fi
and cellular and back, then reload the peer's HTTPS page. On the tested
phone each switch logged `Retained active VPN TUN across phone network handover`.
The counters continued increasing and the page loaded after the return to
Wi-Fi. A peer TSMP attempt timed out during the transition and its retry
succeeded. Applications may still need to retry requests in flight.

## Browser reports a DNS error for an HTTPS-only peer

In one phone test the native resolver returned the correct tailnet IPv4
address and a native HTTPS request returned 200. The browser still showed
`ERR_NAME_NOT_RESOLVED` (-105). Its navigation log recorded `protocol:http`,
an earlier connection refusal (-102), then an HTTPDNS fallback with no
address. The VPN had answered the A query correctly. Check the original
scheme and the first error before changing DNS. Enter the full
`https://<peer>.<tailnet>.ts.net/` address in a new navigation. Refreshing
the HTTP error page repeats the original request. Avoid clearing user
browsing data or changing DNS privacy settings as a first step.
