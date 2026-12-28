/**
 * Gua H5 小游戏通用框架 SDK（零依赖 ESM）
 * 统一承载：
 * - 四端原生宿主 Bridge（Android WebView / Windows WebView2 / Apple WKWebView / 浏览器开发沙盒）
 * - 房主权威调度、公私状态分离、动作 aid 自动重发去重、rev 丢包追帧
 * - 内置大厅 UI（入座 / 规则选配 / 准备 / 开局 / 观战 / 离桌处理）
 * - 桌面工具函数与轻量 Web Audio 兜底音效
 */

const ACTION_RETRY_MS = 1200;
const ACTION_MAX_RETRIES = 2;
const SEEN_AID_LIMIT = 40;
const MAX_PACKET_BYTES = 900;

export function utf8ByteLength(str) {
  if (typeof TextEncoder !== 'undefined') {
    return new TextEncoder().encode(str).length;
  }
  return unescape(encodeURIComponent(str)).length;
}

export function createUtils(rng = Math.random) {
  return {
    randomInt(min, max) {
      return Math.floor(rng() * (max - min + 1)) + min;
    },
    rollDice(count = 5, sides = 6) {
      const out = [];
      for (let i = 0; i < count; i++) {
        out.push(Math.floor(rng() * sides) + 1);
      }
      return out;
    },
    shuffle(items) {
      const copy = [...items];
      for (let i = copy.length - 1; i > 0; i--) {
        const j = Math.floor(rng() * (i + 1));
        [copy[i], copy[j]] = [copy[j], copy[i]];
      }
      return copy;
    },
    nextIndex(current, length, predicate = () => true) {
      if (length <= 0) return -1;
      for (let step = 1; step <= length; step++) {
        const idx = (current + step) % length;
        if (predicate(idx)) return idx;
      }
      return -1;
    },
  };
}

/**
 * 纯逻辑运行时（无 DOM 依赖，既驱动浏览器内游戏，也可在 Node.js 中直接做多端联调单元测试）。
 */
export class GuaGameRuntime {
  constructor(spec, transport, opts = {}) {
    this.spec = {
      minPlayers: 2,
      maxPlayers: 5,
      lobbyOptions: [],
      ...spec,
    };
    this.transport = transport;
    this.now = opts.now ?? (() => Date.now());
    this.setTimer = opts.setTimer ?? ((fn, ms) => setTimeout(fn, ms));
    this.clearTimer = opts.clearTimer ?? ((id) => clearTimeout(id));
    this.utils = createUtils(opts.rng);

    this.sid = '';
    this.gid = this.spec.id;
    this.hostUid = '';
    this.myUid = '';
    this.myName = '好友';
    this.myAvatar = 0;
    this.avatarBaseUrl = '../../avatars';
    this.sfxMuted = false;
    this.initialized = false;
    this.closedReason = null;

    /** @type {Map<string, { uid: string, name: string, avatar: number, speaking: boolean }>} */
    this.membersMap = new Map();
    /** @type {string[]} */
    this.subRoomUids = [];

    // 权威 / 同步态
    this.rev = 0;
    this.phase = 'lobby'; // 'lobby' | 'playing' | 'ended'
    /** @type {Array<{ u: string, n: string, a: number, r: number }>} */
    this.seats = [];
    this.options = this._buildDefaultOptions();
    this.publicGameState = null;
    this.myPrivateState = null;

    // 仅房主持有完整私密状态表与幂等去重集
    /** @type {Record<string, any>} */
    this._hostPrivateStates = {};
    /** @type {string[]} */
    this._seenAids = [];

    // 客户端动作重试表
    /** @type {Map<string, { payload: any, retries: number, timer: any }>} */
    this._pendingActions = new Map();
    this._aidSeq = 0;

    // UI 观察回调
    this.onUpdate = opts.onUpdate ?? (() => {});
    this.onEvent = opts.onEvent ?? ((evt) => this.spec.onEvent?.(this.createCtx(), evt));
    this.onStream = opts.onStream ?? ((fromUid, p) => this.spec.onStream?.(this.createCtx(), fromUid, p));
    this.onToast = opts.onToast ?? (() => {});
  }

  get isHost() {
    return Boolean(this.myUid && this.hostUid && this.myUid === this.hostUid);
  }

  get mySeatIndex() {
    return this.seats.findIndex((s) => s.u === this.myUid);
  }

  get isSeated() {
    return this.mySeatIndex >= 0;
  }

  get isSpectator() {
    return !this.isSeated;
  }

  get myRole() {
    if (this.isHost) return 'host';
    return this.isSeated ? 'player' : 'spec';
  }

  _buildDefaultOptions() {
    const out = {};
    for (const opt of this.spec.lobbyOptions ?? []) {
      out[opt.key] = opt.default;
    }
    return out;
  }

  start() {
    this.transport.postToHost({ type: 'game_ready', payload: { gid: this.gid } });
  }

