import { useEffect, useMemo, useRef } from "react";
import { convertFileSrc } from "@tauri-apps/api/core";
import type { ClipItem as ClipItemType } from "../lib/types";
import { fileBasename, formatRelativeTime, formatSize, typeLabel } from "../lib/format";
import { sanitizeHtml } from "../lib/sanitize";
import { Btn, CloseButton, Kbd } from "./ui";

/**
 * 全文查看浮层（评审 U8）。
 *
 * 卡片高度固定 220px，长文本只能 `line-clamp-9` 硬切，用户没有任何入口看到
 * 完整内容。这里给一个只读的全文视图：富文本走同一套白名单消毒，纯文本保留
 * 换行；底部给「复制」「回贴」两个动作，避免看完还要回去找卡片。
 */
export default function ClipDetail({
  clip,
  onClose,
  onCopy,
  onCopyOcr,
  onPinToScreen,
  onPaste,
}: {
  clip: ClipItemType;
  onClose: () => void;
  onCopy: () => void;
  onCopyOcr?: () => void;
  onPinToScreen?: () => void;
  onPaste: () => void;
}) {
  const isEncrypted =
    (clip.content.kind === "text" || clip.content.kind === "html") &&
    clip.content.value.startsWith("halo-enc:v1:");
  const html = useMemo(
    () => (clip.content.kind === "html" && !isEncrypted ? sanitizeHtml(clip.content.value) : ""),
    [clip, isEncrypted],
  );
  const rawText =
    clip.content.kind === "text" || clip.content.kind === "html"
      ? clip.content.value
      : clip.preview;
  const text = isEncrypted
    ? "该条目已在本地加密存储，点击下方「复制」或「回贴」时自动解密。"
    : rawText;
  const dialogRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    // 焦点管理（评审 U5）：打开时把焦点移入对话框，Tab 在框内循环，
    // 关闭时归还到触发元素 —— 否则键盘 / 读屏用户会滞留在背景卡片上。
    const previouslyFocused = document.activeElement as HTMLElement | null;
    const node = dialogRef.current;
    node?.focus();

    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        onClose();
      } else if (e.key === "Enter") {
        // 底部写着「回贴 ⏎」：这里必须真的能按。捕获相位拦下，
        // 否则事件会冒泡回面板，作用到「当前选中」的另一条记录。
        e.preventDefault();
        e.stopPropagation();
        onPaste();
      } else if (e.key === "Tab") {
        // 焦点陷阱：只在对话框内的可聚焦元素之间循环。
        if (!node) return;
        const focusables = Array.from(
          node.querySelectorAll<HTMLElement>(
            'button, [href], input, select, textarea, [tabindex]:not([tabindex="-1"])',
          ),
        ).filter((el) => !el.hasAttribute("disabled"));
        if (focusables.length === 0) {
          e.preventDefault();
          return;
        }
        const first = focusables[0];
        const last = focusables[focusables.length - 1];
        const active = document.activeElement as HTMLElement | null;
        if (e.shiftKey) {
          if (active === first || active === node) {
            e.preventDefault();
            last.focus();
          }
        } else if (active === last) {
          e.preventDefault();
          first.focus();
        }
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => {
      window.removeEventListener("keydown", onKey, true);
      previouslyFocused?.focus?.();
    };
  }, [onClose, onPaste]);

  const meta = `${typeLabel(clip.content_type)} · ${formatSize(clip.size_bytes)} · ${formatRelativeTime(clip.created_at)}`;

  return (
    <div
      className="fixed inset-0 z-[55] flex items-center justify-center bg-black/40 p-[24px]"
      onClick={onClose}
    >
      <div
        ref={dialogRef}
        tabIndex={-1}
        className="menu flex h-full max-h-[560px] w-full max-w-[640px] flex-col rounded-[10px] p-0 shadow-modal outline-none"
        onClick={(e) => e.stopPropagation()}
        role="dialog"
        aria-modal="true"
        aria-label="查看完整内容"
      >
        <header className="flex h-[44px] shrink-0 items-center gap-[8px] border-b border-white/[0.08] px-[12px]">
          <span className="truncate text-[13px]/[18px] font-medium text-white">
            {clip.source_app ?? "剪贴板内容"}
          </span>
          <span className="shrink-0 text-[11px]/[14px] text-white/45">{meta}</span>
          <div className="ml-auto shrink-0">
            <CloseButton title="关闭（Esc）" onClick={onClose} />
          </div>
        </header>

        <div className="scroll-apple min-h-0 flex-1 overflow-y-auto px-[16px] py-[14px]">
          {clip.content.kind === "files" ? (
            <ul className="space-y-[4px]">
              {clip.content.value.map((f, i) => (
                <li
                  key={`${f}-${i}`}
                  className="break-all rounded-[5px] bg-white/[0.05] px-[8px] py-[5px] font-mono text-[12px]/[16px] text-white/75"
                >
                  {fileBasename(f)}
                </li>
              ))}
            </ul>
          ) : clip.content.kind === "image" ? (
            // 图片走 asset 协议（scope 已收敛到 $HOME/.halo），原图等比展示。
            <img
              src={convertFileSrc(clip.content.value.path)}
              alt={clip.preview || "剪贴板图片"}
              className="mx-auto max-h-[420px] max-w-full rounded-[6px] object-contain"
            />
          ) : html ? (
            <div
              className="clip-rich-preview whitespace-pre-wrap break-words text-[13px]/[1.6] text-preview"
              dangerouslySetInnerHTML={{ __html: html }}
            />
          ) : (
            <p className="whitespace-pre-wrap break-words text-[13px]/[1.6] text-preview">
              {text || "（空）"}
            </p>
          )}
        </div>

        <footer className="flex h-[48px] shrink-0 items-center gap-[8px] border-t border-white/[0.08] px-[12px]">
          <span className="text-[11px]/[14px] text-white/35">
            内容来自剪贴板，已按白名单过滤脚本与外部资源
          </span>
          <div className="ml-auto flex items-center gap-[8px]">
            {(clip.content.kind === "image" ||
              clip.content.kind === "text" ||
              clip.content.kind === "html") &&
              onPinToScreen && (
              <Btn size="sm" onClick={onPinToScreen}>
                贴到屏幕
              </Btn>
            )}
            {clip.content.kind === "image" && onCopyOcr && (
              <Btn size="sm" onClick={onCopyOcr}>
                提取文字
              </Btn>
            )}
            <Btn size="sm" onClick={onCopy}>
              复制
            </Btn>
            <Btn size="sm" variant="primary" onClick={onPaste}>
              回贴 <Kbd className="ml-[2px]">⏎</Kbd>
            </Btn>
          </div>
        </footer>
      </div>
    </div>
  );
}
