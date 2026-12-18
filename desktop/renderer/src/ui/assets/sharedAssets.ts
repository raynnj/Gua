import avatar0 from '@shared/avatars/avatar_0.svg';
import avatar1 from '@shared/avatars/avatar_1.svg';
import avatar2 from '@shared/avatars/avatar_2.svg';
import avatar3 from '@shared/avatars/avatar_3.svg';
import avatar4 from '@shared/avatars/avatar_4.svg';
import avatar5 from '@shared/avatars/avatar_5.svg';
import avatar6 from '@shared/avatars/avatar_6.svg';
import avatar7 from '@shared/avatars/avatar_7.svg';
import avatarManifest from '@shared/avatars/manifest.json';

import emojiHeart from '@shared/emojis/heart.svg';
import emojiDoge from '@shared/emojis/doge.svg';
import emojiFire from '@shared/emojis/fire.svg';
import emojiGg from '@shared/emojis/gg.svg';
import emojiManifest from '@shared/emojis/manifest.json';

export interface PresetAvatarMeta {
  id: number;
  key: string;
  label: string;
  src: string;
}

const AVATAR_SRCS = [avatar0, avatar1, avatar2, avatar3, avatar4, avatar5, avatar6, avatar7];

export const PRESET_AVATARS: PresetAvatarMeta[] = avatarManifest.avatars.map((item) => ({
  id: item.id,
  key: item.key,
  label: item.label,
  src: AVATAR_SRCS[item.id] ?? avatar0,
}));

export function getAvatarSrc(avatarId: number): string {
  const safeIdx = Number.isInteger(avatarId) && avatarId >= 0 && avatarId < AVATAR_SRCS.length ? avatarId : 0;
  return AVATAR_SRCS[safeIdx];
}

export interface CustomEmojiMeta {
  code: string;
  label: string;
  src: string;
}

const EMOJI_SRC_MAP: Record<string, string> = {
  heart: emojiHeart,
  doge: emojiDoge,
  fire: emojiFire,
  gg: emojiGg,
};

export const CUSTOM_EMOJIS: CustomEmojiMeta[] = emojiManifest.emojis.map((item) => ({
  code: item.code,
  label: item.label,
  src: EMOJI_SRC_MAP[item.code] ?? '',
}));

export function getEmojiByCode(code: string): CustomEmojiMeta | undefined {
  return CUSTOM_EMOJIS.find((e) => e.code === code);
}