  destroy() {
    for (const entry of this._pendingActions.values()) {
      this.clearTimer(entry.timer);
    }
    this._pendingActions.clear();
  }

  createCtx() {
    const runtime = this;
    return {
      sid: runtime.sid,
      gid: runtime.gid,
      hostUid: runtime.hostUid,
      myUid: runtime.myUid,
      isHost: runtime.isHost,
      isSpectator: runtime.isSpectator,
      utils: runtime.utils,
      getAvatarUrl(avatarId) {
        const clamped = Math.max(0, Math.min(35, Math.trunc(Number(avatarId) || 0)));
        return `${runtime.avatarBaseUrl.replace(/\/+$/, '')}/avatar_${clamped}.svg`;
      },
      getMember(uid) {
        const m = runtime.membersMap.get(uid);
        if (m) return m;
        const seat = runtime.seats.find((s) => s.u === uid);
        return seat
          ? { uid: seat.u, name: seat.n, avatar: seat.a, speaking: false }
          : { uid, name: '好友', avatar: 0, speaking: false };
      },
      dispatch(action) {
        runtime.dispatchAction(action);
      },
      sendStream(payload, to = null) {
        runtime.sendStream(payload, to);
      },
      playSfx(name) {
        runtime.playSfx(name);
      },
      haptic(style = 'light') {
        runtime.transport.postToHost({ type: 'game_haptic', payload: { style } });
      },
      toast(message) {
        runtime.onToast(String(message ?? ''));
      },
      rematch() {
        runtime.hostStartMatch();
      },
      backToLobby() {
        runtime.hostBackToLobby();
      },
      leaveSubRoom(reason = 'user') {
        runtime.transport.postToHost({ type: 'game_leave_request', payload: { reason } });
      },
    };
  }

  handleHostMessage(msg) {
    if (!msg || typeof msg !== 'object') return;
    const { type, payload } = msg;
    switch (type) {
      case 'host_init':
        this._handleHostInit(payload);
        break;
      case 'host_members':
        this._handleHostMembers(payload);
        break;
      case 'host_packet':
        this._handleHostPacket(payload);
        break;
      case 'host_presence_rev':
        this._handlePresenceRev(payload);
        break;
      case 'host_sfx_muted':
        this.sfxMuted = Boolean(payload?.muted);
        break;
      case 'host_peer_offline':
        this._handlePeerOffline(payload?.uid);
        break;
      case 'host_send_error':
        if (payload?.code === 'PACKET_TOO_LARGE') {
          this.onToast('状态数据包超出上限，操作未能发送');
        }
        break;
      default:
        break;
    }
  }

  _handleHostInit(payload) {
    if (!payload) return;
    this.sid = String(payload.sid || '');
    this.gid = String(payload.gid || this.spec.id);
    this.hostUid = String(payload.hostUid || '');
    this.myUid = String(payload.myUid || '');
    this.myName = String(payload.myName || '好友');
    this.myAvatar = Math.max(0, Math.min(35, Math.trunc(Number(payload.myAvatar) || 0)));
    this.avatarBaseUrl = String(payload.avatarBaseUrl || '../../avatars');
    this.sfxMuted = Boolean(payload.sfxMuted);
    this.closedReason = null;
    this.initialized = true;

    this._ingestMembers(payload.members);

    if (this.isHost) {
      this.rev = 1;
      this.phase = 'lobby';
      this.seats = [{ u: this.myUid, n: this.myName.slice(0, 16), a: this.myAvatar, r: 1 }];
      this.options = this._buildDefaultOptions();
      this.publicGameState = null;
      this._hostPrivateStates = {};
      this.myPrivateState = null;
      this._emitMeta();
      this._sendRaw({ t: 'open', rev: this.rev, p: { cfg: this.options } });
      this._hostBroadcastState();
    } else {
      this.rev = 0;
      this.phase = 'lobby';
      this.seats = [];
      this._emitMeta();
      const wantJoin = payload.initialRole !== 'spec';
      if (wantJoin) {
        this._sendRaw({
          t: 'join',
          to: this.hostUid,
          p: { n: this.myName.slice(0, 16), a: this.myAvatar },
        });
      } else {
        this._sendRaw({ t: 'sync_req', to: this.hostUid, p: {} });
      }
    }

    this._notifyUpdate();
  }

  _handleHostMembers(payload) {
    if (!payload) return;
    this._ingestMembers(payload.members);
    if (Array.isArray(payload.subRoomUids)) {
      this.subRoomUids = payload.subRoomUids.map(String);
    }
    this._notifyUpdate();
  }

  _ingestMembers(list) {
    if (!Array.isArray(list)) return;
    for (const m of list) {
      if (!m || !m.uid) continue;
      this.membersMap.set(String(m.uid), {
        uid: String(m.uid),
        name: String(m.name || '好友'),
        avatar: Math.max(0, Math.min(35, Math.trunc(Number(m.avatar) || 0))),
        speaking: Boolean(m.speaking),
      });
    }
  }

