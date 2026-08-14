import { Want } from '@kit.AbilityKit';
import { BusinessError, commonEventManager } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VpnExtensionAbility, vpnExtension } from '@kit.NetworkKit';
import * as nativeBridge from 'libhos_tailscale.so';

const DOMAIN = 0x0000;
const TAG = 'TailscaleVPN';
const AUTH_URL_EVENT = 'com.tailscale.hos.AUTH_URL';

interface CoreVPNStatus {
  generation: number;
  addresses: Array<string>;
  routes: Array<string>;
}

interface CoreStatus {
  backendState: string;
  authURL?: string;
  tailscaleIPs: Array<string>;
  vpn: CoreVPNStatus;
  error?: string;
  diagnostic?: string;
}

function vpnConfig(address: string): vpnExtension.VpnConfig {
  return {
    addresses: [
      {
        address: { address: address, family: 1 },
        prefixLength: 32
      }
    ],
    routes: [
      {
        interface: '',
        destination: {
          address: { address: '100.64.0.0', family: 1 },
          prefixLength: 10
        },
        gateway: { address: '', family: 1 },
        hasGateway: false,
        isDefaultRoute: false
      }
    ],
    mtu: 1280,
    isIPv4Accepted: true,
    isIPv6Accepted: false,
    isBlocking: true,
    dnsAddresses: [],
    trustedApplications: [],
    blockedApplications: []
  };
}

export default class TailscaleVpnAbility extends VpnExtensionAbility {
  private connection?: vpnExtension.VpnConnection;
  private tunFd: number = -1;
  private statusTimer: number = -1;
  private lastStatus: string = '';
  private lastAuthURL: string = '';
  private lastDiagnostic: string = '';
  private appliedVpnGeneration: number = 0;
  private reconfiguringTun: boolean = false;

  async onCreate(want: Want): Promise<void> {
    hilog.info(DOMAIN, TAG, 'VPN ability created: %{public}s', want.abilityName ?? '');
    this.connection = vpnExtension.createVpnConnection(this.context);

    try {
      const underlayNetId: number = nativeBridge.getDefaultNetId();
      if (underlayNetId < 0) {
        throw new Error('Failed to capture the default underlay network');
      }
      this.tunFd = await this.connection.create(vpnConfig('10.200.0.1'));
      hilog.info(DOMAIN, TAG, 'Probe TUN created with fd %{public}d', this.tunFd);

      // Protect only after the VPN exists, but before loading the Go bridge,
      // so every Tailscale transport socket uses the underlying network.
      await this.connection.protectProcessNet();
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
      this.logTailscaleStatus();
      this.statusTimer = setInterval(() => this.logTailscaleStatus(), 2000);
    } catch (error) {
      const vpnError = error as Error;
      hilog.error(DOMAIN, TAG, 'Failed to create probe TUN: %{public}s', vpnError.message);
      await this.destroyConnection();
    }
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'VPN ability destroyed');
    if (this.statusTimer !== -1) {
      clearInterval(this.statusTimer);
      this.statusTimer = -1;
    }
    nativeBridge.stopTailscale();
    this.destroyConnection();
  }

  private logTailscaleStatus(): void {
    const statusJSON: string = nativeBridge.getTailscaleStatus();
    if (statusJSON === this.lastStatus) {
      return;
    }
    this.lastStatus = statusJSON;
    try {
      const status = JSON.parse(statusJSON) as CoreStatus;
      const tailscaleIPs: Array<string> = status.tailscaleIPs ?? [];
      hilog.info(DOMAIN, TAG, 'Tailscale state %{public}s, IPs %{public}s',
        status.backendState, tailscaleIPs.join(','));
      if (status.diagnostic !== undefined && status.diagnostic.length > 0 &&
        status.diagnostic !== this.lastDiagnostic) {
        this.lastDiagnostic = status.diagnostic;
        hilog.info(DOMAIN, TAG, 'Core diagnostic: %{public}s', status.diagnostic);
      }
      this.reconfigureTunIfNeeded(status);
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
    if (this.reconfiguringTun || status.vpn === undefined ||
      status.vpn.generation <= this.appliedVpnGeneration) {
      return;
    }
    let ipv4Address: string = '';
    for (const prefix of status.vpn.addresses ?? []) {
      if (prefix.indexOf(':') === -1) {
        ipv4Address = prefix.split('/')[0];
        break;
      }
    }
    if (ipv4Address.length === 0) {
      return;
    }
    this.reconfigureTun(ipv4Address, status.vpn.generation);
  }

  private async reconfigureTun(ipv4Address: string, generation: number): Promise<void> {
    if (this.connection === undefined) {
      return;
    }
    this.reconfiguringTun = true;
    try {
      await this.connection.destroy();
      this.connection = vpnExtension.createVpnConnection(this.context);
      this.tunFd = await this.connection.create(vpnConfig(ipv4Address));
      await this.connection.protectProcessNet();
      const replaceError: string = nativeBridge.replaceTailscaleTunFd(this.tunFd);
      if (replaceError.length > 0) {
        throw new Error(replaceError);
      }
      this.appliedVpnGeneration = generation;
      hilog.info(DOMAIN, TAG, 'VPN TUN configured as %{public}s/32, generation %{public}d',
        ipv4Address, generation);
    } catch (error) {
      const vpnError = error as Error;
      hilog.error(DOMAIN, TAG, 'Failed to reconfigure VPN TUN: %{public}s', vpnError.message);
    } finally {
      this.reconfiguringTun = false;
    }
  }

  private async destroyConnection(): Promise<void> {
    if (this.connection === undefined) {
      return;
    }
    try {
      await this.connection.destroy();
    } catch (error) {
      const vpnError = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to destroy VPN connection: %{public}s', JSON.stringify(vpnError));
    } finally {
      this.connection = undefined;
      this.tunFd = -1;
    }
  }
}
