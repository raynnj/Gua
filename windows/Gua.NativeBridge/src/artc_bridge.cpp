#include "gua_native_bridge.h"

#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>
#include <sstream>
#include <string>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#endif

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

class GuaArtcContext final : public AliRTCSdk::AliEngineEventListener {
public:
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
        std::lock_guard<std::mutex> lock(mu_);
        destroyed_.store(true);
        if (audio_mgr_) {
            audio_mgr_->Release();
            audio_mgr_ = nullptr;
        }
        if (engine_) {
            engine_->SetEngineEventListener(nullptr);
            engine_->LeaveChannel();
            AliRTCSdk::AliEngine::Destroy();
            engine_ = nullptr;
        }
    }

    int32_t Join(const char* token, const char* channel, const char* uid, const char* name, bool mic_enabled) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!engine_) return -1;
        // 每次进房重置闭耳状态，避免上一房间闭耳后退房导致新房间无声
        deafened_ = false;
        engine_->MuteAllRemoteAudio(false);
        engine_->SetPlayoutVolume(last_volume_);
        // 进房前保持推音频流开启，闭麦仅通过 MuteLocalMic(true) 推静音帧以维持 DataChannel 活跃
        engine_->PublishLocalAudioStream(true);
        engine_->MuteLocalMic(!mic_enabled, AliRTCSdk::AliEngineMuteLocalAudioModeDefault);
        return engine_->JoinChannel(token ? token : "", channel ? channel : "", uid ? uid : "", name ? name : "");
    }

    int32_t Leave() {
        std::lock_guard<std::mutex> lock(mu_);
        if (!engine_) return -1;
        deafened_ = false;
        engine_->MuteAllRemoteAudio(false);
        return engine_->LeaveChannel();
    }

    int32_t MuteLocalMic(bool muted) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!engine_) return -1;
        return engine_->MuteLocalMic(muted, AliRTCSdk::AliEngineMuteLocalAudioModeDefault);
    }

    int32_t SetDeafened(bool deafened) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!engine_) return -1;
        deafened_ = deafened;
        engine_->MuteAllRemoteAudio(deafened);
        return engine_->SetPlayoutVolume(deafened ? 0 : last_volume_);
    }

    int32_t SetPlayoutVolume(int32_t volume_percent) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!engine_) return -1;
        last_volume_ = std::clamp(volume_percent, 0, 200);
        if (deafened_) return 0;
        return engine_->SetPlayoutVolume(last_volume_);
    }

    int32_t SendDataChannel(const uint8_t* data, int32_t length) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!engine_ || !data || length <= 0) return -1;
        AliRTCSdk::AliEngineDataChannelMsg msg{};
        msg.type = AliRTCSdk::AliEngineDataChannelCustom;
        msg.data = const_cast<uint8_t*>(data);
        msg.dataLen = length;
        return engine_->SendDataChannelMessage(msg);
    }

    std::string GetDevicesJson(bool is_recording) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!audio_mgr_) return "[]";
        AliRTCSdk::AliEngineDeviceInfoList* list =
            is_recording ? audio_mgr_->GetAudioCaptureList() : audio_mgr_->GetAudioPlayerList();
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
        std::lock_guard<std::mutex> lock(mu_);
        if (!audio_mgr_) return "";
        auto s = is_recording ? audio_mgr_->GetCurrentAudioCaptureID() : audio_mgr_->GetCurrentAudioPlayerID();
        return s.c_str() ? std::string(s.c_str()) : std::string();
    }

    int32_t SetCurrentDeviceId(bool is_recording, const char* device_id) {
        std::lock_guard<std::mutex> lock(mu_);
        if (!audio_mgr_ || !device_id) return -1;
        return is_recording
            ? audio_mgr_->SetCurrentAudioCaptureID(device_id)
            : audio_mgr_->SetCurrentAudioPlayerID(device_id);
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

private:
    gua_artc_callbacks callbacks_{};
    std::mutex mu_;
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
#ifdef _WIN32
    HMODULE rts = GetModuleHandleW(L"RtsSDK.dll");
    bool loaded_here = false;
    if (!rts) {
        rts = LoadLibraryW(L"RtsSDK.dll");
        loaded_here = (rts != nullptr);
    }
    if (rts && GetProcAddress(rts, "get_rts_funcs") != nullptr) {
        caps |= GUA_CAP_RTS;
    }
    if (loaded_here && rts) {
        FreeLibrary(rts);
    }
#endif
#if GUA_HAS_FFMPEG
    caps |= GUA_CAP_FFMPEG;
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
    int32_t mic_enabled) {
    auto* ctx = static_cast<GuaArtcContext*>(handle);
    if (!ctx) return -1;
#if GUA_HAS_ARTC_SDK
    return ctx->Join(base64_token, channel_id, user_id, user_name, mic_enabled != 0);
#else
    (void)base64_token;
    (void)user_name;
    (void)mic_enabled;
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