  _handlePresenceRev(payload) {
    if (!this.initialized || this.isHost || this.closedReason) return;
    if (payload?.hostUid !== this.hostUid) return;
    const remoteRev = Number(payload?.rev || 0);
    if (remoteRev > this.rev) {
      this._sendRaw({ t: 'sync_req', to: this.hostUid, p: {} });
    }
  }

  _handlePeerOffline(uid) {
    if (!uid || !this.initialized || this.closedReason) return;
    if (uid === this.hostUid && !this.isHost) {
      this.closedReason = '房主已离开，本桌对局已结束';
      this._clearPendingActions();
      this._notifyUpdate();
      return;
    }
    if (this.isHost) {
      this._hostRemovePlayer(uid);
    }
  }

  _handleHostPacket(payload) {
    if (!payload || !payload.d || this.closedReason) return;
    const fromUid = String(payload.fromUid || '');
    const d = payload.d;
    if (d.sid && d.sid !== this.sid) return;
    if (d.to && d.to !== this.myUid) return;

    const t = d.t;
    if (t === 'close' && fromUid === this.hostUid && !this.isHost) {
      this.closedReason = '房主已结束本桌游戏';
      this._clearPendingActions();
      this._notifyUpdate();
      return;
    }

    if (t === 'stream') {
      this.onStream(fromUid, d.p);
      return;
    }

    if (t === 'evt') {
      if (fromUid === this.hostUid) {
        this.onEvent(d.p);
      }
      return;
    }

    if (this.isHost) {
      this._handlePacketAsHost(fromUid, d);
    } else {
      this._handlePacketAsClient(fromUid, d);
    }
  }

  _handlePacketAsHost(fromUid, d) {
    const t = d.t;
    if (t === 'join') {
      const existing = this.seats.find((s) => s.u === fromUid);
      if (!existing && this.phase === 'lobby' && this.seats.length < this.spec.maxPlayers) {
        const mem = this.membersMap.get(fromUid);
        const name = String(d.p?.n || mem?.name || '好友').slice(0, 16);
        const avatar = Math.max(0, Math.min(35, Math.trunc(Number(d.p?.a ?? mem?.avatar ?? 0))));
        this.seats = [...this.seats, { u: fromUid, n: name, a: avatar, r: 0 }];
        this.rev += 1;
        this._emitMeta();
        this._hostBroadcastState();
        this._notifyUpdate();
      } else {
        // 满员或已开局：以观战同步最新公开态
        this._hostSendSyncTo(fromUid);
      }
      return;
    }

    if (t === 'leave') {
      this._hostRemovePlayer(fromUid);
      return;
    }

    if (t === 'ready') {
      if (this.phase !== 'lobby') return;
      const idx = this.seats.findIndex((s) => s.u === fromUid);
      if (idx < 0 || fromUid === this.hostUid) return;
      const readyFlag = d.p?.ready ? 1 : 0;
      if (this.seats[idx].r === readyFlag) return;
      this.seats = this.seats.map((s, i) => (i === idx ? { ...s, r: readyFlag } : s));
      this.rev += 1;
      this._emitMeta();
      this._hostBroadcastState();
      this._notifyUpdate();
      return;
    }

    if (t === 'sync_req') {
      this._hostSendSyncTo(fromUid);
      return;
    }

    if (t === 'act') {
      if (this.phase !== 'playing') return;
      const aid = d.aid ? String(d.aid) : null;
      const dedupKey = aid ? `${fromUid}:${aid}` : null;
      if (dedupKey && this._seenAids.includes(dedupKey)) {
        // 幂等去重：直接给请求方回最新公开态确认
        this._hostSendSyncTo(fromUid);
        return;
      }
      if (dedupKey) {
        this._seenAids.push(dedupKey);
        if (this._seenAids.length > SEEN_AID_LIMIT) {
          this._seenAids.shift();
        }
      }
      this._hostApplyAction(fromUid, d.p, aid);
    }
  }

  _handlePacketAsClient(fromUid, d) {
    if (fromUid !== this.hostUid) return;
    const t = d.t;
    const incomingRev = typeof d.rev === 'number' ? d.rev : 0;

    if (t === 'state' || t === 'start') {
      if (incomingRev > 0 && incomingRev < this.rev) {
        return;
      }
      const p = d.p || {};
      this.rev = Math.max(this.rev, incomingRev);
      if (p.ph) this.phase = p.ph;
      if (Array.isArray(p.st)) this.seats = p.st;
      if (p.op && typeof p.op === 'object') this.options = { ...this.options, ...p.op };
      if ('gs' in p) this.publicGameState = p.gs;

      // 确认待重试动作
      if (p.la && this._pendingActions.has(p.la)) {
        const pending = this._pendingActions.get(p.la);
        this.clearTimer(pending.timer);
        this._pendingActions.delete(p.la);
      } else if (this.phase !== 'playing') {
        this._clearPendingActions();
      }

      this._emitMeta();
      this._notifyUpdate();
      return;
    }

    if (t === 'priv') {
      if (incomingRev > 0 && incomingRev < this.rev) {
        return;
      }
      this.myPrivateState = d.p ?? null;
      if (incomingRev > this.rev) {
        // 收到比本地公开态更新的 priv，主动追一次公开态
        this._sendRaw({ t: 'sync_req', to: this.hostUid, p: {} });
      }
      this._notifyUpdate();
    }
  }

