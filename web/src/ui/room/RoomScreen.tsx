import { useEffect, useRef, useState } from 'react';
import {
  ArrowLeft,
  Download,
  FileText,
  HeadphoneOff,
  Headphones,
  Image as ImageIcon,
  Loader2,
  Mic,
  MicOff,
  Plus,
  Radio,
  SendHorizontal,
  Smile,
  X,
} from 'lucide-react';
import {
  MAX_TEXT_UTF8_BYTES,
  utf8ByteLength,
} from '../../core/protocol/messageValidator';
import {
  ChatItem,
  FileKinds,
  isFileChat,
  isTextChat,
} from '../../core/protocol/protocolModels';
import { CUSTOM_EMOJIS, getAvatarSrc } from '../assets/sharedAssets';
import { EmojiRichText } from '../components/EmojiRichText';
import { FloatingVoiceRail, VoiceMemberUi } from '../components/FloatingVoiceRail';
import { DanmakuEntry, LiveStage } from '../components/LiveStage';
import { ObsStreamModal } from '../components/ObsStreamModal';

interface RoomScreenProps {
  roomCode: string;
  myUid: string;
  micEnabled: boolean;
  deafened: boolean;
  liveVolume: number;
  voiceVolume: number;
  liveMuted: boolean;
  isBroadcastingLive: boolean;
  watchingStream: string | null;
  watchingHostName: string;
  livePlayError: string | null;
  fullscreenStage: boolean;
  danmakuEnabled: boolean;
  danmakuEntries: DanmakuEntry[];
  whipPushUrl: string | null;
  uploadingFile: boolean;
  members: VoiceMemberUi[];
  messages: ChatItem[];
  videoRef: React.RefObject<HTMLVideoElement | null>;
  onLeaveRoom: () => void;
  onToggleMic: () => void;
  onToggleDeafen: () => void;
  onLiveVolumeChange: (v: number) => void;
  onVoiceVolumeChange: (v: number) => void;
  onToggleLiveMute: () => void;
  onToggleFullscreen: () => void;
  onToggleDanmaku: () => void;
  onSendText: (text: string) => Promise<boolean>;
  onSendFile: (file: File) => Promise<void>;
  onToggleBroadcast: () => void;
  onWatchMember: (member: VoiceMemberUi) => void;
  onStopWatching: () => void;
}

function formatTime(ts: number): string {
  const d = new Date(ts);
  return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
}

function formatFileSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function RoomScreen(props: RoomScreenProps) {
  const [inputText, setInputText] = useState('');
  const [plusOpen, setPlusOpen] = useState(false);
  const [emojiOpen, setEmojiOpen] = useState(false);
  const [obsOpen, setObsOpen] = useState(false);
  const [railCollapsed, setRailCollapsed] = useState(false);
  const [lightboxUrl, setLightboxUrl] = useState<string | null>(null);
  const [draggingFile, setDraggingFile] = useState(false);

  const scrollRef = useRef<HTMLDivElement>(null);
  const imageInputRef = useRef<HTMLInputElement>(null);
  const fileInputRef = useRef<HTMLInputElement>(null);
  const textInputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    const el = scrollRef.current;
    if (el) {
      el.scrollTop = el.scrollHeight;
    }
  }, [props.messages.length]);

  const byteLen = utf8ByteLength(inputText);
  const showCounter = byteLen >= 500;
  const overLimit = byteLen > MAX_TEXT_UTF8_BYTES;
  const isWatching = Boolean(props.watchingStream);

  const handleSend = async () => {
    if (!inputText.trim() || overLimit) return;
    const ok = await props.onSendText(inputText);
    if (ok) {
      setInputText('');
      setEmojiOpen(false);
    }
  };

  const handleInsertEmoji = (code: string) => {
    setInputText((prev) => `${prev}::${code}::`);
    textInputRef.current?.focus();
  };

  const handlePaste = (e: React.ClipboardEvent<HTMLInputElement>) => {
    const items = e.clipboardData?.items;
    if (!items) return;
    for (const item of Array.from(items)) {
      if (item.kind === 'file') {
        const file = item.getAsFile();
        if (file) {
          e.preventDefault();
          void props.onSendFile(file);
          return;
        }
      }
    }
  };

  const handleDrop = (e: React.DragEvent<HTMLDivElement>) => {
    e.preventDefault();
    setDraggingFile(false);
    const file = e.dataTransfer?.files?.[0];
    if (file) {
      void props.onSendFile(file);
    }
  };

  return (
    <div
      className="h-full w-full flex flex-col bg-[#0d0f16] relative overflow-hidden"
      onDragOver={(e) => {
        e.preventDefault();
        setDraggingFile(true);
      }}
      onDragLeave={(e) => {
        if (e.currentTarget === e.target) setDraggingFile(false);
      }}
      onDrop={handleDrop}
    >
      {/* 顶栏：左上返回退房 + 纯房间号与在线人数；右侧仅麦克风与闭耳 */}
      <header className="shrink-0 h-13 px-3.5 py-2 bg-[#141722] border-b border-white/[0.07] flex items-center justify-between gap-3">
        <div className="flex items-center gap-2.5 min-w-0">
          <button
            type="button"
            onClick={props.onLeaveRoom}
            title="退出房间"
            className="w-9 h-9 rounded-xl hover:bg-white/[0.07] flex items-center justify-center text-slate-300 hover:text-white transition shrink-0"
          >
            <ArrowLeft className="w-5 h-5" />
          </button>
          <div className="flex items-center gap-2.5 min-w-0">
            <span className="text-[15px] font-semibold text-white truncate">
              {props.roomCode}
            </span>
            <span className="inline-flex items-center gap-1.5 text-xs text-slate-400 shrink-0">
              <span className="w-2 h-2 rounded-full bg-emerald-500" />
              <span>{props.members.length} 人在线</span>
            </span>
          </div>
        </div>

        <div className="flex items-center gap-2 shrink-0">
          <button
            type="button"
            onClick={props.onToggleMic}
            title={props.micEnabled ? '闭麦' : '开麦'}
            className={`w-9 h-9 rounded-xl flex items-center justify-center transition ${
              props.micEnabled
                ? 'bg-emerald-500/15 text-emerald-400 hover:bg-emerald-500/25'
                : 'bg-red-500/15 text-red-400 hover:bg-red-500/25'
            }`}
          >
            {props.micEnabled ? <Mic className="w-4 h-4" /> : <MicOff className="w-4 h-4" />}
          </button>
          <button
            type="button"
            onClick={props.onToggleDeafen}
            title={props.deafened ? '取消闭耳' : '闭耳'}
            className={`w-9 h-9 rounded-xl flex items-center justify-center transition ${
              props.deafened
                ? 'bg-red-500/15 text-red-400 hover:bg-red-500/25'
                : 'bg-white/[0.06] text-slate-300 hover:bg-white/[0.12]'
            }`}
          >
            {props.deafened ? (
              <HeadphoneOff className="w-4 h-4" />
            ) : (
              <Headphones className="w-4 h-4" />
            )}
          </button>
        </div>
      </header>

      {/* 主体：桌面宽屏看播自动左右分栏（左大屏直播 + 右 360px 聊天）；窄屏上下布局 */}
      <div
        className={`flex-1 min-h-0 flex overflow-hidden ${
          isWatching ? 'flex-col lg:flex-row' : 'flex-col'
        }`}
      >
        {isWatching && (
          <section className="shrink-0 w-full aspect-video lg:aspect-auto lg:flex-1 lg:min-w-0 lg:h-full bg-black border-b lg:border-b-0 lg:border-r border-white/[0.07]">
            <LiveStage
              hostName={props.watchingHostName}
              streamUrl={props.watchingStream}
              playError={props.livePlayError}
              liveVolume={props.liveVolume}
              voiceVolume={props.voiceVolume}
              liveMuted={props.liveMuted}
              micEnabled={props.micEnabled}
              fullscreen={props.fullscreenStage}
              danmakuEnabled={props.danmakuEnabled}
              danmakuEntries={props.danmakuEntries}
              members={props.members}
              watchingStream={props.watchingStream}
              videoRef={props.videoRef}
              onClose={props.onStopWatching}
              onLiveVolumeChange={props.onLiveVolumeChange}
              onVoiceVolumeChange={props.onVoiceVolumeChange}
              onToggleLiveMute={props.onToggleLiveMute}
              onToggleMic={props.onToggleMic}
              onToggleFullscreen={props.onToggleFullscreen}
              onToggleDanmaku={props.onToggleDanmaku}
              onSendDanmakuText={(txt) => void props.onSendText(txt)}
              onSwitchMember={props.onWatchMember}
            />
          </section>
        )}

        {/* 聊天区域 */}
        <section
          className={`min-h-0 flex flex-col bg-[#0d0f16] relative ${
            isWatching ? 'flex-1 lg:flex-none lg:w-[360px] xl:w-[380px]' : 'flex-1'
          }`}
        >
          {/* 消息列表 + 右侧浮动语音列（严格限定在消息区内部，绝不遮挡底部输入框） */}
          <div className="flex-1 min-h-0 relative overflow-hidden flex flex-col">
            <div
              ref={scrollRef}
              className="flex-1 min-h-0 overflow-y-auto gua-scroll px-4 py-4 pr-14"
            >
              <div className="max-w-3xl mx-auto space-y-3.5">
                {props.messages.length === 0 ? (
                  <div className="py-16 text-center text-xs text-slate-500">
                    发一条消息或直接开麦聊天吧
                  </div>
                ) : (
                  props.messages.map((item) => (
                    <MessageRow
                      key={item.id}
                      item={item}
                      isMe={item.uid === props.myUid}
                      onImageClick={(url) => setLightboxUrl(url)}
                    />
                  ))
                )}
              </div>
            </div>

            <div className="absolute right-2.5 top-3 z-20">
              <FloatingVoiceRail
                members={props.members}
                watchingStream={props.watchingStream}
                collapsed={railCollapsed}
                onToggleCollapsed={() => setRailCollapsed((p) => !p)}
                onMemberClick={props.onWatchMember}
              />
            </div>
          </div>

          {/* + 展开折叠面板（图片 / 文件 / 开播） */}
          {plusOpen && (
            <div className="shrink-0 px-4 py-3 bg-[#141722] border-t border-white/[0.07]">
              <div className="max-w-3xl mx-auto grid grid-cols-3 gap-2.5">
                <button
                  type="button"
                  onClick={() => {
                    setPlusOpen(false);
                    imageInputRef.current?.click();
                  }}
                  className="py-2.5 px-3 rounded-xl bg-[#1c2030] hover:bg-[#252b40] border border-white/[0.06] flex items-center justify-center gap-2 text-xs text-slate-200 transition"
                >
                  <ImageIcon className="w-4 h-4 text-sky-400" />
                  <span>图片</span>
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setPlusOpen(false);
                    fileInputRef.current?.click();
                  }}
                  className="py-2.5 px-3 rounded-xl bg-[#1c2030] hover:bg-[#252b40] border border-white/[0.06] flex items-center justify-center gap-2 text-xs text-slate-200 transition"
                >
                  <FileText className="w-4 h-4 text-amber-400" />
                  <span>文件</span>
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setPlusOpen(false);
                    setObsOpen(true);
                  }}
                  className="py-2.5 px-3 rounded-xl bg-[#1c2030] hover:bg-[#252b40] border border-white/[0.06] flex items-center justify-center gap-2 text-xs text-slate-200 transition"
                >
                  <Radio
                    className={`w-4 h-4 ${
                      props.isBroadcastingLive ? 'text-red-400 animate-pulse' : 'text-red-400'
                    }`}
                  />
                  <span>{props.isBroadcastingLive ? '直播中' : '开播'}</span>
                </button>
              </div>
            </div>
          )}

          {/* 自定义表情选择器 */}
          {emojiOpen && (
            <div className="shrink-0 px-4 py-2.5 bg-[#141722] border-t border-white/[0.07]">
              <div className="max-w-3xl mx-auto flex items-center gap-2 flex-wrap">
                {CUSTOM_EMOJIS.map((emoji) => (
                  <button
                    key={emoji.code}
                    type="button"
                    onClick={() => handleInsertEmoji(emoji.code)}
                    className="px-2.5 py-1.5 rounded-xl bg-[#1c2030] hover:bg-[#272d44] flex items-center gap-1.5 text-xs text-slate-300 transition"
                  >
                    <img src={emoji.src} alt={emoji.label} className="w-5 h-5 object-contain" />
                    <span>{emoji.label}</span>
                  </button>
                ))}
              </div>
            </div>
          )}

          {/* 底部输入栏 */}
          <div className="shrink-0 px-3.5 py-2.5 bg-[#141722] border-t border-white/[0.07]">
            <div className="max-w-3xl mx-auto flex items-center gap-2">
              <button
                type="button"
                onClick={() => {
                  setEmojiOpen(false);
                  setPlusOpen((p) => !p);
                }}
                title="更多"
                className={`w-9 h-9 rounded-xl flex items-center justify-center transition shrink-0 ${
                  plusOpen
                    ? 'bg-indigo-500/25 text-indigo-300'
                    : 'bg-white/[0.06] hover:bg-white/[0.12] text-slate-300 hover:text-white'
                }`}
              >
                <Plus className={`w-5 h-5 transition-transform ${plusOpen ? 'rotate-45' : ''}`} />
              </button>

              <div className="flex-1 min-w-0 relative flex items-center">
                <input
                  ref={textInputRef}
                  type="text"
                  value={inputText}
                  onChange={(e) => setInputText(e.target.value)}
                  onPaste={handlePaste}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter' && !e.shiftKey) {
                      e.preventDefault();
                      void handleSend();
                    }
                  }}
                  placeholder={props.uploadingFile ? '正在上传...' : '说点什么…'}
                  className="w-full h-10 pl-3.5 pr-20 rounded-xl bg-[#0d0f16] border border-white/10 text-sm text-white placeholder-slate-500 focus:outline-none focus:border-indigo-500 transition"
                />
                {showCounter && (
                  <span
                    className={`absolute right-10 text-[11px] font-mono tabular-nums ${
                      overLimit ? 'text-red-400' : 'text-amber-400'
                    }`}
                  >
                    {byteLen}/{MAX_TEXT_UTF8_BYTES}
                  </span>
                )}
                <button
                  type="button"
                  onClick={() => {
                    setPlusOpen(false);
                    setEmojiOpen((p) => !p);
                  }}
                  title="表情"
                  className="absolute right-1.5 w-7 h-7 rounded-lg hover:bg-white/10 flex items-center justify-center text-slate-400 hover:text-white transition"
                >
                  <Smile className="w-4 h-4" />
                </button>
              </div>

              <button
                type="button"
                disabled={!inputText.trim() || overLimit || props.uploadingFile}
                onClick={() => void handleSend()}
                className="h-10 px-3.5 rounded-xl text-xs font-semibold text-white shrink-0 inline-flex items-center gap-1 transition active:scale-95 disabled:opacity-40"
                style={{ background: 'linear-gradient(135deg, #5865F2 0%, #7C5CFF 100%)' }}
              >
                {props.uploadingFile ? (
                  <Loader2 className="w-4 h-4 animate-spin" />
                ) : (
                  <SendHorizontal className="w-4 h-4" />
                )}
              </button>
            </div>
          </div>
        </section>
      </div>

      {/* 隐藏文件选择器 */}
      <input
        ref={imageInputRef}
        type="file"
        accept="image/*,video/*"
        className="hidden"
        onChange={(e) => {
          const file = e.target.files?.[0];
          e.target.value = '';
          if (file) void props.onSendFile(file);
        }}
      />
      <input
        ref={fileInputRef}
        type="file"
        className="hidden"
        onChange={(e) => {
          const file = e.target.files?.[0];
          e.target.value = '';
          if (file) void props.onSendFile(file);
        }}
      />

      {/* 拖拽上传覆盖提示 */}
      {draggingFile && (
        <div className="fixed inset-0 z-50 bg-indigo-950/60 backdrop-blur-sm border-2 border-dashed border-indigo-400 flex items-center justify-center pointer-events-none">
          <div className="px-5 py-3 rounded-2xl bg-[#141722] border border-indigo-400/40 text-sm text-indigo-100 font-medium">
            松开鼠标即可发送图片或文件
          </div>
        </div>
      )}

      {/* 图片大图预览 */}
      {lightboxUrl && (
        <div
          className="fixed inset-0 z-50 bg-black/85 backdrop-blur-sm flex items-center justify-center p-4"
          onClick={() => setLightboxUrl(null)}
        >
          <button
            type="button"
            onClick={() => setLightboxUrl(null)}
            className="absolute top-4 right-4 w-9 h-9 rounded-full bg-white/10 hover:bg-white/20 flex items-center justify-center text-white"
          >
            <X className="w-5 h-5" />
          </button>
          <img
            src={lightboxUrl}
            alt="预览"
            className="max-w-full max-h-full object-contain rounded-xl shadow-2xl"
            onClick={(e) => e.stopPropagation()}
          />
        </div>
      )}

      {/* 房内 OBS 开播弹窗 */}
      <ObsStreamModal
        open={obsOpen}
        whipUrl={props.whipPushUrl}
        isBroadcasting={props.isBroadcastingLive}
        onToggleBroadcast={props.onToggleBroadcast}
        onClose={() => setObsOpen(false)}
      />
    </div>
  );
}

