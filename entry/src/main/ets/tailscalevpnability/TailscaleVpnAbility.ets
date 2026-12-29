import { Want } from '@kit.AbilityKit';
import { BusinessError, commonEventManager, deviceInfo, settings } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { connection, VpnExtensionAbility, vpnExtension } from '@kit.NetworkKit';
import * as nativeBridge from 'libhos_tailscale.so';

const DOMAIN = 0x0000;
const TAG = 'TailscaleVPN';
const PHONE = deviceInfo.deviceType === 'phone';
const AUTH_URL_EVENT = 'com.tailscale.hos.AUTH_URL';
const STATUS_EVENT = 'com.tailscale.hos.STATUS';
const SET_EXIT_NODE_EVENT = 'com.tailscale.hos.SET_EXIT_NODE';
const REQUEST_STATUS_EVENT = 'com.tailscale.hos.REQUEST_STATUS';

interface CoreVPNStatus {
  generation: number;
  addresses: Array<string>;
  routes: Array<string>;
  dnsServers: Array<string>;
  searchDomains: Array<string>;
}

interface MachineStatus {
  id: string;
  name: string;
  dnsName?: string;
  hostName?: string;
  os?: string;
  ips: Array<string>;
  online: boolean;
  self: boolean;
  exitNode: boolean;
  exitNodeOption: boolean;
}

interface CoreStatus {
  sequence: number;
  backendState: string;
  authURL?: string;
  tailscaleIPs: Array<string>;
  machines: Array<MachineStatus>;
  exitNodeID?: string;
  acceptRoutes: boolean;
  acceptDNS: boolean;
  vpn: CoreVPNStatus;
  error?: string;
  diagnostic?: string;
  dns?: DNSStatus;
  tunNeedsRecovery: boolean;
}

interface DNSStatus {
  proxied: boolean;
  domains: Array<string>;
  routeCount: number;
  appRouteCount: number;
  conn25Enabled: boolean;
}

interface PublishedStatus {
  backendState: string;
  tailscaleIPs: Array<string>;
  machines: Array<MachineStatus>;
  exitNodeID: string;
  acceptRoutes: boolean;
  acceptDNS: boolean;
  error?: string;
}

function prefixAddress(prefix: string): string {
  return prefix.split('/')[0];
}

function prefixLength(prefix: string): number {
  const parts: Array<string> = prefix.split('/');
  return Number.parseInt(parts[1]);
}

function addressFamily(address: string): number {
  return address.indexOf(':') === -1 ? 1 : 2;
}

function vpnConfig(addressPrefixes: Array<string>, routePrefixes: Array<string>, dnsServers: Array<string>,
  searchDomains: Array<string>): vpnExtension.VpnConfig {
  const addresses: Array<vpnExtension.LinkAddress> = [];
  for (const prefix of addressPrefixes) {
    const address: string = prefixAddress(prefix);
    addresses.push({
      address: { address: address, family: addressFamily(address) },
      prefixLength: prefixLength(prefix)
    });
  }

  const routes: Array<vpnExtension.RouteInfo> = [];
  for (const prefix of routePrefixes) {
    const address: string = prefixAddress(prefix);
    const bits: number = prefixLength(prefix);
    const family: number = addressFamily(address);
    routes.push({
      interface: '',
      destination: {
        address: { address: address, family: family },
        prefixLength: bits
      },
      gateway: { address: '', family: family },
      hasGateway: false,
      isDefaultRoute: bits === 0,
      isExcludedRoute: false
    });
  }

  return {
    addresses: addresses,
    routes: routes,
    mtu: 1280,
    isIPv4Accepted: addressPrefixes.some((prefix: string): boolean => prefix.indexOf(':') === -1),
    isIPv6Accepted: addressPrefixes.some((prefix: string): boolean => prefix.indexOf(':') !== -1),
    isBlocking: true,
    dnsAddresses: dnsServers,
    searchDomains: searchDomains,
    trustedApplications: [],
    blockedApplications: []
  };
}

