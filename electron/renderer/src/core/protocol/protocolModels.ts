export const PROTOCOL_VERSION = 1;
export const AVATAR_COUNT = 36;
export const MAX_AVATAR_ID = AVATAR_COUNT - 1;

export const PacketKinds = {
  PRESENCE: 'presence',
  CHAT: 'chat',
  SYNC_REQ: 'sync_req',
  SYNC_RES: 'sync_res',
} as const;

export type PacketKind = (typeof PacketKinds)[keyof typeof PacketKinds];

export const ChatTypes = {
  TEXT: 'text',
  FILE: 'file',
} as const;

export type ChatType = (typeof ChatTypes)[keyof typeof ChatTypes];

export const FileKinds = {
  IMAGE: 'image',
  GIF: 'gif',
  VIDEO: 'video',
  FILE: 'file',
} as const;

export type FileKind = (typeof FileKinds)[keyof typeof FileKinds];

export interface DcPacket<T = unknown> {
  v: number;
  k: string;
  uid: string;
  ts: number;
  d: T;
}

export interface PresenceData {
  name: string;
  avatar: number;
  joinedAt: number;
  liveStream?: string | null;
}

export interface TextBody {
  text: string;
}

export interface FileBody {
  kind: FileKind;
  url: string;
  fileName: string;
  mime: string;
  size: number;
  w?: number | null;
  h?: number | null;
  dur?: number | null;
}

export interface ChatData {
  id: string;
  name: string;
  avatar: number;
  type: ChatType;
  body: TextBody | FileBody;
}

export interface ChatItem {
  id: string;
  uid: string;
  ts: number;
  name: string;
  avatar: number;
  type: ChatType;
  body: TextBody | FileBody;
}

export interface SyncReqData {
  reqId: string;
  targetUid: string;
  sinceTs: number;
  limit: number;
}

export interface SyncResData {
  reqId: string;
  toUid: string;
  idx: number;
  tot: number;
  items: ChatItem[];
}

export interface PacketCodec {
  encode(packet: DcPacket): Uint8Array;
  decode(bytes: Uint8Array): DcPacket | null;
}

export class JsonPacketCodec implements PacketCodec {
  private readonly encoder = new TextEncoder();
  private readonly decoder = new TextDecoder();

  encode(packet: DcPacket): Uint8Array {
    return this.encoder.encode(JSON.stringify(packet));
  }

  decode(bytes: Uint8Array): DcPacket | null {
    try {
      const parsed = JSON.parse(this.decoder.decode(bytes));
      if (
        !parsed ||
        typeof parsed !== 'object' ||
        typeof parsed.v !== 'number' ||
        typeof parsed.k !== 'string' ||
        typeof parsed.uid !== 'string' ||
        typeof parsed.ts !== 'number' ||
        !parsed.d ||
        typeof parsed.d !== 'object'
      ) {
        return null;
      }
      return parsed as DcPacket;
    } catch {
      return null;
    }
  }
}

export function isTextChat(item: Pick<ChatItem, 'type' | 'body'>): item is ChatItem & { type: 'text'; body: TextBody } {
  return item.type === ChatTypes.TEXT && typeof (item.body as TextBody)?.text === 'string';
}

export function isFileChat(item: Pick<ChatItem, 'type' | 'body'>): item is ChatItem & { type: 'file'; body: FileBody } {
  return item.type === ChatTypes.FILE && typeof (item.body as FileBody)?.url === 'string';
}
