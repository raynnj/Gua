#include "gua_native_bridge.h"

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <sstream>
#include <string>
#include <vector>

#if GUA_HAS_ARTC_SDK
#include "rtc/engine_interface.h"
#include "rtc/engine_device_manager.h"
#endif

namespace {

int32_t CopyStringToBuf(const std::string& src, char* out_buf, int32_t buf_size) {
    if (!out_buf || buf_size <= 0) return -1;
    const size_t copy_len = std::min(src.size(), static_cast<size_t>(buf_size - 1));
    std::memcpy(out_buf, src.data(), copy_len);
    out_buf[copy_len] = '\0';
    return static_cast<int32_t>(copy_len);
}

std::string EscapeJson(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
        }
    }
    return out;
}

#if GUA_HAS_ARTC_SDK

template <typename Fn>
struct MemberFnArg1;

template <typename C, typename R, typename A1>
struct MemberFnArg1<R (C::*)(A1)> {
    using Arg1 = A1;
};

template <typename Fn>
struct MemberFnArgs2;

template <typename C, typename R, typename A1, typename A2>
struct MemberFnArgs2<R (C::*)(A1, A2)> {
    using Arg1 = A1;
    using Arg2 = A2;
};

class GuaArtcContext final : public AliRTCSdk::AliEngineEventListener {
public:
    using OnByeSig = MemberFnArg1<decltype(&AliRTCSdk::AliEngineEventListener::OnBye)>;
    using OnConnStatusSig = MemberFnArgs2<decltype(&AliRTCSdk::AliEngineEventListener::OnConnectionStatusChange)>;

    explicit GuaArtcContext(const gua_artc_callbacks& cbs) : callbacks_(cbs) {
        engine_ = AliRTCSdk::AliEngine::Create("");
        if (engine_) {
            engine_->SetEngineEventListener(this);
            // 开启 DataChannel 收发通道
            engine_->SetParameter("{\"data\":{\"enablePubDataChannel\":true,\"enableSubDataChannel\":true}}");
            // 统一音乐高音质模式 + 仅推音频不推视频（与 Android / Desktop 一致）
            engine_->SetChannelProfile(AliRTCSdk::AliEngineCommunication);
            engine_->SetAudioProfile(
                AliRTCSdk::AliEngineHighQualityMode,
                AliRTCSdk::AliEngineSceneMusicMode);
            engine_->PublishLocalVideoStream(false);
            engine_->PublishLocalAudioStream(true);
            engine_->SetDefaultSubscribeAllRemoteVideoStreams(false);
            engine_->SetDefaultSubscribeAllRemoteAudioStreams(true);
            engine_->EnableAudioVolumeIndication(300, 3, 1);

            void* raw_mgr = nullptr;
            if (engine_->QueryInterface(AliRTCSdk::AliEngineInterfaceAudioDeviceManger, &raw_mgr) == 0 && raw_mgr) {
                audio_mgr_ = static_cast<AliRTCSdk::IAliEngineAudioDeviceManager*>(raw_mgr);
            }
        }
    }

    ~GuaArtcContext() override {
        AliRTCSdk::IAliEngineAudioDeviceManager* audio_mgr = nullptr;
        AliRTCSdk::AliEngine* engine = nullptr;
        {
            std::unique_lock<std::mutex> lock(mu_);
            destroyed_.store(true);
            call_cv_.wait(lock, [this]() { return active_calls_ == 0; });
            audio_mgr = audio_mgr_;
            audio_mgr_ = nullptr;
            engine = engine_;
            engine_ = nullptr;
        }
        // 释放锁后再执行 SDK 销毁与退房，避免 SDK 内部回调线程反向等待 mu_ 导致析构死锁
        if (audio_mgr) {
            audio_mgr->Release();
        }
        if (engine) {
            engine->SetEngineEventListener(nullptr);
            engine->LeaveChannel();
            AliRTCSdk::AliEngine::Destroy();
        }
    }

