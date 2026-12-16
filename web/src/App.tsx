import { JoinScreen } from './ui/join/JoinScreen';
import { RoomScreen } from './ui/room/RoomScreen';
import { useRoomController } from './ui/room/useRoomController';

export function App() {
  const ctrl = useRoomController();

  return (
    <div className="h-full w-full relative bg-[#0d0f16] text-[#eef1f8]">
      {ctrl.currentRoomCode === null ? (
        <JoinScreen
          profile={ctrl.profile}
          onNicknameChange={(nickname) => ctrl.updateProfile({ nickname })}
          onAvatarChange={(avatarId) => ctrl.updateProfile({ avatarId })}
          onJoinMicChange={(joinMicEnabled) => ctrl.updateProfile({ joinMicEnabled })}
          onEnterRoom={(room) => void ctrl.enterRoom(room)}
        />
      ) : (
        <RoomScreen
          roomCode={ctrl.currentRoomCode}
          myUid={ctrl.profile.uid}
          micEnabled={ctrl.micEnabled}
          deafened={ctrl.deafened}
          liveVolume={ctrl.profile.liveVolume}
          voiceVolume={ctrl.profile.voiceVolume}
          liveMuted={ctrl.liveMuted}
          isBroadcastingLive={ctrl.isBroadcastingLive}
          watchingStream={ctrl.watchingStream}
          watchingHostName={ctrl.watchingHostName}
          livePlayError={ctrl.livePlayError}
          fullscreenStage={ctrl.fullscreenStage}
          danmakuEnabled={ctrl.danmakuEnabled}
          danmakuEntries={ctrl.danmakuEntries}
          whipPushUrl={ctrl.whipPushUrl}
          uploadingFile={ctrl.uploadingFile}
          members={ctrl.members}
          messages={ctrl.messages}
          videoRef={ctrl.videoRef}
          onLeaveRoom={() => void ctrl.leaveRoom()}
          onToggleMic={ctrl.toggleMic}
          onToggleDeafen={ctrl.toggleDeafen}
          onLiveVolumeChange={ctrl.setLiveVolume}
          onVoiceVolumeChange={ctrl.setVoiceVolume}
          onToggleLiveMute={ctrl.toggleLiveMute}
          onToggleFullscreen={() => ctrl.setFullscreenStage((p) => !p)}
          onToggleDanmaku={ctrl.toggleDanmaku}
          onSendText={ctrl.sendTextMessage}
          onSendFile={ctrl.sendFile}
          onToggleBroadcast={ctrl.toggleBroadcast}
          onWatchMember={ctrl.watchMember}
          onStopWatching={ctrl.stopWatching}
        />
      )}

      {ctrl.toast && (
        <div className="pointer-events-none fixed top-16 left-1/2 -translate-x-1/2 z-50 px-4 py-1.5 rounded-full bg-[#1c2030]/95 border border-white/10 text-xs text-white shadow-xl">
          {ctrl.toast}
        </div>
      )}
    </div>
  );
}
