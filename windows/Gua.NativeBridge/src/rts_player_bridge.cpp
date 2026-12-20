#include "gua_native_bridge.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#include <audioclient.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>

// WinUI 3 ISwapChainPanelNative (Microsoft.UI.Xaml.Media.DXInterop.h)
MIDL_INTERFACE("63aad0b8-7c24-40ff-85a8-640d944cc325")
IGuaSwapChainPanelNative : public IUnknown {
public:
    virtual HRESULT STDMETHODCALLTYPE SetSwapChain(IDXGISwapChain* swapChain) = 0;
};
#endif

#if GUA_HAS_RTS_SDK
#include "rts_api.h"
#else
// 阿里云 Windows Native RTS SDK 2.5.0 官方 ABI 占位定义（与 ali_net_api.h / rts_api.h 字节级一致）
struct pusher_delay {
    long long cap_time_ms;
    long long enc_time_ms;
};

struct rts_worker_demux_info {
    int audio_flag;        // 1 = 有效
    int audio_channels;    // 例如 2
    int audio_sample_rate; // 例如 48000

    int video_flag;        // 1 = 有效
    int video_codec;       // 1 = H.264, 2 = H.265/HEVC
    int video_width;
    int video_height;
    int video_profile;
    int video_level;

    unsigned char spspps[10 * 1024];
    int spspps_len;
};

struct rts_frame {
    void* buf;                  // 帧数据指针
    int size;                   // 帧字节数
    int is_audio;               // 1 = PCM 音频帧, 0 = 压缩视频帧 (H.264/HEVC)
    unsigned long long pts;     // ms
    unsigned long long dts;     // ms
    int flag;                   // 视频标志：bit0=关键帧, bit1=损坏, bit2=sps, bit3=sps变化
    int duration;               // ms
    void (*free_ptr)(struct rts_frame*);
    unsigned int uid;
    struct pusher_delay delay;
};

struct rts_glue_funcs {
    int api_version; // 必须为 2
    int (*preconfig)(const char* key, const char* val);
    void* (*open)(const char* url, const char* mode);
    void (*close)(void* handle);
    long long (*ioctl)(void* handle, const char* cmd, void* arg);
    int (*read)(struct rts_frame** frame, void* handle);
    int (*write)(struct rts_frame** frame, void* handle);
};
#endif

#if GUA_HAS_FFMPEG
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}
#endif

namespace {

using GetRtsFuncsFn = const struct rts_glue_funcs* (*)(int version);

enum RtsStateCode : int32_t {
    StateIdle = 0,
    StateConnecting = 1,
    StatePlaying = 2,
    StateReconnecting = 3,
    StateError = 4,
};

#ifdef _WIN32

using Microsoft::WRL::ComPtr;

/**
 * 轻量级 WASAPI 共享模式音频输出：
 * - 不抢占系统/语音独占焦点（与 ARTC 语音平滑混音）
 * - 支持 0.0 .. 1.5 软件音量增益与静音
 */
class WasapiAudioOut {
public:
    ~WasapiAudioOut() { Shutdown(); }

    bool Init(int sample_rate, int channels) {
        Shutdown();
        HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        com_initialized_ = SUCCEEDED(hr);

        ComPtr<IMMDeviceEnumerator> enumerator;
        hr = CoCreateInstance(
            __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
            __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(enumerator.GetAddressOf()));
        if (FAILED(hr)) return false;

        ComPtr<IMMDevice> device;
        hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, device.GetAddressOf());
        if (FAILED(hr)) return false;

        hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(client_.GetAddressOf()));
        if (FAILED(hr)) return false;

        WAVEFORMATEX* mix = nullptr;
        hr = client_->GetMixFormat(&mix);
        if (FAILED(hr) || !mix) return false;

        // 使用设备混音格式（Float32），降低重采样延迟
        mix_sample_rate_ = static_cast<int>(mix->nSamplesPerSec);
        mix_channels_ = static_cast<int>(mix->nChannels);

