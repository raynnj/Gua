import { GuaGame } from '../sdk/gua-game-sdk.js';
import {
  createLiarsDiceSpec,
  getAliveSeatIndices,
  getTotalAliveDice,
  isBidHigher,
} from './logic.js';

const PIP_POSITIONS = {
  1: [[50, 50]],
  2: [[28, 28], [72, 72]],
  3: [[28, 28], [50, 50], [72, 72]],
  4: [[28, 28], [72, 28], [28, 72], [72, 72]],
  5: [[28, 28], [72, 28], [50, 50], [28, 72], [72, 72]],
  6: [[28, 25], [72, 25], [28, 50], [72, 50], [28, 75], [72, 75]],
};

function renderDieSvg(face, { small = false, highlight = '', shake = false } = {}) {
  const pips = PIP_POSITIONS[face] || PIP_POSITIONS[1];
  const color = face === 1 || face === 4 ? '#ef4444' : '#1e293b';
  const r = face === 1 ? 13 : 9.5;
  const circles = pips
    .map(([cx, cy]) => `<circle cx="${cx}" cy="${cy}" r="${r}" fill="${color}" />`)
    .join('');
  const cls = ['ld-die', small ? 'sm' : '', highlight, shake ? 'shake' : '']
    .filter(Boolean)
    .join(' ');
  return `<span class="${cls}" aria-label="${face}点"><svg viewBox="0 0 100 100" width="100%" height="100%">${circles}</svg></span>`;
}