  // ---- 用户操作 API（由内置大厅或具体游戏调用）----

  toggleReady() {
    if (!this.initialized || this.phase !== 'lobby' || this.isHost || !this.isSeated) return;
    const me = this.seats[this.mySeatIndex];
    this._sendRaw({
      t: 'ready',
      to: this.hostUid,
      p: { ready: me.r !== 1 },
    });
  }

  requestSeat() {
    if (!this.initialized || this.phase !== 'lobby' || this.isSeated) return;
    if (this.seats.length >= this.spec.maxPlayers) {
      this.onToast('当前桌位已满');
      return;
    }
    this._sendRaw({
      t: 'join',
      to: this.hostUid,
      p: { n: this.myName.slice(0, 16), a: this.myAvatar },
    });
  }

  hostSetOption(key, value) {
    if (!this.isHost || this.phase !== 'lobby') return;
    this.options = { ...this.options, [key]: value };
    this.rev += 1;
    this._emitMeta();
    this._hostBroadcastState();
    this._notifyUpdate();
  }

  canHostStart() {
    if (!this.isHost || this.phase !== 'lobby') return false;
    if (this.seats.length < this.spec.minPlayers || this.seats.length > this.spec.maxPlayers) return false;
    return this.seats.every((s) => s.u === this.hostUid || s.r === 1);
  }

  hostStartMatch() {
    if (!this.isHost) return;
    if (this.phase === 'lobby' && !this.canHostStart()) {
      this.onToast(`需要 ${this.spec.minPlayers}～${this.spec.maxPlayers} 人且全员准备`);
      return;
    }
    if (this.seats.length < this.spec.minPlayers) {
      this.onToast(`至少需要 ${this.spec.minPlayers} 人才能开始`);
      return;
    }
    const seatViews = this.getExpandedSeats();
    const res = this.spec.initMatch(this.createCtx(), seatViews, { ...this.options });
    if (!res || !res.publicState) return;

    this.phase = res.phase || 'playing';
    this.publicGameState = res.publicState;
    this._hostPrivateStates = res.privateStates || {};
    this.myPrivateState = this._hostPrivateStates[this.myUid] ?? null;
    this._seenAids = [];
    this.rev += 1;

    this._emitMeta();
    this._hostBroadcastState({ asStart: true });
    this._hostBroadcastAllPrivates();
    if (res.event) {
      this._hostBroadcastEvent(res.event);
    }
    this._notifyUpdate();
  }

  hostBackToLobby() {
    if (!this.isHost) return;
    this.phase = 'lobby';
    this.publicGameState = null;
    this._hostPrivateStates = {};
    this.myPrivateState = null;
    this.seats = this.seats.map((s) => ({ ...s, r: s.u === this.hostUid ? 1 : 0 }));
    this.rev += 1;
    this._emitMeta();
    this._hostBroadcastState();
    this._notifyUpdate();
  }

  dispatchAction(action) {
    if (!this.initialized || this.closedReason || this.phase !== 'playing') return;
    if (this.isSpectator) return;

    const uidTag = String(this.myUid || 'u').slice(-4);
    const aid = `${uidTag}_${(++this._aidSeq).toString(36)}`;
    if (this.isHost) {
      this._hostApplyAction(this.myUid, action, aid);
      return;
    }

    const packet = { t: 'act', to: this.hostUid, aid, p: action };
    this._sendRaw(packet);
    this._scheduleActionRetry(aid, packet, 0);
  }

  sendStream(payload, to = null) {
    if (!this.initialized || this.closedReason) return;
    this._sendRaw({ t: 'stream', to, p: payload });
  }

  playSfx(name) {
    if (this.sfxMuted) return;
    this.transport.postToHost({ type: 'game_sfx', payload: { name: String(name || 'click') } });
  }

  _scheduleActionRetry(aid, packet, retryCount) {
    const timer = this.setTimer(() => {
      const entry = this._pendingActions.get(aid);
      if (!entry) return;
      if (retryCount >= ACTION_MAX_RETRIES) {
        this._pendingActions.delete(aid);
        this._sendRaw({ t: 'sync_req', to: this.hostUid, p: {} });
        return;
      }
      this._sendRaw(packet);
      this._scheduleActionRetry(aid, packet, retryCount + 1);
    }, ACTION_RETRY_MS);
    this._pendingActions.set(aid, { payload: packet, retries: retryCount, timer });
  }