function MessageRow({
  item,
  isMe,
  onImageClick,
}: {
  item: ChatItem;
  isMe: boolean;
  onImageClick: (url: string) => void;
}) {
  return (
    <div className="flex items-start gap-2.5">
      <img
        src={getAvatarSrc(item.avatar)}
        alt={item.name}
        className="w-8 h-8 rounded-full object-cover shrink-0 mt-0.5"
      />
      <div className="min-w-0 flex-1">
        <div className="flex items-baseline gap-2">
          <span className={`text-xs font-semibold ${isMe ? 'text-indigo-300' : 'text-slate-200'}`}>
            {item.name}
          </span>
          <span className="text-[11px] text-slate-500">{formatTime(item.ts)}</span>
        </div>

        <div className="mt-0.5">
          {isTextChat(item) && <EmojiRichText text={item.body.text} />}

          {isFileChat(item) && (item.body.kind === FileKinds.IMAGE || item.body.kind === FileKinds.GIF) && (
            <button
              type="button"
              onClick={() => onImageClick(item.body.url)}
              className="mt-1 block rounded-xl overflow-hidden border border-white/10 bg-[#141722] hover:opacity-95 transition max-w-xs"
            >
              <img
                src={item.body.url}
                alt={item.body.fileName}
                loading="lazy"
                className="max-h-64 max-w-full object-cover"
              />
            </button>
          )}

          {isFileChat(item) && item.body.kind === FileKinds.VIDEO && (
            <video
              src={item.body.url}
              controls
              preload="metadata"
              className="mt-1 max-w-xs max-h-64 rounded-xl border border-white/10 bg-black"
            />
          )}

          {isFileChat(item) && item.body.kind === FileKinds.FILE && (
            <a
              href={item.body.url}
              target="_blank"
              rel="noreferrer"
              download={item.body.fileName}
              className="mt-1 inline-flex items-center gap-2.5 px-3 py-2 rounded-xl bg-[#141722] hover:bg-[#1c2030] border border-white/10 transition max-w-xs"
            >
              <FileText className="w-5 h-5 text-amber-400 shrink-0" />
              <div className="min-w-0 flex-1">
                <div className="text-xs font-medium text-slate-200 truncate">
                  {item.body.fileName}
                </div>
                <div className="text-[11px] text-slate-400">{formatFileSize(item.body.size)}</div>
              </div>
              <Download className="w-4 h-4 text-slate-400 shrink-0" />
            </a>
          )}
        </div>
      </div>
    </div>
  );
}
