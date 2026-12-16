import { useState } from 'react';
import { Check, Copy, X } from 'lucide-react';

interface ObsStreamModalProps {
  open: boolean;
  whipUrl: string | null;
  isBroadcasting: boolean;
  onToggleBroadcast: () => void;
  onClose: () => void;
}

export function ObsStreamModal({
  open,
  whipUrl,
  isBroadcasting,
  onToggleBroadcast,
  onClose,
}: ObsStreamModalProps) {
  const [copied, setCopied] = useState(false);

  if (!open) return null;

  const handleCopy = async () => {
    if (!whipUrl) return;
    try {
      await navigator.clipboard.writeText(whipUrl);
      setCopied(true);
      setTimeout(() => setCopied(false), 1800);
    } catch {
      // ignore clipboard errors
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 bg-black/65 backdrop-blur-sm flex items-center justify-center p-4"
      onClick={onClose}
    >
      <div
        className="w-full max-w-md bg-[#181c2a] border border-white/10 rounded-2xl p-5 shadow-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="flex items-center justify-between">
          <h3 className="text-base font-semibold text-white">电脑开播</h3>
          <button
            type="button"
            onClick={onClose}
            className="w-8 h-8 rounded-lg hover:bg-white/10 flex items-center justify-center text-slate-400 hover:text-white transition"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        {whipUrl ? (
          <>
            <p className="mt-2.5 text-xs text-slate-400 leading-relaxed">
              在电脑 OBS「设置 → 推流」中将服务选为 <span className="text-slate-200 font-medium">WHIP</span>
              ，粘贴下方地址（Bearer Token 留空），再点击下方按钮通知房间内好友观看。
            </p>

            <div className="mt-3.5 p-3 rounded-xl bg-[#0d0f16] border border-white/10 flex items-center gap-2">
              <code className="flex-1 text-xs text-indigo-300 break-all font-mono select-all">
                {whipUrl}
              </code>
              <button
                type="button"
                onClick={handleCopy}
                className="px-3 py-1.5 rounded-lg bg-indigo-500/20 hover:bg-indigo-500/35 text-indigo-200 text-xs font-medium shrink-0 inline-flex items-center gap-1 transition"
              >
                {copied ? <Check className="w-3.5 h-3.5" /> : <Copy className="w-3.5 h-3.5" />}
                {copied ? '已复制' : '复制'}
              </button>
            </div>

            <div className="mt-4 flex items-center justify-end gap-2">
              <button
                type="button"
                onClick={onClose}
                className="h-9 px-4 rounded-xl bg-white/[0.06] hover:bg-white/[0.12] text-xs text-slate-300 transition"
              >
                关闭
              </button>
              <button
                type="button"
                onClick={onToggleBroadcast}
                className={`h-9 px-4 rounded-xl text-xs font-semibold text-white transition ${
                  isBroadcasting
                    ? 'bg-slate-600 hover:bg-slate-500'
                    : 'bg-red-500 hover:bg-red-400'
                }`}
              >
                {isBroadcasting ? '结束直播' : '开始直播'}
              </button>
            </div>
          </>
        ) : (
          <div className="mt-3 text-sm text-slate-400 leading-relaxed">
            当前版本尚未启用直播推流服务，请联系房主配置后重新构建。
          </div>
        )}
      </div>
    </div>
  );
}
