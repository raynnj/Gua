#include "gua_native_bridge.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#include <audioclient.h>
#include <mmreg.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <dxgi1_3.h>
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

// 异步后台诊断日志（仅落盘到 %LOCALAPPDATA%\Gua\live.log，不暴露到用户界面）：
// - 单后台线程 + 有界队列（满队丢弃，绝不阻塞 UI 或解码线程）
// - 长驻 FILE* 句柄（Reset 截断重开，大小超限自动轮转，所有播放器释放时优雅关闭）
class LiveDiagLogger {
public:
    static void Acquire() {
        auto& inst = Instance();
        std::lock_guard<std::mutex> lock(inst.mu_);
        inst.ref_count_++;
        if (inst.ref_count_ == 1) {
            inst.stop_ = false;
            inst.cached_path_ = ResolvePath();
            inst.worker_ = std::thread([&inst]() { inst.RunWorker(); });
        }
    }

    static void Release() {
        auto& inst = Instance();
        std::thread to_join;
        {
            std::lock_guard<std::mutex> lock(inst.mu_);
            if (inst.ref_count_ <= 0) return;
            inst.ref_count_--;
            if (inst.ref_count_ == 0) {
                inst.stop_ = true;
                inst.cv_.notify_one();
                to_join = std::move(inst.worker_);
            }
        }
        if (to_join.joinable()) {
            to_join.join();
        }
    }

    static void Reset() {
        auto& inst = Instance();
        std::lock_guard<std::mutex> lock(inst.mu_);
        if (inst.ref_count_ <= 0 || inst.stop_) return;
        inst.queue_.clear();
        inst.queue_.push_back(LogEntry{ true, "=== Gua Live Session ===" });
        inst.cv_.notify_one();
    }

    static void Log(const char* fmt, ...) {
        if (!fmt) return;
        char buf[512]{};
        va_list args;
        va_start(args, fmt);
        const int written = std::vsnprintf(buf, sizeof(buf), fmt, args);
        va_end(args);
        if (written <= 0) return;

        std::string line(buf, static_cast<size_t>(std::min(written, static_cast<int>(sizeof(buf) - 1))));
        SanitizeAuthKey(line);

        auto& inst = Instance();
        std::lock_guard<std::mutex> lock(inst.mu_);
        if (inst.ref_count_ <= 0 || inst.stop_) return;
        if (inst.queue_.size() >= kMaxQueueSize) {
            return; // 队满直接丢弃，绝不阻塞解码或 UI 线程
        }
        inst.queue_.push_back(LogEntry{ false, std::move(line) });
        inst.cv_.notify_one();
    }

private:
    static constexpr size_t kMaxQueueSize = 128;
    static constexpr int kMaxLinesPerSession = 200;
    static constexpr size_t kMaxFileBytes = 512 * 1024;

    struct LogEntry {
        bool reset_file{false};
        std::string text;
    };

    static LiveDiagLogger& Instance() {
        static LiveDiagLogger logger;
        return logger;
    }

    static void SanitizeAuthKey(std::string& line) {
        size_t pos = 0;
        while ((pos = line.find("auth_key=", pos)) != std::string::npos) {
            const size_t val_start = pos + 9;
            size_t val_end = val_start;
            while (val_end < line.size() &&
                   line[val_end] != '&' &&
                   line[val_end] != ' ' &&
                   line[val_end] != '"' &&
                   line[val_end] != '\'') {
                ++val_end;
            }
            line.replace(val_start, val_end - val_start, "***");
            pos = val_start + 3;
        }
    }

    void OpenFileLocked(bool truncate) {
        if (fp_) {
            std::fclose(fp_);
            fp_ = nullptr;
        }
        if (cached_path_.empty()) return;
        FILE* fp = nullptr;
        if (_wfopen_s(&fp, cached_path_.c_str(), truncate ? L"wb" : L"ab") == 0 && fp) {
            fp_ = fp;
            if (truncate) {
                bytes_written_ = 0;
                session_lines_ = 0;
            }
        }
    }

    void RunWorker() {
        std::deque<LogEntry> batch;
        while (true) {
            {
                std::unique_lock<std::mutex> lock(mu_);
                cv_.wait(lock, [this]() { return stop_ || !queue_.empty(); });
                batch.swap(queue_);
                if (stop_ && batch.empty()) {
                    break;
                }
            }

            for (const auto& entry : batch) {
                if (entry.reset_file) {
                    OpenFileLocked(true);
                    if (fp_) {
                        const int n = std::fprintf(fp_, "%s\n", entry.text.c_str());
                        if (n > 0) bytes_written_ += static_cast<size_t>(n);
                    }
                    continue;
                }

                if (session_lines_ >= kMaxLinesPerSession) continue;
                if (!fp_) {
                    OpenFileLocked(false);
                }
                if (fp_ && bytes_written_ >= kMaxFileBytes) {
                    OpenFileLocked(true);
                }
                if (fp_) {
                    const int n = std::fprintf(fp_, "%s\n", entry.text.c_str());
                    if (n > 0) bytes_written_ += static_cast<size_t>(n);
                    session_lines_++;
                }
            }

            if (fp_) {
                std::fflush(fp_);
            }
            batch.clear();
        }

        if (fp_) {
            std::fclose(fp_);
            fp_ = nullptr;
        }
    }

    static std::wstring ResolvePath() {
        wchar_t buf[MAX_PATH]{};
        const DWORD len = GetEnvironmentVariableW(L"LOCALAPPDATA", buf, MAX_PATH);
        if (len == 0 || len >= MAX_PATH) return {};
        std::wstring dir(buf, len);
        dir += L"\\Gua";
        CreateDirectoryW(dir.c_str(), nullptr);
        return dir + L"\\live.log";
    }

    std::mutex mu_;
    std::condition_variable cv_;
    std::deque<LogEntry> queue_;
    std::thread worker_;
    std::wstring cached_path_;
    FILE* fp_{nullptr};
    size_t bytes_written_{0};
    int session_lines_{0};
    int ref_count_{0};
    bool stop_{false};
};

/**
 * 轻量级 WASAPI 共享模式音频输出：
 * - 不抢占系统/语音独占焦点（与 ARTC 语音平滑混音）
 * - 同时支持 32-bit IEEE_FLOAT 与 16-bit PCM 混音格式，避免缓冲区溢出
 * - 检测 AUDCLNT_E_DEVICE_INVALIDATED 自动重置并支持 2 秒失败退避冷却
 * - 支持 0.0 .. 1.5 软件音量增益与静音
 */
class WasapiAudioOut {
public:
    ~WasapiAudioOut() { Shutdown(); }

    bool IsInitialized() const { return initialized_; }

