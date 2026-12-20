/*
 * Core tool & remote configuration types for Swai's DeepSeek Harness (DSH) bridge.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

export interface FunctionCallInfo {
  name: string;
  arguments: string;
}

export interface ToolCall {
  id: string;
  type: string;
  function: FunctionCallInfo;
}

export class ToolProperty {
  type: string = 'string';
  description: string = '';
  items?: Record<string, string>;

  constructor(type: string, description: string, items?: Record<string, string>) {
    this.type = type;
    this.description = description;
    this.items = items;
  }
}

export class ToolParameters {
  type: string = 'object';
  properties: Record<string, ToolProperty> = {};
  required?: string[];

  constructor(properties: Record<string, ToolProperty>, required?: string[]) {
    this.type = 'object';
    this.properties = properties;
    this.required = required;
  }
}

export class ToolFunctionDefinition {
  name: string = '';
  description: string = '';
  parameters: ToolParameters = new ToolParameters({});

  constructor(name: string, description: string, parameters: ToolParameters) {
    this.name = name;
    this.description = description;
    this.parameters = parameters;
  }
}

export class ToolDefinition {
  type: string = 'function';
  function: ToolFunctionDefinition;

  constructor(funcDef: ToolFunctionDefinition) {
    this.type = 'function';
    this.function = funcDef;
  }
}

export interface ToolResult {
  toolCallId: string;
  toolName: string;
  output: string;
  error?: string;
  isError: boolean;
}

export interface RemoteServerConfig {
  id: string;
  name: string;
  description: string;
  enabled: boolean;
  host: string;
  port: number;
  username: string;
  password: string;
  privateKeyPem: string;
  defaultWorkDir: string;
  expectedFingerprint: string;
}

export interface RemoteSshStoreState {
  servers: RemoteServerConfig[];
  defaultServerId: string;
}

export interface RemoteServerResolution {
  server: RemoteServerConfig | null;
  error: string;
  ambiguousMatches?: RemoteServerConfig[];
}

export type RemoteDeviceKind = 'ssh' | 'adb';

export interface AdbDeviceConfig {
  id: string;
  name: string;
  description: string;
  enabled: boolean;
  host: string;
  port: number;
  defaultTmpDir: string;
  androidModel: string;
}

export interface RemoteAdbStoreState {
  devices: AdbDeviceConfig[];
  defaultDeviceId: string;
}

export interface AdbDeviceResolution {
  device: AdbDeviceConfig | null;
  error: string;
  ambiguousMatches?: AdbDeviceConfig[];
}

export interface RemoteDeviceListItem {
  kind: RemoteDeviceKind;
  id: string;
  ssh?: RemoteServerConfig;
  adb?: AdbDeviceConfig;
}
