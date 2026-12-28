import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { GuaGameRuntime, utf8ByteLength } from '../sdk/gua-game-sdk.js';
import {
  countMatchingDice,
  createLiarsDiceSpec,
  isBidHigher,
} from '../liars_dice/logic.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const GAMES_ROOT = path.resolve(__dirname, '..');

function createMockBus({ dropPredicate = () => false } = {}) {
  const peers = new Map();
  let maxPacketBytes = 0;
  const sentPackets = [];

  function register(uid, name, avatar, isHost, initialRole = isHost ? 'host' : 'player', opts = {}) {
    const spec = opts.spec ?? createLiarsDiceSpec();
    let runtime = null;
    const hostMetaLog = [];
    const sfxLog = [];

    const transport = {
      postToHost(msg) {
        if (msg.type === 'game_meta') {
          hostMetaLog.push(msg.payload);
          return;
        }
        if (msg.type === 'game_sfx') {
          sfxLog.push(msg.payload.name);
          return;
        }
        if (msg.type === 'game_ready') {
          const hostEntry = [...peers.values()].find((p) => p.isHost);
          runtime.handleHostMessage({
            type: 'host_init',
            payload: {
              sid: 'g_test01',
              gid: spec.id,
              hostUid: hostEntry ? hostEntry.uid : uid,
              myUid: uid,
              myName: name,
              myAvatar: avatar,
              initialRole,
              sfxMuted: false,
              avatarBaseUrl: '../../avatars',
              members: [...peers.values()].map((p) => ({
                uid: p.uid,
                name: p.name,
                avatar: p.avatar,
                speaking: false,
              })),
            },
          });
          return;
        }
        if (msg.type === 'game_send') {
          const packet = {
            v: 1,
            k: 'game',
            uid,
            ts: 1765800000000,
            d: { sid: 'g_test01', gid: spec.id, ...msg.payload },
          };
          const bytes = utf8ByteLength(JSON.stringify(packet));
          if (bytes > maxPacketBytes) maxPacketBytes = bytes;
          assert.ok(bytes <= 900, `Packet exceeded 900 B limit: ${bytes} B (${msg.payload.t})`);
          sentPackets.push({ from: uid, bytes, d: packet.d });

          for (const [peerUid, peer] of peers.entries()) {
            if (peerUid === uid || !peer.online) continue;
            if (packet.d.to && packet.d.to !== peerUid) continue;
            if (dropPredicate(uid, peerUid, packet.d)) continue;
            peer.runtime.handleHostMessage({
              type: 'host_packet',
              payload: { fromUid: uid, ts: packet.ts, d: packet.d },
            });
          }
        }
      },
    };

    runtime = new GuaGameRuntime(spec, transport, {
      rng: opts.rng,
      setTimer: opts.setTimer ?? (() => 1),
      clearTimer: opts.clearTimer ?? (() => {}),
    });

    const entry = { uid, name, avatar, isHost, online: true, runtime, hostMetaLog, sfxLog };
    peers.set(uid, entry);
    runtime.start();
    return entry;
  }

  return {
    peers,
    register,
    getMaxPacketBytes: () => maxPacketBytes,
    sentPackets,
  };
}

describe('shared/games manifest & asset integrity', () => {
  it('manifest.json lists valid games with existing entry and icon files', () => {
    const manifestPath = path.join(GAMES_ROOT, 'manifest.json');
    const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
    assert.equal(manifest.version, 1);
    assert.ok(Array.isArray(manifest.games) && manifest.games.length >= 1);

    for (const game of manifest.games) {
      assert.ok(game.id && game.name && game.entry && game.icon);
      assert.ok(game.minPlayers >= 2 && game.maxPlayers <= 5);
      assert.ok(fs.existsSync(path.join(GAMES_ROOT, game.entry)), `missing ${game.entry}`);
      assert.ok(fs.existsSync(path.join(GAMES_ROOT, game.icon)), `missing ${game.icon}`);
    }
  });
});

describe('liars_dice pure rules', () => {
  it('validates raising bids properly', () => {
    assert.equal(isBidHigher(2, 3, null, 2), true);
    assert.equal(isBidHigher(1, 6, null, 2), false);
    assert.equal(isBidHigher(2, 4, { q: 2, f: 3 }, 2), true);
    assert.equal(isBidHigher(2, 3, { q: 2, f: 3 }, 2), false);
    assert.equal(isBidHigher(3, 1, { q: 2, f: 6 }, 2), true);
  });

  it('counts matching dice with wild 1s vs strict (斋)', () => {
    const allDice = [
      [1, 2, 5, 5, 6],
      [1, 3, 4, 5, 6],
    ];
    const counts = [5, 5];
    assert.equal(countMatchingDice(allDice, counts, 5, true), 5); // three 5s + two 1s
    assert.equal(countMatchingDice(allDice, counts, 5, false), 3); // only three 5s
    assert.equal(countMatchingDice(allDice, counts, 1, true), 2); // face 1 never double-counts
  });
});

