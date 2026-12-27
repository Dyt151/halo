import { useEffect, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { useClipStore } from "./store/useClipStore";
import {
  onClipboardChanged,
  onConfigChanged,
  onHistoryDeleted,
  onSyncCompleted,
} from "./lib/events";
import { isPanelWindow, isPinWindow, isTrayPanelWindow, isVoiceCmdWindow } from "./lib/windows";
import { useDisplayPreferences } from "./lib/useDisplayPreferences";
import { getDialog } from "./lib/dialog";
import { isTextEditing, isTextEditingAt } from "./lib/focus";
import Panel from "./windows/Panel";
import TrayPanel from "./windows/TrayPanel";
import VoiceCmdBar from "./windows/VoiceCmdBar";
import PinImageWindow from "./windows/PinImageWindow";
import DialogHost from "./components/DialogHost";

function useThemeSync() {
  const theme = useClipStore((s) => s.config?.theme);
  useEffect(() => {
    const root = document.documentElement;
    const media = window.matchMedia("(prefers-color-scheme: light)");
    const apply = () => {
      const light = theme === "light" || (theme !== "dark" && media.matches);
      root.classList.toggle("light", light);
    };
    apply();
    media.addEventListener("change", apply);
    return () => media.removeEventListener("change", apply);
  }, [theme]);
}

/**
 * 轻量配置壳：供 `traypanel` 与 `cmdbar` 使用，绝不加载剪贴板历史/同步/模块数据，
 * 避免多个 WebView 重复在 JS 堆里缓存整份剪贴板历史。
 */
function LightweightShell({ kind }: { kind: "tray" | "cmd" }) {
  useDisplayPreferences();
  useThemeSync();
  const loadConfig = useClipStore((s) => s.loadConfig);

  useEffect(() => {
    void loadConfig();
    const unsub = onConfigChanged(() => void loadConfig());
    return () => {
      void unsub.then((fn) => fn());
    };
  }, [loadConfig]);

  return (
    <>
      {kind === "tray" ? <TrayPanel /> : <VoiceCmdBar />}
      <DialogHost />
    </>
  );
}

/**
 * 剪贴板面板壳：仅在 `panel` 窗口按需挂载历史、事件订阅与 ⌘Z 撤销逻辑。
 */
function PanelShell() {
  useDisplayPreferences();
  useThemeSync();
  const refresh = useClipStore((s) => s.refresh);
  const loadConfig = useClipStore((s) => s.loadConfig);
  const applyClipboardChanged = useClipStore((s) => s.applyClipboardChanged);
  const undo = useClipStore((s) => s.undo);
  const redo = useClipStore((s) => s.redo);

  useEffect(() => {
    void refresh();
    void loadConfig();

    const unlisteners: Promise<() => void>[] = [
      onClipboardChanged((item) => applyClipboardChanged(item)),
      onHistoryDeleted(() => void refresh()),
      onConfigChanged(() => {
        void loadConfig();
        void refresh();
      }),
      onSyncCompleted(() => void refresh()),
    ];

    return () => {
      void Promise.all(unlisteners).then((fns) => fns.forEach((fn) => fn()));
    };
  }, [refresh, loadConfig, applyClipboardChanged]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (!(e.metaKey || e.ctrlKey) || e.key.toLowerCase() !== "z") return;
      if (getDialog()) return;
      if (isTextEditingAt(e.target as Element | null)) return;
      e.preventDefault();
      if (e.shiftKey) void redo();
      else void undo();
    };

    const runMenuCommand = (kind: "undo" | "redo") => {
      if (isTextEditing()) {
        document.execCommand(kind);
        return;
      }
      if (getDialog()) return;
      void (kind === "undo" ? undo() : redo());
    };
    const unlisteners = [
      listen("halo://menu-undo", () => runMenuCommand("undo")),
      listen("halo://menu-redo", () => runMenuCommand("redo")),
    ];
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("keydown", onKey);
      void Promise.all(unlisteners).then((fns) => fns.forEach((fn) => fn()));
    };
  }, [undo, redo]);

  return (
    <>
      <Panel />
      <DialogHost />
    </>
  );
}

/**
 * 应用入口：按窗口标签严格分流（旧版独立设置窗口已全面迁至 macOS「系统设置 → Halo」）。
 */
export default function App() {
  const [kind] = useState(() => {
    if (isPinWindow()) return "pin" as const;
    if (isTrayPanelWindow()) return "tray" as const;
    if (isVoiceCmdWindow()) return "cmd" as const;
    if (isPanelWindow()) return "panel" as const;
    return "panel" as const;
  });

  if (kind === "pin") return <PinImageWindow />;
  if (kind === "tray" || kind === "cmd") return <LightweightShell kind={kind} />;
  return <PanelShell />;
}