    int32_t Join(
        const char* token,
        const char* channel,
        const char* uid,
        const char* name,
        bool mic_enabled,
        bool initial_deafened) {
        std::lock_guard<std::mutex> control_lock(control_mu_);
        AliRTCSdk::AliEngine* engine = nullptr;
        int32_t volume = 100;
        const std::string tok(token ? token : "");
        const std::string ch(channel ? channel : "");
        const std::string u(uid ? uid : "");
        const std::string n(name ? name : "");
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !engine_) return -1;
            deafened_ = initial_deafened;
            volume = last_volume_;
            engine = engine_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        // 释放 mu_ 后再调用 SDK 接口，避免析构/回调竞争，同时由 control_mu_ 保证进退房与调音顺序一致
        engine->MuteAllRemoteAudio(false);
        engine->SetPlayoutVolume(initial_deafened ? 0 : volume);
        // 进房前保持推音频流开启，闭麦仅通过 MuteLocalMic(true) 推静音帧以维持 DataChannel 活跃
        engine->PublishLocalAudioStream(true);
        engine->MuteLocalMic(!mic_enabled, AliRTCSdk::AliEngineMuteLocalAudioModeDefault);
        return engine->JoinChannel(tok.c_str(), ch.c_str(), u.c_str(), n.c_str());
    }

    int32_t Leave() {
        std::lock_guard<std::mutex> control_lock(control_mu_);
        AliRTCSdk::AliEngine* engine = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !engine_) return -1;
            deafened_ = false;
            engine = engine_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        // 释放 mu_ 后再调用 LeaveChannel，防止同步事件回调重入导致自死锁
        engine->MuteAllRemoteAudio(false);
        return engine->LeaveChannel();
    }

    int32_t MuteLocalMic(bool muted) {
        std::lock_guard<std::mutex> control_lock(control_mu_);
        AliRTCSdk::AliEngine* engine = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !engine_) return -1;
            engine = engine_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        return engine->MuteLocalMic(muted, AliRTCSdk::AliEngineMuteLocalAudioModeDefault);
    }

    int32_t SetDeafened(bool deafened) {
        std::lock_guard<std::mutex> control_lock(control_mu_);
        AliRTCSdk::AliEngine* engine = nullptr;
        int32_t volume = 100;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !engine_) return -1;
            deafened_ = deafened;
            volume = last_volume_;
            engine = engine_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        // 与 Android/Apple 对齐：闭耳仅调节总播放音量，不调用 MuteAllRemoteAudio 以免破坏子房间单人静音表
        return engine->SetPlayoutVolume(deafened ? 0 : volume);
    }

    int32_t SetPlayoutVolume(int32_t volume_percent) {
        std::lock_guard<std::mutex> control_lock(control_mu_);
        AliRTCSdk::AliEngine* engine = nullptr;
        int32_t volume = 100;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !engine_) return -1;
            last_volume_ = std::clamp(volume_percent, 0, 200);
            if (deafened_) return 0;
            volume = last_volume_;
            engine = engine_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        return engine->SetPlayoutVolume(volume);
    }

    int32_t MuteRemoteAudio(const char* uid, bool muted) {
        if (!uid || uid[0] == '\0') return -1;
        std::lock_guard<std::mutex> control_lock(control_mu_);
        AliRTCSdk::AliEngine* engine = nullptr;
        const std::string target(uid);
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !engine_) return -1;
            engine = engine_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        return engine->MuteRemoteAudio(target.c_str(), muted);
    }

    int32_t SendDataChannel(const uint8_t* data, int32_t length) {
        if (!data || length <= 0) return -1;
        AliRTCSdk::AliEngine* engine = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !engine_) return -1;
            engine = engine_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        AliRTCSdk::AliEngineDataChannelMsg msg{};
        msg.type = AliRTCSdk::AliEngineDataChannelCustom;
        msg.data = const_cast<uint8_t*>(data);
        msg.dataLen = length;
        return engine->SendDataChannelMessage(msg);
    }

    std::string GetDevicesJson(bool is_recording) {
        AliRTCSdk::IAliEngineAudioDeviceManager* audio_mgr = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !audio_mgr_) return "[]";
            audio_mgr = audio_mgr_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        AliRTCSdk::AliEngineDeviceInfoList* list =
            is_recording ? audio_mgr->GetAudioCaptureList() : audio_mgr->GetAudioPlayerList();
        if (!list) return "[]";

        std::ostringstream oss;
        oss << "[";
        const unsigned int count = list->GetCount();
        for (unsigned int i = 0; i < count; ++i) {
            auto info = list->GetDeviceInfo(i);
            const char* id_c = info.deviceID.c_str();
            const char* name_c = info.deviceName.c_str();
            if (i > 0) oss << ",";
            oss << "{\"id\":\"" << EscapeJson(id_c ? id_c : "")
                << "\",\"name\":\"" << EscapeJson(name_c ? name_c : "") << "\"}";
        }
        oss << "]";
        list->Release();
        return oss.str();
    }

    std::string GetCurrentDeviceId(bool is_recording) {
        AliRTCSdk::IAliEngineAudioDeviceManager* audio_mgr = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !audio_mgr_) return "";
            audio_mgr = audio_mgr_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        auto s = is_recording ? audio_mgr->GetCurrentAudioCaptureID() : audio_mgr->GetCurrentAudioPlayerID();
        return s.c_str() ? std::string(s.c_str()) : std::string();
    }

    int32_t SetCurrentDeviceId(bool is_recording, const char* device_id) {
        if (!device_id) return -1;
        const std::string target_id(device_id);
        AliRTCSdk::IAliEngineAudioDeviceManager* audio_mgr = nullptr;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (destroyed_.load() || !audio_mgr_) return -1;
            audio_mgr = audio_mgr_;
            ++active_calls_;
        }
        ActiveCallGuard guard(this);
        return is_recording
            ? audio_mgr->SetCurrentAudioCaptureID(target_id.c_str())
            : audio_mgr->SetCurrentAudioPlayerID(target_id.c_str());
    }

    // AliEngineEventListener overrides
    void OnJoinChannelResult(int result, const char* channel, const char* userId, int /*elapsed*/) override {
        if (destroyed_.load()) return;
        if (callbacks_.on_join_result) {
            callbacks_.on_join_result(callbacks_.user_data, result, channel ? channel : "", userId ? userId : "");
        }
    }

    void OnLeaveChannelResult(int result, AliRTCSdk::AliEngineStats /*stats*/) override {
        if (destroyed_.load()) return;
        if (callbacks_.on_leave_result) {
            callbacks_.on_leave_result(callbacks_.user_data, result);
        }
    }

    void OnRemoteUserOnLineNotify(const char* uid, int /*elapsed*/) override {
        if (destroyed_.load()) return;
        if (callbacks_.on_peer_presence) {
            callbacks_.on_peer_presence(callbacks_.user_data, uid ? uid : "", 1);
        }
    }

    void OnRemoteUserOffLineNotify(const char* uid, AliRTCSdk::AliEngineUserOfflineReason /*reason*/) override {
        if (destroyed_.load()) return;
        if (callbacks_.on_peer_presence) {
            callbacks_.on_peer_presence(callbacks_.user_data, uid ? uid : "", 0);
        }
    }

    void OnDataChannelMessage(const char* uid, const AliRTCSdk::AliEngineDataChannelMsg& msg) override {
        if (destroyed_.load()) return;
        if (callbacks_.on_data_channel_msg && msg.data && msg.dataLen > 0) {
            callbacks_.on_data_channel_msg(
                callbacks_.user_data,
                uid ? uid : "",
                static_cast<const uint8_t*>(msg.data),
                msg.dataLen);
        }
    }

    void OnAudioVolumeCallback(const AliRTCSdk::AliEngineUserVolumeInfo* volumeInfo, int volumeInfoCount, int /*totalVolume*/) override {
        if (destroyed_.load() || !callbacks_.on_audio_volume) return;
        callbacks_.on_audio_volume(callbacks_.user_data, "__reset__", 0, 0);
        if (volumeInfo && volumeInfoCount > 0) {
            for (int i = 0; i < volumeInfoCount; ++i) {
                const char* uid_c = volumeInfo[i].uid.c_str();
                const int32_t speaking = (volumeInfo[i].speechState || volumeInfo[i].volume > 12) ? 1 : 0;
                callbacks_.on_audio_volume(callbacks_.user_data, uid_c ? uid_c : "", speaking, volumeInfo[i].volume);
            }
        }
        callbacks_.on_audio_volume(callbacks_.user_data, "__commit__", 0, 0);
    }

    void OnConnectionLost() override {
        if (destroyed_.load() || !callbacks_.on_connection_status) return;
        callbacks_.on_connection_status(callbacks_.user_data, GUA_ARTC_CONN_RECONNECTING, 0);
    }

    void OnTryToReconnect() override {
        if (destroyed_.load() || !callbacks_.on_connection_status) return;
        callbacks_.on_connection_status(callbacks_.user_data, GUA_ARTC_CONN_RECONNECTING, 0);
    }

    void OnConnectionRecovery() override {
        if (destroyed_.load() || !callbacks_.on_connection_status) return;
        callbacks_.on_connection_status(callbacks_.user_data, GUA_ARTC_CONN_CONNECTED, 0);
    }

    void OnConnectionStatusChange(OnConnStatusSig::Arg1 status, OnConnStatusSig::Arg2 reason) override {
        if (destroyed_.load() || !callbacks_.on_connection_status) return;
        // AliEngineConnectionStatus: 0=Init, 1=Disconnected, 2=Connecting, 3=Connected, 4=Reconnecting, 5=Failed
        const int s = static_cast<int>(status);
        int32_t mapped = -1;
        if (s == 3) {
            mapped = GUA_ARTC_CONN_CONNECTED;
        } else if (s == 4) {
            mapped = GUA_ARTC_CONN_RECONNECTING;
        } else if (s == 5) {
            mapped = GUA_ARTC_CONN_FAILED;
        }
        if (mapped >= 0) {
            callbacks_.on_connection_status(callbacks_.user_data, mapped, static_cast<int32_t>(reason));
        }
    }

    void OnBye(OnByeSig::Arg1 code) override {
        if (destroyed_.load() || !callbacks_.on_connection_status) return;
        callbacks_.on_connection_status(callbacks_.user_data, GUA_ARTC_CONN_FAILED, static_cast<int32_t>(code));
    }