    bool CanRetryInit() const {
        if (!has_init_failed_) return true;
        const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - last_init_fail_time_).count();
        return elapsed >= 2000;
    }

    bool Init(int sample_rate, int channels) {
        Shutdown();
        HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        com_initialized_ = SUCCEEDED(hr);

        ComPtr<IMMDeviceEnumerator> enumerator;
        ComPtr<IMMDevice> device;
        WAVEFORMATEX* mix = nullptr;

        auto fail = [this, &enumerator, &device, &mix]() -> bool {
            if (mix) {
                CoTaskMemFree(mix);
                mix = nullptr;
            }
            device.Reset();
            enumerator.Reset();
            Shutdown();
            has_init_failed_ = true;
            last_init_fail_time_ = std::chrono::steady_clock::now();
            return false;
        };

        hr = CoCreateInstance(
            __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
            __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(enumerator.GetAddressOf()));
        if (FAILED(hr)) return fail();

        hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, device.GetAddressOf());
        if (FAILED(hr)) return fail();

        hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(client_.GetAddressOf()));
        if (FAILED(hr)) return fail();

        hr = client_->GetMixFormat(&mix);
        if (FAILED(hr) || !mix) return fail();

        const bool format_ok = DetectMixFormat(mix, mix_format_);
        if (!format_ok || mix->nSamplesPerSec == 0 || mix->nChannels == 0) {
            LiveDiagLogger::Log(
                "[wasapi] Unsupported mix format: tag=0x%X bits=%u ch=%u sr=%u",
                static_cast<unsigned>(mix->wFormatTag),
                static_cast<unsigned>(mix->wBitsPerSample),
                static_cast<unsigned>(mix->nChannels),
                static_cast<unsigned>(mix->nSamplesPerSec));
            return fail();
        }

        mix_sample_rate_ = static_cast<int>(mix->nSamplesPerSec);
        mix_channels_ = static_cast<int>(mix->nChannels);

        // 100ms 共享模式环形缓冲容量：单帧 48kHz AAC 为 1024 采样（21.3ms），
        // 20ms 缓冲会截断每帧尾部样本导致杂音；增大容量不会增加 RTS 播放延迟
        constexpr REFERENCE_TIME hns_buffer = 1000000;
        hr = client_->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, hns_buffer, 0, mix, nullptr);
        CoTaskMemFree(mix);
        mix = nullptr;
        if (FAILED(hr)) return fail();

        hr = client_->GetBufferSize(&buffer_frames_);
        if (FAILED(hr)) return fail();

        hr = client_->GetService(__uuidof(IAudioRenderClient), reinterpret_cast<void**>(render_.GetAddressOf()));
        if (FAILED(hr)) return fail();

        hr = client_->Start();
        if (FAILED(hr)) return fail();

        device.Reset();
        enumerator.Reset();

        input_sample_rate_ = sample_rate > 0 ? sample_rate : 48000;
        input_channels_ = channels > 0 ? channels : 2;
        has_init_failed_ = false;
        initialized_ = true;
        return true;
    }

    int MixSampleRate() const { return mix_sample_rate_; }
    int MixChannels() const { return mix_channels_; }

    void WriteFloatInterleaved(const float* samples, int frame_count, float volume, bool muted) {
        if (!initialized_ || !client_ || !render_ || !samples || frame_count <= 0) return;

        UINT32 padding = 0;
        HRESULT hr = client_->GetCurrentPadding(&padding);
        if (hr == AUDCLNT_E_DEVICE_INVALIDATED) {
            LiveDiagLogger::Log("[wasapi] Audio endpoint invalidated (GetCurrentPadding), scheduling re-init");
            Shutdown();
            return;
        }
        if (FAILED(hr)) return;

        const UINT32 available = buffer_frames_ > padding ? (buffer_frames_ - padding) : 0;
        const UINT32 to_write = std::min(static_cast<UINT32>(frame_count), available);
        if (to_write == 0) return;

        BYTE* dst = nullptr;
        hr = render_->GetBuffer(to_write, &dst);
        if (hr == AUDCLNT_E_DEVICE_INVALIDATED) {
            LiveDiagLogger::Log("[wasapi] Audio endpoint invalidated (GetBuffer), scheduling re-init");
            Shutdown();
            return;
        }
        if (FAILED(hr) || !dst) return;

        const float gain = muted ? 0.0f : std::clamp(volume, 0.0f, 1.5f);
        const size_t total = static_cast<size_t>(to_write) * static_cast<size_t>(mix_channels_);

        if (mix_format_ == MixFormat::Float32) {
            auto* out = reinterpret_cast<float*>(dst);
            if (gain == 0.0f) {
                std::memset(out, 0, total * sizeof(float));
            } else {
                for (size_t i = 0; i < total; ++i) {
                    out[i] = std::clamp(samples[i] * gain, -1.0f, 1.0f);
                }
            }
        } else {
            auto* out = reinterpret_cast<int16_t*>(dst);
            if (gain == 0.0f) {
                std::memset(out, 0, total * sizeof(int16_t));
            } else {
                for (size_t i = 0; i < total; ++i) {
                    const float clamped = std::clamp(samples[i] * gain, -1.0f, 1.0f);
                    out[i] = static_cast<int16_t>(std::lround(clamped * 32767.0f));
                }
            }
        }

        hr = render_->ReleaseBuffer(to_write, 0);
        if (hr == AUDCLNT_E_DEVICE_INVALIDATED) {
            LiveDiagLogger::Log("[wasapi] Audio endpoint invalidated (ReleaseBuffer), scheduling re-init");
            Shutdown();
        }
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
    enum class MixFormat {
        Float32,
        Pcm16,
    };

    static bool DetectMixFormat(const WAVEFORMATEX* mix, MixFormat& out_format) {
        static constexpr GUID kSubFormatPcm = {
            0x00000001, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 }
        };
        static constexpr GUID kSubFormatIeeeFloat = {
            0x00000003, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 }
        };

        if (mix->wFormatTag == WAVE_FORMAT_IEEE_FLOAT && mix->wBitsPerSample == 32) {
            out_format = MixFormat::Float32;
            return true;
        }
        if (mix->wFormatTag == WAVE_FORMAT_PCM && mix->wBitsPerSample == 16) {
            out_format = MixFormat::Pcm16;
            return true;
        }
        if (mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
            mix->cbSize >= (sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX))) {
            const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(mix);
            if (std::memcmp(&ext->SubFormat, &kSubFormatIeeeFloat, sizeof(GUID)) == 0 && mix->wBitsPerSample == 32) {
                out_format = MixFormat::Float32;
                return true;
            }
            if (std::memcmp(&ext->SubFormat, &kSubFormatPcm, sizeof(GUID)) == 0 && mix->wBitsPerSample == 16) {
                out_format = MixFormat::Pcm16;
                return true;
            }
        }
        return false;
    }

    ComPtr<IAudioClient> client_;
    ComPtr<IAudioRenderClient> render_;
    UINT32 buffer_frames_{0};
    MixFormat mix_format_{MixFormat::Float32};
    int mix_sample_rate_{48000};
    int mix_channels_{2};
    int input_sample_rate_{48000};
    int input_channels_{2};
    bool initialized_{false};
    bool com_initialized_{false};
    bool has_init_failed_{false};
    std::chrono::steady_clock::time_point last_init_fail_time_{};
};

