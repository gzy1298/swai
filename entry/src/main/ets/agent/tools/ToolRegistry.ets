/*
 * Privileged Native Tool Registry for DeepSeek Harness (DSH) Bridge.
 * Dispatches HarmonyOS-native tools (bash, ui, run_code/offline_code, remote_bash,
 * remote_adb, calendar, files, torch, device, location, notify) invoked from
 * DshToolBridge via executeRaw().
 *
 * SPDX-License-Identifier: Apache-2.0
 */
import { ToolCall, ToolDefinition, ToolResult } from '../types';
import { BashTool } from './BashTool';
import { UiTool } from './UiTool';
import { RunCodeTool } from './RunCodeTool';
import { RemoteBashTool } from './RemoteBashTool';
import { RemoteAdbTool } from './RemoteAdbTool';
import { CalendarTool } from './CalendarTool';
import { PublicFileTool } from './PublicFileTool';
import { TorchTool } from './TorchTool';
import { DeviceTool } from './DeviceTool';
import { LocationTool } from './LocationTool';
import { NotifyTool } from './NotifyTool';

export class ToolRegistry {
  static getDefinitions(): ToolDefinition[] {
    return [
      BashTool.getDefinition(),
      UiTool.getDefinition(),
      RunCodeTool.getDefinition(),
      RemoteBashTool.getDefinition(),
      RemoteAdbTool.getDefinition(),
      CalendarTool.getDefinition(),
      PublicFileTool.getDefinition(),
      TorchTool.getDefinition(),
      DeviceTool.getDefinition(),
      LocationTool.getDefinition(),
      NotifyTool.getDefinition()
    ];
  }

  private static async dispatchTool(id: string, name: string, args: Record<string, Object>): Promise<ToolResult> {
    switch (name) {
      case 'bash':
        return await BashTool.execute(id, args);
      case 'ui':
        return await UiTool.execute(id, args);
      case 'run_code':
      case 'offline_code':
        return await RunCodeTool.execute(id, args);
      case 'remote_bash':
        return await RemoteBashTool.execute(id, args);
      case 'remote_adb':
        return await RemoteAdbTool.execute(id, args);
      case 'calendar':
        return await CalendarTool.execute(id, args);
      case 'files':
        return await PublicFileTool.execute(id, args);
      case 'torch':
        return await TorchTool.execute(id, args);
      case 'device':
        return await DeviceTool.execute(id, args);
      case 'location':
        return await LocationTool.execute(id, args);
      case 'notify':
        return await NotifyTool.execute(id, args);
      default:
        return {
          toolCallId: id,
          toolName: name,
          output: '',
          error: `Unknown tool: ${name}`,
          isError: true
        };
    }
  }

  /**
   * Executes a native privileged tool directly without legacy pipeline wrapping or pre-truncation.
   * Used by DshToolBridge so DeepSeek Harness manages spill/truncation and stdio cleanly.
   */
  static async executeRaw(toolCall: ToolCall): Promise<ToolResult> {
    const id = toolCall.id;
    const name = toolCall.function.name;
    const rawArgs = toolCall.function.arguments;

    let parsedArgs: Record<string, Object> = {};
    if (rawArgs && rawArgs.trim().length > 0) {
      try {
        parsedArgs = JSON.parse(rawArgs) as Record<string, Object>;
      } catch (err) {
        return {
          toolCallId: id,
          toolName: name,
          output: '',
          error: `Failed to parse tool arguments JSON: ${err}`,
          isError: true
        };
      }
    }

    try {
      return await ToolRegistry.dispatchTool(id, name, parsedArgs);
    } catch (toolEx) {
      return {
        toolCallId: id,
        toolName: name,
        output: '',
        error: `Tool exception: ${toolEx}`,
        isError: true
      };
    }
  }
}