function escapeHtml(text) {
  return String(text ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

const uiState = {
  pickQ: 2,
  pickF: 2,
  cupHidden: false,
  lastBidKey: '',
  shakeRound: 0,
};

const baseSpec = createLiarsDiceSpec();

GuaGame.define({
  ...baseSpec,

  onEvent(ctx, event) {
    if (!event) return;
    if (event.type === 'roll') {
      uiState.shakeRound = event.rd || 0;
      ctx.playSfx('dice');
      ctx.haptic('medium');
    } else if (event.type === 'bid') {
      ctx.playSfx('click');
      ctx.haptic('light');
      if (event.brokeWild) {
        ctx.toast('有人叫了 1 点，本轮破飞转斋！');
      }
    } else if (event.type === 'reveal') {
      const meIdx = -1;
      void meIdx;
      ctx.playSfx('turn');
      ctx.haptic('heavy');
    }
  },

  onRender(ctx, root, gs, priv, meta) {
    if (!gs) return;
    const seats = meta.seats;
    const myIdx = seats.findIndex((s) => s.isMe);
    const totalDice = getTotalAliveDice(gs.cnt);
    const aliveCount = getAliveSeatIndices(gs.cnt).length;
    const minQty = Math.max(2, aliveCount);

    // 当叫注变更时自动将本地选点调整为合法最小值
    const bidKey = `${gs.rd}_${gs.bid ? `${gs.bid.q}_${gs.bid.f}` : 'none'}`;
    if (uiState.lastBidKey !== bidKey) {
      uiState.lastBidKey = bidKey;
      if (!gs.bid) {
        uiState.pickQ = minQty;
        uiState.pickF = 2;
      } else if (gs.bid.f < 6) {
        uiState.pickQ = gs.bid.q;
        uiState.pickF = gs.bid.f + 1;
      } else {
        uiState.pickQ = Math.min(totalDice, gs.bid.q + 1);
        uiState.pickF = 1;
      }
    }
    uiState.pickQ = Math.max(minQty, Math.min(totalDice, uiState.pickQ));

    const isMyTurn = !gs.rv && myIdx >= 0 && gs.tr === myIdx && gs.cnt[myIdx] > 0;
    const canBid = isMyTurn && isBidHigher(uiState.pickQ, uiState.pickF, gs.bid, minQty);
    const canCall = isMyTurn && gs.bid !== null && gs.bid.i !== myIdx;
    const isQuick = meta.options.mode === 'quick';

    // 顶部玩家栏
    const playersHtml = seats
      .map((s, idx) => {
        const cnt = gs.cnt[idx] ?? 0;
        const score = gs.sc[idx] ?? 0;
        const isTurn = !gs.rv && gs.tr === idx && cnt > 0;
        const elim = cnt <= 0;
        const metaText = isQuick ? `胜 ${score} · ${cnt}骰` : elim ? '已淘汰' : `${cnt} 颗骰子`;
        return `
          <div class="ld-player ${isTurn ? 'turn' : ''} ${elim ? 'eliminated' : ''}">
            ${isTurn ? '<span class="ld-turn-tag">叫骰</span>' : ''}
            <img class="gua-avatar ${s.speaking ? 'speaking' : ''}" src="${escapeHtml(ctx.getAvatarUrl(s.avatar))}" alt="${escapeHtml(s.name)}" />
            <div class="ld-player-name">${escapeHtml(s.name)}${s.isMe ? ' (我)' : ''}</div>
            <div class="ld-player-meta">${metaText}</div>
          </div>
        `;
      })
      .join('');

    // 中央桌况区
    let centerHtml = '';
    if (gs.rv) {
      const rv = gs.rv;
      const winner = seats[rv.w];
      const loser = seats[rv.l];
      const bidder = seats[rv.b];
      const challenger = seats[rv.c];
      const bannerTone = myIdx === rv.w ? 'win' : myIdx === rv.l ? 'lose' : '';
      const isChamp = gs.win !== null && seats[gs.win];
      const titleText = isChamp
        ? `🏆 ${escapeHtml(seats[gs.win].name)} 赢得整局胜利！`
        : `${escapeHtml(winner?.name || '玩家')} 获胜！`;
      const subText = `${escapeHtml(challenger?.name || '')} 开 ${escapeHtml(bidder?.name || '')} 的「${rv.q} 个 ${rv.f} 点」· 场上实际 ${rv.tot} 个${rv.ow === 1 && rv.f !== 1 ? '（含通用1点）' : '（斋）'}${!isQuick && loser ? ` · ${escapeHtml(loser.name)} -1 骰` : ''}`;

      const rowsHtml = seats
        .map((s, idx) => {
          const dice = rv.d[idx] || [];
          if (dice.length === 0) return '';
          const diceHtml = dice
            .map((d) => {
              const hl = d === rv.f ? 'match' : rv.ow === 1 && rv.f !== 1 && d === 1 ? 'wild' : '';
              return renderDieSvg(d, { small: true, highlight: hl });
            })
            .join('');
          return `
            <div class="ld-reveal-row">
              <div class="ld-reveal-user">
                <img class="gua-avatar ${s.speaking ? 'speaking' : ''}" src="${escapeHtml(ctx.getAvatarUrl(s.avatar))}" alt="" />
                <span>${escapeHtml(s.name)}</span>
              </div>
              <div class="ld-reveal-dice">${diceHtml}</div>
            </div>
          `;
        })
        .join('');

      centerHtml = `
        <div class="ld-reveal-box">
          <div class="ld-reveal-banner ${bannerTone}">
            <div class="ld-reveal-title">${titleText}</div>
            <div class="ld-reveal-sub">${subText}</div>
          </div>
          <div class="ld-reveal-rows">${rowsHtml}</div>
        </div>
      `;
    } else {
      const bidHtml = gs.bid
        ? `
          <div class="ld-bid-big">
            <span>${gs.bid.q} 个</span>
            ${renderDieSvg(gs.bid.f)}
          </div>
          <div class="ld-bid-who">${escapeHtml(seats[gs.bid.i]?.name || '玩家')} 刚叫 · 轮到 ${escapeHtml(seats[gs.tr]?.name || '')}</div>
        `
        : `
          <div class="ld-bid-big" style="font-size:18px;color:var(--gua-text-secondary)">尚未叫骰</div>
          <div class="ld-bid-who">轮到 ${escapeHtml(seats[gs.tr]?.name || '')} 先手叫注（至少 ${minQty} 个）</div>
        `;

      const myDice = priv?.dice || [];
      const shouldShake = uiState.shakeRound === gs.rd;
      let cupHtml = '';
      if (meta.isSpectator) {
        cupHtml = `<div class="ld-cup"><div class="ld-cup-hidden" style="text-align:center">观战视角 · 开盅后可查看全场骰子</div></div>`;
      } else if (myIdx >= 0 && gs.cnt[myIdx] <= 0) {
        cupHtml = `<div class="ld-cup"><div class="ld-cup-hidden" style="text-align:center">你本局已无骰子，正在观战</div></div>`;
      } else {
        const diceContent = uiState.cupHidden
          ? `<div class="ld-cup-hidden">骰盅已盖上，点击右上角查看</div>`
          : myDice.map((d) => renderDieSvg(d, { shake: shouldShake })).join('');
        cupHtml = `
          <div class="ld-cup">
            <div class="ld-cup-head">
              <span>我的暗骰（仅自己可见）</span>
              <button type="button" class="gua-btn gua-btn-ghost" id="ld-toggle-cup" style="padding:3px 10px;font-size:11px">
                ${uiState.cupHidden ? '掀开看骰' : '盖上骰盅'}
              </button>
            </div>
            <div class="ld-cup-dice">${diceContent}</div>
          </div>
        `;
      }

      centerHtml = `
        <div class="ld-bid-display">${bidHtml}</div>
        ${cupHtml}
      `;
    }

    // 底部操作区
    let controlsHtml = '';
    if (gs.rv) {
      if (meta.isHost) {
        controlsHtml =
          gs.win !== null
            ? `
              <div class="ld-action-row">
                <button type="button" class="gua-btn gua-btn-primary" id="ld-rematch">再来一局</button>
                <button type="button" class="gua-btn gua-btn-ghost" id="ld-back-lobby">回大厅改规则</button>
              </div>
            `
            : `
              <div class="ld-action-row">
                <button type="button" class="gua-btn gua-btn-primary" id="ld-next-round">开始下一把</button>
                <button type="button" class="gua-btn gua-btn-ghost" id="ld-back-lobby">回大厅</button>
              </div>
            `;
      } else {
        controlsHtml = `<div class="ld-wait-tip">等待房主开始下一把…</div>`;
      }
    } else if (isMyTurn) {
      const faceBtns = [1, 2, 3, 4, 5, 6]
        .map(
          (f) =>
            `<button type="button" class="ld-face-btn ${uiState.pickF === f ? 'active' : ''}" data-face="${f}">${renderDieSvg(f, { small: true })}</button>`,
        )
        .join('');
      controlsHtml = `
        <div class="ld-picker-row">
          <div class="ld-qty-group">
            <button type="button" class="gua-btn ld-qty-btn" id="ld-qty-dec">−</button>
            <span class="ld-qty-val">${uiState.pickQ} 个</span>
            <button type="button" class="gua-btn ld-qty-btn" id="ld-qty-inc">+</button>
          </div>
          <div class="ld-face-group">${faceBtns}</div>
        </div>
        <div class="ld-action-row">
          <button type="button" class="gua-btn gua-btn-primary" id="ld-btn-bid" ${canBid ? '' : 'disabled'}>
            叫 ${uiState.pickQ} 个 ${uiState.pickF} 点
          </button>
          <button type="button" class="gua-btn gua-btn-danger" id="ld-btn-call" ${canCall ? '' : 'disabled'}>
            开！
          </button>
        </div>
      `;
    } else {
      const turnName = seats[gs.tr]?.name || '玩家';
      controlsHtml = `<div class="ld-wait-tip">${meta.isSpectator ? '观战中' : `等待 ${escapeHtml(turnName)} 叫骰或开盅…`}</div>`;
    }

    const wildBadge =
      gs.ow === 1
        ? `<span class="gua-badge gua-badge-amber">1点通用(飞)</span>`
        : `<span class="gua-badge">纯点数(斋)</span>`;

    root.innerHTML = `
      <div class="ld-shell">
        <div class="ld-players">${playersHtml}</div>
        <div class="ld-table">
          <div class="ld-status-row">
            <span>第 ${gs.rd} 把 · 场上共 ${totalDice} 颗骰子</span>
            ${wildBadge}
          </div>
          ${centerHtml}
        </div>
        <div class="ld-controls">${controlsHtml}</div>
      </div>
    `;

    // 绑定事件
    root.querySelector('#ld-toggle-cup')?.addEventListener('click', () => {
      uiState.cupHidden = !uiState.cupHidden;
      ctx.playSfx('click');
      this.onRender(ctx, root, gs, priv, meta);
    });
    root.querySelector('#ld-qty-dec')?.addEventListener('click', () => {
      if (uiState.pickQ > minQty) {
        uiState.pickQ--;
        ctx.playSfx('click');
        this.onRender(ctx, root, gs, priv, meta);
      }
    });
    root.querySelector('#ld-qty-inc')?.addEventListener('click', () => {
      if (uiState.pickQ < totalDice) {
        uiState.pickQ++;
        ctx.playSfx('click');
        this.onRender(ctx, root, gs, priv, meta);
      }
    });
    root.querySelectorAll('[data-face]').forEach((btn) => {
      btn.addEventListener('click', () => {
        uiState.pickF = Number(btn.getAttribute('data-face'));
        ctx.playSfx('click');
        this.onRender(ctx, root, gs, priv, meta);
      });
    });
    root.querySelector('#ld-btn-bid')?.addEventListener('click', () => {
      ctx.dispatch({ op: 'bid', q: uiState.pickQ, f: uiState.pickF });
    });
    root.querySelector('#ld-btn-call')?.addEventListener('click', () => {
      ctx.dispatch({ op: 'call' });
    });
    root.querySelector('#ld-next-round')?.addEventListener('click', () => {
      ctx.dispatch({ op: 'next_round' });
    });
    root.querySelector('#ld-rematch')?.addEventListener('click', () => {
      ctx.rematch();
    });
    root.querySelector('#ld-back-lobby')?.addEventListener('click', () => {
      ctx.backToLobby();
    });
  },
});