/**
 * Direct3D 11 + DXGI Composition SwapChain 渲染器，直接绑定到 WinUI 3 SwapChainPanel。
 *
 * 线程契约：
 * - AttachPanel / Shutdown 仅在 XAML UI 线程调用，负责 ISwapChainPanelNative::SetSwapChain；
 * - PresentBgra / EnsureSwapChainForRender 在后台解码线程调用，绝不跨线程调用 SetSwapChain，
 *   并在 ResizeBuffers 或重建 SwapChain 时通过 out_reattach_needed 通知 UI 线程重新绑定。
 */
class D3D11PanelPresenter {
public:
    bool Init() {
        std::lock_guard<std::mutex> lock(mu_);
        return InitUnlocked();
    }

    // 必须在 XAML UI 线程调用
    bool AttachPanel(void* panel_unknown) {
        std::lock_guard<std::mutex> lock(mu_);
        if (panel_ && !panel_unknown) {
            panel_->SetSwapChain(nullptr);
        }
        panel_.Reset();
        if (!panel_unknown) return true;

        if (!InitUnlocked()) {
            LiveDiagLogger::Log("[presenter] AttachPanel: D3D11 Init failed");
            return false;
        }

        // 确保首次在 UI 线程绑定时已有可用的 Composition SwapChain
        if (!swap_chain_) {
            const int init_w = width_ > 0 ? width_ : 1280;
            const int init_h = height_ > 0 ? height_ : 720;
            if (!CreateSwapChainUnlocked(init_w, init_h)) {
                LiveDiagLogger::Log("[presenter] AttachPanel: CreateSwapChain(%dx%d) failed", init_w, init_h);
                return false;
            }
        }

        auto* unk = static_cast<IUnknown*>(panel_unknown);
        HRESULT hr = unk->QueryInterface(__uuidof(IGuaSwapChainPanelNative), reinterpret_cast<void**>(panel_.GetAddressOf()));
        if (FAILED(hr) || !panel_) {
            LiveDiagLogger::Log("[presenter] AttachPanel: QI ISwapChainPanelNative failed hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }

        hr = panel_->SetSwapChain(swap_chain_.Get());
        LiveDiagLogger::Log(
            "[presenter] AttachPanel(UI): SetSwapChain(%dx%d) hr=0x%08X",
            width_, height_, static_cast<unsigned>(hr));
        ApplyMatrixTransformUnlocked();
        return SUCCEEDED(hr);
    }

    void SetTargetLogicalSize(int dip_w, int dip_h) {
        // 使用原子字段保存逻辑尺寸，避免 UI 线程在窗口缩放时与 60fps PresentBgra 争抢 mu_
        target_dip_w_.store(std::max(2, dip_w), std::memory_order_relaxed);
        target_dip_h_.store(std::max(2, dip_h), std::memory_order_relaxed);
        matrix_dirty_.store(true, std::memory_order_release);

        std::unique_lock<std::mutex> lock(mu_, std::try_to_lock);
        if (lock.owns_lock()) {
            ApplyMatrixTransformUnlocked();
        }
    }

    bool PresentBgra(const uint8_t* bgra_data, int stride, int width, int height, bool& out_reattach_needed) {
        out_reattach_needed = false;
        std::lock_guard<std::mutex> lock(mu_);
        if (!bgra_data || stride <= 0 || width <= 0 || height <= 0) return false;

        if (!EnsureSwapChainForRenderUnlocked(width, height, out_reattach_needed)) {
            return false;
        }
        if (!EnsureStagingTextureUnlocked(width, height)) {
            return false;
        }

        if (matrix_dirty_.load(std::memory_order_acquire)) {
            ApplyMatrixTransformUnlocked();
        }

        D3D11_MAPPED_SUBRESOURCE mapped{};
        HRESULT hr = context_->Map(staging_tex_.Get(), 0, D3D11_MAP_WRITE, 0, &mapped);
        if (FAILED(hr) || !mapped.pData) {
            if (!logged_present_err_) {
                logged_present_err_ = true;
                LiveDiagLogger::Log("[presenter] Map staging failed hr=0x%08X", static_cast<unsigned>(hr));
            }
            return false;
        }

        const int row_bytes = std::min(stride, static_cast<int>(mapped.RowPitch));
        const uint8_t* src_row = bgra_data;
        auto* dst_row = static_cast<uint8_t*>(mapped.pData);
        for (int y = 0; y < height; ++y) {
            std::memcpy(dst_row, src_row, static_cast<size_t>(row_bytes));
            src_row += stride;
            dst_row += mapped.RowPitch;
        }
        context_->Unmap(staging_tex_.Get(), 0);

        ComPtr<ID3D11Texture2D> back_buffer;
        hr = swap_chain_->GetBuffer(0, __uuidof(ID3D11Texture2D), reinterpret_cast<void**>(back_buffer.GetAddressOf()));
        if (FAILED(hr) || !back_buffer) {
            if (!logged_present_err_) {
                logged_present_err_ = true;
                LiveDiagLogger::Log("[presenter] GetBuffer(0) failed hr=0x%08X", static_cast<unsigned>(hr));
            }
            return false;
        }

        D3D11_TEXTURE2D_DESC bb_desc{};
        back_buffer->GetDesc(&bb_desc);
        if (static_cast<int>(bb_desc.Width) == width && static_cast<int>(bb_desc.Height) == height) {
            context_->CopyResource(back_buffer.Get(), staging_tex_.Get());
        } else {
            D3D11_BOX src_box{};
            src_box.left = 0;
            src_box.top = 0;
            src_box.front = 0;
            src_box.right = std::min(bb_desc.Width, static_cast<UINT>(width));
            src_box.bottom = std::min(bb_desc.Height, static_cast<UINT>(height));
            src_box.back = 1;
            context_->CopySubresourceRegion(back_buffer.Get(), 0, 0, 0, 0, staging_tex_.Get(), 0, &src_box);
        }

        // SyncInterval = 0：零垂直同步排队，最低显示延迟
        hr = swap_chain_->Present(0, 0);
        if (hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) {
            LiveDiagLogger::Log("[presenter] Present device lost hr=0x%08X, resetting", static_cast<unsigned>(hr));
            staging_tex_.Reset();
            swap_chain_.Reset();
            context_.Reset();
            device_.Reset();
            width_ = 0;
            height_ = 0;
            out_reattach_needed = true;
            return false;
        }
        if (FAILED(hr)) {
            if (!logged_present_err_) {
                logged_present_err_ = true;
                LiveDiagLogger::Log("[presenter] Present failed hr=0x%08X", static_cast<unsigned>(hr));
            }
            return false;
        }

        if (!logged_first_present_) {
            logged_first_present_ = true;
            LiveDiagLogger::Log(
                "[presenter] First frame presented OK (%dx%d, targetDip=%dx%d)",
                width, height,
                target_dip_w_.load(std::memory_order_relaxed),
                target_dip_h_.load(std::memory_order_relaxed));
        }
        return true;
    }

    void ResetSessionLogFlags() {
        std::lock_guard<std::mutex> lock(mu_);
        logged_first_present_ = false;
        logged_present_err_ = false;
    }

    void Clear() {
        std::lock_guard<std::mutex> lock(mu_);
        if (!device_ || !context_ || !swap_chain_) return;
        ComPtr<ID3D11Texture2D> back_buffer;
        if (FAILED(swap_chain_->GetBuffer(0, __uuidof(ID3D11Texture2D), reinterpret_cast<void**>(back_buffer.GetAddressOf()))) || !back_buffer) {
            return;
        }
        ComPtr<ID3D11RenderTargetView> rtv;
        if (SUCCEEDED(device_->CreateRenderTargetView(back_buffer.Get(), nullptr, rtv.GetAddressOf())) && rtv) {
            const float bg[4] = { 0x05 / 255.0f, 0x07 / 255.0f, 0x0B / 255.0f, 1.0f };
            context_->ClearRenderTargetView(rtv.Get(), bg);
            swap_chain_->Present(0, 0);
        }
    }

    // 必须在 XAML UI 线程调用
    void Shutdown() {
        std::lock_guard<std::mutex> lock(mu_);
        if (panel_) {
            panel_->SetSwapChain(nullptr);
            panel_.Reset();
        }
        staging_tex_.Reset();
        swap_chain_.Reset();
        context_.Reset();
        device_.Reset();
        width_ = 0;
        height_ = 0;
    }

private:
    bool InitUnlocked() {
        if (device_) return true;
        UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
        D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
        HRESULT hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
            levels, 2, D3D11_SDK_VERSION,
            device_.GetAddressOf(), nullptr, context_.GetAddressOf());
        if (FAILED(hr)) {
            // 无硬件 GPU 时自动回退到 WARP 软件渲染器，确保画面仍可见
            hr = D3D11CreateDevice(
                nullptr, D3D_DRIVER_TYPE_WARP, nullptr, flags,
                levels, 2, D3D11_SDK_VERSION,
                device_.GetAddressOf(), nullptr, context_.GetAddressOf());
            if (FAILED(hr)) {
                LiveDiagLogger::Log("[presenter] D3D11CreateDevice failed hr=0x%08X", static_cast<unsigned>(hr));
                return false;
            }
            LiveDiagLogger::Log("[presenter] Using D3D11 WARP fallback device");
        }

        ComPtr<ID3D10Multithread> mt;
        if (SUCCEEDED(device_.As(&mt))) {
            mt->SetMultithreadProtected(TRUE);
        }
        return true;
    }

    bool CreateSwapChainUnlocked(int width, int height) {
        width = std::max(width, 2);
        height = std::max(height, 2);
        staging_tex_.Reset();
        swap_chain_.Reset();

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
        if (FAILED(hr) || !swap_chain_) {
            LiveDiagLogger::Log("[presenter] CreateSwapChainForComposition(%dx%d) failed hr=0x%08X", width, height, static_cast<unsigned>(hr));
            return false;
        }

        width_ = width;
        height_ = height;
        ApplyMatrixTransformUnlocked();
        return true;
    }

    bool EnsureSwapChainForRenderUnlocked(int width, int height, bool& out_reattach_needed) {
        width = std::max(width, 2);
        height = std::max(height, 2);
        if (!InitUnlocked()) return false;

        if (swap_chain_ && width == width_ && height == height_) {
            return true;
        }

        if (swap_chain_) {
            staging_tex_.Reset();
            context_->ClearState();
            context_->Flush();
            HRESULT hr = swap_chain_->ResizeBuffers(
                2, static_cast<UINT>(width), static_cast<UINT>(height),
                DXGI_FORMAT_B8G8R8A8_UNORM, 0);
            if (SUCCEEDED(hr)) {
                width_ = width;
                height_ = height;
                ApplyMatrixTransformUnlocked();
                out_reattach_needed = true;
                LiveDiagLogger::Log("[presenter] ResizeBuffers OK -> %dx%d", width_, height_);
                return true;
            }
            LiveDiagLogger::Log("[presenter] ResizeBuffers(%dx%d) failed hr=0x%08X, recreating", width, height, static_cast<unsigned>(hr));
        }

        if (!CreateSwapChainUnlocked(width, height)) {
            return false;
        }
        out_reattach_needed = true;
        return true;
    }

    bool EnsureStagingTextureUnlocked(int width, int height) {
        if (staging_tex_ && staging_w_ == width && staging_h_ == height) {
            return true;
        }
        staging_tex_.Reset();

        D3D11_TEXTURE2D_DESC desc{};
        desc.Width = static_cast<UINT>(width);
        desc.Height = static_cast<UINT>(height);
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_STAGING;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;

        HRESULT hr = device_->CreateTexture2D(&desc, nullptr, staging_tex_.GetAddressOf());
        if (FAILED(hr) || !staging_tex_) {
            LiveDiagLogger::Log("[presenter] CreateTexture2D staging(%dx%d) failed hr=0x%08X", width, height, static_cast<unsigned>(hr));
            return false;
        }
        staging_w_ = width;
        staging_h_ = height;
        return true;
    }

    void ApplyMatrixTransformUnlocked() {
        if (!swap_chain_ || width_ <= 0 || height_ <= 0) return;
        matrix_dirty_.exchange(false, std::memory_order_acq_rel);
        const int dip_w = target_dip_w_.load(std::memory_order_relaxed);
        const int dip_h = target_dip_h_.load(std::memory_order_relaxed);

        ComPtr<IDXGISwapChain2> sc2;
        if (FAILED(swap_chain_.As(&sc2)) || !sc2) return;

        // WinUI 3 SwapChainPanel 已由 DirectComposition 按 DPI 缩放，
        // 此处矩阵将 SwapChain 像素缓冲映射到逻辑 DIP 尺寸，避免高 DPI 下二次放大裁切
        DXGI_MATRIX_3X2_F m{};
        if (dip_w > 0 && dip_h > 0) {
            m._11 = static_cast<float>(dip_w) / static_cast<float>(width_);
            m._22 = static_cast<float>(dip_h) / static_cast<float>(height_);
        } else {
            m._11 = 1.0f;
            m._22 = 1.0f;
        }
        sc2->SetMatrixTransform(&m);
    }

    std::mutex mu_;
    ComPtr<ID3D11Device> device_;
    ComPtr<ID3D11DeviceContext> context_;
    ComPtr<IDXGISwapChain1> swap_chain_;
    ComPtr<ID3D11Texture2D> staging_tex_;
    ComPtr<IGuaSwapChainPanelNative> panel_;
    int width_{0};
    int height_{0};
    int staging_w_{0};
    int staging_h_{0};
    std::atomic<int> target_dip_w_{0};
    std::atomic<int> target_dip_h_{0};
    std::atomic<bool> matrix_dirty_{false};
    bool logged_first_present_{false};
    bool logged_present_err_{false};
};

#endif // _WIN32

class GuaRtsPlayer {
public:
    explicit GuaRtsPlayer(const gua_rts_callbacks& cbs) : callbacks_(cbs) {
#ifdef _WIN32
        LiveDiagLogger::Acquire();
        presenter_.Init();
#endif
    }