private:
    struct ActiveCallGuard {
        GuaArtcContext* self;
        explicit ActiveCallGuard(GuaArtcContext* ctx) : self(ctx) {}
        ~ActiveCallGuard() {
            std::lock_guard<std::mutex> lock(self->mu_);
            if (--self->active_calls_ == 0) {
                self->call_cv_.notify_all();
            }
        }
    };

    gua_artc_callbacks callbacks_{};
    std::mutex control_mu_;
    std::mutex mu_;
    std::condition_variable call_cv_;
    int active_calls_{0};
    std::atomic<bool> destroyed_{false};
    AliRTCSdk::AliEngine* engine_{nullptr};
    AliRTCSdk::IAliEngineAudioDeviceManager* audio_mgr_{nullptr};
    bool deafened_{false};
    int32_t last_volume_{100};
};

#else

// 无本地 AliRTCSdk 时的占位实现，保证 CI 与界面开发可正常编译运行
struct GuaArtcContext {
    gua_artc_callbacks callbacks{};
    explicit GuaArtcContext(const gua_artc_callbacks& cbs) : callbacks(cbs) {}
};

#endif

} // namespace

extern "C" {

GUA_API int32_t GUA_CALL gua_bridge_get_capabilities(void) {
    int32_t caps = 0;
#if GUA_HAS_ARTC_SDK
    caps |= GUA_CAP_ARTC;
#endif
    return caps;
}

GUA_API void* GUA_CALL gua_artc_create(const gua_artc_callbacks* callbacks) {
    gua_artc_callbacks cbs{};
    if (callbacks) cbs = *callbacks;
    return new GuaArtcContext(cbs);
}

GUA_API void GUA_CALL gua_artc_destroy(void* handle) {
    delete static_cast<GuaArtcContext*>(handle);
}

GUA_API int32_t GUA_CALL gua_artc_join_channel(
    void* handle,
    const char* base64_token,
    const char* channel_id,
    const char* user_id,
    const char* user_name,
    int32_t mic_enabled,
    int32_t initial_deafened) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->Join(base64_token, channel_id, user_id, user_name, mic_enabled != 0, initial_deafened != 0);
#else
    (void)base64_token;
    (void)user_name;
    (void)mic_enabled;
    (void)initial_deafened;
    if (ctx->callbacks.on_join_result) {
        ctx->callbacks.on_join_result(ctx->callbacks.user_data, -1001, channel_id ? channel_id : "", user_id ? user_id : "");
    }
    return -1001;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_leave_channel(void* handle) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->Leave();
#else
    return 0;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_mute_local_mic(void* handle, int32_t muted) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->MuteLocalMic(muted != 0);
#else
    (void)muted;
    return 0;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_set_deafened(void* handle, int32_t deafened) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->SetDeafened(deafened != 0);
#else
    (void)deafened;
    return 0;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_set_playout_volume(void* handle, int32_t volume_percent) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->SetPlayoutVolume(volume_percent);
#else
    (void)volume_percent;
    return 0;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_mute_remote_audio(void* handle, const char* uid, int32_t muted) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->MuteRemoteAudio(uid, muted != 0);
#else
    (void)uid;
    (void)muted;
    return 0;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_send_data_channel(void* handle, const uint8_t* data, int32_t length) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->SendDataChannel(data, length);
#else
    (void)data;
    (void)length;
    return -1001;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_get_recording_devices_json(void* handle, char* out_buf, int32_t buf_size) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return CopyStringToBuf("[]", out_buf, buf_size);
#if GUA_HAS_ARTC_SDK
    return CopyStringToBuf(ctx->GetDevicesJson(true), out_buf, buf_size);
#else
    return CopyStringToBuf("[]", out_buf, buf_size);
#endif
}

