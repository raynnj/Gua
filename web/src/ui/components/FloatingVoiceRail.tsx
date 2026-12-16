import { ChevronDown, ChevronUp } from 'lucide-react';
import { getAvatarSrc } from '../assets/sharedAssets';

export interface VoiceMemberUi {
  uid: string;
  name: string;
  avatarId: number;
  isMe: boolean;
  isSpeaking: boolean;
  liveStream: string | null;
}

interface FloatingVoiceRailProps {
  members: VoiceMemberUi[];
  watchingStream: string | null;
  collapsed: boolean;
  onToggleCollapsed: () => void;
  onMemberClick: (member: VoiceMemberUi) => void;
  onlyLive?: boolean;
}

/**
 * 右侧紧凑毛玻璃浮动语音列：
 * - 严格定位在消息列表区域内部，绝不遮挡底部输入框
 * - 带直播红标头像点击直接拉流或切换主播视角
 */
export function FloatingVoiceRail({
  members,
  watchingStream,
  collapsed,
  onToggleCollapsed,
  onMemberClick,
  onlyLive = false,
}: FloatingVoiceRailProps) {
  const displayMembers = onlyLive ? members.filter((m) => m.liveStream) : members;
  if (displayMembers.length === 0) return null;

  if (collapsed && !onlyLive) {
    return (
      <div className="glass-rail rounded-2xl p-1.5 flex flex-col items-center shadow-xl">
        <button
          type="button"
          onClick={onToggleCollapsed}
          title="展开在线成员"
          className="w-8 h-8 rounded-xl hover:bg-white/10 flex flex-col items-center justify-center text-slate-200 transition"
        >
          <span className="text-[11px] font-semibold leading-none">{displayMembers.length}</span>
          <ChevronDown className="w-3.5 h-3.5 text-slate-400 mt-0.5" />
        </button>
      </div>
    );
  }

  return (
    <div className="glass-rail rounded-2xl p-1.5 flex flex-col items-center gap-2 shadow-xl max-h-[calc(100%-1.5rem)] overflow-y-auto gua-scroll">
      {displayMembers.map((member) => {
        const isLive = Boolean(member.liveStream);
        const isWatching = isLive && watchingStream === member.liveStream;
        return (
          <button
            key={member.uid}
            type="button"
            onClick={() => onMemberClick(member)}
            title={`${member.name}${isLive ? ' · 正在直播（点击观看）' : ''}`}
            className={`relative w-8 h-8 rounded-full transition transform hover:scale-105 shrink-0 ${
              member.isSpeaking ? 'speaking-ring' : ''
            } ${isWatching ? 'ring-2 ring-indigo-400' : ''}`}
          >
            <img
              src={getAvatarSrc(member.avatarId)}
              alt={member.name}
              className="w-8 h-8 rounded-full object-cover"
            />
            {isLive && (
              <span className="absolute -bottom-0.5 -right-0.5 w-3 h-3 rounded-full bg-red-500 ring-2 ring-[#141722]" />
            )}
          </button>
        );
      })}

      {!onlyLive && (
        <button
          type="button"
          onClick={onToggleCollapsed}
          title="折叠成员列"
          className="w-7 h-5 rounded-lg hover:bg-white/10 flex items-center justify-center text-slate-400 hover:text-slate-200 transition shrink-0"
        >
          <ChevronUp className="w-3.5 h-3.5" />
        </button>
      )}
    </div>
  );
}
