import { common, Want } from '@kit.AbilityKit';
import { LengthMetrics } from '@kit.ArkUI';
import { BusinessError, commonEventManager, deviceInfo, pasteboard } from '@kit.BasicServicesKit';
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
const REQUEST_STATUS_EVENT = 'com.tailscale.hos.REQUEST_STATUS';
const PHONE = deviceInfo.deviceType === 'phone';
// The native CARD group adds 12 vp outside and 4 vp inside each side.
const PHONE_GUTTER = 28;
const CARD_INSET = 16;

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
  @State vpnStartPending: boolean = false;
  @State vpnStopPending: boolean = false;
  @State pickingExit: boolean = false;
  @State selectedMachineID: string = '';
  @State showingMachine: boolean = false;
  @State searchText: string = '';
  private activePage: boolean = false;
  private resumeTimer: number = -1;
  private vpnObserver?: vpnExtension.VpnObserver;
  private denied: boolean = false;
  private authURL: string = '';
  private readonly onAuthorization = (granted: boolean): void => {
    if (!granted && this.activePage && !this.isConnected()) {
      this.denied = true;
      this.backendState = 'Stopped';
      this.statusText = '未授权 VPN，打开开关可重新申请';
    }
  };

  aboutToAppear(): void {
    this.activePage = true;
    if (PHONE) {
      try {
        this.vpnObserver = vpnExtension.createVpnObserver();
        this.vpnObserver.onAuthorizationResult(this.onAuthorization);
      } catch {
        this.vpnObserver = undefined;
      }
    }
    void this.initialize();
  }

  aboutToDisappear(): void {
    this.authURL = '';
    this.activePage = false;
    if (this.vpnObserver !== undefined) {
      this.vpnObserver.offAuthorizationResult(this.onAuthorization);
      this.vpnObserver = undefined;
    }
    this.cancelResumeTimer();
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
    if (!subscribed || !this.activePage) {
      return;
    }
    if (PHONE) {
      // The extension can outlive the phone UI. Give it one chance to
      // replay its current status before requesting another VPN start.
      this.resumeTimer = setTimeout((): void => {
        this.resumeTimer = -1;
        if (this.activePage) {
          void this.startVpn();
        }
      }, 400);
      this.requestStatus();
    } else {
      await this.startVpn();
    }
  }

  private cancelResumeTimer(): void {
    if (this.resumeTimer !== -1) {
      clearTimeout(this.resumeTimer);
      this.resumeTimer = -1;
    }
  }

  onPageShow(): void {
    if (PHONE && this.eventSubscriber !== undefined) {
      this.requestStatus();
    }
  }

  private requestStatus(): void {
    commonEventManager.publish(REQUEST_STATUS_EVENT, { bundleName: BUNDLE_NAME },
      (_error: BusinessError): void => {});
  }

  private async subscribeToEvents(): Promise<boolean> {
    try {
      this.eventSubscriber = await commonEventManager.createSubscriber({
        events: [AUTH_URL_EVENT, STATUS_EVENT],
        publisherBundleName: BUNDLE_NAME
      });
      if (!this.activePage) {
        commonEventManager.unsubscribe(this.eventSubscriber);
        this.eventSubscriber = undefined;
        return false;
      }
      commonEventManager.subscribe(this.eventSubscriber,
        (error: BusinessError, data: commonEventManager.CommonEventData): void => {
          if (!this.activePage || this.vpnStopPending) {
            return;
          }
          if (error !== undefined && error !== null) {
            this.statusText = 'Unable to receive VPN status';
            return;
          }
          if (data.event === AUTH_URL_EVENT && data.data !== undefined && data.data.length > 0) {
            this.authURL = data.data;
            this.openLogin();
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

  private openLogin(): void {
    if (!this.authURL) {
      commonEventManager.publish(REQUEST_STATUS_EVENT, { bundleName: BUNDLE_NAME, data: 'login' },
        (_error: BusinessError): void => {});
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    context.openLink(this.authURL).catch(() => {
      this.statusText = PHONE ? '登录页打开失败，请重试' : 'Unable to open Tailscale login';
    });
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
      this.cancelResumeTimer();
      this.backendState = status.backendState;
      if (this.isConnected() || this.backendState === 'Stopped') {
        this.authURL = '';
      }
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
    if (this.vpnStartPending || this.vpnStopPending || this.backendState !== 'Stopped') {
      return;
    }
    this.vpnStartPending = true;
    this.denied = false;
    this.statusText = 'Waiting for VPN authorization';
    try {
      await vpnExtension.startVpnExtensionAbility(VPN_WANT);
      if (this.backendState === 'Stopped' && !this.denied) {
        this.backendState = 'Starting';
        this.statusText = 'Starting';
      }
      if (PHONE) {
        this.requestStatus();
      }
    } catch (error) {
      const vpnError = error as BusinessError;
      this.statusText = PHONE ? `VPN 启动失败（${vpnError.code}）` : `VPN start failed (${vpnError.code})`;
    } finally {
      this.vpnStartPending = false;
    }
  }

  private async stopVpn(): Promise<void> {
    if (this.vpnStopPending || this.vpnStartPending) {
      return;
    }
    this.cancelResumeTimer();
    this.vpnStopPending = true;
    try {
      await vpnExtension.stopVpnExtensionAbility(VPN_WANT);
      this.backendState = 'Stopped';
      this.statusText = 'VPN is stopped';
      this.tailscaleIPs = [];
      this.machines = [];
      this.exitNodeID = '';
      this.authURL = '';
      this.pickingExit = false;
      this.showingMachine = false;
      this.searchText = '';
    } catch (error) {
      const vpnError = error as BusinessError;
      this.statusText = PHONE ? `VPN 断开失败（${vpnError.code}）` : `VPN stop failed (${vpnError.code})`;
    } finally {
      this.vpnStopPending = false;
    }
  }

  private setExitNode(stableID: string): void {
    this.statusText = PHONE ? '正在切换出口节点' :
      (stableID.length === 0 ? 'Disabling exit node' : 'Switching exit node');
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
      this.showCopyFeedback(PHONE ? `已复制${label}` : `${label} copied`);
    }).catch((): void => {
      this.showCopyFeedback(PHONE ? '复制失败' : 'Copy failed');
    });
  }

  private showCopyFeedback(message: string): void {
    if (PHONE) {
      try {
        this.getUIContext().getPromptAction().showToast({ message: message });
      } catch {
        // The activity may have closed before the pasteboard completed.
      }
      return;
    }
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

  @Builder
  private desktopContent() {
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

  private phoneStatus(): string {
    if (this.vpnStopPending) {
      return '正在断开';
    }
    if (this.vpnStartPending && !this.isConnected()) {
      return '等待 VPN 授权';
    }
    if (this.statusText === 'Connected') {
      return '已连接';
    }
    if (this.statusText === 'VPN is stopped') {
      return '未连接';
    }
    if (this.statusText === 'Starting' || this.statusText === 'NoState') {
      return '正在连接';
    }
    if (this.statusText === 'NeedsMachineAuth') {
      return '等待管理员批准设备';
    }
    if (this.statusText === 'Login required') {
      return '请在浏览器中登录';
    }
    return this.statusText;
  }

  private exitLabel(): string {
    if (!this.exitNodeID) {
      return '不使用';
    }
    const selected = this.machines.find((item: MachineStatus): boolean => item.id === this.exitNodeID);
    return selected?.name ?? '已选择';
  }

  private filteredMachines(): Array<MachineStatus> {
    const query = this.searchText.trim().toLowerCase();
    if (query.length === 0) {
      return this.machines;
    }
    return this.machines.filter((device: MachineStatus): boolean =>
      device.name.toLowerCase().includes(query) || (device.dnsName ?? '').toLowerCase().includes(query) ||
      device.ips.some((ip: string): boolean => ip.toLowerCase().includes(query)));
  }

  @Builder
  private phoneExitOption(id: string, label: string, online: boolean) {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(label)
          .fontSize($r('sys.float.Body_L'))
          .fontColor($r('sys.color.font_primary'))
        if (!online) {
          Text('离线').fontSize($r('sys.float.Body_M')).fontColor($r('sys.color.font_secondary'))
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Radio({ value: id, group: 'phone-exit' })
        .checked(this.exitNodeID === id)
        .accessibilityText(label)
        .onChange((checked: boolean): void => {
          if (checked) {
            this.choosePhoneExit(id);
          }
        })
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .onClick((): void => this.choosePhoneExit(id))
  }

  private choosePhoneExit(id: string): void {
    if (!this.pickingExit) {
      return;
    }
    this.pickingExit = false;
    if (id !== this.exitNodeID) {
      this.setExitNode(id);
    }
  }

  @Builder
  private phoneExitSheet() {
    List() {
      ListItem() {
        this.phoneExitOption('', '不使用出口节点', true)
      }
      ForEach(this.exitNodes(), (device: MachineStatus): void => {
        ListItem() {
          this.phoneExitOption(device.id, device.name, device.online)
        }
      }, (device: MachineStatus): string => JSON.stringify([device.id, device.name, device.online]))
    }
    .width('100%')
    .padding({ left: 24, right: 24, bottom: 24 })
    .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider') })
  }

  @Builder
  private phoneCopyRow(label: string, value: string) {
    Row({ space: 12 }) {
      Column({ space: 5 }) {
        Text(label).fontSize($r('sys.float.Body_M')).fontColor($r('sys.color.font_secondary'))
        Text(value).fontSize($r('sys.float.Body_L')).fontColor($r('sys.color.font_primary'))
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      SymbolGlyph($r('sys.symbol.rectangle_on_rectangle'))
        .fontSize(20)
        .fontColor([$r('sys.color.icon_emphasize')])
    }
    .width('100%')
    .padding({ top: 16, bottom: 16 })
    .accessibilityGroup(true)
    .accessibilityText(`复制${label} ${value}`)
    .onClick((): void => this.copyValue(value, label))
  }

  @Builder
  private phoneMachineSheet() {
    Scroll() {
      Column() {
        ForEach(this.machines.filter((item: MachineStatus): boolean => item.id === this.selectedMachineID),
          (device: MachineStatus): void => {
            this.phoneCopyRow('设备名称', device.name)
            if (device.dnsName) {
              this.phoneCopyRow('完整域名', device.dnsName)
            }
            ForEach(device.ips, (ip: string): void => {
              this.phoneCopyRow(ip.includes(':') ? 'IPv6' : 'IPv4', ip)
            }, (ip: string): string => ip)
          }, (device: MachineStatus): string => JSON.stringify([device.name, device.dnsName, device.ips]))
      }
      .width('100%')
      .padding({ left: 24, right: 24, bottom: 24 })
    }
  }

  @Builder
  private phoneMachineRow(device: MachineStatus) {
    Row({ space: 12 }) {
      Circle()
        .width(9)
        .height(9)
        .fill(device.online ? $r('app.color.status_online') : $r('sys.color.icon_fourth'))
      Column({ space: 4 }) {
        Text(device.name)
          .fontSize($r('sys.float.Body_L'))
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(device.ips[0] ?? device.os)
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text(device.self ? '本机' : (device.online ? '在线' : '离线'))
        .fontSize($r('sys.float.Body_M'))
        .fontColor($r('sys.color.font_secondary'))
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('sys.color.icon_tertiary')])
    }
    .width('100%')
    .padding({ left: CARD_INSET, right: CARD_INSET, top: 17, bottom: 17 })
    .onClick((): void => {
      this.selectedMachineID = device.id;
      this.showingMachine = true;
    })
  }

  @Builder
  private phoneContent() {
    Navigation() {
      List({ space: 16 }) {
        ListItemGroup({ style: ListItemGroupStyle.CARD }) {
          ListItem() {
            Row({ space: 12 }) {
              Column({ space: 5 }) {
                Text(this.phoneStatus()).fontSize($r('sys.float.Title_S')).fontColor($r('sys.color.font_primary'))
                if (this.tailscaleIPs.length > 0) {
                  Text(this.tailscaleIPs[0]).fontSize($r('sys.float.Body_M')).fontColor($r('sys.color.font_secondary'))
                    .onClick((): void => this.copyValue(this.tailscaleIPs[0], 'IP'))
                }
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.backendState !== 'Stopped' || this.vpnStartPending })
                .enabled(!this.vpnStartPending && !this.vpnStopPending)
                .accessibilityText('Tailscale VPN')
                .onChange((on: boolean): void => {
                  if (on) {
                    void this.startVpn();
                  } else {
                    void this.stopVpn();
                  }
                })
            }
            .width('100%')
            .padding({ left: CARD_INSET, right: CARD_INSET, top: 22, bottom: 22 })
          }
          if (this.backendState === 'NeedsLogin') {
            ListItem() {
              Row() {
                Button('打开网页登录').width('100%')
                  .onClick((): void => this.openLogin())
              }
              .width('100%')
              .padding({ left: CARD_INSET, right: CARD_INSET, top: 14, bottom: 18 })
            }
          }
          if (this.isConnected()) {
            ListItem() {
              Row({ space: 8 }) {
                Text('出口节点').fontSize($r('sys.float.Body_L')).fontColor($r('sys.color.font_primary'))
                Text(this.exitLabel()).fontSize($r('sys.float.Body_M')).fontColor($r('sys.color.font_secondary'))
                  .layoutWeight(1).textAlign(TextAlign.End).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('sys.color.icon_tertiary')])
              }
              .width('100%')
              .padding({ left: CARD_INSET, right: CARD_INSET, top: 12, bottom: 12 })
              .constraintSize({ minHeight: 60 })
              .onClick((): void => { this.pickingExit = true; })
            }
          }
        }
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'),
          startMargin: CARD_INSET, endMargin: CARD_INSET })

        if (this.isConnected()) {
          ListItem() {
            Row() {
              Search({ value: this.searchText, placeholder: '搜索设备名称或 IP 地址' })
                .onChange((value: string): void => { this.searchText = value; })
            }
            .width('100%')
            .padding({ left: 12, right: 12 })
          }
          ListItemGroup({ style: ListItemGroupStyle.CARD }) {
            ForEach(this.filteredMachines(), (device: MachineStatus): void => {
              ListItem() {
                this.phoneMachineRow(device)
              }
            }, (device: MachineStatus): string =>
              JSON.stringify([device.id, device.name, device.ips[0], device.online, device.self]))
            if (this.filteredMachines().length === 0) {
              ListItem() {
                Text('没有匹配的设备').fontColor($r('sys.color.font_secondary')).padding(20)
              }
            }
          }
          .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'),
            startMargin: CARD_INSET + 21, endMargin: CARD_INSET })
        }
      }
      .padding({ left: PHONE_GUTTER - 12, right: PHONE_GUTTER - 12 })
      .contentStartOffset(12)
      // Scroll behind the gesture indicator, but keep the final row tappable.
      .contentEndOffset(48)
      .width('100%')
      .height(LayoutPolicy.matchParent)
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.BOTTOM])
      .bindSheet($$this.pickingExit, this.phoneExitSheet(), {
        title: { title: '出口节点' }, height: SheetSize.MEDIUM, showClose: true
      })
    }
    .bindSheet($$this.showingMachine, this.phoneMachineSheet(), {
      title: { title: '设备详情' }, height: SheetSize.FIT_CONTENT, showClose: true
    })
    .title('Tailscale HOS', {
      paddingStart: LengthMetrics.vp(PHONE_GUTTER), paddingEnd: LengthMetrics.vp(PHONE_GUTTER)
    })
    .mode(NavigationMode.Stack)
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
    .height(LayoutPolicy.matchParent)
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.BOTTOM])
    .backgroundColor($r('sys.color.background_secondary'))
  }

  build() {
    if (PHONE) {
      this.phoneContent()
    } else {
      this.desktopContent()
    }
  }
}