        // 20ms 低延迟音频缓冲
        constexpr REFERENCE_TIME hns_buffer = 200000;
        hr = client_->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, hns_buffer, 0, mix, nullptr);
        CoTaskMemFree(mix);
        if (FAILED(hr)) return false;

        hr = client_->GetBufferSize(&buffer_frames_);
        if (FAILED(hr)) return false;

        hr = client_->GetService(__uuidof(IAudioRenderClient), reinterpret_cast<void**>(render_.GetAddressOf()));
        if (FAILED(hr)) return false;

        hr = client_->Start();
        if (FAILED(hr)) return false;

        input_sample_rate_ = sample_rate > 0 ? sample_rate : 48000;
        input_channels_ = channels > 0 ? channels : 2;
        initialized_ = true;
        return true;
    }

    int MixSampleRate() const { return mix_sample_rate_; }
    int MixChannels() const { return mix_channels_; }

    void WriteFloatInterleaved(const float* samples, int frame_count, float volume, bool muted) {
        if (!initialized_ || !client_ || !render_ || !samples || frame_count <= 0) return;

        UINT32 padding = 0;
        if (FAILED(client_->GetCurrentPadding(&padding))) return;
        const UINT32 available = buffer_frames_ > padding ? (buffer_frames_ - padding) : 0;
        const UINT32 to_write = std::min(static_cast<UINT32>(frame_count), available);
        if (to_write == 0) return;

        BYTE* dst = nullptr;
        if (FAILED(render_->GetBuffer(to_write, &dst)) || !dst) return;

        const float gain = muted ? 0.0f : std::clamp(volume, 0.0f, 1.5f);
        auto* out = reinterpret_cast<float*>(dst);
        const size_t total = static_cast<size_t>(to_write) * static_cast<size_t>(mix_channels_);
        if (gain == 0.0f) {
            std::memset(out, 0, total * sizeof(float));
        } else {
            for (size_t i = 0; i < total; ++i) {
                out[i] = std::clamp(samples[i] * gain, -1.0f, 1.0f);
            }
        }
        render_->ReleaseBuffer(to_write, 0);
    }

    void Shutdown() {
        if (client_) {
            client_->Stop();
            client_.Reset();
        }
        render_.Reset();
        initialized_ = false;
        if (com_initialized_) {
            CoUninitialize();
            com_initialized_ = false;
        }
    }

private:
    ComPtr<IAudioClient> client_;
    ComPtr<IAudioRenderClient> render_;
    UINT32 buffer_frames_{0};
    int mix_sample_rate_{48000};
    int mix_channels_{2};
    int input_sample_rate_{48000};
    int input_channels_{2};
    bool initialized_{false};
    bool com_initialized_{false};
};

/**
 * Direct3D 11 + DXGI Composition SwapChain 渲染器，直接绑定到 WinUI 3 SwapChainPanel。
 */
class D3D11PanelPresenter {
public:
    bool Init() {
        std::lock_guard<std::mutex> lock(mu_);
        if (device_) return true;
        UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
        D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
        HRESULT hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
            levels, 2, D3D11_SDK_VERSION,
            device_.GetAddressOf(), nullptr, context_.GetAddressOf());
        if (FAILED(hr)) return false;

