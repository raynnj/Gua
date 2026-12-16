import { useState } from 'react';
import { Dices, Mic, MicOff } from 'lucide-react';
import { UserProfile } from '../../core/storage/localStoragePrefs';
import { getAvatarSrc, PRESET_AVATARS } from '../assets/sharedAssets';

interface JoinScreenProps {
  profile: UserProfile;
  onNicknameChange: (name: string) => void;
  onAvatarChange: (avatarId: number) => void;
  onJoinMicChange: (enabled: boolean) => void;
  onEnterRoom: (roomCode: string) => void;
}

const ROOM_WORDS = ['apex', 'gua', 'night', 'chill', 'dota', 'party', 'squad', 'boss'];

function generateRandomRoomCode(): string {
  const word = ROOM_WORDS[Math.floor(Math.random() * ROOM_WORDS.length)];
  const num = Math.floor(100 + Math.random() * 900);
  return `${word}-${num}`;
}

export function JoinScreen({
  profile,
  onNicknameChange,
  onAvatarChange,
  onJoinMicChange,
  onEnterRoom,
}: JoinScreenProps) {
  const [roomCode, setRoomCode] = useState('');

  const handleSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    const clean = roomCode.trim();
    if (!clean) return;
    onEnterRoom(clean);
  };

  return (
    <div className="h-full w-full flex items-center justify-center p-5 overflow-y-auto gua-scroll bg-[#0d0f16]">
      <form
        onSubmit={handleSubmit}
        className="w-full max-w-[400px] bg-[#141722] border border-white/[0.07] rounded-3xl p-7 shadow-2xl"
      >
        {/* 顶部已选头像 + 品牌名 */}
        <div className="flex flex-col items-center">
          <div className="w-20 h-20 rounded-full overflow-hidden ring-4 ring-indigo-500/30 shadow-lg">
            <img
              src={getAvatarSrc(profile.avatarId)}
              alt={profile.nickname}
              className="w-full h-full object-cover"
            />
          </div>
          <h1 className="mt-3 text-xl font-bold tracking-tight text-white">Gua</h1>
        </div>

        {/* 8 套本地预设头像 */}
        <div className="mt-5 grid grid-cols-4 gap-2.5">
          {PRESET_AVATARS.map((item) => {
            const selected = profile.avatarId === item.id;
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => onAvatarChange(item.id)}
                title={item.label}
                className={`aspect-square rounded-2xl overflow-hidden transition transform hover:scale-105 ${
                  selected
                    ? 'ring-2 ring-indigo-400 scale-[1.03]'
                    : 'opacity-75 hover:opacity-100'
                }`}
              >
                <img
                  src={item.src}
                  alt={item.label}
                  className="w-full h-full object-cover"
                />
              </button>
            );
          })}
        </div>

        {/* 昵称输入 */}
        <div className="mt-5">
          <input
            type="text"
            maxLength={16}
            value={profile.nickname}
            onChange={(e) => onNicknameChange(e.target.value)}
            placeholder="输入你的昵称"
            className="w-full h-11 px-4 rounded-xl bg-[#0d0f16] border border-white/10 text-center text-sm text-white placeholder-slate-500 focus:outline-none focus:border-indigo-500 transition"
          />
        </div>

        {/* 空白临时房间号 + 随机生成（不保留历史记录） */}
        <div className="mt-3 flex items-center gap-2">
          <input
            type="text"
            maxLength={32}
            value={roomCode}
            onChange={(e) => setRoomCode(e.target.value)}
            placeholder="输入临时房间号"
            autoComplete="off"
            className="flex-1 h-11 px-4 rounded-xl bg-[#0d0f16] border border-white/10 text-sm text-white placeholder-slate-500 focus:outline-none focus:border-indigo-500 transition"
          />
          <button
            type="button"
            onClick={() => setRoomCode(generateRandomRoomCode())}
            title="随机生成房间号"
            className="h-11 px-3.5 rounded-xl bg-[#1c2030] hover:bg-[#252a3f] border border-white/10 text-slate-300 hover:text-white text-xs font-medium inline-flex items-center gap-1.5 transition shrink-0"
          >
            <Dices className="w-4 h-4" />
            随机
          </button>
        </div>

        {/* 进房默认开麦开关 */}
        <div className="mt-4 px-3.5 py-2.5 rounded-xl bg-[#0d0f16]/70 border border-white/[0.06] flex items-center justify-between">
          <div className="flex items-center gap-2 text-sm text-slate-300">
            {profile.joinMicEnabled ? (
              <Mic className="w-4 h-4 text-emerald-400" />
            ) : (
              <MicOff className="w-4 h-4 text-slate-500" />
            )}
            <span>进房默认开麦</span>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={profile.joinMicEnabled}
            onClick={() => onJoinMicChange(!profile.joinMicEnabled)}
            className={`w-11 h-6 rounded-full relative transition ${
              profile.joinMicEnabled ? 'bg-indigo-500' : 'bg-white/15'
            }`}
          >
            <span
              className={`absolute top-0.5 w-5 h-5 rounded-full bg-white shadow transition-all ${
                profile.joinMicEnabled ? 'left-[22px]' : 'left-[2px]'
              }`}
            />
          </button>
        </div>

        {/* 进入房间按钮 */}
        <button
          type="submit"
          disabled={!roomCode.trim()}
          className="mt-5 w-full h-11 rounded-xl font-semibold text-sm text-white shadow-lg shadow-indigo-600/25 transition active:scale-[0.99] disabled:opacity-45 disabled:cursor-not-allowed"
          style={{ background: 'linear-gradient(135deg, #5865F2 0%, #7C5CFF 100%)' }}
        >
          进入房间
        </button>
      </form>
    </div>
  );
}
