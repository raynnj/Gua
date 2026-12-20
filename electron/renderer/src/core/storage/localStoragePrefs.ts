import { MAX_AVATAR_ID } from '../protocol/protocolModels';

export interface UserProfile {
  uid: string;
  nickname: string;
  avatarId: number;
  joinMicEnabled: boolean;
  liveVolume: number; // 0..1
  voiceVolume: number; // 0..100
  inputDeviceId: string; // '' 表示跟随系统默认麦克风
  outputDeviceId: string; // '' 表示跟随系统默认扬声器/耳机
}

const STORAGE_KEY = 'gua_user_profile_v1';

function generateShortUid(): string {
  const bytes = new Uint8Array(4);
  if (globalThis.crypto?.getRandomValues) {
    globalThis.crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < 4; i++) bytes[i] = Math.floor(Math.random() * 256);
  }
  const hex = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
  return `u_${hex}`;
}

export function loadUserProfile(): UserProfile {
  try {
    const raw = window.localStorage.getItem(STORAGE_KEY);
    if (raw) {
      const parsed = JSON.parse(raw) as Partial<UserProfile>;
      if (parsed.uid && typeof parsed.uid === 'string') {
        return {
          uid: parsed.uid,
          nickname: typeof parsed.nickname === 'string' && parsed.nickname.trim() ? parsed.nickname : '好友',
          avatarId:
            typeof parsed.avatarId === 'number' &&
            Number.isInteger(parsed.avatarId) &&
            parsed.avatarId >= 0 &&
            parsed.avatarId <= MAX_AVATAR_ID
              ? parsed.avatarId
              : 3,
          joinMicEnabled: typeof parsed.joinMicEnabled === 'boolean' ? parsed.joinMicEnabled : true,
          liveVolume: typeof parsed.liveVolume === 'number' ? Math.min(1, Math.max(0, parsed.liveVolume)) : 0.7,
          voiceVolume: typeof parsed.voiceVolume === 'number' ? Math.min(100, Math.max(0, parsed.voiceVolume)) : 100,
          inputDeviceId: typeof parsed.inputDeviceId === 'string' ? parsed.inputDeviceId : '',
          outputDeviceId: typeof parsed.outputDeviceId === 'string' ? parsed.outputDeviceId : '',
        };
      }
    }
  } catch {
    // ignore corrupted storage
  }

  const created: UserProfile = {
    uid: generateShortUid(),
    nickname: '好友',
    avatarId: 3,
    joinMicEnabled: true,
    liveVolume: 0.7,
    voiceVolume: 100,
    inputDeviceId: '',
    outputDeviceId: '',
  };
  saveUserProfile(created);
  return created;
}

export function saveUserProfile(profile: UserProfile): void {
  try {
    window.localStorage.setItem(STORAGE_KEY, JSON.stringify(profile));
  } catch {
    // ignore quota errors
  }
}
