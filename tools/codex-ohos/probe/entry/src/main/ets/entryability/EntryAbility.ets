// SPDX-License-Identifier: Apache-2.0
import { UiTransfer } from '../pages/UiTransfer';
import UIAbility from '@ohos.app.ability.UIAbility';
import type window from '@ohos.window';
import probe from 'libswaiprobe.so';

export default class EntryAbility extends UIAbility {
  onWindowStageCreate(stage: window.WindowStage): void {
    stage.loadContent('pages/Index');
  }

  onDestroy(): void {
    UiTransfer.shutdown();
    probe.term('stop', '', '');
    probe.stop();
  }
}