export default class TailscaleVpnAbility extends VpnExtensionAbility {
  private connection?: vpnExtension.VpnConnection;
  private tunFd: number = -1;
  private destroying: boolean = false;
  private watchingStatus: boolean = false;
  private statusSequence: number = 0;
  private statusWatchRetryTimer: number = -1;
  private lastStateSummary: string = '';
  private lastPublishedStatus: string = '';
  private lastAuthURL: string = '';
  private loginRefreshPending: boolean = false;
  private lastDiagnostic: string = '';
  private lastDNSStatus: string = '';
  private appliedVpnGeneration: number = 0;
  private reconfiguringTun: boolean = false;
  private pendingVPNStatus?: CoreVPNStatus;
  private vpnRetryTimer: number = -1;
  private vpnRetryDelay: number = 1000;
  private stabilizationTimer: number = -1;
  private latestVPNStatus?: CoreVPNStatus;
  private pendingTunRecovery: boolean = false;
  private pendingTunRecoveryStabilization: boolean = false;
  private tunRecoveryTimer: number = -1;
  private underlayMonitor?: connection.NetConnection;
  private availableUnderlays: Set<number> = new Set<number>();
  private underlayMetadata: Map<string, string> = new Map<string, string>();
  private currentUnderlayNetId: number = -1;
  private underlayMonitorPriming: boolean = true;
  private underlayPrimingTimer: number = -1;
  private underlayChangeTimer: number = -1;
  private pendingUnderlayNetId: number = -2;
  private pendingUnderlayRebuild: boolean = false;
  private commandSubscriber?: commonEventManager.CommonEventSubscriber;

  private async deviceName(): Promise<string> {
    try {
      const name = (await settings.getValue(this.context, settings.general.DEVICE_NAME))?.trim();
      if (name && name.toLowerCase() !== 'localhost' && name.toLowerCase() !== 'null') {
        return name;
      }
    } catch {
      // Some devices only expose the public model name to third-party apps.
    }
    return deviceInfo.marketName || deviceInfo.productModel || 'HarmonyOS Phone';
  }

  async onCreate(want: Want): Promise<void> {
    hilog.info(DOMAIN, TAG, 'VPN ability created: %{public}s', want.abilityName ?? '');
    await this.subscribeToCommands();
    const hostname = PHONE ? await this.deviceName() : '';
    if (this.destroying) {
      return;
    }
    const probeConnection: vpnExtension.VpnConnection = vpnExtension.createVpnConnection(this.context);
    this.connection = probeConnection;

    try {
      const underlayNetId: number = nativeBridge.getDefaultNetId();
      if (underlayNetId < 0) {
        throw new Error('Failed to capture the default underlay network');
      }
      this.currentUnderlayNetId = underlayNetId;
      this.tunFd = await probeConnection.create(vpnConfig(
        ['10.200.0.1/32'], ['100.64.0.0/10'], [], []));
      if (this.destroying) {
        await this.destroyVPNConnection(probeConnection);
        return;
      }
      hilog.info(DOMAIN, TAG, 'Probe TUN created with fd %{public}d', this.tunFd);

      // Protect only after the VPN exists, but before loading the Go bridge,
      // so every Tailscale transport socket uses the underlying network.
      await probeConnection.protectProcessNet();
      if (this.destroying) {
        await this.destroyVPNConnection(probeConnection);
        return;
      }
      hilog.info(DOMAIN, TAG, 'VPN process network protected');

      const goVersion: string = nativeBridge.getGoVersion();
      const fdValid: boolean = nativeBridge.probeTunFd(this.tunFd);
      hilog.info(DOMAIN, TAG, 'Native bridge %{public}s, TUN fd valid: %{public}s',
        goVersion, fdValid.toString());

      const startError: string = nativeBridge.startTailscale(
        this.tunFd, `${this.context.filesDir}/tailscale`, '', underlayNetId, hostname);
      if (startError.length > 0) {
        throw new Error(startError);
      }
      this.watchingStatus = true;
      void this.watchTailscaleStatus();
      await this.startUnderlayMonitor();
    } catch (error) {
      const vpnError = error as Error;
      if (!this.destroying) {
        hilog.error(DOMAIN, TAG, 'Failed to create probe TUN: %{public}s', vpnError.message);
        if (PHONE) {
          this.lastPublishedStatus = JSON.stringify({
            backendState: 'Error', error: 'VPN 初始化失败，请检查网络后关闭再重新打开'
          });
          this.sendStatus(this.lastPublishedStatus);
        }
      }
      await this.destroyConnection();
    }
  }

