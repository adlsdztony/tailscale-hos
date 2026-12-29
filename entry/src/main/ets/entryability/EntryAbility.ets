import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';

const DOMAIN = 0x0000;
const TAG = 'TailscaleTray';
const DESKTOP = deviceInfo.deviceType === '2in1';

export default class EntryAbility extends UIAbility {
  private windowStage?: window.WindowStage;
  private trayRegistered: boolean = false;
  private launchedFromAutoStartup: boolean = false;

  private readonly handleStatusBarIconClick = (): void => {
    void this.showMainWindow();
  };

  private readonly handleWindowStageClose = (): boolean => {
    if (!this.trayRegistered) {
      return false;
    }
    void this.hideMainWindow();
    return true;
  };

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.launchedFromAutoStartup =
      launchParam.launchReason === AbilityConstant.LaunchReason.AUTO_STARTUP;
    hilog.info(DOMAIN, TAG, 'Ability onCreate, auto startup: %{public}s',
      this.launchedFromAutoStartup.toString());
  }

  onDestroy(): void {
    if (this.trayRegistered) {
      if (canIUse('SystemCapability.PCService.StatusBarManager')) {
        statusBarManager.off('statusBarIconClick', this.handleStatusBarIconClick);
      }
    }
    this.unregisterWindowStageClose();
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageCreate');
    if (DESKTOP) {
      this.windowStage = windowStage;
      try {
        windowStage.on('windowStageClose', this.handleWindowStageClose);
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'Failed to listen for window close: %{public}s', JSON.stringify(err));
      }
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'Succeeded in loading the content.');
      void this.completeWindowSetup();
    });

    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
  }

  private async completeWindowSetup(): Promise<void> {
    if (!DESKTOP) {
      return;
    }
    await this.registerStatusBar();
    if (this.launchedFromAutoStartup && this.trayRegistered) {
      await this.hideMainWindow();
    }
  }

  onWindowStageDestroy(): void {
    this.unregisterWindowStageClose();
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onForeground');
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onBackground');
  }

  private async registerStatusBar(): Promise<void> {
    if (canIUse('SystemCapability.PCService.StatusBarManager')) {
      try {
        const supported = await statusBarManager.isStatusBarCapabilitySupported(this.context);
        if (!supported) {
          hilog.warn(DOMAIN, TAG, '%{public}s', 'Status bar capability is not available');
          return;
        }

        const resourceMgr = this.context.resourceManager;
        const whiteData = resourceMgr.getRawFileContentSync('tailscale_tray_white.svg');
        const blackData = resourceMgr.getRawFileContentSync('tailscale_tray_black.svg');
        const whiteSource = image.createImageSource(whiteData.buffer);
        const blackSource = image.createImageSource(blackData.buffer);
        const whitePixelMap = await whiteSource.createPixelMap();
        const blackPixelMap = await blackSource.createPixelMap();

        const item: statusBarManager.StatusBarItem = {
          icons: {
            white: whitePixelMap,
            black: blackPixelMap
          },
          quickOperation: {
            abilityName: '',
            title: 'Tailscale HOS',
            height: 1
          },
          hoverTips: 'Tailscale HOS'
        };

        statusBarManager.on('statusBarIconClick', this.handleStatusBarIconClick);
        statusBarManager.addToStatusBar(this.context, item);
        this.trayRegistered = true;
        hilog.info(DOMAIN, TAG, '%{public}s', 'Status bar icon registered');
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'Failed to register status bar icon: %{public}s', JSON.stringify(err));
      }
    }
  }

  private async hideMainWindow(): Promise<void> {
    try {
      await this.context.hideAbility();
      hilog.info(DOMAIN, TAG, '%{public}s', 'Main window hidden; service remains active');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to hide main window: %{public}s', JSON.stringify(err));
    }
  }

  private async showMainWindow(): Promise<void> {
    try {
      await this.context.showAbility();
      hilog.info(DOMAIN, TAG, '%{public}s', 'Main window restored from status bar');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to restore main window: %{public}s', JSON.stringify(err));
    }
  }

  private unregisterWindowStageClose(): void {
    if (!this.windowStage) {
      return;
    }
    try {
      this.windowStage.off('windowStageClose', this.handleWindowStageClose);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to stop listening for window close: %{public}s', JSON.stringify(err));
    }
    this.windowStage = undefined;
  }
}