    ~GuaRtsPlayer() {
        {
            std::lock_guard<std::mutex> lock(lifecycle_mu_);
            StopLocked(/*notify_idle=*/false);
        }
#ifdef _WIN32
        presenter_.Shutdown();
        if (rts_module_) {
            FreeLibrary(rts_module_);
            rts_module_ = nullptr;
        }
        LiveDiagLogger::Release();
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
        const int32_t w = std::max(2, width);
        const int32_t h = std::max(2, height);
        surface_width_.store(w);
        surface_height_.store(h);
#ifdef _WIN32
        presenter_.SetTargetLogicalSize(w, h);
#endif
        return 0;
    }

    int32_t Start(const char* artc_url, float volume, bool muted) {
        std::lock_guard<std::mutex> lock(lifecycle_mu_);
        // 切流时不触发 StateIdle，避免冲掉新流加载状态
        StopLocked(/*notify_idle=*/false);
        if (!artc_url || artc_url[0] == '\0') {
            NotifyState(StateIdle, "");
            return -1;
        }

        volume_.store(std::clamp(volume, 0.0f, 1.0f));
        muted_.store(muted);
        url_ = artc_url;
        stop_requested_.store(false);
#ifdef _WIN32
        LiveDiagLogger::Reset();
        presenter_.ResetSessionLogFlags();
#endif

        NotifyState(StateConnecting, "正在连接直播画面...");
        worker_ = std::thread([this]() { RunLoop(); });
        return 0;
    }