  onDestroy(): void {
    if (PHONE) {
      this.sendStatus(JSON.stringify({ backendState: 'Stopped' }));
    }
    hilog.info(DOMAIN, TAG, 'VPN ability destroyed');
    this.destroying = true;
    this.watchingStatus = false;
    if (this.statusWatchRetryTimer !== -1) {
      clearTimeout(this.statusWatchRetryTimer);
      this.statusWatchRetryTimer = -1;
    }
    if (this.stabilizationTimer !== -1) {
      clearTimeout(this.stabilizationTimer);
      this.stabilizationTimer = -1;
    }
    if (this.vpnRetryTimer !== -1) {
      clearTimeout(this.vpnRetryTimer);
      this.vpnRetryTimer = -1;
    }
    this.pendingVPNStatus = undefined;
    this.latestVPNStatus = undefined;
    this.pendingTunRecovery = false;
    this.pendingTunRecoveryStabilization = false;
    if (this.tunRecoveryTimer !== -1) {
      clearTimeout(this.tunRecoveryTimer);
      this.tunRecoveryTimer = -1;
    }
    this.stopUnderlayMonitor();
    if (this.commandSubscriber !== undefined) {
      commonEventManager.unsubscribe(this.commandSubscriber);
      this.commandSubscriber = undefined;
    }
    nativeBridge.stopTailscale();
    this.destroyConnection();
  }

  private async watchTailscaleStatus(): Promise<void> {
    if (!this.watchingStatus) {
      return;
    }
    try {
      const statusJSON: string = await nativeBridge.waitTailscaleStatus(this.statusSequence, 300000);
      if (!this.watchingStatus) {
        return;
      }
      this.handleTailscaleStatus(statusJSON);
      void this.watchTailscaleStatus();
    } catch (error) {
      const waitError = error as Error;
      hilog.error(DOMAIN, TAG, 'Status event wait failed: %{public}s', waitError.message);
      if (this.watchingStatus && this.statusWatchRetryTimer === -1) {
        this.statusWatchRetryTimer = setTimeout((): void => {
          this.statusWatchRetryTimer = -1;
          void this.watchTailscaleStatus();
        }, 5000);
      }
    }
  }

  private handleTailscaleStatus(statusJSON: string): void {
    try {
      const status = JSON.parse(statusJSON) as CoreStatus;
      if ((status.sequence ?? 0) < this.statusSequence) {
        return;
      }
      this.statusSequence = Math.max(this.statusSequence, status.sequence ?? 0);
      const tailscaleIPs: Array<string> = status.tailscaleIPs ?? [];
      const stateSummary: string = `${status.backendState}|${tailscaleIPs.join(',')}`;
      if (stateSummary !== this.lastStateSummary) {
        this.lastStateSummary = stateSummary;
        hilog.info(DOMAIN, TAG, 'Tailscale state %{public}s, IPs %{public}s',
          status.backendState, tailscaleIPs.join(','));
      }
      if (status.diagnostic !== undefined && status.diagnostic.length > 0 &&
        status.diagnostic !== this.lastDiagnostic) {
        this.lastDiagnostic = status.diagnostic;
        hilog.info(DOMAIN, TAG, 'Core diagnostic: %{public}s', status.diagnostic);
      }
      if (status.dns !== undefined) {
        const dnsStatus: string = JSON.stringify(status.dns);
        if (dnsStatus !== this.lastDNSStatus) {
          this.lastDNSStatus = dnsStatus;
          hilog.info(DOMAIN, TAG, 'Core DNS status: %{public}s', dnsStatus);
        }
      }
      if (status.vpn !== undefined && this.hasIPv4Address(status.vpn)) {
        this.latestVPNStatus = this.cloneVPNStatus(status.vpn);
      }
      if (status.tunNeedsRecovery && this.currentUnderlayNetId >= 0) {
        this.scheduleTunRecovery(750, false);
      }
      this.reconfigureTunIfNeeded(status);
      this.publishStatus(status);
      if (status.backendState === 'Running' || status.backendState === 'Stopped') {
        this.lastAuthURL = '';
      } else if (status.authURL !== undefined && status.authURL.length > 0 && status.authURL !== this.lastAuthURL) {
        this.lastAuthURL = status.authURL;
        commonEventManager.publish(AUTH_URL_EVENT, {
          bundleName: 'com.tailscale.hos',
          data: status.authURL
        }, (error: BusinessError): void => {
          if (error !== undefined && error !== null) {
            hilog.error(DOMAIN, TAG, 'Failed to publish login URL: %{public}d', error.code);
          }
        });
      }
    } catch (error) {
      const statusError = error as Error;
      hilog.error(DOMAIN, TAG, 'Invalid Tailscale status: %{public}s', statusError.message);
    }
  }

