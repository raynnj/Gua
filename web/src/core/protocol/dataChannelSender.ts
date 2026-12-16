import { DcPacket, PacketCodec, PacketKinds } from './protocolModels';
import { MAX_PACKET_UTF8_BYTES } from './messageValidator';

export const SendPriority = {
  HIGH: 0, // chat
  NORMAL: 1, // presence, sync_req
  LOW: 2, // sync_res
} as const;

export type SendPriorityLevel = (typeof SendPriority)[keyof typeof SendPriority];

interface QueuedItem {
  kind: string;
  priority: SendPriorityLevel;
  bytes: Uint8Array;
  minIntervalMs: number;
}

/**
 * 单一优先级限速发送队列（遵守 specs/protocol.md）：
 * - 上限 20 KB/s、30 包/秒
 * - 优先级：chat (HIGH) > presence / sync_req (NORMAL) > sync_res (LOW)
 * - presence 在队列中仅保留最新一条，旧心跳自动覆盖丢弃
 */
export class DataChannelSender {
  private readonly maxBytesPerSec = 20 * 1024;
  private readonly maxPacketsPerSec = 30;
  private readonly queues: [QueuedItem[], QueuedItem[], QueuedItem[]] = [[], [], []];
  private sentHistory: Array<{ ts: number; bytes: number }> = [];
  private timer: ReturnType<typeof setTimeout> | null = null;
  private running = false;
  private lastLowSendTs = 0;

  constructor(
    private readonly codec: PacketCodec,
    private readonly transportSend: (bytes: Uint8Array) => boolean,
    private readonly nowProvider: () => number = () => Date.now(),
  ) {}

  start(): void {
    this.running = true;
    this.scheduleNext(0);
  }

  stop(): void {
    this.running = false;
    if (this.timer !== null) {
      clearTimeout(this.timer);
      this.timer = null;
    }
    this.queues[0].length = 0;
    this.queues[1].length = 0;
    this.queues[2].length = 0;
    this.sentHistory = [];
  }

  enqueue(packet: DcPacket, priority: SendPriorityLevel, minIntervalMs = 0): boolean {
    const bytes = this.codec.encode(packet);
    if (bytes.length > MAX_PACKET_UTF8_BYTES) {
      return false;
    }

    const q = this.queues[priority];
    if (packet.k === PacketKinds.PRESENCE) {
      for (let i = q.length - 1; i >= 0; i--) {
        if (q[i].kind === PacketKinds.PRESENCE) {
          q.splice(i, 1);
        }
      }
    }

    q.push({ kind: packet.k, priority, bytes, minIntervalMs });
    if (this.running) {
      this.scheduleNext(0);
    }
    return true;
  }

  /**
   * 同步排空当前可发送的包（供单测与定时器循环共用）
   */
  drainOnce(): number {
    let sentCount = 0;
    while (true) {
      const now = this.nowProvider();
      this.pruneWindow(now);

      const next = this.peekNext(now);
      if (!next) break;

      const windowPackets = this.sentHistory.length;
      const windowBytes = this.sentHistory.reduce((acc, s) => acc + s.bytes, 0);
      if (windowPackets + 1 > this.maxPacketsPerSec || windowBytes + next.bytes.length > this.maxBytesPerSec) {
        break;
      }

      this.queues[next.priority].shift();
      const ok = this.transportSend(next.bytes);
      if (ok) {
        this.sentHistory.push({ ts: now, bytes: next.bytes.length });
        if (next.priority === SendPriority.LOW) {
          this.lastLowSendTs = now;
        }
        sentCount++;
      } else {
        // 传输暂不可用，放回队首等待下轮重试
        this.queues[next.priority].unshift(next);
        break;
      }
    }
    return sentCount;
  }

  private peekNext(now: number): QueuedItem | null {
    if (this.queues[SendPriority.HIGH].length > 0) {
      return this.queues[SendPriority.HIGH][0];
    }
    if (this.queues[SendPriority.NORMAL].length > 0) {
      return this.queues[SendPriority.NORMAL][0];
    }
    if (this.queues[SendPriority.LOW].length > 0) {
      const lowItem = this.queues[SendPriority.LOW][0];
      if (lowItem.minIntervalMs > 0 && now - this.lastLowSendTs < lowItem.minIntervalMs) {
        return null;
      }
      return lowItem;
    }
    return null;
  }

  private pruneWindow(now: number): void {
    const cutoff = now - 1000;
    while (this.sentHistory.length > 0 && this.sentHistory[0].ts < cutoff) {
      this.sentHistory.shift();
    }
  }

  private hasPending(): boolean {
    return this.queues[0].length > 0 || this.queues[1].length > 0 || this.queues[2].length > 0;
  }

  private scheduleNext(delayMs: number): void {
    if (!this.running || this.timer !== null) return;
    this.timer = setTimeout(() => {
      this.timer = null;
      if (!this.running) return;
      this.drainOnce();
      if (this.hasPending()) {
        this.scheduleNext(40);
      }
    }, delayMs);
  }
}
