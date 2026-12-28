/**
 * 大话骰（吹牛骰）纯规则引擎（零 DOM 依赖，房主权威执行，同时供 Node 单元测试）。
 *
 * 规则要点：
 * - 2～5 人游玩，每人初始 5 或 6 颗暗骰（通过 priv 下发，彼此不可见）
 * - 支持「飞」（1点可作任意点数通用，一旦有人叫 1 点则本轮自动破飞转斋）与「斋」（1点不通用）
 * - 支持「单局快玩」（一开定胜负，记录胜场，随时下一把）与「淘汰赛」（输家减 1 颗骰子，留到最后夺冠）
 */

export const LIARS_DICE_OPTIONS = [
  {
    key: 'mode',
    label: '玩法模式',
    type: 'select',
    choices: [
      { value: 'quick', label: '快玩计分' },
      { value: 'elim', label: '扣骰淘汰' },
    ],
    default: 'quick',
  },
  {
    key: 'diceCount',
    label: '每人骰子数',
    type: 'select',
    choices: [
      { value: 5, label: '5 颗' },
      { value: 6, label: '6 颗' },
    ],
    default: 5,
  },
  {
    key: 'onesWild',
    label: '1点通用(飞)',
    type: 'boolean',
    trueLabel: '飞(通用)',
    falseLabel: '斋(纯点)',
    default: true,
  },
];

export function isBidHigher(nextQ, nextF, currentBid, minTotalQty = 2) {
  if (!Number.isInteger(nextQ) || !Number.isInteger(nextF)) return false;
  if (nextF < 1 || nextF > 6) return false;
  if (nextQ < minTotalQty || nextQ > 30) return false;
  if (!currentBid) return true;
  if (nextQ > currentBid.q) return true;
  if (nextQ === currentBid.q && nextF > currentBid.f) return true;
  return false;
}

export function countMatchingDice(allDiceBySeat, counts, face, onesWildActive) {
  let total = 0;
  for (let i = 0; i < counts.length; i++) {
    if (counts[i] <= 0) continue;
    const dice = allDiceBySeat[i] || [];
    for (const d of dice) {
      if (d === face || (onesWildActive && face !== 1 && d === 1)) {
        total++;
      }
    }
  }
  return total;
}

export function getTotalAliveDice(counts) {
  return counts.reduce((acc, c) => acc + Math.max(0, c), 0);
}

export function getAliveSeatIndices(counts) {
  const out = [];
  for (let i = 0; i < counts.length; i++) {
    if (counts[i] > 0) out.push(i);
  }
  return out;
}

