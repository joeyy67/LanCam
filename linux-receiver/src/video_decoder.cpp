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

VideoDecoder::VideoDecoder(int out_width, int out_height, FitMode fit_mode)
    : out_w_(out_width), out_h_(out_height), fit_mode_(fit_mode) {
    av_log_set_level(AV_LOG_ERROR);
    frame_ = av_frame_alloc();
    pkt_ = av_packet_alloc();
}

VideoDecoder::~VideoDecoder() {
    reset();
    if (frame_) av_frame_free(&frame_);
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
    initialized_ = false;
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

    // Zero-frame-buffering low-latency settings:
    // Slice threading parallelizes within a single frame without adding multi-frame delay.
    codec_ctx_->flags |= AV_CODEC_FLAG_LOW_DELAY;
    codec_ctx_->flags2 |= AV_CODEC_FLAG2_FAST;
    codec_ctx_->thread_type = FF_THREAD_SLICE;
    codec_ctx_->thread_count = 4;

    if (avcodec_open2(codec_ctx_, codec, nullptr) < 0) {
        std::cerr << "[video] Failed to open decoder\n";
        avcodec_free_context(&codec_ctx_);
        return false;
    }

    current_hevc_ = is_hevc;
    initialized_ = true;
    std::cout << "[video] Initialized low-latency " << (is_hevc ? "HEVC" : "H.264") << " decoder\n";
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
    // Black in YUYV is Y=16 (or 0), U=128, V=128 -> 0x80008000 little-endian pattern per 2 pixels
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

    auto src_fmt = static_cast<AVPixelFormat>(frame_->format);
    if (!ensure_scaler(frame_->width, frame_->height, src_fmt)) {
        return false;
    }

    const size_t canvas_bytes = static_cast<size_t>(out_w_) * out_h_ * 2;
    if (out_yuyv.size() != canvas_bytes) {
        out_yuyv.resize(canvas_bytes);
    }

    if (dst_w_ == out_w_ && dst_h_ == out_h_ && dst_x_ == 0 && dst_y_ == 0) {
        // Fast zero-copy path: scale directly into output YUYV buffer
        uint8_t* dst_slices[4] = {out_yuyv.data(), nullptr, nullptr, nullptr};
        int dst_strides[4] = {out_w_ * 2, 0, 0, 0};
        sws_scale(sws_ctx_, frame_->data, frame_->linesize, 0, frame_->height, dst_slices, dst_strides);
    } else if (fit_mode_ == FitMode::Contain) {
        // Letterbox / pillarbox onto black canvas
        fill_yuyv_black(out_yuyv.data(), out_w_, out_h_);
        uint8_t* dst_slices[4] = {scaled_buf_.data(), nullptr, nullptr, nullptr};
        int dst_strides[4] = {dst_w_ * 2, 0, 0, 0};
        sws_scale(sws_ctx_, frame_->data, frame_->linesize, 0, frame_->height, dst_slices, dst_strides);

        const size_t row_bytes = static_cast<size_t>(dst_w_) * 2;
        const size_t out_stride = static_cast<size_t>(out_w_) * 2;
        for (int y = 0; y < dst_h_; ++y) {
            uint8_t* dst_row = out_yuyv.data() + static_cast<size_t>(dst_y_ + y) * out_stride + static_cast<size_t>(dst_x_) * 2;
            const uint8_t* src_row = scaled_buf_.data() + static_cast<size_t>(y) * row_bytes;
            std::memcpy(dst_row, src_row, row_bytes);
        }
    } else {
        // Cover: center-crop scaled image into out_w_ x out_h_
        uint8_t* dst_slices[4] = {scaled_buf_.data(), nullptr, nullptr, nullptr};
        int dst_strides[4] = {dst_w_ * 2, 0, 0, 0};
        sws_scale(sws_ctx_, frame_->data, frame_->linesize, 0, frame_->height, dst_slices, dst_strides);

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
