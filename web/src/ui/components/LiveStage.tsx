import { useEffect, useRef, useState } from 'react';
import {
  Maximize2,
  Mic,
  MicOff,
  Minimize2,
  SlidersHorizontal,
  Volume2,
  VolumeX,
  X,
} from 'lucide-react';
import { ChatItem, isTextChat } from '../../core/protocol/protocolModels';
import { EmojiRichText } from './EmojiRichText';
import { FloatingVoiceRail, VoiceMemberUi } from './FloatingVoiceRail';

export interface DanmakuEntry {
  key: string;
  item: ChatItem;
  topPercent: number;
  durationSec: number;
}

interface LiveStageProps {
  hostName: string;
  streamUrl: string | null;
  playError: string | null;
  liveVolume: number; // 0..1
  voiceVolume: number; // 0..100
  liveMuted: boolean;
  micEnabled: boolean;
  fullscreen: boolean;
  danmakuEnabled: boolean;
  danmakuEntries: DanmakuEntry[];
  members: VoiceMemberUi[];
  watchingStream: string | null;
  videoRef: React.RefObject<HTMLVideoElement | null>;
  onClose: () => void;
  onLiveVolumeChange: (v: number) => void;
  onVoiceVolumeChange: (v: number) => void;
  onToggleLiveMute: () => void;
  onToggleMic: () => void;
  onToggleFullscreen: () => void;
  onToggleDanmaku: () => void;
  onSendDanmakuText: (text: string) => void;
  onSwitchMember: (member: VoiceMemberUi) => void;
}