export function createLiarsDiceSpec() {
  function rollAllForRound(utils, seats, counts) {
    const privateStates = {};
    for (let i = 0; i < seats.length; i++) {
      const uid = seats[i].uid;
      const cnt = counts[i] || 0;
      privateStates[uid] = {
        dice: cnt > 0 ? utils.rollDice(cnt, 6).sort((a, b) => a - b) : [],
      };
    }
    return privateStates;
  }

  return {
    id: 'liars_dice',
    name: '大话骰',
    subtitle: '经典吹牛摇骰子，暗盅心理博弈',
    minPlayers: 2,
    maxPlayers: 5,
    lobbyOptions: LIARS_DICE_OPTIONS,

    initMatch(ctx, seats, options) {
      const diceCount = Number(options.diceCount) === 6 ? 6 : 5;
      const counts = seats.map(() => diceCount);
      const scores = seats.map(() => 0);
      const starter = ctx.utils.randomInt(0, seats.length - 1);
      const privateStates = rollAllForRound(ctx.utils, seats, counts);

      return {
        phase: 'playing',
        publicState: {
          rd: 1,
          tr: starter,
          cnt: counts,
          sc: scores,
          ow: options.onesWild ? 1 : 0,
          bid: null,
          rv: null,
          win: null,
        },
        privateStates,
        event: { type: 'roll', rd: 1 },
      };
    },

    onAction(ctx, { publicState: gs, privateStates, seats, options }, fromUid, action) {
      if (!gs || !action || typeof action !== 'object') return null;
      const seatIdx = seats.findIndex((s) => s.uid === fromUid);
      if (seatIdx < 0) return null;

      // 揭晓阶段：仅房主可触发「下一把」
      if (action.op === 'next_round') {
        if (fromUid !== ctx.hostUid || !gs.rv || gs.win !== null) return null;
        const nextCounts = [...gs.cnt];
        const alive = getAliveSeatIndices(nextCounts);
        if (alive.length < 2) return null;

        let starter = gs.rv.l;
        if (nextCounts[starter] <= 0) {
          starter = ctx.utils.nextIndex(starter, seats.length, (i) => nextCounts[i] > 0);
        }
        const nextPrivate = rollAllForRound(ctx.utils, seats, nextCounts);
        return {
          phase: 'playing',
          publicState: {
            ...gs,
            rd: gs.rd + 1,
            tr: starter,
            cnt: nextCounts,
            ow: options.onesWild ? 1 : 0,
            bid: null,
            rv: null,
          },
          privateStates: nextPrivate,
          broadcastPrivates: true,
          event: { type: 'roll', rd: gs.rd + 1 },
        };
      }

      // 正常对局阶段不可在揭晓态下操作
      if (gs.rv !== null) return null;
      if (seatIdx !== gs.tr || gs.cnt[seatIdx] <= 0) return null;

      if (action.op === 'bid') {
        const q = Number(action.q);
        const f = Number(action.f);
        const aliveCount = getAliveSeatIndices(gs.cnt).length;
        const minQty = Math.max(2, aliveCount);
        const totalDice = getTotalAliveDice(gs.cnt);
        if (q > totalDice || !isBidHigher(q, f, gs.bid, minQty)) {
          return null;
        }
        const nextOw = f === 1 ? 0 : gs.ow;
        const nextTurn = ctx.utils.nextIndex(seatIdx, seats.length, (i) => gs.cnt[i] > 0);
        return {
          publicState: {
            ...gs,
            tr: nextTurn,
            ow: nextOw,
            bid: { i: seatIdx, q, f },
          },
          event: { type: 'bid', i: seatIdx, q, f, brokeWild: gs.ow === 1 && nextOw === 0 },
        };
      }

      if (action.op === 'call') {
        if (!gs.bid || gs.bid.i === seatIdx) return null;
        const allDice = seats.map((s, idx) =>
          gs.cnt[idx] > 0 ? [...(privateStates[s.uid]?.dice || [])] : [],
        );
        const onesWildActive = gs.ow === 1;
        const totalMatch = countMatchingDice(allDice, gs.cnt, gs.bid.f, onesWildActive);
        const bidSuccess = totalMatch >= gs.bid.q;
        const bidderIdx = gs.bid.i;
        const winnerIdx = bidSuccess ? bidderIdx : seatIdx;
        const loserIdx = bidSuccess ? seatIdx : bidderIdx;

        const nextCounts = [...gs.cnt];
        const nextScores = [...gs.sc];
        nextScores[winnerIdx] = (nextScores[winnerIdx] || 0) + 1;

        let championIdx = null;
        if (options.mode === 'elim') {
          nextCounts[loserIdx] = Math.max(0, nextCounts[loserIdx] - 1);
          const remaining = getAliveSeatIndices(nextCounts);
          if (remaining.length <= 1) {
            championIdx = remaining[0] ?? winnerIdx;
          }
        }

        const reveal = {
          c: seatIdx,
          b: bidderIdx,
          q: gs.bid.q,
          f: gs.bid.f,
          ow: gs.ow,
          tot: totalMatch,
          w: winnerIdx,
          l: loserIdx,
          d: allDice,
        };

        return {
          phase: championIdx !== null ? 'ended' : 'playing',
          publicState: {
            ...gs,
            cnt: nextCounts,
            sc: nextScores,
            rv: reveal,
            win: championIdx,
          },
          event: { type: 'reveal', w: winnerIdx, l: loserIdx, tot: totalMatch, q: gs.bid.q, f: gs.bid.f },
        };
      }

      return null;
    },

    onPlayerLeave(ctx, { publicState: gs, privateStates, seats }, leftUid) {
      if (!gs) return null;
      const leftIdx = seats.findIndex((s) => s.uid === leftUid);
      if (leftIdx < 0) return null;

      const remainingSeats = seats.filter((_, idx) => idx !== leftIdx);
      const nextCounts = gs.cnt.filter((_, idx) => idx !== leftIdx);
      const nextScores = gs.sc.filter((_, idx) => idx !== leftIdx);
      const nextPriv = { ...privateStates };
      delete nextPriv[leftUid];

      const alive = getAliveSeatIndices(nextCounts);
      if (alive.length < 2) {
        return {
          phase: 'ended',
          publicState: {
            ...gs,
            cnt: nextCounts,
            sc: nextScores,
            rv: null,
            win: alive[0] ?? 0,
          },
          privateStates: nextPriv,
        };
      }

      let nextTurn = gs.tr;
      if (leftIdx < nextTurn) nextTurn--;
      if (nextTurn >= remainingSeats.length || nextCounts[nextTurn] <= 0) {
        nextTurn = alive[0];
      }

      let nextBid = gs.bid;
      if (nextBid) {
        if (nextBid.i === leftIdx) {
          nextBid = null;
        } else if (nextBid.i > leftIdx) {
          nextBid = { ...nextBid, i: nextBid.i - 1 };
        }
      }

      return {
        publicState: {
          ...gs,
          tr: nextTurn,
          cnt: nextCounts,
          sc: nextScores,
          bid: nextBid,
          rv: null,
        },
        privateStates: nextPriv,
      };
    },
  };
}
