/*
 * The ArkTS view of the native library.
 *
 * The native module is libswshell.so (entry/src/main/cpp).  It speaks the HDC
 * wire protocol to the device's own hdcd daemon; everything above it in the
 * app is ordinary ArkTS.
 */
import swshell from 'libswshell.so';

export interface ShellExecResult {
  ok: boolean;
  output: string;
  error: string;
  exitCode: number;
}

export type ShellConnectReason =
  'ok' |
  'not_running' |
  'auth_rejected' |
  'auth_timeout' |
  'connect_timeout' |
  'key_error' |
  'unsupported_auth' |
  'error';

export interface ShellConnectResult {
  ok: boolean;
  port: number;
  reason: string;
  error: string;
}

export interface ShellSessionState {
  connected: boolean;
  connecting: boolean;
  awaitingAuth: boolean;
  port: number;
}

export interface ShellDiscoveryResult {
  /** The port the device's hdc daemon is listening on, or 0. */
  port: number;
  error: string;
}

export interface JsEvalNativeResult {
  ok: boolean;
  result: string;
  logs: string;
  error: string;
  elapsedMs: number;
}

export interface PyEvalNativeResult {
  ok: boolean;
  stdout: string;
  stderr: string;
  timedOut: boolean;
  elapsedMs: number;
}

export interface SshExecNativeRequest {
  host: string;
  port: number;
  username: string;
  password: string;
  privateKeyPem: string;
  command: string;
  expectedFingerprint: string;
  timeoutSeconds: number;
}

export interface SshExecNativeResult {
  ok: boolean;
  exitCode: number;
  output: string;
  stderrOutput: string;
  error: string;
  hostFingerprint: string;
}

export interface AdbExecNativeRequest {
  host: string;
  port: number;
  command: string;
  mode: string;
  outputFilePath?: string;
  keyDir?: string;
  timeoutSeconds: number;
}

export interface AdbExecNativeResult {
  ok: boolean;
  exitCode: number;
  output: string;
  error: string;
  reason: string;
  deviceBanner: string;
  bytesTransferred: number;
}

export interface AdbSyncNativeRequest {
  host: string;
  port: number;
  direction: 'pull' | 'push';
  remotePath: string;
  localPath: string;
  mode?: number;
  keyDir?: string;
  timeoutSeconds: number;
}

export interface AdbSyncNativeResult {
  ok: boolean;
  bytesTransferred: number;
  error: string;
  reason: string;
  deviceBanner: string;
}

export interface AdbAuthPublicKeyNativeResult {
  ok: boolean;
  payload: string;
  error: string;
}

export interface AdbSignTokenNativeResult {
  ok: boolean;
  signature: Uint8Array;
  error: string;
}

export interface DshHostStartOptions {
  runtimeRoot: string;
  workspaceRoot: string;
  customNodePath?: string;
  env?: Record<string, string>;
}

export interface DshHostStartResult {
  ok: boolean;
  error?: string;
}

export interface DshHostSnapshot {
  phase: string; // 'idle' | 'starting' | 'running' | 'stopping' | 'exited' | 'error'
  port: number;
  baseUrl: string;
  token: string;
  exitCode: number;
  errorCode: string;
  errorMessage: string;
  pendingTools: number;
  bridgePort?: number;
  bridgeError?: string;
}

export interface DshToolClaimResult {
  requestId: string;
  tool: string;
  argsJson: string;
  deadlineMs: number;
}

export interface DshToolFinishInput {
  requestId: string;
  success: boolean;
  output: string;
  error: string;
  exitCode: number;
}

/**
 * Points the native layer at the directory it keeps its client keypair in.
 * The keypair has to be stable: the device remembers our public key and only
 * skips its permit dialog when the same key comes back.
 */
export function initNative(keyDir: string): boolean {
  return swshell.init(keyDir);
}

/**
 * Connects to the device's hdcd daemon over the loopback interface and
 * completes the handshake.  The device shows its own permit dialog at this
 * point; the user has to allow it.
 */