  private reconfigureTunIfNeeded(status: CoreStatus): void {
    if (status.vpn === undefined || status.vpn.generation <= this.appliedVpnGeneration) {
      return;
    }
    let hasIPv4Address: boolean = false;
    for (const prefix of status.vpn.addresses ?? []) {
      if (prefix.indexOf(':') === -1) {
        hasIPv4Address = true;
        break;
      }
    }
    if (!hasIPv4Address) {
      return;
    }
    const vpnStatus: CoreVPNStatus = this.cloneVPNStatus(status.vpn);
    if (this.reconfiguringTun) {
      if (this.pendingVPNStatus === undefined || vpnStatus.generation > this.pendingVPNStatus.generation) {
        this.pendingVPNStatus = vpnStatus;
      }
      return;
    }
    if (this.vpnRetryTimer !== -1) {
      clearTimeout(this.vpnRetryTimer);
      this.vpnRetryTimer = -1;
    }
    this.reconfigureTun(status.vpn.addresses ?? [], status.vpn.routes ?? [],
      status.vpn.dnsServers ?? [], status.vpn.searchDomains ?? [], status.vpn.generation, true);
  }

  private async reconfigureTun(addresses: Array<string>, routes: Array<string>, dnsServers: Array<string>,
    searchDomains: Array<string>, generation: number, stabilize: boolean): Promise<void> {
    if (this.destroying || this.currentUnderlayNetId < 0) {
      if (!this.destroying) {
        this.pendingTunRecovery = true;
      }
      return;
    }
    let configured: boolean = false;
    let operation: string = 'release Go TUN';
    this.reconfiguringTun = true;
    try {
      // Release Go's duplicate and drain its active poll before destroying the
      // platform owner. Otherwise the old interface survives and create fails
      // with EBUSY on newer systems, repeatedly clearing system DNS caches.
      const detachError: string = nativeBridge.detachTailscaleTunFd();
      if (detachError.length > 0) {
        throw new Error(`Release previous TUN: ${detachError}`);
      }
      const previousConnection: vpnExtension.VpnConnection | undefined = this.connection;
      if (previousConnection !== undefined) {
        operation = 'destroy previous VPN';
        this.connection = undefined;
        this.tunFd = -1;
        try {
          await previousConnection.destroy();
        } catch (error) {
          const destroyError = error as Error;
          if (!this.destroying && this.connection === undefined) {
            this.connection = previousConnection;
          }
          throw destroyError;
        }
      }
      if (this.destroying) {
        return;
      }
      if (this.currentUnderlayNetId < 0) {
        this.pendingTunRecovery = true;
        return;
      }
      const nextConnection: vpnExtension.VpnConnection = vpnExtension.createVpnConnection(this.context);
      this.connection = nextConnection;
      operation = 'create replacement VPN';
      this.tunFd = await nextConnection.create(vpnConfig(addresses, routes, dnsServers, searchDomains));
      if (this.destroying) {
        await this.destroyVPNConnection(nextConnection);
        return;
      }
      operation = 'protect VPN process';
      await nextConnection.protectProcessNet();
      if (this.destroying) {
        await this.destroyVPNConnection(nextConnection);
        return;
      }
      operation = 'attach replacement TUN';
      const replaceError: string = nativeBridge.replaceTailscaleTunFd(this.tunFd);
      if (replaceError.length > 0) {
        throw new Error(replaceError);
      }
      this.appliedVpnGeneration = generation;
      this.vpnRetryDelay = 1000;
      this.pendingTunRecovery = false;
      this.pendingTunRecoveryStabilization = false;
      configured = true;
      hilog.info(DOMAIN, TAG,
        'VPN TUN configured with %{public}d addresses, %{public}d routes, %{public}d DNS servers, generation %{public}d',
        addresses.length, routes.length, dnsServers.length, generation);
      if (stabilize) {
        if (this.stabilizationTimer !== -1) {
          clearTimeout(this.stabilizationTimer);
        }
        const stableAddresses: Array<string> = addresses.slice();
        const stableRoutes: Array<string> = routes.slice();
        const stableDNSServers: Array<string> = dnsServers.slice();
        const stableSearchDomains: Array<string> = searchDomains.slice();
        this.stabilizationTimer = setTimeout((): void => {
          this.stabilizationTimer = -1;
          if (this.appliedVpnGeneration === generation && !this.reconfiguringTun) {
            this.reconfigureTun(stableAddresses, stableRoutes, stableDNSServers,
              stableSearchDomains, generation, false);
          }
        }, 1000);
      }
    } catch (error) {
      const vpnError = error as BusinessError;
      hilog.error(DOMAIN, TAG,
        'Failed to reconfigure VPN TUN at %{public}s (code %{public}d, generation %{public}d): %{public}s',
        operation, vpnError.code ?? 0, generation, vpnError.message);
    } finally {
      this.reconfiguringTun = false;
      const pendingStatus: CoreVPNStatus | undefined = this.pendingVPNStatus;
      this.pendingVPNStatus = undefined;
      if (pendingStatus !== undefined && pendingStatus.generation > this.appliedVpnGeneration) {
        this.reconfigureTun(pendingStatus.addresses, pendingStatus.routes, pendingStatus.dnsServers,
          pendingStatus.searchDomains, pendingStatus.generation, true);
      } else if (!configured && this.watchingStatus && this.currentUnderlayNetId >= 0) {
        this.scheduleVPNRetry({ generation: generation, addresses: addresses, routes: routes,
          dnsServers: dnsServers, searchDomains: searchDomains }, stabilize);
      } else if (configured && this.pendingTunRecovery && this.currentUnderlayNetId >= 0) {
        // The replacement can itself be invalidated between ReplaceFD and this
        // finally block. Preserve that newer recovery request.
        this.armTunRecovery(250);
      }
    }
  }

