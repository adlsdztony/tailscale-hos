import { common, Want } from '@kit.AbilityKit';
import { BusinessError, commonEventManager, pasteboard } from '@kit.BasicServicesKit';
import { vpnExtension } from '@kit.NetworkKit';

const BUNDLE_NAME = 'com.tailscale.hos';
const VPN_WANT: Want = {
  deviceId: '',
  bundleName: BUNDLE_NAME,
  abilityName: 'TailscaleVpnAbility'
};
const AUTO_STARTUP_SETTINGS_WANT: Want = {
  bundleName: 'com.huawei.hmos.settings',
  abilityName: 'com.huawei.hmos.settings.MainAbility',
  uri: 'pc_app_setup_settings'
};
const AUTH_URL_EVENT = 'com.tailscale.hos.AUTH_URL';
const STATUS_EVENT = 'com.tailscale.hos.STATUS';
const SET_EXIT_NODE_EVENT = 'com.tailscale.hos.SET_EXIT_NODE';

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
  backendState: string;
  tailscaleIPs: Array<string>;
  machines: Array<MachineStatus>;
  exitNodeID?: string;
  acceptRoutes: boolean;
  acceptDNS: boolean;
  error?: string;
}

@Entry
@Component
struct Index {
  @State backendState: string = 'Stopped';
  @State statusText: string = 'VPN is stopped';
  @State tailscaleIPs: Array<string> = [];
  @State machines: Array<MachineStatus> = [];
  @State exitNodeID: string = '';
  @State copyFeedback: string = '';
  private eventSubscriber?: commonEventManager.CommonEventSubscriber;
  private copyFeedbackTimer: number = -1;
  private vpnStartPending: boolean = false;

  aboutToAppear(): void {
    void this.initialize();
  }

  aboutToDisappear(): void {
    if (this.eventSubscriber !== undefined) {
      commonEventManager.unsubscribe(this.eventSubscriber);
      this.eventSubscriber = undefined;
    }
    if (this.copyFeedbackTimer !== -1) {
      clearTimeout(this.copyFeedbackTimer);
      this.copyFeedbackTimer = -1;
    }
  }

  private async initialize(): Promise<void> {
    const subscribed: boolean = await this.subscribeToEvents();
    if (subscribed) {
      await this.startVpn();
    }
  }

  private async subscribeToEvents(): Promise<boolean> {
    try {
      this.eventSubscriber = await commonEventManager.createSubscriber({
        events: [AUTH_URL_EVENT, STATUS_EVENT],
        publisherBundleName: BUNDLE_NAME
      });
      commonEventManager.subscribe(this.eventSubscriber,
        (error: BusinessError, data: commonEventManager.CommonEventData): void => {
          if (error !== undefined && error !== null) {
            this.statusText = 'Unable to receive VPN status';
            return;
          }
          if (data.event === AUTH_URL_EVENT && data.data !== undefined && data.data.length > 0) {
            const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
            context.openLink(data.data).catch(() => {
              this.statusText = 'Unable to open Tailscale login';
            });
          } else if (data.event === STATUS_EVENT && data.data !== undefined) {
            this.applyStatus(data.data);
          }
        });
      return true;
    } catch (error) {
      this.statusText = 'Unable to prepare Tailscale events';
      return false;
    }
  }

  private openAutoStartupSettings(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    context.startAbility(AUTO_STARTUP_SETTINGS_WANT).catch((error: BusinessError): void => {
      const settingsError = error as BusinessError;
      this.statusText = `Startup settings unavailable (${settingsError.code})`;
    });
  }

  private applyStatus(statusJSON: string): void {
    try {
      const status = JSON.parse(statusJSON) as CoreStatus;
      this.backendState = status.backendState;
      this.tailscaleIPs = (status.tailscaleIPs ?? []).slice();
      this.machines = (status.machines ?? []).slice();
      this.exitNodeID = status.exitNodeID ?? '';
      if (status.error !== undefined && status.error.length > 0) {
        this.statusText = status.error;
      } else if (status.backendState === 'Running') {
        this.statusText = 'Connected';
      } else if (status.backendState === 'NeedsLogin') {
        this.statusText = 'Login required';
      } else {
        this.statusText = status.backendState;
      }
    } catch (error) {
      this.statusText = 'Invalid VPN status';
    }
  }