  _clearPendingActions() {
    for (const entry of this._pendingActions.values()) {
      this.clearTimer(entry.timer);
    }
    this._pendingActions.clear();
  }

  _hostApplyAction(fromUid, action, aid) {
    if (!this.isHost || this.phase !== 'playing') return;
    const result = this.spec.onAction(
      this.createCtx(),
      {
        publicState: this.publicGameState,
        privateStates: this._hostPrivateStates,
        seats: this.getExpandedSeats(),
        options: this.options,
      },
      fromUid,
      action,
    );
    if (!result) return;

    if (result.publicState !== undefined) {
      this.publicGameState = result.publicState;
    }
    if (result.privateStates !== undefined) {
      this._hostPrivateStates = result.privateStates;
      this.myPrivateState = this._hostPrivateStates[this.myUid] ?? null;
    }
    if (result.phase) {
      this.phase = result.phase;
    }

    this.rev += 1;
    this._emitMeta();
    this._hostBroadcastState({ lastAid: aid });
    if (result.broadcastPrivates) {
      this._hostBroadcastAllPrivates();
    } else if (Array.isArray(result.dirtyPrivateUids)) {
      for (const uid of result.dirtyPrivateUids) {
        if (uid !== this.myUid && uid in this._hostPrivateStates) {
          this._sendRaw({ t: 'priv', to: uid, rev: this.rev, p: this._hostPrivateStates[uid] });
        }
      }
    }
    if (result.event) {
      this._hostBroadcastEvent(result.event);
    }
    this._notifyUpdate();
  }

  _hostRemovePlayer(uid) {
    if (!this.isHost || uid === this.hostUid) return;
    const existed = this.seats.some((s) => s.u === uid);
    if (!existed) return;

    if (this.phase === 'lobby' || this.phase === 'ended') {
      this.seats = this.seats.filter((s) => s.u !== uid);
      this.rev += 1;
      this._emitMeta();
      this._hostBroadcastState();
      this._notifyUpdate();
      return;
    }

    // 对局中：交给游戏自定义处理；若未实现则直接回到大厅
    if (typeof this.spec.onPlayerLeave === 'function') {
      const result = this.spec.onPlayerLeave(
        this.createCtx(),
        {
          publicState: this.publicGameState,
          privateStates: this._hostPrivateStates,
          seats: this.getExpandedSeats(),
          options: this.options,
        },
        uid,
      );
      this.seats = this.seats.filter((s) => s.u !== uid);
      if (result) {
        if (result.publicState !== undefined) this.publicGameState = result.publicState;
        if (result.privateStates !== undefined) {
          this._hostPrivateStates = result.privateStates;
          this.myPrivateState = this._hostPrivateStates[this.myUid] ?? null;
        }
        if (result.phase) this.phase = result.phase;
        this.rev += 1;
        this._emitMeta();
        this._hostBroadcastState();
        if (result.broadcastPrivates) this._hostBroadcastAllPrivates();
        if (result.event) this._hostBroadcastEvent(result.event);
        this._notifyUpdate();
        return;
      }
    }

    this.seats = this.seats.filter((s) => s.u !== uid);
    if (this.seats.length < this.spec.minPlayers) {
      this.phase = 'ended';
    }
    this.rev += 1;
    this._emitMeta();
    this._hostBroadcastState();
    this._notifyUpdate();
  }

  _hostBroadcastState({ asStart = false, lastAid = null } = {}) {
    const p = {
      ph: this.phase,
      st: this.seats,
      op: this.options,
      gs: this.publicGameState,
    };
    if (lastAid) p.la = lastAid;
    this._sendRaw({ t: asStart ? 'start' : 'state', rev: this.rev, p });
  }

  _hostBroadcastAllPrivates() {
    for (const [uid, priv] of Object.entries(this._hostPrivateStates)) {
      if (uid === this.myUid) continue;
      this._sendRaw({ t: 'priv', to: uid, rev: this.rev, p: priv });
    }
  }

  _hostSendSyncTo(targetUid) {
    if (!this.isHost || !targetUid || targetUid === this.myUid) return;
    const p = {
      ph: this.phase,
      st: this.seats,
      op: this.options,
      gs: this.publicGameState,
    };
    this._sendRaw({ t: 'state', to: targetUid, rev: this.rev, p });
    if (targetUid in this._hostPrivateStates) {
      this._sendRaw({ t: 'priv', to: targetUid, rev: this.rev, p: this._hostPrivateStates[targetUid] });
    }
  }

  _hostBroadcastEvent(event) {
    this._sendRaw({ t: 'evt', rev: this.rev, p: event });
    this.onEvent(event);
  }

  _emitMeta() {
    this.transport.postToHost({
      type: 'game_meta',
      payload: {
        role: this.myRole,
        phase: this.phase,
        rev: this.isHost ? this.rev : undefined,
      },
    });
  }