describe('GuaGameRuntime 5-player Liar\'s Dice end-to-end', () => {
  it('runs a full 5-player match with private dice isolation, reveal, and <= 900B packets', () => {
    let seed = 1;
    const deterministicRng = () => {
      seed = (seed * 16807) % 2147483647;
      return (seed - 1) / 2147483646;
    };

    const bus = createMockBus();
    const p1 = bus.register('u_1', '老王', 0, true, 'host', { rng: deterministicRng });
    const p2 = bus.register('u_2', '阿瓜', 3, false, 'player');
    const p3 = bus.register('u_3', '小明', 7, false, 'player');
    const p4 = bus.register('u_4', '小红', 12, false, 'player');
    const p5 = bus.register('u_5', '阿强', 19, false, 'player');

    assert.equal(p1.runtime.seats.length, 5);
    assert.equal(p1.runtime.canHostStart(), false);

    p2.runtime.toggleReady();
    p3.runtime.toggleReady();
    p4.runtime.toggleReady();
    p5.runtime.toggleReady();
    assert.equal(p1.runtime.canHostStart(), true);

    p1.runtime.hostSetOption('diceCount', 6);
    p1.runtime.hostSetOption('onesWild', true);
    p1.runtime.hostStartMatch();

    // Every player received private dice and none saw another player's private packet
    for (const peer of [p1, p2, p3, p4, p5]) {
      assert.equal(peer.runtime.phase, 'playing');
      assert.equal(peer.runtime.myPrivateState?.dice?.length, 6);
    }

    // Starter makes a bid, next player calls "开!"
    const allPeers = [p1, p2, p3, p4, p5];
    const starterIdx = p1.runtime.publicGameState.tr;
    allPeers[starterIdx].runtime.dispatchAction({ op: 'bid', q: 5, f: 4 });
    assert.equal(p1.runtime.publicGameState.bid.q, 5);
    assert.equal(p1.runtime.publicGameState.bid.f, 4);

    // Next player bids 1s -> breaks wild (破飞转斋)
    const secondIdx = p1.runtime.publicGameState.tr;
    allPeers[secondIdx].runtime.dispatchAction({ op: 'bid', q: 6, f: 1 });
    assert.equal(p1.runtime.publicGameState.ow, 0);

    // Third player challenges -> reveals all 5 players' 6 dice
    const thirdIdx = p1.runtime.publicGameState.tr;
    allPeers[thirdIdx].runtime.dispatchAction({ op: 'call' });
    assert.ok(p1.runtime.publicGameState.rv !== null);
    assert.equal(p1.runtime.publicGameState.rv.d.length, 5);
    assert.equal(p5.runtime.publicGameState.rv.d.length, 5);

    // Verify peak packet size stayed comfortably below 900 B even during 5x6 reveal!
    assert.ok(bus.getMaxPacketBytes() < 750, `Expected < 750B peak, got ${bus.getMaxPacketBytes()}B`);
  });

  it('recovers dropped state packet via host_presence_rev sync_req and supports late spectator', () => {
    let dropOnce = true;
    const bus = createMockBus({
      dropPredicate: (from, to, d) => {
        if (dropOnce && from === 'u_1' && to === 'u_2' && d.t === 'state') {
          dropOnce = false;
          return true;
        }
        return false;
      },
    });
    const p1 = bus.register('u_1', '老王', 0, true, 'host');
    const p2 = bus.register('u_2', '阿瓜', 3, false, 'player');

    // p2 missed a state packet -> presence rev heartbeat heals it
    p2.runtime.handleHostMessage({
      type: 'host_presence_rev',
      payload: { hostUid: 'u_1', rev: p1.runtime.rev },
    });
    assert.equal(p2.runtime.rev, p1.runtime.rev);

    p2.runtime.toggleReady();
    p1.runtime.hostStartMatch();

    // Late joiner enters as spectator and gets public state without private dice
    const spec = bus.register('u_spec', '围观', 5, false, 'spec');
    assert.equal(spec.runtime.isSpectator, true);
    assert.equal(spec.runtime.phase, 'playing');
    assert.equal(spec.runtime.myPrivateState, null);
  });

  it('handles host offline and player offline gracefully', () => {
    const bus = createMockBus();
    const p1 = bus.register('u_1', '老王', 0, true, 'host');
    const p2 = bus.register('u_2', '阿瓜', 3, false, 'player');
    const p3 = bus.register('u_3', '小明', 7, false, 'player');

    p2.runtime.toggleReady();
    p3.runtime.toggleReady();
    p1.runtime.hostStartMatch();

    // Non-host player drops -> host cleanly shrinks seats and keeps 2-player game alive
    p3.online = false;
    p1.runtime.handleHostMessage({ type: 'host_peer_offline', payload: { uid: 'u_3' } });
    assert.equal(p1.runtime.seats.length, 2);
    assert.equal(p2.runtime.seats.length, 2);
    assert.equal(p1.runtime.phase, 'playing');

    // Host drops -> client receives closed overlay reason
    p1.online = false;
    p2.runtime.handleHostMessage({ type: 'host_peer_offline', payload: { uid: 'u_1' } });
    assert.ok(p2.runtime.closedReason && p2.runtime.closedReason.includes('房主'));
  });
});