  private async startVpn(): Promise<void> {
    if (this.vpnStartPending || this.backendState !== 'Stopped') {
      return;
    }
    this.vpnStartPending = true;
    this.statusText = 'Waiting for VPN authorization';
    try {
      await vpnExtension.startVpnExtensionAbility(VPN_WANT);
      this.statusText = 'Starting';
    } catch (error) {
      const vpnError = error as BusinessError;
      this.statusText = `VPN start failed (${vpnError.code})`;
    } finally {
      this.vpnStartPending = false;
    }
  }

  private async stopVpn(): Promise<void> {
    try {
      await vpnExtension.stopVpnExtensionAbility(VPN_WANT);
      this.backendState = 'Stopped';
      this.statusText = 'VPN is stopped';
      this.tailscaleIPs = [];
      this.machines = [];
      this.exitNodeID = '';
    } catch (error) {
      const vpnError = error as BusinessError;
      this.statusText = `VPN stop failed (${vpnError.code})`;
    }
  }

  private setExitNode(stableID: string): void {
    this.statusText = stableID.length === 0 ? 'Disabling exit node' : 'Switching exit node';
    commonEventManager.publish(SET_EXIT_NODE_EVENT, {
      bundleName: BUNDLE_NAME,
      data: stableID
    }, (error: BusinessError): void => {
      if (error !== undefined && error !== null) {
        this.statusText = `Exit node change failed (${error.code})`;
      }
    });
  }

