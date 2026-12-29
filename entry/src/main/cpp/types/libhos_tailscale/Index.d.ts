export interface HosTailscaleNative {
  getGoVersion(): string;
  probeTunFd(fd: number): boolean;
  getDefaultNetId(): number;
  startTailscale(fd: number, stateDir: string, authKey: string, underlayNetId: number, hostname: string): string;
  getTailscaleStatus(): string;
  waitTailscaleStatus(afterSequence: number, timeoutMillis: number): Promise<string>;
  replaceTailscaleTunFd(fd: number): string;
  detachTailscaleTunFd(): string;
  updateTailscaleUnderlay(netId: number): string;
  setTailscaleExitNode(stableId: string): string;
  stopTailscale(): void;
}

export const getGoVersion: () => string;
export const probeTunFd: (fd: number) => boolean;
export const getDefaultNetId: () => number;
export const startTailscale: (fd: number, stateDir: string, authKey: string, underlayNetId: number, hostname: string) => string;
export const getTailscaleStatus: () => string;
export const waitTailscaleStatus: (afterSequence: number, timeoutMillis: number) => Promise<string>;
export const replaceTailscaleTunFd: (fd: number) => string;
export const detachTailscaleTunFd: () => string;
export const updateTailscaleUnderlay: (netId: number) => string;
export const setTailscaleExitNode: (stableId: string) => string;
export const stopTailscale: () => void;