    int32_t Stop() {
        std::lock_guard<std::mutex> lock(lifecycle_mu_);
        return StopLocked(/*notify_idle=*/true);
    }

    void SetVolume(float volume) { volume_.store(std::clamp(volume, 0.0f, 1.0f)); }
    void SetMuted(bool muted) { muted_.store(muted); }

private:
    int32_t StopLocked(bool notify_idle) {
        stop_requested_.store(true);
        if (worker_.joinable()) {
            worker_.join();
        }
#ifdef _WIN32
        presenter_.Clear();
#endif
        if (notify_idle) {
            NotifyState(StateIdle, "");
        }
        return 0;
    }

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
    struct AnnexBInfo {
        bool has_start_code{false};
        bool detected_hevc{false};
        bool detected_h264{false};
        bool has_hevc_key{false};
        bool has_h264_key{false};
    };

    static AnnexBInfo InspectAnnexB(const uint8_t* data, int size) {
        AnnexBInfo info{};
        if (!data || size < 5) return info;

        int i = 0;
        while (i + 4 < size) {
            int sc_len = 0;
            if (data[i] == 0 && data[i + 1] == 0) {
                if (data[i + 2] == 1) {
                    sc_len = 3;
                } else if (i + 4 < size && data[i + 2] == 0 && data[i + 3] == 1) {
                    sc_len = 4;
                }
            }
            if (sc_len == 0) {
                ++i;
                continue;
            }
            info.has_start_code = true;
            const int nal_pos = i + sc_len;
            if (nal_pos >= size) break;

            const uint8_t b0 = data[nal_pos];
            const uint8_t b1 = (nal_pos + 1 < size) ? data[nal_pos + 1] : 0;

            if ((b0 & 0x80) == 0) {
                // HEVC 2-byte NAL header: F(1)=0 | Type(6) | LayerId(6) | TID(3)>=1
                const uint8_t hevc_type = static_cast<uint8_t>((b0 >> 1) & 0x3F);
                const bool valid_hevc_hdr = (nal_pos + 1 < size) && ((b1 & 0x07) >= 1) && ((b0 & 0x01) == 0) && ((b1 & 0xF8) == 0);
                if (valid_hevc_hdr) {
                    if (hevc_type == 32 || hevc_type == 33 || hevc_type == 34) {
                        info.detected_hevc = true;
                        info.has_hevc_key = true;
                    } else if (hevc_type == 19 || hevc_type == 20 || hevc_type == 21) {
                        info.has_hevc_key = true;
                    }
                }

                // H.264 1-byte NAL header: F(1)=0 | NRI(2) | Type(5)
                const uint8_t h264_type = static_cast<uint8_t>(b0 & 0x1F);
                if (h264_type == 7 || h264_type == 8) {
                    info.detected_h264 = true;
                    info.has_h264_key = true;
                } else if (h264_type == 5) {
                    info.has_h264_key = true;
                }
            }

            i = nal_pos + 1;
        }
        return info;
    }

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
        const int safe_ch = (channels > 0 && channels <= 8) ? channels : 2;
        av_channel_layout_default(&dec->ctx->ch_layout, safe_ch);
        dec->ctx->sample_rate = sample_rate > 0 ? sample_rate : 48000;
        if (avcodec_open2(dec->ctx, codec, nullptr) < 0) {
            avcodec_free_context(&dec->ctx);
            delete dec;
            return nullptr;
        }
        dec->frame = av_frame_alloc();
        dec->pkt = av_packet_alloc();
        if (!dec->frame || !dec->pkt) {
            GuaAacDecoderClose(dec);
            return nullptr;
        }
        dec->out_sample_rate = (sample_rate > 0 && sample_rate <= 24000) ? sample_rate * 2 : (sample_rate > 0 ? sample_rate : 48000);
        dec->out_channels = safe_ch;
        return dec;
    }