  private copyValue(value: string, label: string): void {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, value);
    pasteboard.getSystemPasteboard().setData(data).then((): void => {
      this.showCopyFeedback(`${label} copied`);
    }).catch((): void => {
      this.showCopyFeedback('Copy failed');
    });
  }

  private showCopyFeedback(message: string): void {
    this.copyFeedback = message;
    if (this.copyFeedbackTimer !== -1) {
      clearTimeout(this.copyFeedbackTimer);
    }
    this.copyFeedbackTimer = setTimeout((): void => {
      this.copyFeedback = '';
      this.copyFeedbackTimer = -1;
    }, 2000);
  }

  private isConnected(): boolean {
    return this.backendState === 'Running';
  }

  private exitNodes(): Array<MachineStatus> {
    return this.machines.filter((machine: MachineStatus): boolean => machine.exitNodeOption && !machine.self);
  }

  @Builder
  private exitNodeRow(machine: MachineStatus) {
    Row({ space: 12 }) {
      Radio({ value: machine.id, group: 'exit-node' })
        .checked(this.exitNodeID === machine.id)
        .onChange((checked: boolean): void => {
          if (checked) {
            this.setExitNode(machine.id);
          }
        })
      Column({ space: 3 }) {
        Text(machine.name)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_body'))
        Text(machine.online ? 'Online' : 'Offline')
          .fontSize(12)
          .fontColor(machine.online ? $r('app.color.status_online_text') : $r('app.color.text_tertiary'))
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .height(54)
  }

  @Builder
  private machineRow(machine: MachineStatus) {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Circle()
          .width(9)
          .height(9)
          .fill(machine.online ? $r('app.color.status_online') : $r('app.color.status_offline'))
        Column({ space: 3 }) {
          Row({ space: 8 }) {
            Text(machine.name)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (machine.self) {
              Text('This device')
                .fontSize(11)
                .fontColor($r('app.color.text_secondary'))
            }
          }
          if (machine.dnsName !== undefined && machine.dnsName.length > 0) {
            Text(machine.dnsName)
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Button('Copy name')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontSize(13)
          .height(34)
          .onClick((): void => this.copyValue(machine.name, 'Name'))
      }
      .width('100%')

      ForEach(machine.ips, (ip: string): void => {
        Row({ space: 8 }) {
          Text(ip)
            .fontSize(13)
            .fontFamily('monospace')
            .fontColor($r('app.color.text_body'))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Button('Copy IP')
            .buttonStyle(ButtonStyleMode.TEXTUAL)
            .fontSize(13)
            .height(32)
            .onClick((): void => this.copyValue(ip, 'IP'))
        }
        .width('100%')
        .padding({ left: 19 })
      }, (ip: string): string => `${machine.id}-${ip}`)
    }
    .width('100%')
    .padding({ top: 16, bottom: 16 })
  }

  build() {
    Column() {
      Row({ space: 14 }) {
        Circle()
          .width(11)
          .height(11)
          .fill(this.isConnected() ? $r('app.color.status_online') : $r('app.color.status_offline'))
        Column({ space: 3 }) {
          Text('Tailscale HOS')
            .fontSize(22)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
          Text(this.copyFeedback.length > 0 ? this.copyFeedback : this.statusText)
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        if (this.backendState === 'Stopped') {
          Button('Connect')
            .height(40)
            .onClick((): void => {
              this.startVpn();
            })
        } else {
          Button('Disconnect')
            .buttonStyle(ButtonStyleMode.TEXTUAL)
            .height(40)
            .onClick((): void => {
              this.stopVpn();
            })
        }
      }
      .width('100%')
      .padding({ left: 28, right: 28, top: 18, bottom: 18 })
      .backgroundColor($r('app.color.surface'))

      Divider().color($r('app.color.divider'))

      Scroll() {
        Column({ space: 28 }) {
          Row({ space: 16 }) {
            Column({ space: 3 }) {
              Text('Launch at startup')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
              Text('Open system application startup management')
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(20)
              .fontColor([$r('app.color.text_secondary')])
          }
          .width('100%')
          .height(72)
          .padding({ left: 22, right: 22 })
          .backgroundColor($r('app.color.surface'))
          .onClick((): void => {
            this.openAutoStartupSettings();
          })

          if (this.isConnected()) {
            Column() {
              Text('Exit node')
                .fontSize(18)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
                .width('100%')
                .margin({ bottom: 8 })

              Row({ space: 12 }) {
                Radio({ value: '', group: 'exit-node' })
                  .checked(this.exitNodeID.length === 0)
                  .onChange((checked: boolean): void => {
                    if (checked) {
                      this.setExitNode('');
                    }
                  })
                Text('None')
                  .fontSize(15)
                  .fontColor($r('app.color.text_body'))
              }
              .width('100%')
              .height(52)

              ForEach(this.exitNodes(), (machine: MachineStatus): void => {
                Divider().color($r('app.color.divider_subtle'))
                this.exitNodeRow(machine)
              }, (machine: MachineStatus): string => machine.id)
            }
            .width('100%')
            .padding({ left: 22, right: 22, top: 20, bottom: 12 })
            .backgroundColor($r('app.color.surface'))

            Column() {
              Row() {
                Text('Machines')
                  .fontSize(18)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
                  .layoutWeight(1)
                Text(`${this.machines.length}`)
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
              }
              .width('100%')
              .margin({ bottom: 4 })

              ForEach(this.machines, (machine: MachineStatus): void => {
                this.machineRow(machine)
                Divider().color($r('app.color.divider_subtle'))
              }, (machine: MachineStatus): string => machine.id)
            }
            .width('100%')
            .padding({ left: 22, right: 22, top: 20 })
            .backgroundColor($r('app.color.surface'))
          } else {
            Column({ space: 10 }) {
              Text('Not connected')
                .fontSize(18)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_body'))
              Text('Connect to view machines and routing options.')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')
            .padding(36)
            .backgroundColor($r('app.color.surface'))
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: 980 })
        .padding({ left: 24, right: 24, top: 24, bottom: 32 })
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
  }
}