export async function connectNative(host: string, port: number): Promise<ShellConnectResult> {
  const raw = await swshell.connect(host, port) as ShellConnectResult | boolean | null | undefined;
  if (typeof raw === 'boolean') {
    return {
      ok: raw,
      port: raw && port > 0 ? port : 0,
      reason: raw ? 'ok' : 'error',
      error: raw ? '' : 'connection failed'
    };
  }
  if (raw && typeof raw === 'object') {
    const resObj = raw as ShellConnectResult;
    const ok = resObj.ok === true;
    const resolvedPort = typeof resObj.port === 'number' && Number.isFinite(resObj.port) && resObj.port > 0
      ? resObj.port
      : (ok && port > 0 ? port : 0);
    const reason = typeof resObj.reason === 'string' && resObj.reason.length > 0
      ? resObj.reason
      : (ok ? 'ok' : 'error');
    const error = typeof resObj.error === 'string' ? resObj.error : '';
    return {
      ok: ok,
      port: resolvedPort,
      reason: reason,
      error: error
    };
  }
  return {
    ok: false,
    port: 0,
    reason: 'error',
    error: 'invalid connect response'
  };
}

/**
 * The ports the device is listening on.  The hdc daemon gets a random port
 * when wireless debugging is switched on, and an app cannot read it, so the
 * bridge finds it by trying them.
 */
export function listPortsNative(): number[] {
  return swshell.listPorts() as number[];
}

export function disconnectNative(): boolean {
  return swshell.disconnect();
}

export function isConnectedNative(): boolean {
  return swshell.isConnected();
}

export function getSessionStateNative(): ShellSessionState {
  try {
    const raw = swshell.getSessionState() as ShellSessionState | null | undefined;
    if (raw && typeof raw === 'object') {
      const portVal = typeof raw.port === 'number' && Number.isFinite(raw.port) && raw.port > 0 ? raw.port : 0;
      return {
        connected: raw.connected === true,
        connecting: raw.connecting === true,
        awaitingAuth: raw.awaitingAuth === true,
        port: portVal
      };
    }
  } catch (_err) {
    // Fallback if native module does not expose getSessionState
  }
  return {
    connected: isConnectedNative(),
    connecting: false,
    awaitingAuth: false,
    port: 0
  };
}

export type ChunkCallback = (chunk: string) => void;
export type StateCallback = (ready: boolean, detail: string) => void;

export function setStateCallbackNative(cb: StateCallback | null): void {
  try {
    swshell.setStateCallback(cb);
  } catch (_err) {
    // Fallback if native module does not expose setStateCallback
  }
}

/**
 * Runs one command on the device with streaming output callback.
 * If onData is passed, chunks are received in real time as they arrive.
 * If timeoutSeconds is 0, the command runs indefinitely until it exits
 * or abortNative() is called.
 */
export async function execStreamNative(
  command: string,
  bundleName: string = '',
  onData?: ChunkCallback,
  timeoutSeconds: number = 0
): Promise<ShellExecResult> {
  const result = await swshell.execStream(command, bundleName, onData, timeoutSeconds) as ShellExecResult;
  return result;
}

/**
 * Interrupts the currently executing command on the daemon.
 */
export function abortNative(): boolean {
  return swshell.abort() as boolean;
}

/**
 * Runs one command on the device and waits for it to finish.  The command
 * runs as uid 2000 (shell), which is what the device's hdc daemon runs shell
 * commands as.  If timeoutSeconds is > 0, aborts the channel after timeout.
 */
export async function execNative(
  command: string,
  bundleName: string = '',
  timeoutSeconds: number = 30
): Promise<ShellExecResult> {
  const result = await swshell.exec(command, bundleName, timeoutSeconds) as ShellExecResult;
  return result;
}

/**
 * The synchronous variant of exec.  The AIDL service needs it because
 * rpc.RemoteObject.onRemoteRequest may not await; the native session
 * already blocks until the command finishes, so this simply waits for it.
 */
export function execSyncNative(command: string, bundleName: string = ''): ShellExecResult {
  const result = swshell.execSync(command, bundleName) as ShellExecResult;
  return result;
}

/**
 * Asks the device's hdc daemon which port it is listening on.  This is the
 * on-device equivalent of `hdc target discover`: the daemon answers the
 * same broadcast and reports its TCP port.
 */
export async function discoverNative(): Promise<ShellDiscoveryResult> {
  const raw = await swshell.discover() as ShellDiscoveryResult | number | null | undefined;
  if (typeof raw === 'number') {
    const validPort = Number.isFinite(raw) && raw > 0 ? raw : 0;
    return {
      port: validPort,
      error: validPort > 0 ? '' : 'discovery failed'
    };
  }
  if (raw && typeof raw === 'object') {
    const resObj = raw as ShellDiscoveryResult;
    const validPort = typeof resObj.port === 'number' && Number.isFinite(resObj.port) && resObj.port > 0
      ? resObj.port
      : 0;
    const error = typeof resObj.error === 'string' ? resObj.error : '';
    return {
      port: validPort,
      error: validPort > 0 ? '' : error
    };
  }
  return {
    port: 0,
    error: 'invalid discovery response'
  };
}