        ComPtr<ID3D10Multithread> mt;
        if (SUCCEEDED(device_.As(&mt))) {
            mt->SetMultithreadProtected(TRUE);
        }
        return true;
    }

    bool AttachPanel(void* panel_unknown) {
        std::lock_guard<std::mutex> lock(mu_);
        panel_.Reset();
        if (!panel_unknown) return true;
        auto* unk = static_cast<IUnknown*>(panel_unknown);
        HRESULT hr = unk->QueryInterface(__uuidof(IGuaSwapChainPanelNative), reinterpret_cast<void**>(panel_.GetAddressOf()));
        if (FAILED(hr)) return false;
        if (swap_chain_) {
            panel_->SetSwapChain(swap_chain_.Get());
        }
        return true;
    }

    bool EnsureSwapChain(int width, int height) {
        std::lock_guard<std::mutex> lock(mu_);
        width = std::max(width, 2);
        height = std::max(height, 2);
        if (!device_ && !InitUnlocked()) return false;

        if (swap_chain_ && width == width_ && height == height_) {
            return true;
        }

        if (swap_chain_) {
            context_->Flush();
            HRESULT hr = swap_chain_->ResizeBuffers(2, static_cast<UINT>(width), static_cast<UINT>(height), DXGI_FORMAT_B8G8R8A8_UNORM, 0);
            if (SUCCEEDED(hr)) {
                width_ = width;
                height_ = height;
                return true;
            }
            swap_chain_.Reset();
        }

        ComPtr<IDXGIDevice1> dxgi_device;
        if (FAILED(device_.As(&dxgi_device))) return false;
        ComPtr<IDXGIAdapter> adapter;
        if (FAILED(dxgi_device->GetAdapter(adapter.GetAddressOf()))) return false;
        ComPtr<IDXGIFactory2> factory;
        if (FAILED(adapter->GetParent(__uuidof(IDXGIFactory2), reinterpret_cast<void**>(factory.GetAddressOf())))) return false;

        DXGI_SWAP_CHAIN_DESC1 desc{};
        desc.Width = static_cast<UINT>(width);
        desc.Height = static_cast<UINT>(height);
        desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.Stereo = FALSE;
        desc.SampleDesc.Count = 1;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 2;
        desc.Scaling = DXGI_SCALING_STRETCH;
        desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
        desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;

        HRESULT hr = factory->CreateSwapChainForComposition(device_.Get(), &desc, nullptr, swap_chain_.GetAddressOf());
        if (FAILED(hr)) return false;

        width_ = width;
        height_ = height;
        if (panel_) {
            panel_->SetSwapChain(swap_chain_.Get());
        }
        return true;
    }

    void PresentBgra(const uint8_t* bgra_data, int stride, int width, int height) {
        std::unique_lock<std::mutex> lock(mu_);
        if (!bgra_data || width <= 0 || height <= 0) return;
        if (!swap_chain_ || width != width_ || height != height_) {
            lock.unlock();
            const bool ok = EnsureSwapChain(width, height);
            lock.lock();
            if (!ok || !swap_chain_) return;
        }

        ComPtr<ID3D11Texture2D> back_buffer;
        if (FAILED(swap_chain_->GetBuffer(0, __uuidof(ID3D11Texture2D), reinterpret_cast<void**>(back_buffer.GetAddressOf())))) {
            return;
        }
        context_->UpdateSubresource(back_buffer.Get(), 0, nullptr, bgra_data, static_cast<UINT>(stride), 0);
        // SyncInterval = 0：零垂直同步排队，最低显示延迟
        swap_chain_->Present(0, 0);
    }

    void Shutdown() {
        std::lock_guard<std::mutex> lock(mu_);
        if (panel_) {
            panel_->SetSwapChain(nullptr);
            panel_.Reset();
        }
        swap_chain_.Reset();
        context_.Reset();
        device_.Reset();
    }

private:
    bool InitUnlocked() {
        UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
        D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
        HRESULT hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
            levels, 2, D3D11_SDK_VERSION,
            device_.GetAddressOf(), nullptr, context_.GetAddressOf());
        return SUCCEEDED(hr);
    }

    std::mutex mu_;
    ComPtr<ID3D11Device> device_;
    ComPtr<ID3D11DeviceContext> context_;
    ComPtr<IDXGISwapChain1> swap_chain_;
    ComPtr<IGuaSwapChainPanelNative> panel_;
    int width_{0};
    int height_{0};
};

#endif // _WIN32

class GuaRtsPlayer {
public:
    explicit GuaRtsPlayer(const gua_rts_callbacks& cbs) : callbacks_(cbs) {
#ifdef _WIN32
        presenter_.Init();
#endif
    }

