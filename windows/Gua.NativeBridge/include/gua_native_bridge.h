#pragma once

#include <stdint.h>

#ifdef _WIN32
#  ifdef GUA_NATIVE_BRIDGE_EXPORTS
#    define GUA_API __declspec(dllexport)
#  else
#    define GUA_API __declspec(dllimport)
#  endif
#  define GUA_CALL __stdcall
#else
#  define GUA_API
#  define GUA_CALL
#endif

#ifdef __cplusplus
extern "C" {
#endif

// Capability bitmask returned by gua_bridge_get_capabilities()
static const int32_t GUA_CAP_ARTC   = 1 << 0;
static const int32_t GUA_CAP_RTS    = 1 << 1;
static const int32_t GUA_CAP_FFMPEG = 1 << 2;

GUA_API int32_t GUA_CALL gua_bridge_get_capabilities(void);

// -------------------- ARTC Voice + DataChannel --------------------

// Normalized connection status codes for gua_artc_conn_status_cb
static const int32_t GUA_ARTC_CONN_DISCONNECTED = 0;
static const int32_t GUA_ARTC_CONN_CONNECTING   = 1;
static const int32_t GUA_ARTC_CONN_CONNECTED    = 2;
static const int32_t GUA_ARTC_CONN_RECONNECTING = 3;
static const int32_t GUA_ARTC_CONN_FAILED       = 4;

typedef void (GUA_CALL *gua_artc_join_cb)(void* user_data, int32_t result, const char* channel_id, const char* user_id);
typedef void (GUA_CALL *gua_artc_leave_cb)(void* user_data, int32_t result);
typedef void (GUA_CALL *gua_artc_peer_cb)(void* user_data, const char* uid, int32_t is_online);
typedef void (GUA_CALL *gua_artc_dc_cb)(void* user_data, const char* uid, const uint8_t* data, int32_t length);
typedef void (GUA_CALL *gua_artc_volume_cb)(void* user_data, const char* uid, int32_t is_speaking, int32_t volume);
typedef void (GUA_CALL *gua_artc_conn_status_cb)(void* user_data, int32_t status, int32_t reason);

typedef struct gua_artc_callbacks {
    void* user_data;
    gua_artc_join_cb on_join_result;
    gua_artc_leave_cb on_leave_result;
    gua_artc_peer_cb on_peer_presence;
    gua_artc_dc_cb on_data_channel_msg;
    gua_artc_volume_cb on_audio_volume;
    gua_artc_conn_status_cb on_connection_status;
} gua_artc_callbacks;

GUA_API void* GUA_CALL gua_artc_create(const gua_artc_callbacks* callbacks);
GUA_API void  GUA_CALL gua_artc_destroy(void* handle);

GUA_API int32_t GUA_CALL gua_artc_join_channel(
    void* handle,
    const char* base64_token,
    const char* channel_id,
    const char* user_id,
    const char* user_name,
    int32_t mic_enabled);

GUA_API int32_t GUA_CALL gua_artc_leave_channel(void* handle);
GUA_API int32_t GUA_CALL gua_artc_mute_local_mic(void* handle, int32_t muted);
GUA_API int32_t GUA_CALL gua_artc_set_deafened(void* handle, int32_t deafened);
GUA_API int32_t GUA_CALL gua_artc_set_playout_volume(void* handle, int32_t volume_percent);
GUA_API int32_t GUA_CALL gua_artc_send_data_channel(void* handle, const uint8_t* data, int32_t length);

// Returns UTF-8 JSON array: [{"id":"...","name":"..."}]
GUA_API int32_t GUA_CALL gua_artc_get_recording_devices_json(void* handle, char* out_buf, int32_t buf_size);
GUA_API int32_t GUA_CALL gua_artc_get_playout_devices_json(void* handle, char* out_buf, int32_t buf_size);
GUA_API int32_t GUA_CALL gua_artc_get_current_recording_device(void* handle, char* out_buf, int32_t buf_size);
GUA_API int32_t GUA_CALL gua_artc_get_current_playout_device(void* handle, char* out_buf, int32_t buf_size);
GUA_API int32_t GUA_CALL gua_artc_set_recording_device(void* handle, const char* device_id);
GUA_API int32_t GUA_CALL gua_artc_set_playout_device(void* handle, const char* device_id);

// -------------------- RTS 2.0 Sub-Second Live Player --------------------

typedef void (GUA_CALL *gua_rts_state_cb)(void* user_data, int32_t state, const char* message);
typedef void (GUA_CALL *gua_rts_video_size_cb)(void* user_data, int32_t width, int32_t height);

typedef struct gua_rts_callbacks {
    void* user_data;
    gua_rts_state_cb on_state_changed;
    gua_rts_video_size_cb on_video_size_changed;
} gua_rts_callbacks;

GUA_API void* GUA_CALL gua_rts_create(const gua_rts_callbacks* callbacks);
GUA_API void  GUA_CALL gua_rts_destroy(void* handle);
GUA_API int32_t GUA_CALL gua_rts_attach_swapchain_panel(void* handle, void* swap_chain_panel_unknown);
GUA_API int32_t GUA_CALL gua_rts_resize(void* handle, int32_t width, int32_t height);
GUA_API int32_t GUA_CALL gua_rts_start(void* handle, const char* artc_url, float volume, int32_t muted);
GUA_API int32_t GUA_CALL gua_rts_stop(void* handle);
GUA_API int32_t GUA_CALL gua_rts_set_volume(void* handle, float volume);
GUA_API int32_t GUA_CALL gua_rts_set_muted(void* handle, int32_t muted);

#ifdef __cplusplus
}
#endif