  _sendRaw(gameBody) {
    const packetPreview = JSON.stringify({
      v: 1,
      k: 'game',
      uid: this.myUid,
      ts: this.now(),
      d: { sid: this.sid, gid: this.gid, ...gameBody },
    });
    if (utf8ByteLength(packetPreview) > MAX_PACKET_BYTES) {
      this.onToast('单包体积超限，请精简游戏状态');
      return false;
    }
    this.transport.postToHost({ type: 'game_send', payload: gameBody });
    return true;
  }

  getExpandedSeats() {
    return this.seats.map((s) => {
      const m = this.membersMap.get(s.u);
      return {
        uid: s.u,
        name: m?.name || s.n || '好友',
        avatar: m?.avatar ?? s.a ?? 0,
        ready: s.r === 1,
        isHost: s.u === this.hostUid,
        isMe: s.u === this.myUid,
        speaking: Boolean(m?.speaking),
      };
    });
  }

  getMeta() {
    return {
      sid: this.sid,
      gid: this.gid,
      hostUid: this.hostUid,
      myUid: this.myUid,
      isHost: this.isHost,
      isSeated: this.isSeated,
      isSpectator: this.isSpectator,
      phase: this.phase,
      rev: this.rev,
      seats: this.getExpandedSeats(),
      options: this.options,
      closedReason: this.closedReason,
    };
  }

  _notifyUpdate() {
    this.onUpdate(this.getMeta(), this.publicGameState, this.myPrivateState);
  }
}

// ---- 浏览器轻量 Web Audio 兜底音效（供桌面 WebView2 / 沙盒使用；原生端会拦截播放原生音效）----

function createWebAudioFallback() {
  let audioCtx = null;
  function ensureCtx() {
    if (typeof window === 'undefined') return null;
    const Ctx = window.AudioContext || window.webkitAudioContext;
    if (!Ctx) return null;
    if (!audioCtx) audioCtx = new Ctx();
    if (audioCtx.state === 'suspended') {
      audioCtx.resume().catch(() => {});
    }
    return audioCtx;
  }

  function beep(freq, dur, type = 'sine', gainVal = 0.08, delay = 0) {
    const ctx = ensureCtx();
    if (!ctx) return;
    const now = ctx.currentTime + delay;
    const osc = ctx.createOscillator();
    const gain = ctx.createGain();
    osc.type = type;
    osc.frequency.setValueAtTime(freq, now);
    gain.gain.setValueAtTime(gainVal, now);
    gain.gain.exponentialRampToValueAtTime(0.0001, now + dur);
    osc.connect(gain);
    gain.connect(ctx.destination);
    osc.start(now);
    osc.stop(now + dur);
  }

  return {
    play(name) {
      try {
        switch (name) {
          case 'dice':
            beep(260, 0.06, 'triangle', 0.09, 0);
            beep(340, 0.06, 'triangle', 0.08, 0.06);
            beep(420, 0.07, 'triangle', 0.07, 0.12);
            break;
          case 'card':
            beep(520, 0.05, 'sine', 0.06, 0);
            break;
          case 'turn':
            beep(660, 0.08, 'sine', 0.07, 0);
            beep(880, 0.1, 'sine', 0.06, 0.08);
            break;
          case 'win':
            beep(523, 0.1, 'triangle', 0.09, 0);
            beep(659, 0.1, 'triangle', 0.09, 0.1);
            beep(784, 0.18, 'triangle', 0.1, 0.2);
            break;
          case 'lose':
            beep(340, 0.12, 'sawtooth', 0.05, 0);
            beep(240, 0.22, 'sawtooth', 0.05, 0.12);
            break;
          default:
            beep(480, 0.04, 'sine', 0.05, 0);
            break;
        }
      } catch {
        // ignore audio errors
      }
    },
  };
}

// ---- 四端自动探测宿主传输桥 ----