    ~GuaRtsPlayer() {
        Stop();
#ifdef _WIN32
        presenter_.Shutdown();
        if (rts_module_) {
            FreeLibrary(rts_module_);
            rts_module_ = nullptr;
        }
#endif
    }

    int32_t AttachPanel(void* panel_unknown) {
#ifdef _WIN32
        return presenter_.AttachPanel(panel_unknown) ? 0 : -1;
#else
        (void)panel_unknown;
        return 0;
#endif
    }

    int32_t Resize(int32_t width, int32_t height) {
        surface_width_.store(std::max(2, width));
        surface_height_.store(std::max(2, height));
        return 0;
    }

    int32_t Start(const char* artc_url, float volume, bool muted) {
        Stop();
        if (!artc_url || artc_url[0] == '\0') return -1;

        volume_.store(std::clamp(volume, 0.0f, 1.0f));
        muted_.store(muted);
        url_ = artc_url;
        stop_requested_.store(false);

        NotifyState(StateConnecting, "正在连接直播画面...");
        worker_ = std::thread([this]() { RunLoop(); });
        return 0;
    }

    int32_t Stop() {
        stop_requested_.store(true);
        if (worker_.joinable()) {
            worker_.join();
        }
        NotifyState(StateIdle, "");
        return 0;
    }

    void SetVolume(float volume) { volume_.store(std::clamp(volume, 0.0f, 1.0f)); }
    void SetMuted(bool muted) { muted_.store(muted); }

private:
    void NotifyState(RtsStateCode state, const char* msg) {
        if (callbacks_.on_state_changed) {
            callbacks_.on_state_changed(callbacks_.user_data, static_cast<int32_t>(state), msg ? msg : "");
        }
    }

    void NotifyVideoSize(int32_t w, int32_t h) {
        if (callbacks_.on_video_size_changed) {
            callbacks_.on_video_size_changed(callbacks_.user_data, w, h);
        }
    }

    const rts_glue_funcs* LoadRtsFuncs() {
#ifdef _WIN32
        if (!rts_module_) {
            rts_module_ = LoadLibraryW(L"RtsSDK.dll");
        }
        if (!rts_module_) return nullptr;
        auto fn = reinterpret_cast<GetRtsFuncsFn>(GetProcAddress(rts_module_, "get_rts_funcs"));
        if (!fn) return nullptr;
        return fn(2);
#else
        return nullptr;
#endif
    }

#if GUA_HAS_FFMPEG
    struct GuaAacDecoder {
        AVCodecContext* ctx{nullptr};
        AVFrame* frame{nullptr};
        AVPacket* pkt{nullptr};
        SwrContext* swr{nullptr};
        int out_sample_rate{48000};
        int out_channels{2};
    };

    static void* GuaAacDecoderCreate(int sample_rate, int channels) {
        const AVCodec* codec = avcodec_find_decoder(AV_CODEC_ID_AAC);
        if (!codec) return nullptr;
        auto* dec = new GuaAacDecoder();
        dec->ctx = avcodec_alloc_context3(codec);
        if (!dec->ctx) {
            delete dec;
            return nullptr;
        }
        av_channel_layout_default(&dec->ctx->ch_layout, channels > 0 ? channels : 2);
        dec->ctx->sample_rate = sample_rate > 0 ? sample_rate : 48000;
        if (avcodec_open2(dec->ctx, codec, nullptr) < 0) {
            avcodec_free_context(&dec->ctx);
            delete dec;
            return nullptr;
        }
        dec->frame = av_frame_alloc();
        dec->pkt = av_packet_alloc();
        dec->out_sample_rate = (sample_rate > 0 && sample_rate <= 24000) ? sample_rate * 2 : (sample_rate > 0 ? sample_rate : 48000);
        dec->out_channels = channels > 0 ? channels : 2;
        return dec;
    }