  private scheduleVPNRetry(status: CoreVPNStatus, stabilize: boolean): void {
    if (this.currentUnderlayNetId < 0) {
      this.pendingTunRecovery = true;
      return;
    }
    if (this.vpnRetryTimer !== -1) {
      clearTimeout(this.vpnRetryTimer);
    }
    const retryStatus: CoreVPNStatus = this.cloneVPNStatus(status);
    const retryDelay: number = this.vpnRetryDelay;
    this.vpnRetryDelay = Math.min(this.vpnRetryDelay * 2, 60000);
    this.vpnRetryTimer = setTimeout((): void => {
      this.vpnRetryTimer = -1;
      // A same-generation retry is required when the delayed stabilization
      // rebuild destroyed the interface but its replacement creation failed.
      if (!this.watchingStatus || this.currentUnderlayNetId < 0 ||
        retryStatus.generation < this.appliedVpnGeneration) {
        return;
      }
      if (this.reconfiguringTun) {
        if (this.pendingVPNStatus === undefined || retryStatus.generation > this.pendingVPNStatus.generation) {
          this.pendingVPNStatus = retryStatus;
        }
        return;
      }
      this.reconfigureTun(retryStatus.addresses, retryStatus.routes, retryStatus.dnsServers,
        retryStatus.searchDomains, retryStatus.generation, stabilize);
    }, retryDelay);
  }

  private cloneVPNStatus(status: CoreVPNStatus): CoreVPNStatus {
    return {
      generation: status.generation,
      addresses: (status.addresses ?? []).slice(),
      routes: (status.routes ?? []).slice(),
      dnsServers: (status.dnsServers ?? []).slice(),
      searchDomains: (status.searchDomains ?? []).slice()
    };
  }

  private hasIPv4Address(status: CoreVPNStatus): boolean {
    for (const prefix of status.addresses ?? []) {
      if (prefix.indexOf(':') === -1) {
        return true;
      }
    }
    return false;
  }

  private scheduleTunRecovery(delay: number, stabilize: boolean): void {
    this.pendingTunRecovery = true;
    this.pendingTunRecoveryStabilization = this.pendingTunRecoveryStabilization || stabilize;
    this.armTunRecovery(delay);
  }

  private armTunRecovery(delay: number): void {
    if (this.tunRecoveryTimer !== -1 || this.destroying || this.currentUnderlayNetId < 0) {
      return;
    }
    this.tunRecoveryTimer = setTimeout((): void => {
      this.tunRecoveryTimer = -1;
      const status: CoreVPNStatus | undefined = this.latestVPNStatus;
      if (!this.pendingTunRecovery || !this.watchingStatus || this.destroying ||
        this.currentUnderlayNetId < 0 || status === undefined) {
        return;
      }
      if (this.reconfiguringTun) {
        return;
      }
      if (this.stabilizationTimer !== -1) {
        clearTimeout(this.stabilizationTimer);
        this.stabilizationTimer = -1;
      }
      const stabilize: boolean = this.pendingTunRecoveryStabilization;
      this.reconfigureTun(status.addresses, status.routes, status.dnsServers,
        status.searchDomains, status.generation, stabilize);
    }, delay);
  }