/** The client public key the device remembers, for diagnostics. */
export function publicKeyNative(): string {
  return swshell.publicKey();
}

/**
 * Evaluates a JavaScript snippet in an isolated HarmonyOS JSVM sandbox.
 */
export async function runJsNative(
  code: string,
  inputJson: string = '',
  timeoutMs: number = 5000
): Promise<JsEvalNativeResult> {
  const result = await swshell.runJs(code, inputJson, timeoutMs) as JsEvalNativeResult;
  return result;
}

/**
 * Evaluates a Python 3 snippet in an isolated native MicroPython sandbox.
 */
export async function runPythonNative(
  code: string,
  inputJson: string = '',
  timeoutMs: number = 5000,
  heapLimitBytes: number = 4 * 1024 * 1024
): Promise<PyEvalNativeResult> {
  const result = await swshell.runPython(code, inputJson, timeoutMs, heapLimitBytes) as PyEvalNativeResult;
  return result;
}

/**
 * Executes a shell command on a remote SSH-2.0 host natively over TCP + CryptoKit.
 */
export async function sshExecNative(req: SshExecNativeRequest): Promise<SshExecNativeResult> {
  const result = await swshell.sshExec(req) as SshExecNativeResult;
  return result;
}

/**
 * Executes a classic ADB TCP/IP command (`shell`, `exec-out`, or `test`) natively over TCP + OpenSSL RSA-2048.
 */
export async function adbExecNative(req: AdbExecNativeRequest): Promise<AdbExecNativeResult> {
  const result = await swshell.adbExec(req) as AdbExecNativeResult;
  return result;
}

/**
 * Transfers a file (`pull` or `push`) over classic ADB TCP/IP `sync:` sub-protocol natively.
 */
export async function adbSyncNative(req: AdbSyncNativeRequest): Promise<AdbSyncNativeResult> {
  const result = await swshell.adbSync(req) as AdbSyncNativeResult;
  return result;
}

/**
 * Loads or generates the persisted RSA-2048 ADB keypair and returns the Android auth public key payload
 * ("<base64(524-byte RSAPublicKey)> swai@harmony") for USB OTG ADB handshake reuse.
 */
export async function adbGetAuthPublicKeyNative(keyDir: string = ''): Promise<AdbAuthPublicKeyNativeResult> {
  const result = await swshell.adbGetAuthPublicKey(keyDir) as AdbAuthPublicKeyNativeResult;
  return result;
}

/**
 * Signs an ADB_AUTH_TOKEN challenge using the persisted RSA-2048 ADB private key so USB OTG and Wi-Fi
 * ADB share the exact same authorized identity on target Android devices.
 */
export async function adbSignAuthTokenNative(
  token: Uint8Array,
  keyDir: string = ''
): Promise<AdbSignTokenNativeResult> {
  const result = await swshell.adbSignAuthToken(token, keyDir) as AdbSignTokenNativeResult;
  return result;
}

/**
 * Starts the embedded DeepSeek Harness (DSH) Node engine.
 */
export function dshHostStartNative(options: DshHostStartOptions): DshHostStartResult {
  return swshell.dshHostStart(options) as DshHostStartResult;
}

/**
 * Stops the running DeepSeek Harness (DSH) Node engine.
 */
export function dshHostStopNative(): boolean {
  return swshell.dshHostStop() as boolean;
}

/**
 * Retrieves the current lifecycle snapshot of the DSH engine.
 */
export function dshHostGetSnapshotNative(): DshHostSnapshot {
  return swshell.dshHostGetSnapshot() as DshHostSnapshot;
}

/**
 * Asynchronously waits and claims the next tool execution request dispatched by DSH.
 */
export async function dshHostClaimNative(waitMs: number = 0): Promise<DshToolClaimResult | null> {
  const result: DshToolClaimResult | null = await swshell.dshHostClaim(waitMs) as (DshToolClaimResult | null);
  if (!result) {
    return null;
  }
  return result;
}

/**
 * Reports the execution result of a claimed tool request back to DSH.
 */
export function dshHostFinishNative(input: DshToolFinishInput): boolean {
  return swshell.dshHostFinish(input) as boolean;
}
