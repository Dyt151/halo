/**
 * 剪贴板条目的共享交互逻辑。
 *
 * 面板窗口与管理窗口的「历史」页都要用到同一套动作（回贴/复制/删除/置顶/收藏/
 * 标签/堆栈/模块动作）与右键菜单状态，抽成 hook 避免两处各写一份、行为漂移。
 */
import { useEffect, useState } from "react";
import { useClipStore } from "../store/useClipStore";
import { api } from "../lib/ipc";
import { onModuleStateChanged } from "../lib/events";
import { confirm } from "../lib/dialog";
import { errorMessage } from "../lib/errors";
import { matchesMime } from "../lib/mime";
import { toast, toastError } from "../lib/toast";
import type { ClipItem as ClipItemType, ContributionEntry } from "../lib/types";
import type { ContextMenuState, ModuleAction } from "../components/ClipContextMenu";

export function useClipActions() {
  const paste = useClipStore((s) => s.paste);
  const pastePlain = useClipStore((s) => s.pastePlain);
  const copy = useClipStore((s) => s.copy);
  const remove = useClipStore((s) => s.remove);
  const togglePin = useClipStore((s) => s.togglePin);
  const toggleFavorite = useClipStore((s) => s.toggleFavorite);
  const setClipTag = useClipStore((s) => s.setClipTag);
  const setError = useClipStore((s) => s.setError);
  const refresh = useClipStore((s) => s.refresh);
  // 标签全集来自后端 DISTINCT（评审 G2），不再从「当前已过滤的列表」里收集。
  const availableTags = useClipStore((s) => s.tags);
  const confirmOnDelete = useClipStore((s) => s.config?.confirm_on_delete) ?? true;

  const [menu, setMenu] = useState<ContextMenuState | null>(null);
  const [contributions, setContributions] = useState<ContributionEntry[]>([]);

  useEffect(() => {
    const load = () => {
      void api
        .listModuleContributions()
        .then(setContributions)
        .catch(() => setContributions([]));
    };
    load();
    // 模块启用/停用会改变右键菜单里的「模块动作」：跟着刷，否则要重开窗口才生效。
    const un = onModuleStateChanged(load);
    return () => void un.then((fn) => fn());
  }, []);

  const moduleActions: ModuleAction[] = menu
    ? contributions
        .filter((c) => c.contribution.type === "clipboard_action")
        .filter((c) =>
          matchesMime(
            menu.clip.content_type,
            c.contribution.type === "clipboard_action" ? c.contribution.mime : [],
          ),
        )
        .map((c) => ({
          module_id: c.module_id,
          module_name: c.module_name,
          label: c.contribution.type === "clipboard_action" ? c.contribution.label : c.module_name,
        }))
    : [];

  return {
    menu,
    setMenu,
    moduleActions,
    availableTags,
    openMenu: (e: React.MouseEvent, clip: ClipItemType) => {
      e.preventDefault();
      setMenu({ x: e.clientX, y: e.clientY, clip });
    },
    handlers: {
      onPaste: (clip: ClipItemType) => void paste(clip.id),
      onPastePlain: (clip: ClipItemType) => void pastePlain(clip.id),
      onCopy: (clip: ClipItemType) => void copy(clip.id),
      onCopyOcr: async (clip: ClipItemType): Promise<boolean> => {
        try {
          const text = await api.copyClipOcr(clip.id);
          if (!text) {
            toast("图片中未识别到文字", { tone: "info" });
            return false;
          }
          toast("已复制图中文字", { tone: "success" });
          return true;
        } catch (e) {
          setError(errorMessage(e, "识别文字失败"));
          toastError(e, "识别文字失败");
          return false;
        }
      },
      onPinToScreen: async (clip: ClipItemType): Promise<boolean> => {
        try {
          await api.pinImageToScreen(clip.id);
          return true;
        } catch (e) {
          setError(errorMessage(e, "贴图到屏幕失败"));
          toastError(e, "贴图到屏幕失败");
          return false;
        }
      },
      onTranslate: async (clip: ClipItemType): Promise<boolean> => {
        try {
          const ok = await api.translateClip(clip.id);
          if (!ok) {
            toast("未识别到可翻译文字", { tone: "info" });
            return false;
          }
          return true;
        } catch (e) {
          setError(errorMessage(e, "调用苹果翻译失败"));
          toastError(e, "调用苹果翻译失败");
          return false;
        }
      },
      onAskAi: async (clip: ClipItemType): Promise<boolean> => {
        try {
          await api.askAiClip(clip.id);
          return true;
        } catch (e) {
          setError(errorMessage(e, "调用 Gemini 失败"));
          toastError(e, "调用 Gemini 失败");
          return false;
        }
      },
      onAirDrop: async (clip: ClipItemType): Promise<boolean> => {
        try {
          await api.airDropClip(clip.id);
          return true;
        } catch (e) {
          setError(errorMessage(e, "隔空投送失败"));
          toastError(e, "隔空投送失败");
          return false;
        }
      },
      onShareToAlbum: async (clip: ClipItemType): Promise<boolean> => {
        try {
          await api.shareClipToAlbum(clip.id);
          return true;
        } catch (e) {
          setError(errorMessage(e, "发送到共享相簿失败"));
          toastError(e, "发送到共享相簿失败");
          return false;
        }
      },
      onDelete: async (clip: ClipItemType) => {
        // 删除是破坏性操作：确认键必须红色（评审 U2）。
        if (confirmOnDelete && !(await confirm("确定删除这条记录？", { danger: true }))) return;
        void remove(clip.id);
      },
      onTogglePin: (clip: ClipItemType, v: boolean) => void togglePin(clip.id, v),
      onToggleFavorite: (clip: ClipItemType, v: boolean) => void toggleFavorite(clip.id, v),
      onPushToStack: (clip: ClipItemType) => {
        void api
          .stackPush(clip.id)
          .then(() => toast("已加入堆栈"))
          .catch((e) => {
            setError(errorMessage(e, "加入堆栈失败"));
            toastError(e, "加入堆栈失败");
          });
      },
      onSetTag: (clip: ClipItemType, tag: string | null) => void setClipTag(clip.id, tag),
      onModuleAction: (moduleId: string, clip: ClipItemType) => {
        void api
          .invokeModule(moduleId, "module.clipboard_action", { clip })
          .then(() => refresh())
          .catch((e) => {
            setError(errorMessage(e, "模块执行失败"));
            toastError(e, "模块执行失败");
          });
      },
    },
  };
}
