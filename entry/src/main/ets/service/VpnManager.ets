import { common, Want, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { vpnExtension } from '@kit.NetworkKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import tizlinkNative from 'libtizlink_native.so';
import { AppSettings, ProxyNode, RoutingMode, TrafficStats, VpnState } from '../model/Models';
import { StorageService } from './StorageService';
import { MihomoConfigBuilder } from './MihomoConfigBuilder';
import { MihomoControllerService } from './MihomoControllerService';
import { APP_BUNDLE_NAME, VPN_CONTROL_EVENT, VPN_STATUS_EVENT } from '../vpn/TizLinkVpnExtensionAbility';

const DOMAIN: number = 0x3200;
const TAG: string = 'VpnManager';

export type VpnUpdateListener = (state: VpnState, traffic: TrafficStats, errorMsg: string) => void;

export class VpnManager {
  private static instance: VpnManager | null = null;
  private abilityContext: common.UIAbilityContext | null = null;
  private subscriber: commonEventManager.CommonEventSubscriber | null = null;
  private listeners: Set<VpnUpdateListener> = new Set<VpnUpdateListener>();
  private currentState: VpnState = 'disconnected';
  private currentTraffic: TrafficStats = { up: 0, down: 0, upTotal: 0, downTotal: 0 };
  private connectedAtMs: number = 0;
  private bgTaskActive: boolean = false;
  private bgTaskStarting: boolean = false;
  private bgTaskCallbacksRegistered: boolean = false;

  static getInstance(): VpnManager {
    if (!VpnManager.instance) {
      VpnManager.instance = new VpnManager();
    }
    return VpnManager.instance;
  }

  async init(context?: common.UIAbilityContext): Promise<void> {
    if (context) {
      this.abilityContext = context;
    }
    this.registerBackgroundTaskCallbacks();
    await this.subscribeEvents();
    await this.syncRuntimeState();
  }

  private registerBackgroundTaskCallbacks(): void {
    if (this.bgTaskCallbacksRegistered) {
      return;
    }
    this.bgTaskCallbacksRegistered = true;
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
        hilog.warn(DOMAIN, TAG, 'Continuous task cancelled by system: id=%{public}d, reason=%{public}d', info.id, info.reason);
        this.bgTaskActive = false;
      });
    } catch (_e) {
      // API < 15 does not support continuousTaskCancel listener
    }
    try {
      backgroundTaskManager.on('continuousTaskSuspend', (info: backgroundTaskManager.ContinuousTaskSuspendInfo) => {
        hilog.warn(DOMAIN, TAG, 'Continuous task suspended: id=%{public}d, reason=%{public}d', info.continuousTaskId, info.suspendReason);
      });
      backgroundTaskManager.on('continuousTaskActive', (info: backgroundTaskManager.ContinuousTaskActiveInfo) => {
        hilog.info(DOMAIN, TAG, 'Continuous task active: id=%{public}d', info.id);
      });
    } catch (_e) {
      // API < 20 does not support suspend/active listeners
    }
  }

  private async startContinuousTask(): Promise<void> {
    if (!this.abilityContext || this.bgTaskActive || this.bgTaskStarting) {
      return;
    }
    this.bgTaskStarting = true;
    try {
      const wantAgentInfo: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: APP_BUNDLE_NAME,
            abilityName: 'EntryAbility'
          }
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent: WantAgent = await wantAgent.getWantAgent(wantAgentInfo);
      await backgroundTaskManager.startBackgroundRunning(
        this.abilityContext,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER,
        agent
      );
      this.bgTaskActive = true;
      hilog.info(DOMAIN, TAG, 'Continuous background task (DATA_TRANSFER) started');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'startBackgroundRunning failed: %{public}s', JSON.stringify(err));
    } finally {
      this.bgTaskStarting = false;
    }
  }

  private async stopContinuousTask(): Promise<void> {
    if (!this.abilityContext || !this.bgTaskActive) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.abilityContext);
      hilog.info(DOMAIN, TAG, 'Continuous background task stopped');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning failed: %{public}s', JSON.stringify(err));
    } finally {
      this.bgTaskActive = false;
    }
  }

  private publishControlEvent(action: string): void {
    const params: Record<string, Object> = {
      'action': action
    };
    const options: commonEventManager.CommonEventPublishData = {
      parameters: params
    };
    commonEventManager.publish(VPN_CONTROL_EVENT, options, () => {});
  }

  private async syncRuntimeState(): Promise<void> {
    const storage: StorageService = StorageService.getInstance();
    const savedState: string = await storage.getVpnRuntimeState();
    const settings: AppSettings = await storage.loadSettings();
    const controllerAlive: boolean = await MihomoControllerService.getInstance().isControllerAlive(settings.controllerPort);

    if (controllerAlive || tizlinkNative.isRunning()) {
      if (this.connectedAtMs <= 0) {
        this.connectedAtMs = Date.now();
      }
      this.notifyListeners('connected', this.currentTraffic, '');
      void this.startContinuousTask();
      this.publishControlEvent('ping');
    } else if (savedState === 'connected' || this.currentState === 'connected') {
      this.connectedAtMs = 0;
      await storage.setVpnRuntimeState('disconnected');
      this.notifyListeners('disconnected', { up: 0, down: 0, upTotal: 0, downTotal: 0 }, '');
      void this.stopContinuousTask();
    } else {
      this.currentState = 'disconnected';
    }
  }

  onAppForeground(): void {
    hilog.info(DOMAIN, TAG, 'App entered foreground, syncing VPN status');
    this.publishControlEvent('uiForeground');
    void this.syncRuntimeState();
  }

  onAppBackground(): void {
    hilog.info(DOMAIN, TAG, 'App entered background, pausing 1s VPN UI traffic broadcast');
    this.publishControlEvent('uiBackground');
    if (this.currentState === 'connected' || this.currentState === 'connecting') {
      void this.startContinuousTask();
    }
  }

  addListener(listener: VpnUpdateListener): void {
    this.listeners.add(listener);
    listener(this.currentState, this.currentTraffic, '');
  }

  removeListener(listener: VpnUpdateListener): void {
    this.listeners.delete(listener);
  }

  getState(): VpnState {
    return this.currentState;
  }

  getConnectedAtMs(): number {
    return this.connectedAtMs;
  }

  getCoreVersion(): string {
    try {
      return tizlinkNative.getVersion();
    } catch (_e) {
      return 'mihomo (harmonyos)';
    }
  }

  isCoreAvailable(): boolean {
    try {
      return tizlinkNative.isCoreAvailable();
    } catch (_e) {
      return false;
    }
  }

  getNativeLogs(): string {
    try {
      return tizlinkNative.getLogs();
    } catch (_e) {
      return '';
    }
  }

  clearNativeLogs(): void {
    try {
      tizlinkNative.clearLogs();
    } catch (_e) {
      // ignore
    }
  }

  private delay(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  async connect(
    nodes: ProxyNode[],
    selectedNodeId: string,
    settings: AppSettings
  ): Promise<string> {
    if (nodes.length === 0) {
      return '暂无可用节点，请先刷新订阅或导入节点';
    }

    const wasConnected: boolean = this.currentState === 'connected';
    this.notifyListeners('connecting', { up: 0, down: 0, upTotal: 0, downTotal: 0 }, '');

    const configYaml: string = MihomoConfigBuilder.buildConfigYaml(nodes, selectedNodeId, settings);
    await StorageService.getInstance().saveLastConfigYaml(configYaml);

    if (wasConnected) {
      try {
        await vpnExtension.stopVpnExtensionAbility({
          bundleName: APP_BUNDLE_NAME,
          abilityName: 'TizLinkVpnExtensionAbility'
        });
        await this.delay(250);
      } catch (_e) {
        // ignore stop error before restart
      }
    }

    await this.startContinuousTask();

    const want: Want = {
      bundleName: APP_BUNDLE_NAME,
      abilityName: 'TizLinkVpnExtensionAbility',
      parameters: {
        'configYaml': configYaml
      }
    };

    try {
      await vpnExtension.startVpnExtensionAbility(want);
      hilog.info(DOMAIN, TAG, 'startVpnExtensionAbility invoked');
      return '';
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.error(DOMAIN, TAG, 'startVpnExtensionAbility failed: %{public}s', msg);
      await this.stopContinuousTask();
      this.notifyListeners('disconnected', { up: 0, down: 0, upTotal: 0, downTotal: 0 }, msg);
      return `启动 VPN 失败: ${msg}`;
    }
  }

  async disconnect(): Promise<void> {
    this.notifyListeners('disconnecting', this.currentTraffic, '');
    const want: Want = {
      bundleName: APP_BUNDLE_NAME,
      abilityName: 'TizLinkVpnExtensionAbility'
    };
    try {
      await vpnExtension.stopVpnExtensionAbility(want);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'stopVpnExtensionAbility error: %{public}s', JSON.stringify(err));
    }
    try {
      tizlinkNative.stop();
    } catch (_e) {
      // ignore
    }
    await this.stopContinuousTask();
    this.connectedAtMs = 0;
    await StorageService.getInstance().setVpnRuntimeState('disconnected');
    this.notifyListeners('disconnected', { up: 0, down: 0, upTotal: 0, downTotal: 0 }, '');
  }

  async hotSwitchNode(nodeName: string, controllerPort: number): Promise<boolean> {
    if (this.currentState !== 'connected') {
      return false;
    }
    return await MihomoControllerService.getInstance().hotSwitchNode(controllerPort, nodeName);
  }

  async switchRoutingMode(mode: RoutingMode, controllerPort: number): Promise<boolean> {
    if (this.currentState !== 'connected') {
      return false;
    }
    return await MihomoControllerService.getInstance().switchMode(controllerPort, mode);
  }

  private async subscribeEvents(): Promise<void> {
    if (this.subscriber) {
      return;
    }
    try {
      const subInfo: commonEventManager.CommonEventSubscribeInfo = {
        events: [VPN_STATUS_EVENT]
      };
      this.subscriber = await commonEventManager.createSubscriber(subInfo);
      commonEventManager.subscribe(this.subscriber, (err, data) => {
        if (err || !data || !data.parameters) {
          return;
        }
        const params = data.parameters as Record<string, Object>;
        const stateStr: string = String(params['state'] ?? 'disconnected');
        const errMsg: string = String(params['error'] ?? '');
        const state: VpnState =
          stateStr === 'connected' || stateStr === 'connecting' || stateStr === 'disconnecting'
            ? (stateStr as VpnState)
            : 'disconnected';
        const connectedAtVal: number = Number(params['connectedAt'] ?? 0) || 0;
        if (state === 'connected') {
          if (connectedAtVal > 0) {
            this.connectedAtMs = connectedAtVal;
          } else if (this.connectedAtMs <= 0) {
            this.connectedAtMs = Date.now();
          }
          void this.startContinuousTask();
        } else if (state === 'disconnected') {
          this.connectedAtMs = 0;
          void this.stopContinuousTask();
        }
        const traffic: TrafficStats = {
          up: Number(params['up'] ?? 0) || 0,
          down: Number(params['down'] ?? 0) || 0,
          upTotal: Number(params['upTotal'] ?? 0) || 0,
          downTotal: Number(params['downTotal'] ?? 0) || 0
        };
        this.notifyListeners(state, traffic, errMsg);
      });
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'subscribeEvents failed: %{public}s', JSON.stringify(err));
    }
  }

  private notifyListeners(state: VpnState, traffic: TrafficStats, errorMsg: string): void {
    this.currentState = state;
    this.currentTraffic = traffic;
    this.listeners.forEach((listener: VpnUpdateListener) => {
      listener(state, traffic, errorMsg);
    });
  }
}