GUA_API int32_t GUA_CALL gua_artc_get_playout_devices_json(void* handle, char* out_buf, int32_t buf_size) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return CopyStringToBuf("[]", out_buf, buf_size);
#if GUA_HAS_ARTC_SDK
    return CopyStringToBuf(ctx->GetDevicesJson(false), out_buf, buf_size);
#else
    return CopyStringToBuf("[]", out_buf, buf_size);
#endif
}

GUA_API int32_t GUA_CALL gua_artc_get_current_recording_device(void* handle, char* out_buf, int32_t buf_size) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return CopyStringToBuf("", out_buf, buf_size);
#if GUA_HAS_ARTC_SDK
    return CopyStringToBuf(ctx->GetCurrentDeviceId(true), out_buf, buf_size);
#else
    return CopyStringToBuf("", out_buf, buf_size);
#endif
}

GUA_API int32_t GUA_CALL gua_artc_get_current_playout_device(void* handle, char* out_buf, int32_t buf_size) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return CopyStringToBuf("", out_buf, buf_size);
#if GUA_HAS_ARTC_SDK
    return CopyStringToBuf(ctx->GetCurrentDeviceId(false), out_buf, buf_size);
#else
    return CopyStringToBuf("", out_buf, buf_size);
#endif
}

GUA_API int32_t GUA_CALL gua_artc_set_recording_device(void* handle, const char* device_id) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->SetCurrentDeviceId(true, device_id);
#else
    (void)device_id;
    return -1001;
#endif
}

GUA_API int32_t GUA_CALL gua_artc_set_playout_device(void* handle, const char* device_id) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->SetCurrentDeviceId(false, device_id);
#else
    (void)device_id;
    return -1001;
#endif
}

} // extern "C"