function createBrowserTransport(onMessage) {
  const isWindowsWebView2 = typeof window !== 'undefined' && Boolean(window.chrome?.webview?.postMessage);
  const isAppleWKWebView = typeof window !== 'undefined' && Boolean(window.webkit?.messageHandlers?.guaGame);
  const isAndroidWebView = typeof window !== 'undefined' && Boolean(window.guaAndroidBridge?.postMessage);
  const isSandboxIframe =
    !isWindowsWebView2 &&
    !isAppleWKWebView &&
    !isAndroidWebView &&
    typeof window !== 'undefined' &&
    window.parent &&
    window.parent !== window;

  const webAudio = createWebAudioFallback();

  function parseIncoming(raw) {
    if (!raw) return null;
    if (typeof raw === 'string') {
      try {
        return JSON.parse(raw);
      } catch {
        return null;
      }
    }
    return typeof raw === 'object' ? raw : null;
  }

  if (typeof window !== 'undefined') {
    // 统一全局回调，供 Apple evaluateJavaScript / Android 兜底调用
    window.__guaOnNativeMessage = (raw) => {
      const parsed = parseIncoming(raw);
      if (parsed) onMessage(parsed);
    };

    if (isWindowsWebView2 && window.chrome.webview.addEventListener) {
      window.chrome.webview.addEventListener('message', (event) => {
        const parsed = parseIncoming(event.data);
        if (parsed) onMessage(parsed);
      });
    }

    if (isAndroidWebView && 'onmessage' in window.guaAndroidBridge) {
      window.guaAndroidBridge.onmessage = (event) => {
        const parsed = parseIncoming(event?.data ?? event);
        if (parsed) onMessage(parsed);
      };
    }

    if (isSandboxIframe) {
      window.addEventListener('message', (event) => {
        if (event.source !== window.parent) return;
        const parsed = parseIncoming(event.data);
        if (parsed && parsed.__guaSandbox) {
          onMessage(parsed.msg);
        }
      });
    }
  }

  return {
    postToHost(msg) {
      // Windows / 浏览器沙盒直接用 Web Audio 播放轻音效，Android / Apple 交给原生防焦点抢占
      if (msg.type === 'game_sfx' && (isWindowsWebView2 || isSandboxIframe)) {
        webAudio.play(msg.payload?.name);
        return;
      }
      const json = JSON.stringify(msg);
      if (isWindowsWebView2) {
        window.chrome.webview.postMessage(json);
      } else if (isAppleWKWebView) {
        window.webkit.messageHandlers.guaGame.postMessage(json);
      } else if (isAndroidWebView) {
        window.guaAndroidBridge.postMessage(json);
      } else if (isSandboxIframe) {
        window.parent.postMessage({ __guaSandbox: true, msg }, '*');
      }
    },
  };
}

// ---- 内置极简大厅与结束浮层渲染 ----

function escapeHtml(text) {
  return String(text ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function renderBuiltinLobby(container, runtime, meta) {
  const ctx = runtime.createCtx();
  const maxPlayers = runtime.spec.maxPlayers;
  const minPlayers = runtime.spec.minPlayers;

  const seatCardsHtml = [];
  for (let i = 0; i < maxPlayers; i++) {
    const seat = meta.seats[i];
    if (seat) {
      const badge = seat.isHost
        ? `<span class="gua-badge gua-badge-accent">房主</span>`
        : seat.ready
          ? `<span class="gua-badge gua-badge-ready">已准备</span>`
          : `<span class="gua-badge">等待中</span>`;
      seatCardsHtml.push(`
        <div class="gua-seat-card ${seat.isMe ? 'me' : ''}">
          <img class="gua-avatar ${seat.speaking ? 'speaking' : ''}" src="${escapeHtml(ctx.getAvatarUrl(seat.avatar))}" alt="${escapeHtml(seat.name)}" />
          <div class="gua-seat-name">${escapeHtml(seat.name)}${seat.isMe ? ' (我)' : ''}</div>
          ${badge}
        </div>
      `);
    } else {
      seatCardsHtml.push(`
        <div class="gua-seat-card empty">
          <span style="font-size:12px;color:var(--gua-text-muted)">空位</span>
        </div>
      `);
    }
  }

  const options = runtime.spec.lobbyOptions ?? [];
  let optionsHtml = '';
  if (options.length > 0) {
    const rows = options
      .map((opt) => {
        const currentVal = meta.options[opt.key];
        const choices =
          opt.type === 'boolean'
            ? [
                { value: true, label: opt.trueLabel || '开启' },
                { value: false, label: opt.falseLabel || '关闭' },
              ]
            : (opt.choices || []).map((c) =>
                typeof c === 'object' ? c : { value: c, label: String(c) },
              );
        const btns = choices
          .map((c, idx) => {
            const active = currentVal === c.value ? 'active' : '';
            const disabled = meta.isHost ? '' : 'disabled';
            return `<button type="button" class="${active}" ${disabled} data-opt-key="${escapeHtml(opt.key)}" data-opt-idx="${idx}">${escapeHtml(c.label)}</button>`;
          })
          .join('');
        return `
          <div class="gua-option-row">
            <span class="gua-option-label">${escapeHtml(opt.label)}</span>
            <div class="gua-segmented">${btns}</div>
          </div>
        `;
      })
      .join('');
    optionsHtml = `<div class="gua-card gua-options-card">${rows}</div>`;
  }

  let actionsHtml = '';
  if (meta.isHost) {
    const readyToStart = runtime.canHostStart();
    const hint =
      meta.seats.length < minPlayers
        ? `还需 ${minPlayers - meta.seats.length} 人入座`
        : readyToStart
          ? '开始游戏'
          : '等待全员准备';
    actionsHtml = `
      <button type="button" class="gua-btn gua-btn-primary" id="gua-btn-start" ${readyToStart ? '' : 'disabled'}>
        ${escapeHtml(hint)}
      </button>
    `;
  } else if (meta.isSeated) {
    const me = meta.seats.find((s) => s.isMe);
    actionsHtml = `
      <button type="button" class="gua-btn ${me?.ready ? 'gua-btn-ghost' : 'gua-btn-success'}" id="gua-btn-ready">
        ${me?.ready ? '取消准备' : '准备'}
      </button>
    `;
  } else {
    const canJoin = meta.seats.length < maxPlayers;
    actionsHtml = canJoin
      ? `<button type="button" class="gua-btn gua-btn-primary" id="gua-btn-seat">入座参与</button>`
      : `<span class="gua-badge gua-badge-amber">桌位已满 · 当前观战中</span>`;
  }

  container.innerHTML = `
    <div class="gua-lobby">
      <div class="gua-lobby-inner">
        <div class="gua-lobby-head">
          <div>
            <h2 class="gua-lobby-title">${escapeHtml(runtime.spec.name || runtime.spec.id)}</h2>
            <div class="gua-lobby-sub">${escapeHtml(runtime.spec.subtitle || `${minPlayers}～${maxPlayers}人派对游戏`)} · 已入座 ${meta.seats.length}/${maxPlayers}</div>
          </div>
          <span class="gua-badge">${minPlayers}-${maxPlayers}人</span>
        </div>
        <div class="gua-seats-grid">${seatCardsHtml.join('')}</div>
        ${optionsHtml}
        <div class="gua-lobby-actions">${actionsHtml}</div>
      </div>
    </div>
  `;

  container.querySelector('#gua-btn-start')?.addEventListener('click', () => {
    runtime.playSfx('click');
    runtime.hostStartMatch();
  });
  container.querySelector('#gua-btn-ready')?.addEventListener('click', () => {
    runtime.playSfx('click');
    runtime.toggleReady();
  });
  container.querySelector('#gua-btn-seat')?.addEventListener('click', () => {
    runtime.playSfx('click');
    runtime.requestSeat();
  });

  if (meta.isHost) {
    container.querySelectorAll('[data-opt-key]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const key = btn.getAttribute('data-opt-key');
        const idx = Number(btn.getAttribute('data-opt-idx'));
        const opt = options.find((o) => o.key === key);
        if (!opt) return;
        const val =
          opt.type === 'boolean'
            ? idx === 0
            : typeof opt.choices[idx] === 'object'
              ? opt.choices[idx].value
              : opt.choices[idx];
        runtime.playSfx('click');
        runtime.hostSetOption(key, val);
      });
    });
  }
}

