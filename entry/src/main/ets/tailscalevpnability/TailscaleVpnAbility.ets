import { Want } from '@kit.AbilityKit';
import { BusinessError, commonEventManager } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VpnExtensionAbility, vpnExtension } from '@kit.NetworkKit';
import * as nativeBridge from 'libhos_tailscale.so';

const DOMAIN = 0x0000;
const TAG = 'TailscaleVPN';
const AUTH_URL_EVENT = 'com.tailscale.hos.AUTH_URL';
const STATUS_EVENT = 'com.tailscale.hos.STATUS';
const SET_EXIT_NODE_EVENT = 'com.tailscale.hos.SET_EXIT_NODE';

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
}

interface DNSStatus {
  proxied: boolean;
  domains: Array<string>;
  routeCount: number;
  appRouteCount: number;
  conn25Enabled: boolean;
  conn25Routes: number;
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
  private lastDiagnostic: string = '';
  private lastDNSStatus: string = '';
  private appliedVpnGeneration: number = 0;
  private reconfiguringTun: boolean = false;
  private pendingVPNStatus?: CoreVPNStatus;
  private vpnRetryTimer: number = -1;
  private vpnRetryDelay: number = 1000;
  private stabilizationTimer: number = -1;
  private commandSubscriber?: commonEventManager.CommonEventSubscriber;

  async onCreate(want: Want): Promise<void> {
    hilog.info(DOMAIN, TAG, 'VPN ability created: %{public}s', want.abilityName ?? '');
    await this.subscribeToCommands();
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
        this.tunFd, `${this.context.filesDir}/tailscale`, '', underlayNetId);
      if (startError.length > 0) {
        throw new Error(startError);
      }
      this.watchingStatus = true;
      void this.watchTailscaleStatus();
    } catch (error) {
      const vpnError = error as Error;
      if (!this.destroying) {
        hilog.error(DOMAIN, TAG, 'Failed to create probe TUN: %{public}s', vpnError.message);
      }
      await this.destroyConnection();
    }
  }

  onDestroy(): void {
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
      const statusJSON: string = await nativeBridge.waitTailscaleStatus(this.statusSequence, 60000);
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
      this.reconfigureTunIfNeeded(status);
      this.publishStatus(status);
      if (status.authURL !== undefined && status.authURL.length > 0 && status.authURL !== this.lastAuthURL) {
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
    if (this.destroying) {
      return;
    }
    let configured: boolean = false;
    this.reconfiguringTun = true;
    try {
      const previousConnection: vpnExtension.VpnConnection | undefined = this.connection;
      if (previousConnection !== undefined) {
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
      const nextConnection: vpnExtension.VpnConnection = vpnExtension.createVpnConnection(this.context);
      this.connection = nextConnection;
      this.tunFd = await nextConnection.create(vpnConfig(addresses, routes, dnsServers, searchDomains));
      if (this.destroying) {
        await this.destroyVPNConnection(nextConnection);
        return;
      }
      await nextConnection.protectProcessNet();
      if (this.destroying) {
        await this.destroyVPNConnection(nextConnection);
        return;
      }
      const replaceError: string = nativeBridge.replaceTailscaleTunFd(this.tunFd);
      if (replaceError.length > 0) {
        throw new Error(replaceError);
      }
      this.appliedVpnGeneration = generation;
      this.vpnRetryDelay = 1000;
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
      const vpnError = error as Error;
      hilog.error(DOMAIN, TAG, 'Failed to reconfigure VPN TUN: %{public}s', vpnError.message);
    } finally {
      this.reconfiguringTun = false;
      const pendingStatus: CoreVPNStatus | undefined = this.pendingVPNStatus;
      this.pendingVPNStatus = undefined;
      if (pendingStatus !== undefined && pendingStatus.generation > this.appliedVpnGeneration) {
        this.reconfigureTun(pendingStatus.addresses, pendingStatus.routes, pendingStatus.dnsServers,
          pendingStatus.searchDomains, pendingStatus.generation, true);
      } else if (!configured && this.watchingStatus) {
        this.scheduleVPNRetry({ generation: generation, addresses: addresses, routes: routes,
          dnsServers: dnsServers, searchDomains: searchDomains });
      }
    }
  }

  private scheduleVPNRetry(status: CoreVPNStatus): void {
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
      if (!this.watchingStatus || retryStatus.generation < this.appliedVpnGeneration) {
        return;
      }
      if (this.reconfiguringTun) {
        if (this.pendingVPNStatus === undefined || retryStatus.generation > this.pendingVPNStatus.generation) {
          this.pendingVPNStatus = retryStatus;
        }
        return;
      }
      this.reconfigureTun(retryStatus.addresses, retryStatus.routes, retryStatus.dnsServers,
        retryStatus.searchDomains, retryStatus.generation, true);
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

  private async subscribeToCommands(): Promise<void> {
    try {
      const subscriber: commonEventManager.CommonEventSubscriber = await commonEventManager.createSubscriber({
        events: [SET_EXIT_NODE_EVENT],
        publisherBundleName: 'com.tailscale.hos'
      });
      if (this.destroying) {
        commonEventManager.unsubscribe(subscriber);
        return;
      }
      this.commandSubscriber = subscriber;
      commonEventManager.subscribe(subscriber,
        (error: BusinessError, data: commonEventManager.CommonEventData): void => {
          if ((error !== undefined && error !== null) || data.data === undefined) {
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
