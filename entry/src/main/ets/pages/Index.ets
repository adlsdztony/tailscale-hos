import { BusinessError, commonEventManager } from '@kit.BasicServicesKit';
import { common, Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';

const VPN_WANT: Want = {
  deviceId: '',
  bundleName: 'com.tailscale.hos',
  abilityName: 'TailscaleVpnAbility'
};
const AUTH_URL_EVENT = 'com.tailscale.hos.AUTH_URL';

@Entry
@Component
struct Index {
  @State status: string = 'VPN is stopped';
  private authSubscriber?: commonEventManager.CommonEventSubscriber;

  aboutToAppear(): void {
    this.subscribeToAuthURL();
  }

  aboutToDisappear(): void {
    if (this.authSubscriber !== undefined) {
      commonEventManager.unsubscribe(this.authSubscriber);
      this.authSubscriber = undefined;
    }
  }

  private async subscribeToAuthURL(): Promise<void> {
    try {
      this.authSubscriber = await commonEventManager.createSubscriber({
        events: [AUTH_URL_EVENT],
        publisherBundleName: 'com.tailscale.hos'
      });
      commonEventManager.subscribe(this.authSubscriber,
        (error: BusinessError, data: commonEventManager.CommonEventData): void => {
          if ((error !== undefined && error !== null) || data.data === undefined || data.data.length === 0) {
            this.status = 'Unable to open Tailscale login';
            return;
          }
          const context = getContext(this) as common.UIAbilityContext;
          context.openLink(data.data).catch(() => {
            this.status = 'Unable to open Tailscale login';
          });
        });
    } catch (error) {
      this.status = 'Unable to prepare Tailscale login';
    }
  }

  private async startVpn(): Promise<void> {
    this.status = 'Waiting for VPN authorization';
    try {
      const want: Want = {
        deviceId: VPN_WANT.deviceId,
        bundleName: VPN_WANT.bundleName,
        abilityName: VPN_WANT.abilityName
      };
      await vpnExtension.startVpnExtensionAbility(want);
      this.status = 'VPN extension started';
    } catch (error) {
      const vpnError = error as BusinessError;
      this.status = `VPN start failed (${vpnError.code})`;
    }
  }

  private async stopVpn(): Promise<void> {
    try {
      await vpnExtension.stopVpnExtensionAbility(VPN_WANT);
      this.status = 'VPN is stopped';
    } catch (error) {
      const vpnError = error as BusinessError;
      this.status = `VPN stop failed (${vpnError.code})`;
    }
  }

  build() {
    Column({ space: 20 }) {
      Text('Tailscale')
        .fontSize(28)
        .fontWeight(FontWeight.Medium)

      Text(this.status)
        .fontSize(16)

      Row({ space: 12 }) {
        Button('Start VPN')
          .onClick(() => this.startVpn())

        Button('Stop')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .onClick(() => this.stopVpn())
      }
    }
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding(32)
    .height('100%')
    .width('100%')
  }
}