export function LiveStage({
  hostName,
  playError,
  liveVolume,
  voiceVolume,
  liveMuted,
  micEnabled,
  fullscreen,
  danmakuEnabled,
  danmakuEntries,
  members,
  watchingStream,
  videoRef,
  onClose,
  onLiveVolumeChange,
  onVoiceVolumeChange,
  onToggleLiveMute,
  onToggleMic,
  onToggleFullscreen,
  onToggleDanmaku,
  onSendDanmakuText,
  onSwitchMember,
}: LiveStageProps) {
  const [showVolume, setShowVolume] = useState(false);
  const [quickText, setQuickText] = useState('');
  const stageRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && fullscreen) {
        onToggleFullscreen();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [fullscreen, onToggleFullscreen]);

  const handleQuickSend = () => {
    const trimmed = quickText.trim();
    if (!trimmed) return;
    onSendDanmakuText(trimmed);
    setQuickText('');
  };

  // 全屏弹幕层严格过滤非文字消息，仅消费 type === 'text'
  const textOnlyDanmaku = danmakuEntries.filter((entry) => isTextChat(entry.item));

  return (
    <div
      ref={stageRef}
      className={
        fullscreen
          ? 'fixed inset-0 z-40 bg-black flex flex-col overflow-hidden'
          : 'relative w-full h-full bg-black flex flex-col overflow-hidden'
      }
    >
      <video
        ref={videoRef}
        autoPlay
        playsInline
        className="w-full h-full object-contain bg-black"
      />

      {playError && (
        <div className="absolute inset-0 flex items-center justify-center bg-black/70 px-6 text-center pointer-events-none">
          <div className="max-w-xs text-sm text-slate-300 leading-relaxed">{playError}</div>
        </div>
      )}

      {/* 全屏弹幕层（严格仅渲染 text 消息） */}
      {fullscreen && danmakuEnabled && (
        <div className="absolute inset-0 overflow-hidden pointer-events-none z-10">
          {textOnlyDanmaku.map((entry) => (
            <div
              key={entry.key}
              className="gua-danmaku-item text-base font-semibold text-white flex items-center gap-1"
              style={{
                top: `${entry.topPercent}%`,
                animationDuration: `${entry.durationSec}s`,
              }}
            >
              <span className="text-indigo-200/90">{entry.item.name}：</span>
              {isTextChat(entry.item) && (
                <EmojiRichText
                  text={entry.item.body.text}
                  allowEnlargeSingle={false}
                  className="text-base font-semibold text-white"
                />
              )}
            </div>
          ))}
        </div>
      )}

      {/* 左上 LIVE + 主播名 */}
      <div className="absolute top-3 left-3 z-20 flex items-center gap-2 px-2.5 py-1 rounded-full bg-black/60 backdrop-blur-md border border-white/10">
        <span className="px-1.5 py-0.5 rounded text-[11px] font-bold bg-red-500 text-white tracking-wide">
          LIVE
        </span>
        <span className="text-xs font-medium text-white max-w-[140px] truncate">{hostName}</span>
      </div>

      {/* 右上关闭画面 */}
      <button
        type="button"
        onClick={onClose}
        title="关闭画面"
        className="absolute top-3 right-3 z-20 w-8 h-8 rounded-full bg-black/60 hover:bg-black/80 backdrop-blur-md border border-white/10 flex items-center justify-center text-slate-200 transition"
      >
        <X className="w-4 h-4" />
      </button>

      {/* 全屏模式右侧迷你浮动头像（一键切换主播） */}
      {fullscreen && (
        <div className="absolute right-3 top-1/2 -translate-y-1/2 z-20">
          <FloatingVoiceRail
            members={members}
            watchingStream={watchingStream}
            collapsed={false}
            onToggleCollapsed={() => {}}
            onMemberClick={onSwitchMember}
            onlyLive
          />
        </div>
      )}

      {/* 左下双轨独立音量抽屉 */}
      {showVolume && (
        <div className="absolute bottom-14 left-3 z-30 w-60 p-3.5 rounded-2xl bg-[#181c2a]/95 backdrop-blur-xl border border-white/10 shadow-2xl space-y-3">
          <div>
            <div className="flex items-center justify-between text-xs mb-1.5">
              <span className="text-slate-300">直播音量</span>
              <span className="text-indigo-300 font-mono tabular-nums">
                {Math.round(liveVolume * 100)}%
              </span>
            </div>
            <input
              type="range"
              min={0}
              max={100}
              value={Math.round(liveVolume * 100)}
              onChange={(e) => onLiveVolumeChange(Number(e.target.value) / 100)}
              className="w-full gua-slider"
            />
          </div>
          <div>
            <div className="flex items-center justify-between text-xs mb-1.5">
              <span className="text-slate-300">语音音量</span>
              <span className="text-emerald-300 font-mono tabular-nums">{voiceVolume}%</span>
            </div>
            <input
              type="range"
              min={0}
              max={100}
              value={voiceVolume}
              onChange={(e) => onVoiceVolumeChange(Number(e.target.value))}
              className="w-full gua-slider"
            />
          </div>
        </div>
      )}

      {/* 底部控制条 */}
      <div className="absolute bottom-0 inset-x-0 z-20 px-3 py-2.5 bg-gradient-to-t from-black/85 via-black/45 to-transparent flex items-center justify-between gap-2">
        <div className="flex items-center gap-2 shrink-0">
          <button
            type="button"
            onClick={() => setShowVolume((prev) => !prev)}
            className="h-8 px-2.5 rounded-lg bg-white/10 hover:bg-white/20 text-xs text-white flex items-center gap-1.5 transition"
          >
            <SlidersHorizontal className="w-3.5 h-3.5" />
            <span>双轨音量</span>
          </button>
          <button
            type="button"
            onClick={onToggleLiveMute}
            title={liveMuted ? '取消直播静音' : '静音直播'}
            className="w-8 h-8 rounded-lg bg-white/10 hover:bg-white/20 flex items-center justify-center text-white transition"
          >
            {liveMuted ? (
              <VolumeX className="w-4 h-4 text-red-400" />
            ) : (
              <Volume2 className="w-4 h-4" />
            )}
          </button>
          {fullscreen && (
            <button
              type="button"
              onClick={onToggleMic}
              title={micEnabled ? '闭麦' : '开麦'}
              className={`w-8 h-8 rounded-lg flex items-center justify-center transition ${
                micEnabled
                  ? 'bg-emerald-500/20 text-emerald-300 hover:bg-emerald-500/30'
                  : 'bg-red-500/25 text-red-300 hover:bg-red-500/35'
              }`}
            >
              {micEnabled ? <Mic className="w-4 h-4" /> : <MicOff className="w-4 h-4" />}
            </button>
          )}
        </div>

        {/* 全屏快捷弹幕输入 */}
        {fullscreen && (
          <div className="flex-1 max-w-md flex items-center gap-1.5">
            <input
              type="text"
              value={quickText}
              onChange={(e) => setQuickText(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'Enter') {
                  e.preventDefault();
                  handleQuickSend();
                }
              }}
              placeholder="发条弹幕..."
              className="flex-1 h-8 px-3 rounded-lg bg-black/60 border border-white/15 text-xs text-white placeholder-slate-400 focus:outline-none focus:border-indigo-400"
            />
            <button
              type="button"
              onClick={handleQuickSend}
              className="h-8 px-3 rounded-lg bg-indigo-500 hover:bg-indigo-400 text-xs font-medium text-white transition"
            >
              发送
            </button>
          </div>
        )}

        <div className="flex items-center gap-2 shrink-0">
          {fullscreen && (
            <button
              type="button"
              onClick={onToggleDanmaku}
              className={`h-8 px-2.5 rounded-lg text-xs transition border ${
                danmakuEnabled
                  ? 'bg-indigo-500/30 border-indigo-400/35 text-indigo-100 hover:bg-indigo-500/45'
                  : 'bg-white/10 border-white/10 text-slate-300 hover:bg-white/20'
              }`}
            >
              {danmakuEnabled ? '弹幕 开' : '弹幕 关'}
            </button>
          )}
          <button
            type="button"
            onClick={onToggleFullscreen}
            title={fullscreen ? '退出全屏' : '全屏观看'}
            className="w-8 h-8 rounded-lg bg-white/10 hover:bg-white/20 flex items-center justify-center text-white transition"
          >
            {fullscreen ? <Minimize2 className="w-4 h-4" /> : <Maximize2 className="w-4 h-4" />}
          </button>
        </div>
      </div>
    </div>
  );
}
