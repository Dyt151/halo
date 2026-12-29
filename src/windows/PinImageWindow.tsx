import { useCallback, useEffect, useRef, useState } from "react";
import { convertFileSrc } from "@tauri-apps/api/core";
import { getCurrentWebviewWindow } from "@tauri-apps/api/webviewWindow";
import { api, type PinImagePayload } from "../lib/ipc";

const OPACITY_STEPS = [1, 0.78, 0.48] as const;
const MIN_SCALE = 0.25;
const MAX_SCALE = 4.0;

/**
 * 悬浮贴图与文字便签窗口（Snipaste 风格）：
 * - 拖拽空白/图片任意处移动窗口；
 * - 触控板双指与鼠标滚轮均采用连续阻尼缩放（25%–400%），不再跳档发飘；
 * - 悬停右上角出现极简操作胶囊（提字/存桌面/复制/透明度/全关/关闭）；
 * - 双击或按 Esc / ⌘W 立即关闭。
 */
export default function PinImageWindow() {
  const [payload, setPayload] = useState<PinImagePayload | null>(null);
  const [scale, setScale] = useState(1);
  const [opacityIdx, setOpacityIdx] = useState(0);
  const [hovered, setHovered] = useState(false);
  const [badge, setBadge] = useState<string | null>(null);

  const scaleRef = useRef(1);
  const payloadRef = useRef<PinImagePayload | null>(null);
  const badgeTimerRef = useRef<number | null>(null);
  const resizePendingRef = useRef<number | null>(null);

  const flashBadge = useCallback((text: string) => {
    setBadge(text);
    if (badgeTimerRef.current !== null) {
      window.clearTimeout(badgeTimerRef.current);
    }
    badgeTimerRef.current = window.setTimeout(() => {
      setBadge(null);
      badgeTimerRef.current = null;
    }, 1100);
  }, []);

  const closeSelf = useCallback(() => {
    void api.closePinWindow().catch(() => {
      void getCurrentWebviewWindow().close();
    });
  }, []);

  const closeAll = useCallback(() => {
    void api.closeAllPins().catch(() => closeSelf());
  }, [closeSelf]);

  const applyScale = useCallback(
    (nextRaw: number) => {
      const p = payloadRef.current;
      if (!p) return;
      const clamped = Math.max(MIN_SCALE, Math.min(MAX_SCALE, Math.round(nextRaw * 1000) / 1000));
      scaleRef.current = clamped;
      setScale(clamped);
      flashBadge(`${Math.round(clamped * 100)}%`);

      if (resizePendingRef.current !== null) {
        window.cancelAnimationFrame(resizePendingRef.current);
      }
      resizePendingRef.current = window.requestAnimationFrame(() => {
        resizePendingRef.current = null;
        void api.resizePinWindow(p.initial_width * clamped, p.initial_height * clamped);
      });
    },
    [flashBadge],
  );

  const copyContent = useCallback(async () => {
    const p = payloadRef.current;
    if (!p) return;
    try {
      await api.copyPinContent();
      flashBadge(p.kind === "text" ? "已复制文本" : "已复制图片");
    } catch {
      flashBadge("复制失败");
    }
  }, [flashBadge]);

  const copyOcr = useCallback(async () => {
    const p = payloadRef.current;
    if (!p) return;
    try {
      const text = await api.copyPinOcr();
      flashBadge(text ? "已复制图中文字" : "未识别到文字");
    } catch {
      flashBadge("识别失败");
    }
  }, [flashBadge]);

  const saveToDesktop = useCallback(async () => {
    try {
      await api.savePinImage();
      flashBadge("已存到桌面");
    } catch {
      flashBadge("保存失败");
    }
  }, [flashBadge]);

  const translatePin = useCallback(async () => {
    try {
      const ok = await api.pinTranslate();
      flashBadge(ok ? "已唤起苹果翻译" : "未识别到可译文字");
    } catch {
      flashBadge("翻译失败");
    }
  }, [flashBadge]);

  const askAiPin = useCallback(async () => {
    try {
      await api.pinAskAi();
      flashBadge("已发给 Gemini");
    } catch {
      flashBadge("调用失败");
    }
  }, [flashBadge]);

  const airDropPin = useCallback(async () => {
    try {
      await api.pinAirDrop();
      flashBadge("已唤起隔空投送");
    } catch {
      flashBadge("投送失败");
    }
  }, [flashBadge]);

  const shareToAlbumPin = useCallback(async () => {
    try {
      await api.pinShareToAlbum();
      flashBadge("已发往共享相簿");
    } catch {
      flashBadge("发送失败");
    }
  }, [flashBadge]);

  const cycleOpacity = useCallback(() => {
    setOpacityIdx((prev) => {
      const next = (prev + 1) % OPACITY_STEPS.length;
      flashBadge(`透明度 ${Math.round(OPACITY_STEPS[next] * 100)}%`);
      return next;
    });
  }, [flashBadge]);

  useEffect(() => {
    let active = true;
    void api
      .getPinImage()
      .then((data) => {
        if (!active) return;
        payloadRef.current = data;
        setPayload(data);
      })
      .catch(() => {
        if (active) closeSelf();
      });
    return () => {
      active = false;
      if (badgeTimerRef.current !== null) window.clearTimeout(badgeTimerRef.current);
      if (resizePendingRef.current !== null) window.cancelAnimationFrame(resizePendingRef.current);
    };
  }, [closeSelf]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape" || ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "w")) {
        e.preventDefault();
        closeSelf();
      } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "c") {
        // 文字便签若用户手动框选了部分文字，让系统复制选区。
        if (window.getSelection()?.toString()) return;
        e.preventDefault();
        void copyContent();
      } else if (e.key === "0") {
        e.preventDefault();
        applyScale(1);
      } else if (e.key === "+" || e.key === "=") {
        e.preventDefault();
        applyScale(scaleRef.current * 1.12);
      } else if (e.key === "-" || e.key === "_") {
        e.preventDefault();
        applyScale(scaleRef.current / 1.12);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [applyScale, closeSelf, copyContent]);

  useEffect(() => {
    const onWheel = (e: WheelEvent) => {
      const p = payloadRef.current;
      // 文字便签内容较长时保留原生滚轮上下滚动，按住 ⌘/Ctrl 滚轮才缩放窗口。
      if (p?.kind === "text" && !(e.metaKey || e.ctrlKey)) {
        return;
      }
      e.preventDefault();
      // 统一把行滚轮（鼠标）与像素滚轮（触控板）折算为连续阻尼因子，彻底告别触控板发飘。
      const rawDelta = e.deltaMode === 1 ? e.deltaY * 18 : e.deltaY;
      if (Math.abs(rawDelta) < 0.4) return;
      const clampedDelta = Math.max(-45, Math.min(45, -rawDelta));
      const factor = Math.exp(clampedDelta * 0.0032);
      applyScale(scaleRef.current * factor);
    };
    window.addEventListener("wheel", onWheel, { passive: false });
    return () => window.removeEventListener("wheel", onWheel);
  }, [applyScale]);

  const onMouseDown = useCallback((e: React.MouseEvent) => {
    if (e.button !== 0) return;
    const target = e.target as HTMLElement | null;
    if (target?.closest("[data-pin-control='true']")) return;
    // 文字便签里允许直接划选正文；拖顶部抓手或空白边框移动窗口。
    if (payloadRef.current?.kind === "text" && target?.closest("[data-pin-text-body='true']")) {
      return;
    }
    if (e.detail >= 2) return;
    void getCurrentWebviewWindow().startDragging();
  }, []);

  if (!payload) return null;

  const opacity = OPACITY_STEPS[opacityIdx];
  const isText = payload.kind === "text";

  return (
    <div
      className={
        isText
          ? "relative flex h-screen w-screen flex-col overflow-hidden rounded-[12px] border border-white/20 bg-[#18191d]/92 text-white shadow-2xl backdrop-blur-2xl"
          : "relative h-screen w-screen select-none overflow-hidden rounded-[10px] border border-white/20 bg-black/5"
      }
      style={{ opacity }}
      onMouseEnter={() => setHovered(true)}
      onMouseLeave={() => setHovered(false)}
      onMouseDown={onMouseDown}
      onDoubleClick={(e) => {
        const target = e.target as HTMLElement | null;
        if (target?.closest("[data-pin-control='true']")) return;
        if (isText && target?.closest("[data-pin-text-body='true']")) return;
        closeSelf();
      }}
      onContextMenu={(e) => e.preventDefault()}
    >
      {isText ? (
        <>
          <div className="flex h-[32px] shrink-0 cursor-move items-center gap-[6px] border-b border-white/[0.08] px-[12px] text-[11px]/[14px] text-white/50">
            <span className="h-[6px] w-[6px] rounded-full bg-amber-400/80" />
            <span className="truncate">{payload.source_app ?? "文字便签"}</span>
            <span className="ml-auto text-[10px] text-white/30">⌘滚轮缩放 · Esc 关闭</span>
          </div>
          <div
            data-pin-text-body="true"
            className="scroll-apple min-h-0 flex-1 select-text overflow-y-auto px-[14px] py-[10px] font-mono text-[12.5px]/[1.65] whitespace-pre-wrap break-words text-white/90"
            style={{ fontSize: `${Math.round(12.5 * Math.sqrt(scale) * 10) / 10}px` }}
          >
            {payload.text ?? ""}
          </div>
        </>
      ) : (
        <img
          src={convertFileSrc(payload.path)}
          alt="贴图"
          draggable={false}
          className="pointer-events-none h-full w-full object-contain"
        />
      )}

      {/* 悬停极简控制胶囊（平时完全隐藏；窄贴图自动折行不裁切） */}
      <div
        data-pin-control="true"
        className={`absolute right-[6px] top-[6px] flex max-w-[calc(100%-12px)] flex-wrap items-center justify-end gap-[2px] rounded-[14px] border border-white/15 bg-black/80 px-[6px] py-[3px] text-[11px]/[14px] text-white/90 shadow-lg backdrop-blur-md transition-opacity duration-150 ${
          hovered ? "opacity-100" : "pointer-events-none opacity-0"
        }`}
      >
        {!isText && (
          <button
            type="button"
            title="识别并复制图中文字"
            onClick={() => void copyOcr()}
            className="rounded-full px-[7px] py-[2px] hover:bg-white/15"
          >
            提字
          </button>
        )}
        <button
          type="button"
          title={isText ? "苹果原生翻译此便签" : "OCR 并用苹果原生翻译"}
          onClick={() => void translatePin()}
          className="rounded-full px-[7px] py-[2px] hover:bg-white/15"
        >
          翻译
        </button>
        <button
          type="button"
          title={isText ? "让 Gemini 解读此便签" : "把原图发给 Gemini 解读"}
          onClick={() => void askAiPin()}
          className="rounded-full px-[7px] py-[2px] text-sky-300 hover:bg-white/15"
        >
          问AI
        </button>
        {!isText && (
          <button
            type="button"
            title="通过隔空投送发送此贴图"
            onClick={() => void airDropPin()}
            className="rounded-full px-[7px] py-[2px] hover:bg-white/15"
          >
            投送
          </button>
        )}
        {!isText && (
          <button
            type="button"
            title="发送到共享相簿 / 照片"
            onClick={() => void shareToAlbumPin()}
            className="rounded-full px-[7px] py-[2px] hover:bg-white/15"
          >
            相簿
          </button>
        )}
        <button
          type="button"
          title={isText ? "复制全文（⌘C）" : "复制图片（⌘C）"}
          onClick={() => void copyContent()}
          className="rounded-full px-[7px] py-[2px] hover:bg-white/15"
        >
          复制
        </button>
        {!isText && (
          <button
            type="button"
            title="另存原图到桌面"
            onClick={() => void saveToDesktop()}
            className="rounded-full px-[7px] py-[2px] hover:bg-white/15"
          >
            存桌面
          </button>
        )}
        <button
          type="button"
          title="切换透明度（100% / 78% / 48%）"
          onClick={cycleOpacity}
          className="rounded-full px-[6px] py-[2px] tabular-nums hover:bg-white/15"
        >
          {Math.round(opacity * 100)}%
        </button>
        {Math.abs(scale - 1) > 0.03 && (
          <button
            type="button"
            title="还原 100%（0）"
            onClick={() => applyScale(1)}
            className="rounded-full px-[6px] py-[2px] tabular-nums text-amber-300 hover:bg-white/15"
          >
            1:1
          </button>
        )}
        <button
          type="button"
          title="一键关闭所有贴图"
          onClick={closeAll}
          className="rounded-full px-[6px] py-[2px] text-white/70 hover:bg-white/15 hover:text-white"
        >
          全关
        </button>
        <button
          type="button"
          title="关闭当前贴图（Esc / 双击）"
          onClick={closeSelf}
          className="flex h-[18px] w-[18px] items-center justify-center rounded-full text-white/80 hover:bg-red-500/80 hover:text-white"
        >
          ×
        </button>
      </div>

      {/* 缩放/操作瞬态反馈胶囊 */}
      {badge && (
        <div className="pointer-events-none absolute bottom-[10px] left-1/2 -translate-x-1/2 rounded-full border border-white/15 bg-black/75 px-[10px] py-[4px] text-[11px]/[14px] font-medium tabular-nums text-white shadow-md backdrop-blur-md">
          {badge}
        </div>
      )}
    </div>
  );
}