    static int GuaAacDecodeFrame(void* param, unsigned char* data, int len, unsigned char* pcm_out, unsigned int* out_len) {
        if (!param || !data || len <= 0 || !pcm_out || !out_len) return -1;
        *out_len = 0;
        auto* dec = static_cast<GuaAacDecoder*>(param);

        av_packet_unref(dec->pkt);
        dec->pkt->data = data;
        dec->pkt->size = len;
        if (avcodec_send_packet(dec->ctx, dec->pkt) != 0) return -1;

        unsigned int sum = 0;
        if (avcodec_receive_frame(dec->ctx, dec->frame) == 0) {
            if (!dec->swr) {
                AVChannelLayout out_layout{};
                av_channel_layout_default(&out_layout, dec->out_channels);
                swr_alloc_set_opts2(
                    &dec->swr,
                    &out_layout, AV_SAMPLE_FMT_S16, dec->out_sample_rate,
                    &dec->frame->ch_layout, static_cast<AVSampleFormat>(dec->frame->format), dec->frame->sample_rate,
                    0, nullptr);
                if (dec->swr) swr_init(dec->swr);
            }
            if (dec->swr) {
                uint8_t* dst = pcm_out;
                const int samples = swr_convert(
                    dec->swr,
                    &dst,
                    1024 * 4,
                    const_cast<const uint8_t**>(dec->frame->data),
                    dec->frame->nb_samples);
                if (samples > 0) {
                    sum = static_cast<unsigned int>(samples * dec->out_channels * static_cast<int>(sizeof(int16_t)));
                }
            }
            av_frame_unref(dec->frame);
        }
        *out_len = sum;
        return sum > 0 ? 0 : -1;
    }

    static void GuaAacDecoderClose(void* param) {
        auto* dec = static_cast<GuaAacDecoder*>(param);
        if (!dec) return;
        if (dec->swr) swr_free(&dec->swr);
        if (dec->pkt) av_packet_free(&dec->pkt);
        if (dec->frame) av_frame_free(&dec->frame);
        if (dec->ctx) avcodec_free_context(&dec->ctx);
        delete dec;
    }
#endif