export const GuaGame = {
  /**
   * 声明并启动一款 H5 小游戏（自动接入宿主 Bridge、内置大厅、掉线提示与 Toast）。
   */
  define(spec) {
    const root = document.getElementById('gua-root') || document.body;
    root.innerHTML = '';

    const stageEl = document.createElement('div');
    stageEl.style.cssText = 'flex:1;min-height:0;display:flex;flex-direction:column;overflow:hidden;';
    root.appendChild(stageEl);

    let toastEl = null;
    let toastTimer = null;
    let closedEl = null;

    function showToast(text) {
      if (!text) return;
      if (!toastEl) {
        toastEl = document.createElement('div');
        toastEl.className = 'gua-toast';
        root.appendChild(toastEl);
      }
      toastEl.textContent = text;
      toastEl.style.display = 'block';
      if (toastTimer) clearTimeout(toastTimer);
      toastTimer = setTimeout(() => {
        if (toastEl) toastEl.style.display = 'none';
      }, 2400);
    }

    function renderClosedOverlay(reason, runtime) {
      if (!reason) {
        if (closedEl) {
          closedEl.remove();
          closedEl = null;
        }
        return;
      }
      if (!closedEl) {
        closedEl = document.createElement('div');
        closedEl.className = 'gua-closed-overlay';
        root.appendChild(closedEl);
      }
      closedEl.innerHTML = `
        <div class="gua-card gua-closed-card">
          <h3>本桌已结束</h3>
          <p>${escapeHtml(reason)}</p>
          <button type="button" class="gua-btn gua-btn-primary" id="gua-closed-exit">返回房间</button>
        </div>
      `;
      closedEl.querySelector('#gua-closed-exit')?.addEventListener('click', () => {
        runtime.createCtx().leaveSubRoom('closed');
      });
    }

    let runtime = null;
    const transport = createBrowserTransport((msg) => {
      runtime?.handleHostMessage(msg);
    });

    runtime = new GuaGameRuntime(spec, transport, {
      onToast: showToast,
      onUpdate(meta, publicState, myPrivateState) {
        renderClosedOverlay(meta.closedReason, runtime);
        if (!runtime.initialized) return;
        if (meta.phase === 'lobby' && !spec.customLobby) {
          renderBuiltinLobby(stageEl, runtime, meta);
        } else {
          spec.onRender(runtime.createCtx(), stageEl, publicState, myPrivateState, meta);
        }
      },
    });

    runtime.start();
    return runtime;
  },
};