    static int GuaAacDecodeFrame(void* param, unsigned char* data, int len, unsigned char* pcm_out, unsigned int* out_len) {
        if (!param || !data || len <= 0 || !pcm_out || !out_len) return -1;
        auto* dec = static_cast<GuaAacDecoder*>(param);
        if (!dec->ctx || !dec->frame || !dec->pkt || dec->out_channels <= 0) {
            *out_len = 0;
            return -1;
        }

        // RTS SDK 提供的输出缓冲容量为 16 KB（4096 帧 * 2ch * S16），按声道数安全钳位防越界
        constexpr unsigned int kRtsPcmCapBytes = 1024u * 4u * 2u * static_cast<unsigned int>(sizeof(int16_t));
        const unsigned int caller_cap = (*out_len > 0 && *out_len <= kRtsPcmCapBytes) ? *out_len : kRtsPcmCapBytes;
        const int bytes_per_frame = dec->out_channels * static_cast<int>(sizeof(int16_t));
        const int max_out_frames = std::min(1024 * 4, static_cast<int>(caller_cap / static_cast<unsigned int>(bytes_per_frame)));
        *out_len = 0;
        if (max_out_frames <= 0) return -1;

        // 通过 av_new_packet 拷贝输入数据，确保满足 FFmpeg 64B AV_INPUT_BUFFER_PADDING_SIZE 要求
        av_packet_unref(dec->pkt);
        if (av_new_packet(dec->pkt, len) < 0) return -1;
        std::memcpy(dec->pkt->data, data, static_cast<size_t>(len));
        const int send_rc = avcodec_send_packet(dec->ctx, dec->pkt);
        av_packet_unref(dec->pkt);
        if (send_rc != 0) return -1;

        unsigned int sum = 0;
        if (avcodec_receive_frame(dec->ctx, dec->frame) == 0) {
            if (!dec->swr) {
                AVChannelLayout out_layout{};
                av_channel_layout_default(&out_layout, dec->out_channels);
                const int opt_rc = swr_alloc_set_opts2(
                    &dec->swr,
                    &out_layout, AV_SAMPLE_FMT_S16, dec->out_sample_rate,
                    &dec->frame->ch_layout, static_cast<AVSampleFormat>(dec->frame->format), dec->frame->sample_rate,
                    0, nullptr);
                if (opt_rc < 0 || !dec->swr || swr_init(dec->swr) < 0) {
                    if (dec->swr) swr_free(&dec->swr);
                }
            }
            if (dec->swr) {
                uint8_t* dst = pcm_out;
                const int samples = swr_convert(
                    dec->swr,
                    &dst,
                    max_out_frames,
                    const_cast<const uint8_t**>(dec->frame->data),
                    dec->frame->nb_samples);
                if (samples > 0) {
                    sum = static_cast<unsigned int>(samples * bytes_per_frame);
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
        try {
            RunLoopImpl();
        } catch (...) {
#ifdef _WIN32
            LiveDiagLogger::Log("[rts] Unhandled exception in RunLoop");
#endif
            if (!stop_requested_.load()) {
                NotifyState(StateError, "直播画面连接异常，请稍后重试");
            }
        }
    }

    void RunLoopImpl() {
        const auto* rts = LoadRtsFuncs();
        if (!rts || rts->api_version != 2 || !rts->read) {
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
#ifdef _WIN32
            LiveDiagLogger::Log("[rts] open failed");
#endif
            if (!stop_requested_.load()) {
                NotifyState(StateError, "直播画面连接失败");
            }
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
            LiveDiagLogger::Log("[rts] get_stream_info timed out");
            NotifyState(StateError, "未检测到直播流，请确认主播已开始推流");
            if (rts->close) rts->close(rts_handle);
            return;
        }

        LiveDiagLogger::Log(
            "[rts] stream_info: audio=%d(%dHz,%dch) video=%d(codec=%d,%dx%d,spspps=%d)",
            stream_info.audio_flag, stream_info.audio_sample_rate, stream_info.audio_channels,
            stream_info.video_flag, stream_info.video_codec, stream_info.video_width, stream_info.video_height,
            stream_info.spspps_len);

        AVCodecContext* vdec = nullptr;
        AVBufferRef* hw_device_ctx = nullptr;
        AVCodecID active_codec_id = AV_CODEC_ID_NONE;
        bool hw_decode_active = false;
        bool sw_fallback_forced = false;
        bool tried_alt_codec = false;
        SwsContext* sws = nullptr;
        AVFrame* frame = av_frame_alloc();
        AVFrame* sw_frame = av_frame_alloc();
        AVPacket* pkt = av_packet_alloc();
        if (!frame || !sw_frame || !pkt) {
            LiveDiagLogger::Log("[vdec] Failed to allocate AVFrame/AVPacket");
            av_packet_free(&pkt);
            av_frame_free(&sw_frame);
            av_frame_free(&frame);
            NotifyState(StateError, "直播解码初始化失败");
            if (rts->close) rts->close(rts_handle);
            return;
        }

        std::vector<uint8_t> bgra_buf;
        int last_w = 0;
        int last_h = 0;
        AVPixelFormat last_pix_fmt = AV_PIX_FMT_NONE;
        bool announced_playing = false;
        bool wait_good_keyframe = true;
        int skipped_before_key = 0;
        int video_packets_seen = 0;
        int decoded_frames_count = 0;
        int consecutive_send_errors = 0;

        WasapiAudioOut audio_out;
        SwrContext* swr = nullptr;
        std::vector<float> audio_float_buf;
        int audio_in_rate = 0;
        int audio_in_ch = 0;

        auto open_video_decoder = [&](AVCodecID av_id, const uint8_t* extradata, int extradata_len, int width, int height, bool allow_hw) -> bool {
            const AVCodec* codec = avcodec_find_decoder(av_id);
            if (!codec) {
                LiveDiagLogger::Log("[vdec] avcodec_find_decoder(%d) not found", static_cast<int>(av_id));
                return false;
            }

            auto try_open = [&](bool use_hw) -> bool {
                if (vdec) avcodec_free_context(&vdec);
                if (hw_device_ctx) av_buffer_unref(&hw_device_ctx);

                vdec = avcodec_alloc_context3(codec);
                if (!vdec) return false;
                vdec->flags |= AV_CODEC_FLAG_LOW_DELAY;
                vdec->flags2 |= AV_CODEC_FLAG2_FAST;
                // D3D11VA 硬解必须用单线程避免帧缓冲池死锁/失败，软解可用多线程
                vdec->thread_count = use_hw ? 1 : 4;
                if (width > 0) vdec->width = width;
                if (height > 0) vdec->height = height;

                if (extradata && extradata_len > 0 && extradata_len <= 10 * 1024) {
                    vdec->extradata = static_cast<uint8_t*>(
                        av_mallocz(static_cast<size_t>(extradata_len) + AV_INPUT_BUFFER_PADDING_SIZE));
                    if (vdec->extradata) {
                        std::memcpy(vdec->extradata, extradata, static_cast<size_t>(extradata_len));
                        vdec->extradata_size = extradata_len;
                    }
                }

                bool hw_attached = false;
                if (use_hw && av_hwdevice_ctx_create(&hw_device_ctx, AV_HWDEVICE_TYPE_D3D11VA, nullptr, nullptr, 0) == 0) {
                    vdec->hw_device_ctx = av_buffer_ref(hw_device_ctx);
                    hw_attached = true;
                }

                const int open_rc = avcodec_open2(vdec, codec, nullptr);
                if (open_rc < 0) {
                    LiveDiagLogger::Log("[vdec] avcodec_open2(codec=%d, hw=%d) failed rc=%d", static_cast<int>(av_id), use_hw ? 1 : 0, open_rc);
                    avcodec_free_context(&vdec);
                    if (hw_device_ctx) av_buffer_unref(&hw_device_ctx);
                    return false;
                }
                active_codec_id = av_id;
                hw_decode_active = hw_attached;
                consecutive_send_errors = 0;
                LiveDiagLogger::Log(
                    "[vdec] opened codec=%s hw=%d extradata=%d (%dx%d)",
                    av_id == AV_CODEC_ID_HEVC ? "HEVC" : "H264",
                    hw_attached ? 1 : 0, extradata_len, width, height);
                return true;
            };

            if (allow_hw && !sw_fallback_forced && try_open(true)) {
                return true;
            }
            return try_open(false);
        };

        auto resolve_codec_from_info = [](const rts_worker_demux_info& info) -> AVCodecID {
            if (info.spspps_len > 4) {
                const auto sps_probe = InspectAnnexB(info.spspps, info.spspps_len);
                if (sps_probe.detected_hevc && !sps_probe.detected_h264) return AV_CODEC_ID_HEVC;
                if (sps_probe.detected_h264 && !sps_probe.detected_hevc) return AV_CODEC_ID_H264;
            }
            // 官方定义：1 = H.264，2 = H.265/HEVC
            return (info.video_codec == 2) ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264;
        };

        if (stream_info.video_flag) {
            const AVCodecID initial_codec = resolve_codec_from_info(stream_info);
            const uint8_t* extra = (stream_info.spspps_len > 0 && stream_info.spspps_len <= static_cast<int>(sizeof(stream_info.spspps)))
                ? stream_info.spspps : nullptr;
            open_video_decoder(initial_codec, extra, extra ? stream_info.spspps_len : 0, stream_info.video_width, stream_info.video_height, true);
        }

        // 与 GuaAacDecoderCreate 保持一致的 HE-AAC (SBR) 采样率归一化（<= 24000 Hz 翻倍）
        const int raw_audio_rate = stream_info.audio_sample_rate > 0 ? stream_info.audio_sample_rate : 48000;
        const int default_audio_rate = raw_audio_rate <= 24000 ? raw_audio_rate * 2 : raw_audio_rate;
        const int default_audio_ch = (stream_info.audio_channels > 0 && stream_info.audio_channels <= 8)
            ? stream_info.audio_channels : 2;

        auto drain_decoded_frames = [&]() -> bool {
            bool hw_failed = false;
            while (true) {
                const int rcv = avcodec_receive_frame(vdec, frame);
                if (rcv == AVERROR(EAGAIN) || rcv == AVERROR_EOF) {
                    break;
                }
                if (rcv < 0) {
                    break;
                }

                AVFrame* src = frame;
                if (frame->format == AV_PIX_FMT_D3D11) {
                    if (av_hwframe_transfer_data(sw_frame, frame, 0) == 0) {
                        src = sw_frame;
                    } else {
                        LiveDiagLogger::Log("[vdec] av_hwframe_transfer_data failed, triggering SW fallback");
                        hw_failed = true;
                        av_frame_unref(sw_frame);
                        av_frame_unref(frame);
                        break;
                    }
                }

                const int w = src->width;
                const int h = src->height;
                const auto src_fmt = static_cast<AVPixelFormat>(src->format);
                if (w > 0 && h > 0 && src_fmt != AV_PIX_FMT_NONE && src_fmt != AV_PIX_FMT_D3D11) {
                    const bool size_changed = (w != last_w || h != last_h);
                    const bool fmt_changed = (src_fmt != last_pix_fmt);
                    if (size_changed || fmt_changed) {
                        last_w = w;
                        last_h = h;
                        last_pix_fmt = src_fmt;
                        if (sws) { sws_freeContext(sws); sws = nullptr; }
                    }
                    if (!sws) {
                        sws = sws_getContext(
                            w, h, src_fmt,
                            w, h, AV_PIX_FMT_BGRA,
                            SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
                        if (!sws) {
                            LiveDiagLogger::Log("[vdec] sws_getContext(%dx%d, fmt=%d) failed", w, h, static_cast<int>(src_fmt));
                        }
                    }
                    if (sws) {
                        const int stride = w * 4;
                        bgra_buf.resize(static_cast<size_t>(stride) * static_cast<size_t>(h));
                        uint8_t* dst_planes[4] = { bgra_buf.data(), nullptr, nullptr, nullptr };
                        int dst_linesize[4] = { stride, 0, 0, 0 };
                        sws_scale(sws, src->data, src->linesize, 0, h, dst_planes, dst_linesize);

                        bool reattach_needed = false;
                        presenter_.PresentBgra(bgra_buf.data(), stride, w, h, reattach_needed);
                        if (size_changed || reattach_needed) {
                            // 通知 UI 线程更新画布尺寸并重新调用 ISwapChainPanelNative::SetSwapChain
                            NotifyVideoSize(w, h);
                        }
                        decoded_frames_count++;
                        if (!announced_playing) {
                            announced_playing = true;
                            LiveDiagLogger::Log("[vdec] First frame decoded (%dx%d, fmt=%d, hw=%d)", w, h, static_cast<int>(src_fmt), hw_decode_active ? 1 : 0);
                            NotifyState(StatePlaying, "");
                        }
                    }
                }
                av_frame_unref(sw_frame);
                av_frame_unref(frame);
            }
            return !hw_failed;
        };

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
                    skipped_before_key = 0;
                    std::this_thread::sleep_for(std::chrono::milliseconds(300));
                }
                continue;
            }
            if (!rf) continue;

            if (!rf->is_audio && rf->buf && rf->size > 0) {
                video_packets_seen++;
                const auto* raw_buf = static_cast<const uint8_t*>(rf->buf);
                const auto probe = InspectAnnexB(raw_buf, rf->size);

                if (video_packets_seen == 1) {
                    char hex[64]{};
                    const int dump_n = std::min(rf->size, 16);
                    for (int bi = 0; bi < dump_n; ++bi) {
                        std::snprintf(hex + bi * 3, sizeof(hex) - static_cast<size_t>(bi * 3), "%02X ", raw_buf[bi]);
                    }
                    LiveDiagLogger::Log(
                        "[rts] First video pkt: size=%d flag=0x%X startCode=%d hevc=%d h264=%d head=[%s]",
                        rf->size, rf->flag, probe.has_start_code ? 1 : 0,
                        probe.detected_hevc ? 1 : 0, probe.detected_h264 ? 1 : 0, hex);
                }

                // 若 get_stream_info 初始未包含视频轨道（音频先到达），在首个视频帧到达时延迟补查并打开解码器
                if (!vdec) {
                    rts_worker_demux_info refreshed{};
                    refreshed.spspps_len = static_cast<int>(sizeof(refreshed.spspps));
                    if (rts->ioctl && rts->ioctl(rts_handle, "get_stream_info", &refreshed) == 0 && refreshed.video_flag) {
                        stream_info = refreshed;
                    }
                    AVCodecID target_codec = resolve_codec_from_info(stream_info);
                    if (probe.detected_hevc && !probe.detected_h264) target_codec = AV_CODEC_ID_HEVC;
                    else if (probe.detected_h264 && !probe.detected_hevc) target_codec = AV_CODEC_ID_H264;
                    const uint8_t* extra = (stream_info.spspps_len > 0 && stream_info.spspps_len <= static_cast<int>(sizeof(stream_info.spspps)))
                        ? stream_info.spspps : nullptr;
                    open_video_decoder(target_codec, extra, extra ? stream_info.spspps_len : 0, stream_info.video_width, stream_info.video_height, true);
                } else if (decoded_frames_count == 0) {
                    // 若实际 Annex-B 码流明确与当前解码器编码类型相反（例如 HEVC vs H.264），立即纠正
                    if (probe.detected_hevc && !probe.detected_h264 && active_codec_id != AV_CODEC_ID_HEVC) {
                        LiveDiagLogger::Log("[vdec] Bitstream detected HEVC, switching decoder from H264 -> HEVC");
                        open_video_decoder(AV_CODEC_ID_HEVC, nullptr, 0, stream_info.video_width, stream_info.video_height, true);
                        wait_good_keyframe = false;
                    } else if (probe.detected_h264 && !probe.detected_hevc && active_codec_id != AV_CODEC_ID_H264) {
                        LiveDiagLogger::Log("[vdec] Bitstream detected H264, switching decoder from HEVC -> H264");
                        open_video_decoder(AV_CODEC_ID_H264, nullptr, 0, stream_info.video_width, stream_info.video_height, true);
                        wait_good_keyframe = false;
                    }
                }

                if (vdec) {
                    const bool nal_is_key = (active_codec_id == AV_CODEC_ID_HEVC) ? probe.has_hevc_key : probe.has_h264_key;
                    const bool is_key = ((rf->flag & 1) != 0) || nal_is_key;
                    const bool is_corrupt = (rf->flag & 2) != 0;
                    if (is_corrupt) {
                        wait_good_keyframe = true;
                        skipped_before_key = 0;
                    }
                    if (is_key && !is_corrupt) {
                        wait_good_keyframe = false;
                        skipped_before_key = 0;
                    }
                    if (wait_good_keyframe) {
                        skipped_before_key++;
                        // 防止某些推流未置 keyframe 标志导致永久丢帧：最多等 30 帧后放行给 FFmpeg 自行恢复
                        if (skipped_before_key >= 30) {
                            LiveDiagLogger::Log("[vdec] Keyframe wait limit reached, feeding decoder directly");
                            wait_good_keyframe = false;
                        }
                    }

                    if (!wait_good_keyframe) {
                        // 使用 av_new_packet 拷贝视频帧，确保尾部满足 64B AV_INPUT_BUFFER_PADDING_SIZE
                        av_packet_unref(pkt);
                        if (av_new_packet(pkt, rf->size) == 0) {
                            std::memcpy(pkt->data, rf->buf, static_cast<size_t>(rf->size));
                            pkt->pts = static_cast<int64_t>(rf->pts);
                            pkt->dts = static_cast<int64_t>(rf->dts);
                            if (is_key) pkt->flags |= AV_PKT_FLAG_KEY;

                            int send_rc = avcodec_send_packet(vdec, pkt);
                            if (send_rc == AVERROR(EAGAIN)) {
                                drain_decoded_frames();
                                send_rc = avcodec_send_packet(vdec, pkt);
                            }
                            av_packet_unref(pkt);

                            if (send_rc == 0) {
                                consecutive_send_errors = 0;
                                if (!drain_decoded_frames() && hw_decode_active) {
                                    sw_fallback_forced = true;
                                    open_video_decoder(active_codec_id, nullptr, 0, stream_info.video_width, stream_info.video_height, false);
                                    wait_good_keyframe = false;
                                }
                            } else {
                                consecutive_send_errors++;
                                if (consecutive_send_errors == 1 || consecutive_send_errors == 10) {
                                    LiveDiagLogger::Log("[vdec] avcodec_send_packet failed rc=%d (streak=%d, hw=%d)", send_rc, consecutive_send_errors, hw_decode_active ? 1 : 0);
                                }
                                if (decoded_frames_count == 0 && hw_decode_active && consecutive_send_errors >= 10) {
                                    LiveDiagLogger::Log("[vdec] Hardware decode failing, falling back to software decoder");
                                    sw_fallback_forced = true;
                                    open_video_decoder(active_codec_id, nullptr, 0, stream_info.video_width, stream_info.video_height, false);
                                    wait_good_keyframe = false;
                                } else if (decoded_frames_count == 0 && !tried_alt_codec && consecutive_send_errors >= 25) {
                                    tried_alt_codec = true;
                                    const AVCodecID alt = (active_codec_id == AV_CODEC_ID_HEVC) ? AV_CODEC_ID_H264 : AV_CODEC_ID_HEVC;
                                    LiveDiagLogger::Log("[vdec] Trying alternate codec %s after %d decode errors", alt == AV_CODEC_ID_HEVC ? "HEVC" : "H264", consecutive_send_errors);
                                    open_video_decoder(alt, nullptr, 0, stream_info.video_width, stream_info.video_height, false);
                                    wait_good_keyframe = false;
                                }
                            }
                        }
                    }
                }
            } else if (rf->is_audio && rf->buf && rf->size > 0) {
                // Native RTS SDK 经 AacdDecodeCallback 解码后直接输出 S16LE PCM
                const int sr = default_audio_rate;
                const int ch = default_audio_ch;
                if (!audio_out.IsInitialized() || sr != audio_in_rate || ch != audio_in_ch) {
                    if (audio_out.CanRetryInit()) {
                        if (audio_out.Init(sr, ch)) {
                            audio_in_rate = sr;
                            audio_in_ch = ch;
                            if (swr) swr_free(&swr);
                            AVChannelLayout in_layout{}, out_layout{};
                            av_channel_layout_default(&in_layout, ch);
                            av_channel_layout_default(&out_layout, audio_out.MixChannels());
                            const int opt_rc = swr_alloc_set_opts2(
                                &swr,
                                &out_layout, AV_SAMPLE_FMT_FLT, audio_out.MixSampleRate(),
                                &in_layout, AV_SAMPLE_FMT_S16, sr,
                                0, nullptr);
                            if (opt_rc < 0 || !swr || swr_init(swr) < 0) {
                                if (swr) swr_free(&swr);
                            }
                        } else if (swr) {
                            swr_free(&swr);
                        }
                    }
                }
                if (audio_out.IsInitialized() && swr) {
                    const int in_samples = rf->size / (ch * 2);
                    if (in_samples > 0) {
                        const int max_out = static_cast<int>(av_rescale_rnd(
                            swr_get_delay(swr, sr) + in_samples,
                            audio_out.MixSampleRate(), sr, AV_ROUND_UP));
                        if (max_out > 0) {
                            audio_float_buf.resize(static_cast<size_t>(max_out) * static_cast<size_t>(audio_out.MixChannels()));
                            const uint8_t* in_planes[1] = { static_cast<const uint8_t*>(rf->buf) };
                            uint8_t* out_planes[1] = { reinterpret_cast<uint8_t*>(audio_float_buf.data()) };
                            const int out_frames = swr_convert(swr, out_planes, max_out, in_planes, in_samples);
                            if (out_frames > 0) {
                                audio_out.WriteFloatInterleaved(audio_float_buf.data(), out_frames, volume_.load(), muted_.load());
                            }
                        }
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
    std::mutex lifecycle_mu_;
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
