/*
 * UsbAdbBootstrapper: One-shot USB OTG bootstrapper to enable `adb tcpip 5555`
 * on an Android device from HarmonyOS NEXT via `@kit.BasicServicesKit` (`usbManager`).
 *
 * Design:
 * - Zero extra permissions in `module.json5` (uses runtime `usbManager.requestRight`).
 * - Reuses the exact persisted RSA-2048 ADB keypair from native `libswshell.so`
 *   (`adbGetAuthPublicKeyNative` / `adbSignAuthTokenNative`), so authorizing once over
 *   USB automatically authorizes subsequent Wi-Fi `remote_adb` connections without re-prompting.
 * - Probes Android model, version, and `wlan0` LAN IP over USB before issuing `tcpip:<port>`,
 *   then cleanly releases the USB interface and closes the pipe.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import { usbManager } from '@kit.BasicServicesKit';
import common from '@ohos.app.ability.common';
import hilog from '@ohos.hilog';
import {
  adbGetAuthPublicKeyNative,
  adbSignAuthTokenNative
} from './NativeBridge';

const DOMAIN: number = 0x3F00;
const TAG: string = 'UsbAdb';

const ADB_CLASS: number = 0xff;
const ADB_SUBCLASS: number = 0x42;
const ADB_PROTOCOL: number = 0x01;
const USB_ENDPOINT_XFER_BULK: number = 2;
const USB_DIR_IN_MASK: number = 0x80;
const USB_REQ_TYPE_ENDPOINT_OUT: number = 0x02;
const USB_REQ_CLEAR_FEATURE: number = 0x01;
const USB_FEATURE_ENDPOINT_HALT: number = 0x00;

const A_SYNC: number = 0x434e5953;
const A_CNXN: number = 0x4e584e43;
const A_OPEN: number = 0x4e45504f;
const A_OKAY: number = 0x59414b4f;
const A_CLSE: number = 0x45534c43;
const A_WRTE: number = 0x45545257;
const A_AUTH: number = 0x48545541;

const ADB_VERSION_LEGACY: number = 0x01000000;
const ADB_VERSION_SKIP_CHECKSUM: number = 0x01000001;
const ADB_MAX_PAYLOAD_V1: number = 4096;
const ADB_MAX_PAYLOAD_V2: number = 256 * 1024;
const ADB_AUTH_TOKEN: number = 1;
const ADB_AUTH_SIGNATURE: number = 2;
const ADB_AUTH_RSAPUBLICKEY: number = 3;

function adbCommandName(cmd: number): string {
  if (cmd === A_SYNC) return 'SYNC';
  if (cmd === A_CNXN) return 'CNXN';
  if (cmd === A_OPEN) return 'OPEN';
  if (cmd === A_OKAY) return 'OKAY';
  if (cmd === A_CLSE) return 'CLSE';
  if (cmd === A_WRTE) return 'WRTE';
  if (cmd === A_AUTH) return 'AUTH';
  return `0x${cmd.toString(16)}`;
}

export type UsbBootstrapProgressCallback = (message: string) => void;

export interface UsbAdbBootstrapOptions {
  port?: number;
  timeoutSeconds?: number;
  keyDir?: string;
  onProgress?: UsbBootstrapProgressCallback;
}

export interface UsbAdbBootstrapResult {
  ok: boolean;
  port: number;
  wifiIp: string;
  model: string;
  androidRelease: string;
  androidModelLabel: string;
  deviceBanner: string;
  tcpipResponse: string;
  usbDeviceName: string;
  reason: string;
  error: string;
}

interface MatchedUsbAdbTarget {
  device: usbManager.USBDevice;
  iface: usbManager.USBInterface;
  epIn: usbManager.USBEndpoint;
  epOut: usbManager.USBEndpoint;
}

interface UsbDeviceScanResult {
  totalUsbDevices: number;
  target: MatchedUsbAdbTarget | null;
}

interface UsbAdbMessage {
  command: number;
  arg0: number;
  arg1: number;
  dataLength: number;
  dataCrc32: number;
  payload: Uint8Array;
}

interface UsbReadMessageOutcome {
  status: 'ok' | 'timeout' | 'disconnected' | 'protocol_error';
  message: UsbAdbMessage | null;
  error: string;
}

interface UsbStreamResult {
  ok: boolean;
  output: string;
  disconnectedAfterOpen: boolean;
  error: string;
}

interface ParsedAndroidProbe {
  model: string;
  androidRelease: string;
  androidModelLabel: string;
  wifiIp: string;
}

function encodeUtf8(text: string, appendNull: boolean = false): Uint8Array {
  const bytes: number[] = [];
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code < 0x80) {
      bytes.push(code);
    } else if (code < 0x800) {
      bytes.push(0xc0 | (code >> 6));
      bytes.push(0x80 | (code & 0x3f));
    } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        const cp = 0x10000 + (((code - 0xd800) << 10) | (next - 0xdc00));
        i += 1;
        bytes.push(0xf0 | (cp >> 18));
        bytes.push(0x80 | ((cp >> 12) & 0x3f));
        bytes.push(0x80 | ((cp >> 6) & 0x3f));
        bytes.push(0x80 | (cp & 0x3f));
        continue;
      }
      bytes.push(0xe0 | (code >> 12));
      bytes.push(0x80 | ((code >> 6) & 0x3f));
      bytes.push(0x80 | (code & 0x3f));
    } else {
      bytes.push(0xe0 | (code >> 12));
      bytes.push(0x80 | ((code >> 6) & 0x3f));
      bytes.push(0x80 | (code & 0x3f));
    }
  }
  if (appendNull) {
    bytes.push(0);
  }
  return new Uint8Array(bytes);
}

function decodeUtf8(bytes: Uint8Array): string {
  let len = bytes.length;
  while (len > 0 && bytes[len - 1] === 0) {
    len -= 1;
  }
  let out = '';
  let i = 0;
  while (i < len) {
    const b0 = bytes[i++];
    if (b0 < 0x80) {
      out += String.fromCharCode(b0);
    } else if ((b0 & 0xe0) === 0xc0 && i < len) {
      const b1 = bytes[i++];
      out += String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f));
    } else if ((b0 & 0xf0) === 0xe0 && i + 1 < len) {
      const b1 = bytes[i++];
      const b2 = bytes[i++];
      out += String.fromCharCode(((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f));
    } else if ((b0 & 0xf8) === 0xf0 && i + 2 < len) {
      const b1 = bytes[i++];
      const b2 = bytes[i++];
      const b3 = bytes[i++];
      const cp = ((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f);
      if (cp >= 0x10000 && cp <= 0x10ffff) {
        const adj = cp - 0x10000;
        out += String.fromCharCode(0xd800 | (adj >> 10), 0xdc00 | (adj & 0x3ff));
      }
    }
  }
  return out;
}

function readLe32(buf: Uint8Array, offset: number): number {
  return (
    (buf[offset] & 0xff) |
    ((buf[offset + 1] & 0xff) << 8) |
    ((buf[offset + 2] & 0xff) << 16) |
    ((buf[offset + 3] & 0xff) << 24)
  ) >>> 0;
}

function writeLe32(buf: Uint8Array, offset: number, val: number): void {
  buf[offset] = val & 0xff;
  buf[offset + 1] = (val >>> 8) & 0xff;
  buf[offset + 2] = (val >>> 16) & 0xff;
  buf[offset + 3] = (val >>> 24) & 0xff;
}

function computePayloadChecksum(payload: Uint8Array): number {
  let sum = 0;
  for (let i = 0; i < payload.length; i++) {
    sum = (sum + payload[i]) >>> 0;
  }
  return sum;
}

function isUsableLanIpv4(ip: string): boolean {
  const parts = ip.split('.');
  if (parts.length !== 4) {
    return false;
  }
  const nums: number[] = [];
  for (let i = 0; i < 4; i++) {
    const n = parseInt(parts[i], 10);
    if (Number.isNaN(n) || n < 0 || n > 255) {
      return false;
    }
    nums.push(n);
  }
  if (nums[0] === 127 || nums[0] === 0) {
    return false;
  }
  if (nums[0] === 169 && nums[1] === 254) {
    return false;
  }
  return true;
}

function isPrivateLanIpv4(ip: string): boolean {
  if (!isUsableLanIpv4(ip)) {
    return false;
  }
  const parts = ip.split('.');
  const a = parseInt(parts[0], 10);
  const b = parseInt(parts[1], 10);
  if (a === 192 && b === 168) return true;
  if (a === 10) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  return false;
}

export function parseAndroidUsbProbeOutput(rawOutput: string, banner: string): ParsedAndroidProbe {
  let model = '';
  let androidRelease = '';
  const candidates: string[] = [];

  const text = (rawOutput ?? '').replace(/\r/g, '');
  const lines = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    if (line.length === 0) continue;
    if (line.startsWith('model=')) {
      model = line.substring('model='.length).trim();
    } else if (line.startsWith('release=')) {
      androidRelease = line.substring('release='.length).trim();
    } else {
      const srcMatch = /\bsrc\s+(\d{1,3}(?:\.\d{1,3}){3})\b/.exec(line);
      if (srcMatch !== null && srcMatch[1]) {
        candidates.push(srcMatch[1]);
      }
      const inetMatch = /\binet\s+(\d{1,3}(?:\.\d{1,3}){3})(?:\/\d+)?\b/.exec(line);
      if (inetMatch !== null && inetMatch[1]) {
        candidates.push(inetMatch[1]);
      }
      const ifconfigMatch = /\binet\s+addr:(\d{1,3}(?:\.\d{1,3}){3})\b/.exec(line);
      if (ifconfigMatch !== null && ifconfigMatch[1]) {
        candidates.push(ifconfigMatch[1]);
      }
    }
  }

  // Fallback model extraction from ADB A_CNXN banner ("device::ro.product.model=...;")
  if (model.length === 0 && banner.length > 0) {
    const bm = /ro\.product\.model=([^;:\r\n]+)/.exec(banner);
    if (bm !== null && bm[1]) {
      model = bm[1].trim();
    }
  }

  let wifiIp = '';
  for (let i = 0; i < candidates.length; i++) {
    if (isPrivateLanIpv4(candidates[i])) {
      wifiIp = candidates[i];
      break;
    }
  }
  if (wifiIp.length === 0) {
    for (let i = 0; i < candidates.length; i++) {
      if (isUsableLanIpv4(candidates[i])) {
        wifiIp = candidates[i];
        break;
      }
    }
  }

  let androidModelLabel = '';
  if (model.length > 0 && androidRelease.length > 0) {
    androidModelLabel = `${model} (Android ${androidRelease})`;
  } else if (model.length > 0) {
    androidModelLabel = model;
  } else if (androidRelease.length > 0) {
    androidModelLabel = `Android ${androidRelease}`;
  }

  return {
    model: model,
    androidRelease: androidRelease,
    androidModelLabel: androidModelLabel,
    wifiIp: wifiIp
  };
}

export class UsbAdbBootstrapper {
  private static resolveKeyDir(explicitKeyDir?: string): string {
    const trimmed = (explicitKeyDir ?? '').trim();
    if (trimmed.length > 0) {
      return trimmed;
    }
    try {
      const ctx = AppStorage.get<common.Context>('abilityContext');
      if (ctx !== undefined && ctx.filesDir && ctx.filesDir.length > 0) {
        return ctx.filesDir;
      }
    } catch (_err) {}
    return '';
  }

  private static scanAdbUsbDevice(): UsbDeviceScanResult {
    const devices = usbManager.getDevices();
    if (!devices || devices.length === 0) {
      return { totalUsbDevices: 0, target: null };
    }
    for (let i = 0; i < devices.length; i++) {
      const dev = devices[i];
      const configs = dev.configs;
      if (!configs) continue;
      for (let c = 0; c < configs.length; c++) {
        const ifaces = configs[c].interfaces;
        if (!ifaces) continue;
        for (let k = 0; k < ifaces.length; k++) {
          const iface = ifaces[k];
          if (iface.clazz !== ADB_CLASS || iface.subClass !== ADB_SUBCLASS || iface.protocol !== ADB_PROTOCOL) {
            continue;
          }
          let epIn: usbManager.USBEndpoint | null = null;
          let epOut: usbManager.USBEndpoint | null = null;
          const eps = iface.endpoints;
          if (!eps) continue;
          for (let e = 0; e < eps.length; e++) {
            const ep = eps[e];
            if ((ep.attributes & 0x03) !== USB_ENDPOINT_XFER_BULK) {
              continue;
            }
            if ((ep.address & USB_DIR_IN_MASK) !== 0) {
              epIn = ep;
            } else {
              epOut = ep;
            }
          }
          if (epIn !== null && epOut !== null) {
            return {
              totalUsbDevices: devices.length,
              target: {
                device: dev,
                iface: iface,
                epIn: epIn,
                epOut: epOut
              }
            };
          }
        }
      }
    }
    return { totalUsbDevices: devices.length, target: null };
  }

  private static async clearEndpointHalt(
    pipe: usbManager.USBDevicePipe,
    ep: usbManager.USBEndpoint,
    label: string
  ): Promise<void> {
    try {
      const req: usbManager.USBDeviceRequestParams = {
        bmRequestType: USB_REQ_TYPE_ENDPOINT_OUT,
        bRequest: USB_REQ_CLEAR_FEATURE,
        wValue: USB_FEATURE_ENDPOINT_HALT,
        wIndex: ep.address & 0xff,
        wLength: 0,
        data: new Uint8Array(0)
      };
      const ret = await usbManager.usbControlTransfer(pipe, req, 1000);
      hilog.info(DOMAIN, TAG, 'CLEAR_FEATURE(HALT) %{public}s (ep=0x%{public}s) ret=%{public}d',
        label, (ep.address & 0xff).toString(16), ret);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'CLEAR_FEATURE(HALT) %{public}s (ep=0x%{public}s) skipped: %{public}s',
        label, (ep.address & 0xff).toString(16), `${err}`);
    }
  }

  private static async prepareUsbEndpoints(
    pipe: usbManager.USBDevicePipe,
    iface: usbManager.USBInterface,
    epIn: usbManager.USBEndpoint,
    epOut: usbManager.USBEndpoint
  ): Promise<void> {
    try {
      const setRet = usbManager.setInterface(pipe, iface);
      hilog.info(DOMAIN, TAG, 'setInterface(id=%{public}d, alt=%{public}d) ret=%{public}d',
        iface.id, iface.alternateSetting, setRet);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setInterface failed (non-fatal): %{public}s', `${err}`);
    }

    await UsbAdbBootstrapper.clearEndpointHalt(pipe, epOut, 'OUT');
    await UsbAdbBootstrapper.clearEndpointHalt(pipe, epIn, 'IN');

    // Best-effort drain of any stale packets left in device IN FIFO from an earlier session
    const drainSize = Math.max(512, epIn.maxPacketSize > 0 ? epIn.maxPacketSize : 512);
    for (let i = 0; i < 2; i++) {
      try {
        const buf = new Uint8Array(drainSize);
        const n = await usbManager.bulkTransfer(pipe, epIn, buf, 120);
        if (n > 0) {
          hilog.info(DOMAIN, TAG, 'Drained %{public}d stale bytes from IN pipe (round %{public}d)', n, i + 1);
          continue;
        }
        break;
      } catch (_drainErr) {
        break;
      }
    }
  }

  private static async writeUsbMessage(
    pipe: usbManager.USBDevicePipe,
    epOut: usbManager.USBEndpoint,
    command: number,
    arg0: number,
    arg1: number,
    payload: Uint8Array,
    timeoutMs: number
  ): Promise<boolean> {
    const header = new Uint8Array(24);
    writeLe32(header, 0, command);
    writeLe32(header, 4, arg0);
    writeLe32(header, 8, arg1);
    writeLe32(header, 12, payload.length);
    writeLe32(header, 16, computePayloadChecksum(payload));
    writeLe32(header, 20, (command ^ 0xffffffff) >>> 0);

    const hdrSent = await usbManager.bulkTransfer(pipe, epOut, header, timeoutMs);
    if (hdrSent < 24) {
      return false;
    }

    if (payload.length > 0) {
      const bodySent = await usbManager.bulkTransfer(pipe, epOut, payload, timeoutMs);
      if (bodySent < payload.length) {
        return false;
      }
      const maxPkt = epOut.maxPacketSize > 0 ? epOut.maxPacketSize : 512;
      if (payload.length % maxPkt === 0) {
        try {
          await usbManager.bulkTransfer(pipe, epOut, new Uint8Array(0), Math.min(timeoutMs, 1000));
        } catch (_zlpErr) {
          // Best-effort ZLP
        }
      }
    }
    return true;
  }

  private static async readUsbMessage(
    pipe: usbManager.USBDevicePipe,
    epIn: usbManager.USBEndpoint,
    deadlineMs: number,
    verifyChecksum: boolean
  ): Promise<UsbReadMessageOutcome> {
    const maxPkt = epIn.maxPacketSize > 0 ? epIn.maxPacketSize : 512;
    const hdrBufSize = Math.max(512, maxPkt);
    let quickFailStreak = 0;

    while (Date.now() < deadlineMs) {
      const rem = deadlineMs - Date.now();
      const sliceTimeout = Math.min(2000, Math.max(200, rem));
      const hdrBuf = new Uint8Array(hdrBufSize);
      const t0 = Date.now();
      let n = -1;
      try {
        n = await usbManager.bulkTransfer(pipe, epIn, hdrBuf, sliceTimeout);
      } catch (_err) {
        n = -1;
      }
      const elapsed = Date.now() - t0;

      if (n < 0) {
        // Immediate negative return (< 60ms) indicates pipe closed/disconnected rather than poll timeout.
        if (elapsed < 60) {
          quickFailStreak += 1;
          if (quickFailStreak >= 2) {
            return {
              status: 'disconnected',
              message: null,
              error: 'USB connection closed by Android device'
            };
          }
        } else {
          quickFailStreak = 0;
        }
        continue;
      }
      quickFailStreak = 0;

      if (n === 0) {
        continue;
      }
      if (n < 24) {
        // Discard stale leftover short USB bulk packet from a previous session
        continue;
      }

      const command = readLe32(hdrBuf, 0);
      const arg0 = readLe32(hdrBuf, 4);
      const arg1 = readLe32(hdrBuf, 8);
      const dataLength = readLe32(hdrBuf, 12);
      const dataCrc32 = readLe32(hdrBuf, 16);
      const magic = readLe32(hdrBuf, 20);
      if (magic !== ((command ^ 0xffffffff) >>> 0)) {
        continue;
      }
      if (dataLength > ADB_MAX_PAYLOAD_V2) {
        return {
          status: 'protocol_error',
          message: null,
          error: `ADB USB payload length exceeds limit (${dataLength})`
        };
      }

      const payload = new Uint8Array(dataLength);
      let got = 0;
      if (n > 24 && dataLength > 0) {
        const inlineLen = Math.min(n - 24, dataLength);
        payload.set(hdrBuf.subarray(24, 24 + inlineLen), 0);
        got = inlineLen;
      }
      let payloadQuickFails = 0;
      while (got < dataLength) {
        const payRem = deadlineMs - Date.now();
        if (payRem <= 0) {
          return {
            status: 'timeout',
            message: null,
            error: 'Timed out reading ADB USB payload'
          };
        }
        const need = dataLength - got;
        const readBuf = new Uint8Array(Math.max(need, maxPkt));
        const pt0 = Date.now();
        let rn = -1;
        try {
          rn = await usbManager.bulkTransfer(pipe, epIn, readBuf, Math.min(2000, Math.max(200, payRem)));
        } catch (_err) {
          rn = -1;
        }
        const pElapsed = Date.now() - pt0;
        if (rn < 0) {
          if (pElapsed < 60) {
            payloadQuickFails += 1;
            if (payloadQuickFails >= 2) {
              return {
                status: 'disconnected',
                message: null,
                error: 'USB connection closed while reading payload'
              };
            }
          }
          continue;
        }
        payloadQuickFails = 0;
        if (rn === 0) {
          continue;
        }
        const take = Math.min(rn, need);
        payload.set(readBuf.subarray(0, take), got);
        got += take;
      }

      if (verifyChecksum && dataLength > 0 && computePayloadChecksum(payload) !== dataCrc32) {
        return {
          status: 'protocol_error',
          message: null,
          error: 'ADB USB payload checksum mismatch'
        };
      }

      return {
        status: 'ok',
        message: {
          command: command,
          arg0: arg0,
          arg1: arg1,
          dataLength: dataLength,
          dataCrc32: dataCrc32,
          payload: payload
        },
        error: ''
      };
    }

    return {
      status: 'timeout',
      message: null,
      error: 'Timed out waiting for USB ADB response'
    };
  }

  private static async openAndReadStream(
    pipe: usbManager.USBDevicePipe,
    epIn: usbManager.USBEndpoint,
    epOut: usbManager.USBEndpoint,
    localId: number,
    destination: string,
    deadlineMs: number,
    verifyChecksum: boolean,
    allowDisconnectAfterOpen: boolean
  ): Promise<UsbStreamResult> {
    const destBytes = encodeUtf8(destination, true);
    const opened = await UsbAdbBootstrapper.writeUsbMessage(
      pipe, epOut, A_OPEN, localId, 0, destBytes, Math.min(3000, Math.max(500, deadlineMs - Date.now()))
    );
    if (!opened) {
      return {
        ok: false,
        output: '',
        disconnectedAfterOpen: false,
        error: `Failed to send ADB A_OPEN (${destination})`
      };
    }

    let remoteId = 0;
    let streamOpened = false;
    const chunks: Uint8Array[] = [];
    let totalLen = 0;

    while (Date.now() < deadlineMs) {
      const rd = await UsbAdbBootstrapper.readUsbMessage(pipe, epIn, deadlineMs, verifyChecksum);
      if (rd.status === 'disconnected') {
        const collected = UsbAdbBootstrapper.concatChunks(chunks, totalLen);
        if (allowDisconnectAfterOpen && (streamOpened || totalLen > 0)) {
          return {
            ok: true,
            output: decodeUtf8(collected),
            disconnectedAfterOpen: true,
            error: ''
          };
        }
        return {
          ok: false,
          output: decodeUtf8(collected),
          disconnectedAfterOpen: streamOpened,
          error: rd.error
        };
      }
      if (rd.status !== 'ok' || rd.message === null) {
        const collected = UsbAdbBootstrapper.concatChunks(chunks, totalLen);
        if (allowDisconnectAfterOpen && streamOpened && totalLen > 0) {
          return {
            ok: true,
            output: decodeUtf8(collected),
            disconnectedAfterOpen: false,
            error: ''
          };
        }
        return {
          ok: false,
          output: decodeUtf8(collected),
          disconnectedAfterOpen: false,
          error: rd.error
        };
      }

      const msg = rd.message;
      if (!streamOpened) {
        if (msg.command === A_OKAY && msg.arg1 === localId) {
          remoteId = msg.arg0;
          streamOpened = true;
          continue;
        }
        if (msg.command === A_CLSE && msg.arg1 === localId) {
          return {
            ok: false,
            output: '',
            disconnectedAfterOpen: false,
            error: `Android adbd refused stream "${destination}"`
          };
        }
        continue;
      }

      if (msg.command === A_WRTE && msg.arg1 === localId) {
        if (msg.payload.length > 0 && totalLen < 128 * 1024) {
          chunks.push(msg.payload);
          totalLen += msg.payload.length;
        }
        await UsbAdbBootstrapper.writeUsbMessage(pipe, epOut, A_OKAY, localId, remoteId, new Uint8Array(0), 1500);
        continue;
      }

      if (msg.command === A_CLSE && msg.arg1 === localId) {
        try {
          await UsbAdbBootstrapper.writeUsbMessage(pipe, epOut, A_CLSE, localId, remoteId, new Uint8Array(0), 800);
        } catch (_clseErr) {}
        const collected = UsbAdbBootstrapper.concatChunks(chunks, totalLen);
        return {
          ok: true,
          output: decodeUtf8(collected),
          disconnectedAfterOpen: false,
          error: ''
        };
      }
    }

    const collected = UsbAdbBootstrapper.concatChunks(chunks, totalLen);
    return {
      ok: false,
      output: decodeUtf8(collected),
      disconnectedAfterOpen: false,
      error: `Timed out executing USB ADB stream "${destination}"`
    };
  }

  private static concatChunks(chunks: Uint8Array[], totalLen: number): Uint8Array {
    const out = new Uint8Array(totalLen);
    let offset = 0;
    for (let i = 0; i < chunks.length; i++) {
      out.set(chunks[i], offset);
      offset += chunks[i].length;
    }
    return out;
  }

  private static failResult(port: number, usbDeviceName: string, reason: string, error: string): UsbAdbBootstrapResult {
    return {
      ok: false,
      port: port,
      wifiIp: '',
      model: '',
      androidRelease: '',
      androidModelLabel: '',
      deviceBanner: '',
      tcpipResponse: '',
      usbDeviceName: usbDeviceName,
      reason: reason,
      error: error
    };
  }

  /**
   * Connects to an attached Android phone over USB OTG, authorizes using Swai's persisted
   * RSA-2048 ADB key, probes model + Wi-Fi IP, and switches adbd to `tcpip:<port>` (default 5555).
   */
  static async bootstrapTcpip(options?: UsbAdbBootstrapOptions): Promise<UsbAdbBootstrapResult> {
    const port = options?.port !== undefined && options.port > 0 && options.port <= 65535
      ? Math.round(options.port)
      : 5555;
    const timeoutSec = options?.timeoutSeconds !== undefined && options.timeoutSeconds >= 8 && options.timeoutSeconds <= 90
      ? Math.round(options.timeoutSeconds)
      : 30;
    const keyDir = UsbAdbBootstrapper.resolveKeyDir(options?.keyDir);
    const emit = (msg: string): void => {
      if (options?.onProgress) {
        options.onProgress(msg);
      }
    };

    emit('正在扫描 USB OTG 设备...');
    let scan: UsbDeviceScanResult;
    try {
      scan = UsbAdbBootstrapper.scanAdbUsbDevice();
    } catch (err) {
      return UsbAdbBootstrapper.failResult(port, '', 'usb_unavailable', `无法访问 USB 主机服务: ${err}`);
    }

    if (scan.target === null) {
      if (scan.totalUsbDevices === 0) {
        return UsbAdbBootstrapper.failResult(
          port,
          '',
          'no_usb_device',
          '未检测到 USB 设备。请确认数据线支持 OTG 且由鸿蒙手机作为主机（双头 Type-C 线可尝试对调两端，或把老安卓 USB 模式切为「仅充电」）。'
        );
      }
      return UsbAdbBootstrapper.failResult(
        port,
        '',
        'no_adb_interface',
        `已检测到 ${scan.totalUsbDevices} 个 USB 设备，但未发现 ADB 调试接口（FF/42/01）。请在老安卓手机开发者选项中开启「USB 调试」后重试。`
      );
    }

    const target = scan.target;
    const usbName = target.device.name ?? '';

    try {
      const alreadyHasRight = usbManager.hasRight(usbName);
      if (!alreadyHasRight) {
        emit('请在鸿蒙系统弹窗点击「允许」授予 USB 访问权限...');
        const granted = await usbManager.requestRight(usbName);
        if (!granted) {
          return UsbAdbBootstrapper.failResult(
            port,
            usbName,
            'usb_permission_denied',
            '未授予 USB 设备访问权限，请在系统弹窗中点击「允许」后重试。'
          );
        }
      }
    } catch (permErr) {
      return UsbAdbBootstrapper.failResult(
        port,
        usbName,
        'usb_permission_error',
        `申请 USB 权限失败: ${permErr}`
      );
    }

    let pipe: usbManager.USBDevicePipe | null = null;
    let claimed = false;

    try {
      pipe = usbManager.connectDevice(target.device);
      const claimRet = usbManager.claimInterface(pipe, target.iface, true);
      hilog.info(
        DOMAIN,
        TAG,
        'Matched USB ADB device=%{public}s vid=0x%{public}s pid=0x%{public}s iface=%{public}d epOut=0x%{public}s epIn=0x%{public}s claimRet=%{public}d',
        usbName,
        (target.device.vendorId ?? 0).toString(16),
        (target.device.productId ?? 0).toString(16),
        target.iface.id,
        (target.epOut.address & 0xff).toString(16),
        (target.epIn.address & 0xff).toString(16),
        claimRet
      );
      if (claimRet !== 0) {
        return UsbAdbBootstrapper.failResult(
          port,
          usbName,
          'usb_claim_failed',
          `占用 USB ADB 接口失败 (code ${claimRet})，请重新插拔数据线后再试。`
        );
      }
      claimed = true;

      await UsbAdbBootstrapper.prepareUsbEndpoints(pipe, target.iface, target.epIn, target.epOut);

      const deadlineMs = Date.now() + timeoutSec * 1000;
      emit('已打开 USB 通道，正在进行 ADB 握手...');

      // Standard AOSP CNXN payload has no trailing NUL; keep a legacy fallback if device stays silent.
      const bannerBytes = encodeUtf8('host::features=shell_v2,cmd,stat_v2', false);
      hilog.info(DOMAIN, TAG, 'Sending A_CNXN v2 (ver=0x%{public}s, maxdata=%{public}d, bannerLen=%{public}d)',
        ADB_VERSION_SKIP_CHECKSUM.toString(16), ADB_MAX_PAYLOAD_V2, bannerBytes.length);
      const cnxnSent = await UsbAdbBootstrapper.writeUsbMessage(
        pipe, target.epOut, A_CNXN, ADB_VERSION_SKIP_CHECKSUM, ADB_MAX_PAYLOAD_V2, bannerBytes, 3000
      );
      if (!cnxnSent) {
        hilog.error(DOMAIN, TAG, 'Failed to write A_CNXN v2 header/payload');
        return UsbAdbBootstrapper.failResult(port, usbName, 'usb_write_failed', '发送 ADB 握手帧 (A_CNXN) 失败。');
      }

      let sentSignature = false;
      let sentPublicKey = false;
      let sentLegacyFallback = false;
      let receivedAnyPacket = false;
      let verifyChecksum = false;
      let deviceBanner = '';
      let handshakeOk = false;

      for (let round = 0; round < 16 && Date.now() < deadlineMs; round++) {
        // On first response before any packet arrives, probe for 5s then retry once with legacy CNXN
        const roundDeadline = (!receivedAnyPacket && !sentLegacyFallback)
          ? Math.min(deadlineMs, Date.now() + 5000)
          : deadlineMs;
        const rd = await UsbAdbBootstrapper.readUsbMessage(pipe, target.epIn, roundDeadline, false);
        if (rd.status !== 'ok' || rd.message === null) {
          if (!receivedAnyPacket && !sentLegacyFallback && rd.status === 'timeout' && Date.now() + 2000 < deadlineMs) {
            sentLegacyFallback = true;
            hilog.warn(DOMAIN, TAG, 'No reply to A_CNXN v2 within 5s; clearing endpoints and retrying legacy A_CNXN');
            emit('设备未响应首次握手，正在复位端点并尝试兼容握手...');
            await UsbAdbBootstrapper.clearEndpointHalt(pipe, target.epOut, 'OUT-retry');
            await UsbAdbBootstrapper.clearEndpointHalt(pipe, target.epIn, 'IN-retry');
            const legacyBanner = encodeUtf8('host::', false);
            const fallbackSent = await UsbAdbBootstrapper.writeUsbMessage(
              pipe, target.epOut, A_CNXN, ADB_VERSION_LEGACY, ADB_MAX_PAYLOAD_V1, legacyBanner, 3000
            );
            if (!fallbackSent) {
              hilog.error(DOMAIN, TAG, 'Failed to write legacy A_CNXN fallback');
              return UsbAdbBootstrapper.failResult(port, usbName, 'usb_write_failed', '发送兼容 ADB 握手帧失败。');
            }
            continue;
          }
          hilog.warn(DOMAIN, TAG, 'USB ADB handshake read ended: status=%{public}s receivedAny=%{public}s sentPubKey=%{public}s err=%{public}s',
            rd.status, receivedAnyPacket ? 'true' : 'false', sentPublicKey ? 'true' : 'false', rd.error);
          if (sentPublicKey && rd.status === 'timeout') {
            return UsbAdbBootstrapper.failResult(
              port,
              usbName,
              'auth_timeout',
              '等待老安卓手机调试授权超时：请在老手机屏幕勾选「始终允许」并点击「允许 USB 调试」后重试。'
            );
          }
          if (sentPublicKey && rd.status === 'disconnected') {
            return UsbAdbBootstrapper.failResult(
              port,
              usbName,
              'auth_rejected',
              '老安卓手机拒绝了 USB 调试授权或连接被断开。'
            );
          }
          if (!receivedAnyPacket && rd.status === 'timeout') {
            return UsbAdbBootstrapper.failResult(
              port,
              usbName,
              'no_adb_response',
              '已发送 USB ADB 握手但目标手机无响应：请解锁老手机，开启「USB 调试」与「仅充电模式下允许 ADB 调试」（或把 USB 模式切为「传输文件」）后重试。'
            );
          }
          return UsbAdbBootstrapper.failResult(port, usbName, rd.status, rd.error || 'USB ADB 握手失败');
        }

        receivedAnyPacket = true;
        const msg = rd.message;
        hilog.info(DOMAIN, TAG, 'RX ADB cmd=%{public}s arg0=0x%{public}s arg1=0x%{public}s len=%{public}d',
          adbCommandName(msg.command), msg.arg0.toString(16), msg.arg1.toString(16), msg.dataLength);
        if (msg.command === A_CNXN) {
          verifyChecksum = msg.arg0 < ADB_VERSION_SKIP_CHECKSUM;
          deviceBanner = decodeUtf8(msg.payload);
          hilog.info(DOMAIN, TAG, 'USB ADB handshake OK: verifyChecksum=%{public}s banner=%{public}s',
            verifyChecksum ? 'true' : 'false', deviceBanner);
          handshakeOk = true;
          break;
        }

        if (msg.command === A_AUTH) {
          if (msg.arg0 !== ADB_AUTH_TOKEN) {
            return UsbAdbBootstrapper.failResult(port, usbName, 'protocol_error', '收到异常的 ADB A_AUTH 子类型。');
          }
          if (!sentSignature) {
            const signRes = await adbSignAuthTokenNative(msg.payload, keyDir);
            if (!signRes.ok || !signRes.signature || signRes.signature.length === 0) {
              return UsbAdbBootstrapper.failResult(
                port,
                usbName,
                'key_error',
                `本地 RSA-2048 签名失败: ${signRes.error || 'unknown'}`
              );
            }
            hilog.info(DOMAIN, TAG, 'Sending A_AUTH SIGNATURE (len=%{public}d)', signRes.signature.length);
            const ok = await UsbAdbBootstrapper.writeUsbMessage(
              pipe, target.epOut, A_AUTH, ADB_AUTH_SIGNATURE, 0, signRes.signature, 3000
            );
            if (!ok) {
              return UsbAdbBootstrapper.failResult(port, usbName, 'usb_write_failed', '发送 ADB 签名帧失败。');
            }
            sentSignature = true;
          } else if (!sentPublicKey) {
            emit('请在老安卓手机屏幕勾选「始终允许」并点击「允许 USB 调试」...');
            const pubRes = await adbGetAuthPublicKeyNative(keyDir);
            if (!pubRes.ok || !pubRes.payload || pubRes.payload.length === 0) {
              return UsbAdbBootstrapper.failResult(
                port,
                usbName,
                'key_error',
                `读取本地 ADB 公钥失败: ${pubRes.error || 'unknown'}`
              );
            }
            const pubBytes = encodeUtf8(pubRes.payload, true);
            hilog.info(DOMAIN, TAG, 'Sending A_AUTH RSAPUBLICKEY (len=%{public}d)', pubBytes.length);
            const ok = await UsbAdbBootstrapper.writeUsbMessage(
              pipe, target.epOut, A_AUTH, ADB_AUTH_RSAPUBLICKEY, 0, pubBytes, 3000
            );
            if (!ok) {
              return UsbAdbBootstrapper.failResult(port, usbName, 'usb_write_failed', '发送 ADB 公钥帧失败。');
            }
            sentPublicKey = true;
          } else {
            return UsbAdbBootstrapper.failResult(port, usbName, 'auth_rejected', '老安卓手机拒绝了 RSA 认证。');
          }
          continue;
        }

        if (msg.command === A_SYNC || msg.command === A_CLSE) {
          continue;
        }
      }

      if (!handshakeOk) {
        return UsbAdbBootstrapper.failResult(port, usbName, 'timeout', 'USB ADB 握手超时。');
      }

      // Step 2: Best-effort probe model, Android release, and Wi-Fi LAN IP before adbd switches to TCP
      emit('ADB 握手成功，正在读取老手机型号与 Wi-Fi IP...');
      const probeDeadline = Math.min(deadlineMs, Date.now() + 6000);
      const probeCmd =
        'shell:echo model=$(getprop ro.product.model); ' +
        'echo release=$(getprop ro.build.version.release); ' +
        'ip route 2>/dev/null; ' +
        'ip -4 addr show wlan0 2>/dev/null; ' +
        'ifconfig wlan0 2>/dev/null';
      const probeRes = await UsbAdbBootstrapper.openAndReadStream(
        pipe, target.epIn, target.epOut, 1, probeCmd, probeDeadline, verifyChecksum, false
      );
      const parsed = parseAndroidUsbProbeOutput(probeRes.output, deviceBanner);
      hilog.info(DOMAIN, TAG, 'USB probe ok=%{public}s model=%{public}s wifiIp=%{public}s',
        probeRes.ok ? 'true' : 'false', parsed.model || 'unknown', parsed.wifiIp || 'none');

      // Step 3: Issue `tcpip:<port>` to switch adbd into TCP/IP listening mode
      emit(`正在开启 adb tcpip ${port}...`);
      const tcpipDeadline = Math.max(Date.now() + 5000, deadlineMs);
      const tcpipRes = await UsbAdbBootstrapper.openAndReadStream(
        pipe, target.epIn, target.epOut, 2, `tcpip:${port}`, tcpipDeadline, verifyChecksum, true
      );
      hilog.info(DOMAIN, TAG, 'USB tcpip:%{public}d ok=%{public}s disconnected=%{public}s out=%{public}s err=%{public}s',
        port, tcpipRes.ok ? 'true' : 'false', tcpipRes.disconnectedAfterOpen ? 'true' : 'false',
        tcpipRes.output.trim(), tcpipRes.error);

      if (!tcpipRes.ok) {
        return UsbAdbBootstrapper.failResult(
          port,
          usbName,
          'tcpip_failed',
          `开启 tcpip:${port} 失败: ${tcpipRes.error}`
        );
      }

      const respText = tcpipRes.output.trim();
      if (respText.toLowerCase().includes('error') || respText.toLowerCase().includes('invalid')) {
        return UsbAdbBootstrapper.failResult(
          port,
          usbName,
          'tcpip_failed',
          `设备拒绝切换 tcpip:${port}: ${respText}`
        );
      }

      return {
        ok: true,
        port: port,
        wifiIp: parsed.wifiIp,
        model: parsed.model,
        androidRelease: parsed.androidRelease,
        androidModelLabel: parsed.androidModelLabel,
        deviceBanner: deviceBanner,
        tcpipResponse: respText.length > 0 ? respText : `restarting in TCP mode port: ${port}`,
        usbDeviceName: usbName,
        reason: 'ok',
        error: ''
      };
    } catch (err) {
      return UsbAdbBootstrapper.failResult(port, usbName, 'usb_error', `USB 引导异常: ${err}`);
    } finally {
      if (pipe !== null) {
        if (claimed) {
          try {
            usbManager.releaseInterface(pipe, target.iface);
          } catch (_relErr) {}
        }
        try {
          usbManager.closePipe(pipe);
        } catch (_closeErr) {}
      }
    }
  }
}
