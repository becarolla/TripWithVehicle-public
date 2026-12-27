import { common } from '@kit.AbilityKit';

/**
 * 应用级上下文持有者：只在 EntryAbility 启动时挂载 UIAbilityContext，
 * 供 Preferences 仓储与 Location Kit 权限申请使用。
 */
class AppContextHolder {
  private context: common.UIAbilityContext | null = null;

  attach(context: common.UIAbilityContext): void {
    this.context = context;
  }

  get(): common.UIAbilityContext {
    if (this.context === null) {
      throw new Error('UIAbilityContext 尚未挂载');
    }
    return this.context;
  }

  has(): boolean {
    return this.context !== null;
  }
}

export const appContext: AppContextHolder = new AppContextHolder();
