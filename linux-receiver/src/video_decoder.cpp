#include "video_decoder.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <iostream>

extern "C" {
#include <libavutil/imgutils.h>
}

namespace lancam {

namespace {

AVPixelFormat get_cuda_format(AVCodecContext* /*ctx*/, const AVPixelFormat* pix_fmts) {
    for (const AVPixelFormat* p = pix_fmts; *p != AV_PIX_FMT_NONE; ++p) {
        if (*p == AV_PIX_FMT_CUDA) {
            return *p;
        }
    }
    // Fallback to first available software format
    return pix_fmts[0];
}

// Fast 1:1 YUV420P / YUVJ420P -> YUYV422 conversion (avoids slow libswscale full-range path)
void fast_yuv420p_to_yuyv(const uint8_t* y_plane, int y_stride,
                          const uint8_t* u_plane, int u_stride,
                          const uint8_t* v_plane, int v_stride,
                          uint8_t* dst, int width, int height) {
    const int dst_stride = width * 2;
    const int half_w = width / 2;
    for (int row = 0; row < height; ++row) {
        const uint8_t* y_row = y_plane + static_cast<size_t>(row) * y_stride;
        const uint8_t* u_row = u_plane + static_cast<size_t>(row >> 1) * u_stride;
        const uint8_t* v_row = v_plane + static_cast<size_t>(row >> 1) * v_stride;
        uint8_t* out = dst + static_cast<size_t>(row) * dst_stride;

        for (int x = 0; x < half_w; ++x) {
            out[0] = y_row[2 * x];
            out[1] = u_row[x];
            out[2] = y_row[2 * x + 1];
            out[3] = v_row[x];
            out += 4;
        }
    }
}

// Fast 1:1 NV12 -> YUYV422 conversion (native CUDA NVDEC & VideoToolbox output layout)
void fast_nv12_to_yuyv(const uint8_t* y_plane, int y_stride,
                       const uint8_t* uv_plane, int uv_stride,
                       uint8_t* dst, int width, int height) {
    const int dst_stride = width * 2;
    const int half_w = width / 2;
    for (int row = 0; row < height; ++row) {
        const uint8_t* y_row = y_plane + static_cast<size_t>(row) * y_stride;
        const uint8_t* uv_row = uv_plane + static_cast<size_t>(row >> 1) * uv_stride;
        uint8_t* out = dst + static_cast<size_t>(row) * dst_stride;

        for (int x = 0; x < half_w; ++x) {
            out[0] = y_row[2 * x];
            out[1] = uv_row[2 * x];
            out[2] = y_row[2 * x + 1];
            out[3] = uv_row[2 * x + 1];
            out += 4;
        }
    }
}

} // namespace

VideoDecoder::VideoDecoder(int out_width, int out_height, FitMode fit_mode, HwAccelMode hw_mode)
    : out_w_(out_width), out_h_(out_height), fit_mode_(fit_mode), hw_mode_(hw_mode) {
    av_log_set_level(AV_LOG_ERROR);
    frame_ = av_frame_alloc();
    sw_frame_ = av_frame_alloc();
    pkt_ = av_packet_alloc();
}

VideoDecoder::~VideoDecoder() {
    reset();
    if (frame_) av_frame_free(&frame_);
    if (sw_frame_) av_frame_free(&sw_frame_);
    if (pkt_) av_packet_free(&pkt_);
}

void VideoDecoder::reset() {
    if (sws_ctx_) {
        sws_freeContext(sws_ctx_);
        sws_ctx_ = nullptr;
    }
    if (codec_ctx_) {
        avcodec_free_context(&codec_ctx_);
        codec_ctx_ = nullptr;
    }
    if (hw_device_ctx_) {
        av_buffer_unref(&hw_device_ctx_);
        hw_device_ctx_ = nullptr;
    }
    initialized_ = false;
    using_hw_cuda_ = false;
    hw_backend_ = "cpu";
    last_src_w_ = 0;
    last_src_h_ = 0;
    last_src_fmt_ = AV_PIX_FMT_NONE;
}

bool VideoDecoder::ensure_decoder(bool is_hevc) {
    if (initialized_ && current_hevc_ == is_hevc && codec_ctx_) {
        return true;
    }

    reset();
    AVCodecID codec_id = is_hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264;
    const AVCodec* codec = avcodec_find_decoder(codec_id);
    if (!codec) {
        std::cerr << "[video] Decoder not found for " << (is_hevc ? "HEVC" : "H.264") << "\n";
        return false;
    }

    codec_ctx_ = avcodec_alloc_context3(codec);
    if (!codec_ctx_) {
        return false;
    }

    // Zero-frame-buffering low-latency settings
    codec_ctx_->flags |= AV_CODEC_FLAG_LOW_DELAY;
    codec_ctx_->flags2 |= AV_CODEC_FLAG2_FAST;

    // Attempt NVIDIA CUDA (NVDEC) hardware decode if enabled
    bool try_cuda = (hw_mode_ == HwAccelMode::Auto || hw_mode_ == HwAccelMode::Cuda);
    if (try_cuda) {
        int hw_ret = av_hwdevice_ctx_create(&hw_device_ctx_, AV_HWDEVICE_TYPE_CUDA, nullptr, nullptr, 0);
        if (hw_ret >= 0 && hw_device_ctx_) {
            codec_ctx_->hw_device_ctx = av_buffer_ref(hw_device_ctx_);
            codec_ctx_->get_format = get_cuda_format;
            using_hw_cuda_ = true;
            hw_backend_ = "cuda";
        } else {
            if (hw_device_ctx_) {
                av_buffer_unref(&hw_device_ctx_);
                hw_device_ctx_ = nullptr;
            }
            using_hw_cuda_ = false;
            hw_backend_ = "cpu";
        }
    }

    // Slice threading parallelizes within a single frame without adding multi-frame delay
    // (also kept active as fallback if CUDA format negotiation falls back to CPU).
    codec_ctx_->thread_type = FF_THREAD_SLICE;
    codec_ctx_->thread_count = 4;

    if (avcodec_open2(codec_ctx_, codec, nullptr) < 0) {
        std::cerr << "[video] Failed to open decoder\n";
        reset();
        return false;
    }

    current_hevc_ = is_hevc;
    initialized_ = true;
    std::cout << "[video] Initialized low-latency " << (is_hevc ? "HEVC" : "H.264")
              << " decoder (backend: " << hw_backend_ << ")\n";
    return true;
}

bool VideoDecoder::ensure_scaler(int src_w, int src_h, AVPixelFormat src_fmt) {
    if (sws_ctx_ && src_w == last_src_w_ && src_h == last_src_h_ && src_fmt == last_src_fmt_) {
        return true;
    }

    if (sws_ctx_) {
        sws_freeContext(sws_ctx_);
        sws_ctx_ = nullptr;
    }

    // Compute aspect-ratio-preserving target box inside out_w_ x out_h_
    double scale_x = static_cast<double>(out_w_) / src_w;
    double scale_y = static_cast<double>(out_h_) / src_h;
    double scale = (fit_mode_ == FitMode::Contain) ? std::min(scale_x, scale_y) : std::max(scale_x, scale_y);

    int target_w = std::max(2, static_cast<int>(std::lround(src_w * scale)) & ~1);
    int target_h = std::max(2, static_cast<int>(std::lround(src_h * scale)) & ~1);

    if (fit_mode_ == FitMode::Contain) {
        dst_w_ = std::min(out_w_, target_w);
        dst_h_ = std::min(out_h_, target_h);
        dst_x_ = ((out_w_ - dst_w_) / 2) & ~1;
        dst_y_ = (out_h_ - dst_h_) / 2;
    } else {
        dst_w_ = target_w;
        dst_h_ = target_h;
        dst_x_ = 0;
        dst_y_ = 0;
    }

    sws_ctx_ = sws_getContext(src_w, src_h, src_fmt,
                              dst_w_, dst_h_, AV_PIX_FMT_YUYV422,
                              SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
    if (!sws_ctx_) {
        std::cerr << "[video] sws_getContext failed (" << src_w << "x" << src_h << " -> "
                  << dst_w_ << "x" << dst_h_ << ")\n";
        return false;
    }

    scaled_buf_.resize(static_cast<size_t>(dst_w_) * dst_h_ * 2);
    last_src_w_ = src_w;
    last_src_h_ = src_h;
    last_src_fmt_ = src_fmt;

    std::cout << "[video] Input stream " << src_w << "x" << src_h
              << " -> canvas " << out_w_ << "x" << out_h_
              << " (fit rect " << dst_w_ << "x" << dst_h_ << " @ " << dst_x_ << "," << dst_y_ << ")\n";
    return true;
}

static void fill_yuyv_black(uint8_t* dst, int width, int height) {
    const uint32_t black_pair = 0x80108010u; // Y0=16, U=128, Y1=16, V=128
    size_t pairs = static_cast<size_t>(width) * height / 2;
    auto* p = reinterpret_cast<uint32_t*>(dst);
    std::fill(p, p + pairs, black_pair);
}

bool VideoDecoder::decode_and_convert(const uint8_t* data,
                                      size_t size,
                                      bool is_hevc,
                                      std::vector<uint8_t>& out_yuyv,
                                      double& decode_ms) {
    if (!data || size == 0) {
        return false;
    }
    if (!ensure_decoder(is_hevc)) {
        return false;
    }

    auto t0 = std::chrono::steady_clock::now();

    av_packet_unref(pkt_);
    if (av_new_packet(pkt_, static_cast<int>(size)) < 0) {
        return false;
    }
    std::memcpy(pkt_->data, data, size);

    int ret = avcodec_send_packet(codec_ctx_, pkt_);
    av_packet_unref(pkt_);
    if (ret < 0) {
        return false;
    }

    ret = avcodec_receive_frame(codec_ctx_, frame_);
    if (ret < 0) {
        return false;
    }

    AVFrame* src = frame_;
    if (frame_->format == AV_PIX_FMT_CUDA) {
        av_frame_unref(sw_frame_);
        if (av_hwframe_transfer_data(sw_frame_, frame_, 0) < 0) {
            return false;
        }
        src = sw_frame_;
        hw_backend_ = "cuda";
    } else {
        hw_backend_ = "cpu";
    }

    auto src_fmt = static_cast<AVPixelFormat>(src->format);
    const size_t canvas_bytes = static_cast<size_t>(out_w_) * out_h_ * 2;
    if (out_yuyv.size() != canvas_bytes) {
        out_yuyv.resize(canvas_bytes);
    }

    // Ultra-fast direct 1:1 path (zero libswscale overhead for matching 1080p/etc. streams)
    if (src->width == out_w_ && src->height == out_h_ && (out_w_ & 1) == 0 && (out_h_ & 1) == 0 &&
        (src_fmt == AV_PIX_FMT_YUV420P || src_fmt == AV_PIX_FMT_YUVJ420P || src_fmt == AV_PIX_FMT_NV12)) {
        if (last_src_w_ != src->width || last_src_h_ != src->height || last_src_fmt_ != src_fmt) {
            last_src_w_ = src->width;
            last_src_h_ = src->height;
            last_src_fmt_ = src_fmt;
            std::cout << "[video] Fast 1:1 SIMD path active (" << src->width << "x" << src->height
                      << ", fmt=" << av_get_pix_fmt_name(src_fmt) << " -> YUYV422)\n";
        }
        if (src_fmt == AV_PIX_FMT_NV12) {
            fast_nv12_to_yuyv(src->data[0], src->linesize[0],
                              src->data[1], src->linesize[1],
                              out_yuyv.data(), out_w_, out_h_);
        } else {
            fast_yuv420p_to_yuyv(src->data[0], src->linesize[0],
                                 src->data[1], src->linesize[1],
                                 src->data[2], src->linesize[2],
                                 out_yuyv.data(), out_w_, out_h_);
        }
        auto t1 = std::chrono::steady_clock::now();
        decode_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
        return true;
    }

    if (!ensure_scaler(src->width, src->height, src_fmt)) {
        return false;
    }

    if (dst_w_ == out_w_ && dst_h_ == out_h_ && dst_x_ == 0 && dst_y_ == 0) {
        uint8_t* dst_slices[4] = {out_yuyv.data(), nullptr, nullptr, nullptr};
        int dst_strides[4] = {out_w_ * 2, 0, 0, 0};
        sws_scale(sws_ctx_, src->data, src->linesize, 0, src->height, dst_slices, dst_strides);
    } else if (fit_mode_ == FitMode::Contain) {
        fill_yuyv_black(out_yuyv.data(), out_w_, out_h_);
        uint8_t* dst_slices[4] = {scaled_buf_.data(), nullptr, nullptr, nullptr};
        int dst_strides[4] = {dst_w_ * 2, 0, 0, 0};
        sws_scale(sws_ctx_, src->data, src->linesize, 0, src->height, dst_slices, dst_strides);

        const size_t row_bytes = static_cast<size_t>(dst_w_) * 2;
        const size_t out_stride = static_cast<size_t>(out_w_) * 2;
        for (int y = 0; y < dst_h_; ++y) {
            uint8_t* dst_row = out_yuyv.data() + static_cast<size_t>(dst_y_ + y) * out_stride + static_cast<size_t>(dst_x_) * 2;
            const uint8_t* src_row = scaled_buf_.data() + static_cast<size_t>(y) * row_bytes;
            std::memcpy(dst_row, src_row, row_bytes);
        }
    } else {
        uint8_t* dst_slices[4] = {scaled_buf_.data(), nullptr, nullptr, nullptr};
        int dst_strides[4] = {dst_w_ * 2, 0, 0, 0};
        sws_scale(sws_ctx_, src->data, src->linesize, 0, src->height, dst_slices, dst_strides);

        int crop_x = ((dst_w_ - out_w_) / 2) & ~1;
        int crop_y = (dst_h_ - out_h_) / 2;
        const size_t out_stride = static_cast<size_t>(out_w_) * 2;
        const size_t src_stride = static_cast<size_t>(dst_w_) * 2;
        for (int y = 0; y < out_h_; ++y) {
            uint8_t* dst_row = out_yuyv.data() + static_cast<size_t>(y) * out_stride;
            const uint8_t* src_row = scaled_buf_.data() + static_cast<size_t>(crop_y + y) * src_stride + static_cast<size_t>(crop_x) * 2;
            std::memcpy(dst_row, src_row, out_stride);
        }
    }

    auto t1 = std::chrono::steady_clock::now();
    decode_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
    return true;
}

} // namespace lancam
