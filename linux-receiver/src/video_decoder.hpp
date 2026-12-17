#pragma once

#include <cstdint>
#include <string>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libswscale/swscale.h>
}

namespace lancam {

enum class FitMode {
    Contain, // Letterbox / pillarbox preserving full image (default)
    Cover,   // Center-crop to fill entire output canvas
};

enum class HwAccelMode {
    Auto, // Try NVIDIA CUDA (NVDEC), fall back to CPU automatically
    Cuda, // Prefer NVIDIA CUDA (NVDEC), fall back to CPU if unavailable
    None, // Force CPU software decoding
};

class VideoDecoder {
public:
    VideoDecoder(int out_width,
                 int out_height,
                 FitMode fit_mode = FitMode::Contain,
                 HwAccelMode hw_mode = HwAccelMode::Auto);
    ~VideoDecoder();

    VideoDecoder(const VideoDecoder&) = delete;
    VideoDecoder& operator=(const VideoDecoder&) = delete;

    // Decodes one Annex-B access unit (H.264 or HEVC) and writes YUYV422 into out_yuyv.
    // Returns true if a frame was produced.
    bool decode_and_convert(const uint8_t* data,
                            size_t size,
                            bool is_hevc,
                            std::vector<uint8_t>& out_yuyv,
                            double& decode_ms);

    void reset();

    int src_width() const { return last_src_w_; }
    int src_height() const { return last_src_h_; }
    bool is_hevc() const { return current_hevc_; }
    std::string hw_backend() const { return hw_backend_; }

private:
    bool ensure_decoder(bool is_hevc);
    bool ensure_scaler(int src_w, int src_h, AVPixelFormat src_fmt);

    int out_w_;
    int out_h_;
    FitMode fit_mode_;
    HwAccelMode hw_mode_;

    AVCodecContext* codec_ctx_ = nullptr;
    AVBufferRef* hw_device_ctx_ = nullptr;
    AVFrame* frame_ = nullptr;
    AVFrame* sw_frame_ = nullptr;
    AVPacket* pkt_ = nullptr;
    SwsContext* sws_ctx_ = nullptr;

    bool current_hevc_ = false;
    bool initialized_ = false;
    bool using_hw_cuda_ = false;
    std::string hw_backend_ = "cpu";

    int last_src_w_ = 0;
    int last_src_h_ = 0;
    AVPixelFormat last_src_fmt_ = AV_PIX_FMT_NONE;

    // Fitted target rect inside out_w_ x out_h_ (even x/w for YUYV macropixel alignment)
    int dst_x_ = 0;
    int dst_y_ = 0;
    int dst_w_ = 0;
    int dst_h_ = 0;
    std::vector<uint8_t> scaled_buf_;
};

} // namespace lancam