    static std::string PtrToDecimalString(const void* ptr) {
        char buf[64]{};
        std::snprintf(buf, sizeof(buf), "%llu", static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(ptr)));
        return std::string(buf);
    }

    void RunLoop() {
        const auto* rts = LoadRtsFuncs();
        if (!rts || rts->api_version != 2) {
            NotifyState(StateError, "当前版本尚未包含直播画面播放组件");
            return;
        }

        // 对延迟不妥协：抖动缓冲压到 250ms，开启断网自动重连，并注入 FFmpeg AAC 解码回调
        if (rts->preconfig) {
            rts->preconfig("AutoReconnect", "true");
            rts->preconfig("BufferingDuration", "250");
            rts->preconfig("SigTimeoutMs", "6000");
#if GUA_HAS_FFMPEG
            const auto cb_create = PtrToDecimalString(reinterpret_cast<const void*>(&GuaAacDecoderCreate));
            const auto cb_decode = PtrToDecimalString(reinterpret_cast<const void*>(&GuaAacDecodeFrame));
            const auto cb_close = PtrToDecimalString(reinterpret_cast<const void*>(&GuaAacDecoderClose));
            rts->preconfig("AacdCreateCallback", cb_create.c_str());
            rts->preconfig("AacdDecodeCallback", cb_decode.c_str());
            rts->preconfig("AacdCloseCallback", cb_close.c_str());
#endif
        }

        void* rts_handle = rts->open ? rts->open(url_.c_str(), "r") : nullptr;
        if (!rts_handle) {
            NotifyState(StateError, "直播画面连接失败");
            return;
        }

#if GUA_HAS_FFMPEG && defined(_WIN32)
        // 轮询 get_stream_info 获取真实编码类型（1=H.264, 2=H.265/HEVC）、SPS/PPS 与音频采样率
        rts_worker_demux_info stream_info{};
        bool got_stream_info = false;
        const auto wait_start = std::chrono::steady_clock::now();
        while (!stop_requested_.load()) {
            stream_info.spspps_len = static_cast<int>(sizeof(stream_info.spspps));
            const long long rc = rts->ioctl ? rts->ioctl(rts_handle, "get_stream_info", &stream_info) : -1;
            if (rc == 0) {
                got_stream_info = true;
                break;
            }
            const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - wait_start).count();
            if (elapsed_ms >= 12000) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }

        if (stop_requested_.load()) {
            if (rts->close) rts->close(rts_handle);
            return;
        }
        if (!got_stream_info) {
            NotifyState(StateError, "未检测到直播流，请确认主播已开始推流");
            if (rts->close) rts->close(rts_handle);
            return;
        }

        AVCodecContext* vdec = nullptr;
        AVBufferRef* hw_device_ctx = nullptr;
        SwsContext* sws = nullptr;
        AVFrame* frame = av_frame_alloc();
        AVFrame* sw_frame = av_frame_alloc();
        AVPacket* pkt = av_packet_alloc();
        std::vector<uint8_t> bgra_buf;
        int last_w = 0;
        int last_h = 0;
        bool announced_playing = false;
        bool wait_good_keyframe = true;

        WasapiAudioOut audio_out;
        SwrContext* swr = nullptr;
        std::vector<float> audio_float_buf;
        int audio_in_rate = 0;
        int audio_in_ch = 0;

        auto open_video_decoder = [&](const rts_worker_demux_info& info) -> bool {
            if (!info.video_flag) return false;
            // 官方定义：1 = H.264，2 = H.265/HEVC
            const AVCodecID av_id = (info.video_codec == 2) ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264;
            const AVCodec* codec = avcodec_find_decoder(av_id);
            if (!codec) return false;

            auto try_open = [&](bool use_hw) -> bool {
                if (vdec) avcodec_free_context(&vdec);
                if (hw_device_ctx) av_buffer_unref(&hw_device_ctx);

                vdec = avcodec_alloc_context3(codec);
                if (!vdec) return false;
                vdec->flags |= AV_CODEC_FLAG_LOW_DELAY;
                vdec->flags2 |= AV_CODEC_FLAG2_FAST;
                vdec->thread_count = 2;
                vdec->width = info.video_width;
                vdec->height = info.video_height;

                if (info.spspps_len > 0 && info.spspps_len <= static_cast<int>(sizeof(info.spspps))) {
                    vdec->extradata = static_cast<uint8_t*>(
                        av_mallocz(static_cast<size_t>(info.spspps_len) + AV_INPUT_BUFFER_PADDING_SIZE));
                    if (vdec->extradata) {
                        std::memcpy(vdec->extradata, info.spspps, static_cast<size_t>(info.spspps_len));
                        vdec->extradata_size = info.spspps_len;
                    }
                }

                if (use_hw && av_hwdevice_ctx_create(&hw_device_ctx, AV_HWDEVICE_TYPE_D3D11VA, nullptr, nullptr, 0) == 0) {
                    vdec->hw_device_ctx = av_buffer_ref(hw_device_ctx);
                }

                if (avcodec_open2(vdec, codec, nullptr) < 0) {
                    avcodec_free_context(&vdec);
                    if (hw_device_ctx) av_buffer_unref(&hw_device_ctx);
                    return false;
                }
                return true;
            };

            // 优先 D3D11VA 硬件解码，失败则无感回退软件解码
            return try_open(true) || try_open(false);
        };

        if (stream_info.video_flag) {
            open_video_decoder(stream_info);
        }

        const int default_audio_rate = stream_info.audio_sample_rate > 0 ? stream_info.audio_sample_rate : 48000;
        const int default_audio_ch = stream_info.audio_channels > 0 ? stream_info.audio_channels : 2;

        while (!stop_requested_.load()) {
            rts_frame* rf = nullptr;
            const int r = rts->read(&rf, rts_handle);
            if (r == 0) {
                std::this_thread::sleep_for(std::chrono::milliseconds(2));
                continue;
            }
            if (r < 0) {
                if (!stop_requested_.load()) {
                    NotifyState(StateReconnecting, "直播画面重连中...");
                    if (rts->ioctl) rts->ioctl(rts_handle, "reload", nullptr);
                    wait_good_keyframe = true;
                    std::this_thread::sleep_for(std::chrono::milliseconds(300));
                }
                continue;
            }
            if (!rf) continue;

            if (!rf->is_audio && rf->buf && rf->size > 0 && vdec) {
                const bool is_key = (rf->flag & 1) != 0;
                const bool is_corrupt = (rf->flag & 2) != 0;
                if (is_corrupt) {
                    wait_good_keyframe = true;
                }
                if (is_key && !is_corrupt) {
                    wait_good_keyframe = false;
                }

                if (!wait_good_keyframe) {
                    av_packet_unref(pkt);
                    pkt->data = static_cast<uint8_t*>(rf->buf);
                    pkt->size = rf->size;
                    pkt->pts = static_cast<int64_t>(rf->pts);
                    pkt->dts = static_cast<int64_t>(rf->dts);
                    if (is_key) pkt->flags |= AV_PKT_FLAG_KEY;

                    if (avcodec_send_packet(vdec, pkt) == 0) {
                        while (avcodec_receive_frame(vdec, frame) == 0) {
                            AVFrame* src = frame;
                            if (frame->format == AV_PIX_FMT_D3D11) {
                                if (av_hwframe_transfer_data(sw_frame, frame, 0) == 0) {
                                    src = sw_frame;
                                }
                            }

                            const int w = src->width;
                            const int h = src->height;
                            if (w > 0 && h > 0) {
                                if (w != last_w || h != last_h) {
                                    last_w = w;
                                    last_h = h;
                                    if (sws) { sws_freeContext(sws); sws = nullptr; }
                                    NotifyVideoSize(w, h);
                                }
                                if (!sws) {
                                    sws = sws_getContext(
                                        w, h, static_cast<AVPixelFormat>(src->format),
                                        w, h, AV_PIX_FMT_BGRA,
                                        SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
                                }
                                if (sws) {
                                    const int stride = w * 4;
                                    bgra_buf.resize(static_cast<size_t>(stride) * static_cast<size_t>(h));
                                    uint8_t* dst_planes[4] = { bgra_buf.data(), nullptr, nullptr, nullptr };
                                    int dst_linesize[4] = { stride, 0, 0, 0 };
                                    sws_scale(sws, src->data, src->linesize, 0, h, dst_planes, dst_linesize);
                                    presenter_.PresentBgra(bgra_buf.data(), stride, w, h);
                                    if (!announced_playing) {
                                        announced_playing = true;
                                        NotifyState(StatePlaying, "");
                                    }
                                }
                            }
                            av_frame_unref(sw_frame);
                            av_frame_unref(frame);
                        }
                    }
                }
            } else if (rf->is_audio && rf->buf && rf->size > 0) {
                // Native RTS SDK 经 AacdDecodeCallback 解码后直接输出 S16LE PCM
                const int sr = default_audio_rate;
                const int ch = default_audio_ch;
                if (sr != audio_in_rate || ch != audio_in_ch) {
                    if (audio_out.Init(sr, ch)) {
                        audio_in_rate = sr;
                        audio_in_ch = ch;
                        if (swr) swr_free(&swr);
                        AVChannelLayout in_layout{}, out_layout{};
                        av_channel_layout_default(&in_layout, ch);
                        av_channel_layout_default(&out_layout, audio_out.MixChannels());
                        swr_alloc_set_opts2(
                            &swr,
                            &out_layout, AV_SAMPLE_FMT_FLT, audio_out.MixSampleRate(),
                            &in_layout, AV_SAMPLE_FMT_S16, sr,
                            0, nullptr);
                        if (swr) swr_init(swr);
                    }
                }
                if (swr) {
                    const int in_samples = rf->size / (ch * 2);
                    const int max_out = static_cast<int>(av_rescale_rnd(
                        swr_get_delay(swr, sr) + in_samples,
                        audio_out.MixSampleRate(), sr, AV_ROUND_UP));
                    audio_float_buf.resize(static_cast<size_t>(max_out) * static_cast<size_t>(audio_out.MixChannels()));
                    const uint8_t* in_planes[1] = { static_cast<const uint8_t*>(rf->buf) };
                    uint8_t* out_planes[1] = { reinterpret_cast<uint8_t*>(audio_float_buf.data()) };
                    const int out_frames = swr_convert(swr, out_planes, max_out, in_planes, in_samples);
                    if (out_frames > 0) {
                        audio_out.WriteFloatInterleaved(audio_float_buf.data(), out_frames, volume_.load(), muted_.load());
                    }
                }
            }

            if (rf->free_ptr) rf->free_ptr(rf);
        }

        if (swr) swr_free(&swr);
        if (sws) sws_freeContext(sws);
        if (vdec) avcodec_free_context(&vdec);
        if (hw_device_ctx) av_buffer_unref(&hw_device_ctx);
        av_packet_free(&pkt);
        av_frame_free(&sw_frame);
        av_frame_free(&frame);
        audio_out.Shutdown();
#else
        NotifyState(StateError, "当前版本尚未包含直播画面解码组件");
#endif

        if (rts->close) rts->close(rts_handle);
    }

    gua_rts_callbacks callbacks_{};
    std::string url_;
    std::thread worker_;
    std::atomic<bool> stop_requested_{false};
    std::atomic<float> volume_{0.7f};
    std::atomic<bool> muted_{false};
    std::atomic<int32_t> surface_width_{1280};
    std::atomic<int32_t> surface_height_{720};
