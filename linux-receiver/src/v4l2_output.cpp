#include "v4l2_output.hpp"

#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <iostream>
#include <linux/videodev2.h>
#include <sys/ioctl.h>
#include <unistd.h>

namespace lancam {

V4L2Output::~V4L2Output() {
    close_all();
}

bool V4L2Output::open_devices(const std::vector<std::string>& paths, int width, int height) {
    close_all();
    width_ = width;
    height_ = height;

    for (const auto& path : paths) {
        int fd = ::open(path.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            std::cerr << "[v4l2] Failed to open " << path << ": " << std::strerror(errno) << "\n";
            continue;
        }

        v4l2_format fmt{};
        fmt.type = V4L2_BUF_TYPE_VIDEO_OUTPUT;
        fmt.fmt.pix.width = static_cast<uint32_t>(width);
        fmt.fmt.pix.height = static_cast<uint32_t>(height);
        fmt.fmt.pix.pixelformat = V4L2_PIX_FMT_YUYV;
        fmt.fmt.pix.field = V4L2_FIELD_NONE;
        fmt.fmt.pix.bytesperline = static_cast<uint32_t>(width * 2);
        fmt.fmt.pix.sizeimage = static_cast<uint32_t>(width * height * 2);
        fmt.fmt.pix.colorspace = V4L2_COLORSPACE_SRGB;

        if (::ioctl(fd, VIDIOC_S_FMT, &fmt) < 0) {
            std::cerr << "[v4l2] VIDIOC_S_FMT failed on " << path << ": " << std::strerror(errno)
                      << " (is another writer holding it?)\n";
            ::close(fd);
            continue;
        }

        if (static_cast<int>(fmt.fmt.pix.width) != width ||
            static_cast<int>(fmt.fmt.pix.height) != height ||
            fmt.fmt.pix.pixelformat != V4L2_PIX_FMT_YUYV) {
            std::cerr << "[v4l2] Device " << path << " negotiated unexpected format "
                      << fmt.fmt.pix.width << "x" << fmt.fmt.pix.height << "\n";
            ::close(fd);
            continue;
        }

        devices_.push_back(Device{path, fd});
        active_paths_.push_back(path);
        std::cout << "[v4l2] Opened " << path << " (" << width << "x" << height << " YUYV)\n";
    }

    if (devices_.empty()) {
        return false;
    }

    // Build subtle dark slate standby image (Y=20, U=128, V=128 in YUYV) with subtle center bar
    standby_buf_.resize(frame_bytes());
    for (int y = 0; y < height_; ++y) {
        uint8_t* row = standby_buf_.data() + static_cast<size_t>(y) * width_ * 2;
        bool center_band = (y >= height_ / 2 - 2 && y <= height_ / 2 + 2);
        for (int x = 0; x < width_; x += 2) {
            bool in_bar = center_band && (x >= width_ / 2 - 80 && x <= width_ / 2 + 80);
            uint8_t luma = in_bar ? 48 : 18;
            row[x * 2 + 0] = luma;
            row[x * 2 + 1] = 128;
            row[x * 2 + 2] = luma;
            row[x * 2 + 3] = 128;
        }
    }

    write_standby_frame();
    return true;
}

void V4L2Output::close_all() {
    for (auto& d : devices_) {
        if (d.fd >= 0) {
            ::close(d.fd);
        }
    }
    devices_.clear();
    active_paths_.clear();
}

bool V4L2Output::write_frame(const uint8_t* yuyv_data, size_t size_bytes) {
    if (devices_.empty() || size_bytes != frame_bytes()) {
        return false;
    }
    bool any_ok = false;
    for (const auto& d : devices_) {
        ssize_t written = ::write(d.fd, yuyv_data, size_bytes);
        if (written == static_cast<ssize_t>(size_bytes)) {
            any_ok = true;
        }
    }
    return any_ok;
}

void V4L2Output::write_standby_frame() {
    if (!standby_buf_.empty()) {
        write_frame(standby_buf_.data(), standby_buf_.size());
    }
}

} // namespace lancam