  private async startUnderlayMonitor(): Promise<void> {
    try {
      const monitor: connection.NetConnection = connection.createNetConnection({
        netCapabilities: {
          networkCap: [connection.NetCap.NET_CAPABILITY_INTERNET,
            connection.NetCap.NET_CAPABILITY_NOT_VPN],
          bearerTypes: [connection.NetBearType.BEARER_WIFI,
            connection.NetBearType.BEARER_ETHERNET,
            connection.NetBearType.BEARER_CELLULAR]
        }
      });
      this.underlayMonitor = monitor;
      monitor.on('netAvailable', (handle: connection.NetHandle): void => {
        this.noteUnderlayAvailable(handle.netId);
      });
      monitor.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo): void => {
        const capabilities: Array<number> = info.netCap.networkCap ?? [];
        const signature: string = `${info.netCap.bearerTypes.join(',')}|${capabilities.join(',')}`;
        this.noteUnderlayMetadata(info.netHandle.netId, 'capabilities', signature);
      });
      monitor.on('netConnectionPropertiesChange', (info: connection.NetConnectionPropertyInfo): void => {
        this.noteUnderlayMetadata(info.netHandle.netId, 'properties', JSON.stringify(info.connectionProperties));
      });
      monitor.on('netLost', (handle: connection.NetHandle): void => {
        this.noteUnderlayLost(handle.netId);
      });
      monitor.on('netUnavailable', (): void => {
        this.availableUnderlays.clear();
        this.underlayMetadata.clear();
        this.scheduleUnderlayChange(-1, false);
      });
      await new Promise<void>((resolve: () => void, reject: (reason: Error) => void): void => {
        monitor.register((error: BusinessError): void => {
          if (error !== undefined && error !== null) {
            reject(new Error(`network callback registration failed (${error.code})`));
          } else {
            resolve();
          }
        });
      });
      if (this.destroying) {
        this.stopUnderlayMonitor();
        return;
      }
      this.underlayPrimingTimer = setTimeout((): void => {
        this.underlayPrimingTimer = -1;
        this.underlayMonitorPriming = false;
      }, 3000);
      hilog.info(DOMAIN, TAG, 'Physical underlay monitor registered');
    } catch (error) {
      const monitorError = error as Error;
      if (!this.destroying) {
        hilog.error(DOMAIN, TAG, 'Failed to monitor the physical underlay: %{public}s', monitorError.message);
      }
      this.stopUnderlayMonitor();
    }
  }

  private noteUnderlayAvailable(netId: number): void {
    if (this.destroying || netId < 0) {
      return;
    }
    this.availableUnderlays.add(netId);
    if (this.currentUnderlayNetId < 0) {
      this.scheduleUnderlayChange(netId, true);
      return;
    }
    if (PHONE && netId !== this.currentUnderlayNetId) {
      this.checkPhoneDefault();
      return;
    }
    // HarmonyOS may retain the same network ID across suspend. A fresh
    // availability callback is still a resume signal and also cancels a
    // coalesced netLost event for that ID.
    if (!this.underlayMonitorPriming && netId === this.currentUnderlayNetId) {
      this.scheduleUnderlayChange(netId, true);
    }
  }

  private noteUnderlayMetadata(netId: number, kind: string, signature: string): void {
    if (this.destroying || netId < 0) {
      return;
    }
    this.availableUnderlays.add(netId);
    const key: string = `${netId}:${kind}`;
    const previous: string | undefined = this.underlayMetadata.get(key);
    this.underlayMetadata.set(key, signature);
    if (PHONE && previous !== signature && netId !== this.currentUnderlayNetId &&
      this.currentUnderlayNetId >= 0) {
      this.checkPhoneDefault();
      return;
    }
    if (this.currentUnderlayNetId < 0) {
      this.scheduleUnderlayChange(netId, true);
      return;
    }
    if (!this.underlayMonitorPriming && netId === this.currentUnderlayNetId &&
      previous !== undefined && previous !== signature) {
      this.scheduleUnderlayChange(netId, false);
    }
  }

  private noteUnderlayLost(netId: number): void {
    if (this.destroying) {
      return;
    }
    this.availableUnderlays.delete(netId);
    this.underlayMetadata.delete(`${netId}:capabilities`);
    this.underlayMetadata.delete(`${netId}:properties`);
    if (netId !== this.currentUnderlayNetId && netId !== this.pendingUnderlayNetId) {
      return;
    }
    let nextUnderlay: number = -1;
    for (const candidate of this.availableUnderlays) {
      nextUnderlay = candidate;
      break;
    }
    if (nextUnderlay >= 0) {
      this.scheduleUnderlayChange(nextUnderlay, true);
    } else {
      this.scheduleUnderlayChange(-1, false);
    }
  }

  // Both Wi-Fi and cellular may stay available. Only follow a system default
  // already observed by the INTERNET + NOT_VPN monitor. Never bind to the VPN
  // itself or pick cellular just because its callback arrived last.
  private phoneDefault(): number {
    try {
      const id: number = connection.getDefaultNetSync().netId;
      if (this.availableUnderlays.has(id)) {
        return id;
      }
    } catch {
      // A handover can briefly have no default. Use the existing loss path.
    }
    return -1;
  }

  private checkPhoneDefault(): void {
    const id: number = this.phoneDefault();
    if (id >= 0 && id !== this.currentUnderlayNetId) {
      this.scheduleUnderlayChange(id, true);
    }
  }

  private scheduleUnderlayChange(netId: number, rebuildTun: boolean): void {
    this.pendingUnderlayNetId = netId;
    this.pendingUnderlayRebuild = this.pendingUnderlayRebuild || rebuildTun ||
      netId !== this.currentUnderlayNetId;
    if (this.underlayChangeTimer !== -1 || this.destroying) {
      return;
    }
    this.underlayChangeTimer = setTimeout((): void => {
      this.underlayChangeTimer = -1;
      let nextNetId: number = this.pendingUnderlayNetId;
      let shouldRebuild: boolean = this.pendingUnderlayRebuild;
      this.pendingUnderlayNetId = -2;
      this.pendingUnderlayRebuild = false;
      if (this.destroying || nextNetId < -1) {
        return;
      }
      const previousNetId: number = this.currentUnderlayNetId;
      if (PHONE) {
        const preferred: number = this.phoneDefault();
        if (preferred >= 0) {
          if (preferred === previousNetId && nextNetId !== previousNetId && nextNetId >= 0) {
            return;
          }
          nextNetId = preferred;
          shouldRebuild = shouldRebuild || preferred !== previousNetId;
        }
      }
      const updateError: string = nativeBridge.updateTailscaleUnderlay(nextNetId);
      if (updateError.length > 0) {
        hilog.error(DOMAIN, TAG, 'Failed to update physical underlay: %{public}s', updateError);
        return;
      }
      this.currentUnderlayNetId = nextNetId;
      hilog.info(DOMAIN, TAG, 'Physical underlay changed from %{public}d to %{public}d',
        previousNetId, nextNetId);
      if (nextNetId >= 0 && shouldRebuild) {
        // During a direct mobile handover Go has already rebound its sockets
        // above. Destroying a working system VPN here flushes DNS and aborts
        // browser requests, twice with stabilization. Preserve the interface
        // only for the currently applied configuration. Invalid-fd events
        // and subsequent route/DNS generations still trigger replacement.
        if (PHONE && previousNetId >= 0 && previousNetId !== nextNetId &&
          this.appliedVpnGeneration > 0 && this.latestVPNStatus?.generation === this.appliedVpnGeneration &&
          this.connection !== undefined && this.tunFd >= 0 && !this.reconfiguringTun &&
          !this.pendingTunRecovery && this.vpnRetryTimer === -1 && nativeBridge.probeTunFd(this.tunFd)) {
          hilog.info(DOMAIN, TAG, 'Retained active VPN TUN across phone network handover');
          return;
        }
        this.scheduleTunRecovery(750, true);
      } else if (nextNetId < 0) {
        this.pendingTunRecovery = true;
        if (this.vpnRetryTimer !== -1) {
          clearTimeout(this.vpnRetryTimer);
          this.vpnRetryTimer = -1;
        }
        if (this.stabilizationTimer !== -1) {
          clearTimeout(this.stabilizationTimer);
          this.stabilizationTimer = -1;
        }
      }
    }, 1000);
  }

  private stopUnderlayMonitor(): void {
    if (this.underlayPrimingTimer !== -1) {
      clearTimeout(this.underlayPrimingTimer);
      this.underlayPrimingTimer = -1;
    }
    if (this.underlayChangeTimer !== -1) {
      clearTimeout(this.underlayChangeTimer);
      this.underlayChangeTimer = -1;
    }
    this.availableUnderlays.clear();
    this.underlayMetadata.clear();
    const monitor: connection.NetConnection | undefined = this.underlayMonitor;
    this.underlayMonitor = undefined;
    if (monitor !== undefined) {
      monitor.unregister((_error: BusinessError): void => {});
    }
  }

  private async subscribeToCommands(): Promise<void> {
    try {
      const subscriber: commonEventManager.CommonEventSubscriber = await commonEventManager.createSubscriber({
        events: [SET_EXIT_NODE_EVENT, REQUEST_STATUS_EVENT],
        publisherBundleName: 'com.tailscale.hos'
      });
      if (this.destroying) {
        commonEventManager.unsubscribe(subscriber);
        return;
      }
      this.commandSubscriber = subscriber;
      commonEventManager.subscribe(subscriber,
        (error: BusinessError, data: commonEventManager.CommonEventData): void => {
          if ((error !== undefined && error !== null) || this.destroying) {
            return;
          }
          if (data.event === REQUEST_STATUS_EVENT) {
            if (data.data === 'login' && this.lastAuthURL.length > 0) {
              commonEventManager.publish(AUTH_URL_EVENT, {
                bundleName: 'com.tailscale.hos', data: this.lastAuthURL
              }, (_error: BusinessError): void => {});
            }
            if (this.lastPublishedStatus.length > 0) {
              this.sendStatus(this.lastPublishedStatus);
            }
            // A phone returning from the browser may have missed a status
            // notification while backgrounded. Refresh once, without polling.
            if (this.watchingStatus && this.lastAuthURL && !this.loginRefreshPending) {
              void this.refreshAfterLogin();
            }
            return;
          }
          if (data.event !== SET_EXIT_NODE_EVENT || data.data === undefined) {
            return;
          }
          const controlError: string = nativeBridge.setTailscaleExitNode(data.data);
          if (controlError.length > 0) {
            hilog.error(DOMAIN, TAG, 'Failed to select exit node: %{public}s', controlError);
          }
        });
    } catch (error) {
      const subscribeError = error as Error;
      hilog.error(DOMAIN, TAG, 'Failed to subscribe to VPN commands: %{public}s', subscribeError.message);
    }
  }

  private async refreshAfterLogin(): Promise<void> {
    this.loginRefreshPending = true;
    try {
      const snapshot = await nativeBridge.waitTailscaleStatus(0, 1);
      if (!this.destroying && this.watchingStatus) {
        this.handleTailscaleStatus(snapshot);
      }
    } catch {
      hilog.warn(DOMAIN, TAG, 'Unable to refresh sign-in state');
    } finally {
      this.loginRefreshPending = false;
    }
  }

  private publishStatus(status: CoreStatus): void {
    const publishedStatus: PublishedStatus = {
      backendState: status.backendState,
      tailscaleIPs: status.tailscaleIPs ?? [],
      machines: status.machines ?? [],
      exitNodeID: status.exitNodeID ?? '',
      acceptRoutes: status.acceptRoutes,
      acceptDNS: status.acceptDNS,
      error: status.error
    };
    const publishedStatusJSON: string = JSON.stringify(publishedStatus);
    if (publishedStatusJSON === this.lastPublishedStatus) {
      return;
    }
    this.lastPublishedStatus = publishedStatusJSON;
    this.sendStatus(publishedStatusJSON);
  }

  private sendStatus(publishedStatusJSON: string): void {
    commonEventManager.publish(STATUS_EVENT, {
      bundleName: 'com.tailscale.hos',
      data: publishedStatusJSON
    }, (error: BusinessError): void => {
      if (error !== undefined && error !== null) {
        hilog.error(DOMAIN, TAG, 'Failed to publish status: %{public}d', error.code);
      }
    });
  }

  private async destroyConnection(): Promise<void> {
    const connection: vpnExtension.VpnConnection | undefined = this.connection;
    if (connection === undefined) {
      return;
    }
    this.connection = undefined;
    this.tunFd = -1;
    await this.destroyVPNConnection(connection);
  }

  private async destroyVPNConnection(connection: vpnExtension.VpnConnection): Promise<void> {
    try {
      await connection.destroy();
    } catch (error) {
      const vpnError = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to destroy VPN connection: %{public}s', JSON.stringify(vpnError));
    } finally {
      if (this.connection === connection) {
        this.connection = undefined;
        this.tunFd = -1;
      }
    }
  }
}