#ifdef _WIN32
    HMODULE rts_module_{nullptr};
    D3D11PanelPresenter presenter_;
#endif
};

} // namespace

extern "C" {

GUA_API void* GUA_CALL gua_rts_create(const gua_rts_callbacks* callbacks) {
    gua_rts_callbacks cbs{};
    if (callbacks) cbs = *callbacks;
    return new GuaRtsPlayer(cbs);
}

GUA_API void GUA_CALL gua_rts_destroy(void* handle) {
    delete static_cast<GuaRtsPlayer*>(handle);
}

GUA_API int32_t GUA_CALL gua_rts_attach_swapchain_panel(void* handle, void* swap_chain_panel_unknown) {
    auto* player = static_cast<GuaRtsPlayer*>(handle);
    return player ? player->AttachPanel(swap_chain_panel_unknown) : -1;
}

GUA_API int32_t GUA_CALL gua_rts_resize(void* handle, int32_t width, int32_t height) {
    auto* player = static_cast<GuaRtsPlayer*>(handle);
    return player ? player->Resize(width, height) : -1;
}

GUA_API int32_t GUA_CALL gua_rts_start(void* handle, const char* artc_url, float volume, int32_t muted) {
    auto* player = static_cast<GuaRtsPlayer*>(handle);
    return player ? player->Start(artc_url, volume, muted != 0) : -1;
}

GUA_API int32_t GUA_CALL gua_rts_stop(void* handle) {
    auto* player = static_cast<GuaRtsPlayer*>(handle);
    return player ? player->Stop() : -1;
}

GUA_API int32_t GUA_CALL gua_rts_set_volume(void* handle, float volume) {
    auto* player = static_cast<GuaRtsPlayer*>(handle);
    if (!player) return -1;
    player->SetVolume(volume);
    return 0;
}

GUA_API int32_t GUA_CALL gua_rts_set_muted(void* handle, int32_t muted) {
    auto* player = static_cast<GuaRtsPlayer*>(handle);
    if (!player) return -1;
    player->SetMuted(muted != 0);
    return 0;
}

} // extern "C"
