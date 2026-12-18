import { ChatItem } from '../protocol/protocolModels';

interface StoredMessage extends ChatItem {
  roomCode: string;
}

const DB_NAME = 'gua_local_db';
const DB_VERSION = 1;
const STORE_NAME = 'messages';

function openDb(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION);
    req.onupgradeneeded = () => {
      const db = req.result;
      if (!db.objectStoreNames.contains(STORE_NAME)) {
        const store = db.createObjectStore(STORE_NAME, { keyPath: 'id' });
        store.createIndex('by_room_ts', ['roomCode', 'ts'], { unique: false });
      }
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

/**
 * 纯端侧 IndexedDB 消息存储（主键 id 幂等去重，对应 Android Room）
 */
export class IndexedDbMessageStore {
  private dbPromise: Promise<IDBDatabase> | null = null;
  private memoryFallback = new Map<string, StoredMessage>();

  private getDb(): Promise<IDBDatabase> | null {
    if (typeof indexedDB === 'undefined') return null;
    if (!this.dbPromise) {
      this.dbPromise = openDb();
    }
    return this.dbPromise;
  }

  async saveMessages(roomCode: string, items: ChatItem[]): Promise<void> {
    if (items.length === 0) return;
    const dbPromise = this.getDb();
    if (!dbPromise) {
      for (const item of items) {
        if (!this.memoryFallback.has(item.id)) {
          this.memoryFallback.set(item.id, { ...item, roomCode });
        }
      }
      return;
    }

    const db = await dbPromise;
    await new Promise<void>((resolve, reject) => {
      const tx = db.transaction(STORE_NAME, 'readwrite');
      const store = tx.objectStore(STORE_NAME);
      for (const item of items) {
        const record: StoredMessage = { ...item, roomCode };
        const req = store.add(record);
        req.onerror = (ev) => {
          // 仅对主键冲突做幂等忽略（等价于 SQLite OnConflictStrategy.IGNORE），保留配额等真实错误
          if (req.error?.name === 'ConstraintError') {
            ev.preventDefault();
            ev.stopPropagation();
          }
        };
      }
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error);
    });
  }

  async loadRoomMessages(roomCode: string, limit = 300): Promise<ChatItem[]> {
    const dbPromise = this.getDb();
    if (!dbPromise) {
      return Array.from(this.memoryFallback.values())
        .filter((m) => m.roomCode === roomCode)
        .sort((a, b) => a.ts - b.ts)
        .slice(-limit);
    }

    const db = await dbPromise;
    return new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_NAME, 'readonly');
      const index = tx.objectStore(STORE_NAME).index('by_room_ts');
      const range = IDBKeyRange.bound([roomCode, 0], [roomCode, Number.MAX_SAFE_INTEGER]);
      const results: ChatItem[] = [];
      const req = index.openCursor(range, 'prev');

      req.onsuccess = () => {
        const cursor = req.result;
        if (cursor && results.length < limit) {
          const { roomCode: _rc, ...item } = cursor.value as StoredMessage;
          results.push(item);
          cursor.continue();
        } else {
          resolve(results.reverse());
        }
      };
      req.onerror = () => reject(req.error);
    });
  }

  async queryRecent(roomCode: string, sinceTs: number, limit: number): Promise<ChatItem[]> {
    const dbPromise = this.getDb();
    if (!dbPromise) {
      return Array.from(this.memoryFallback.values())
        .filter((m) => m.roomCode === roomCode && m.ts >= sinceTs)
        .sort((a, b) => a.ts - b.ts)
        .slice(-limit);
    }

    const db = await dbPromise;
    return new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_NAME, 'readonly');
      const index = tx.objectStore(STORE_NAME).index('by_room_ts');
      const range = IDBKeyRange.bound([roomCode, sinceTs], [roomCode, Number.MAX_SAFE_INTEGER]);
      const results: ChatItem[] = [];
      const req = index.openCursor(range, 'prev');

      req.onsuccess = () => {
        const cursor = req.result;
        if (cursor && results.length < limit) {
          const { roomCode: _rc, ...item } = cursor.value as StoredMessage;
          results.push(item);
          cursor.continue();
        } else {
          resolve(results.reverse());
        }
      };
      req.onerror = () => reject(req.error);
    });
  }

  async getLatestTimestamp(roomCode: string): Promise<number | null> {
    const recent = await this.loadRoomMessages(roomCode, 1);
    return recent.length > 0 ? recent[recent.length - 1].ts : null;
  }
}
