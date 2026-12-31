#include "CLibRaw.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>

#include "libraw.h"

namespace {

void copy_string(char *dst, size_t dst_size, const char *src) {
    if (!dst || dst_size == 0) return;
    std::snprintf(dst, dst_size, "%s", src ? src : "");
}

void fill_metadata(const LibRaw &raw, cp_metadata *out) {
    const libraw_data_t &d = raw.imgdata;
    std::memset(out, 0, sizeof(*out));
    copy_string(out->make, sizeof(out->make), d.idata.make);
    copy_string(out->model, sizeof(out->model), d.idata.model);
    copy_string(out->lens, sizeof(out->lens), d.lens.Lens);
    out->iso = d.other.iso_speed;
    out->shutter_seconds = d.other.shutter;
    out->aperture = d.other.aperture;
    out->focal_length_mm = d.other.focal_len;
    out->timestamp = static_cast<int64_t>(d.other.timestamp);
    out->raw_width = d.sizes.raw_width;
    out->raw_height = d.sizes.raw_height;
    for (int i = 0; i < 4; i++) out->camera_wb[i] = d.color.cam_mul[i];
    out->width = d.sizes.width;
    out->height = d.sizes.height;
    out->flip = d.sizes.flip;
}

// As-shot white balance (daylight if the file has none) and the camera
// matrix, as LibRaw has them once the file is open.
void fill_color(const LibRaw &raw, float camera_wb[3], float xyz_to_camera[3][3], int *has_matrix) {
    const libraw_data_t &d = raw.imgdata;
    const float *mul = d.color.cam_mul[0] > 0 && d.color.cam_mul[1] > 0 ? d.color.cam_mul : d.color.pre_mul;
    camera_wb[0] = mul[0];
    camera_wb[1] = mul[1];
    camera_wb[2] = mul[2];
    float sum = 0;
    for (int i = 0; i < 3; i++) {
        for (int j = 0; j < 3; j++) {
            xyz_to_camera[i][j] = d.color.cam_xyz[i][j];
            sum += d.color.cam_xyz[i][j] < 0 ? -d.color.cam_xyz[i][j] : d.color.cam_xyz[i][j];
        }
    }
    *has_matrix = sum > 0;
}

}  // namespace

extern "C" int cp_read_header(const void *buffer, size_t size, cp_header *out) {
    std::memset(out, 0, sizeof(*out));
    auto raw = std::make_unique<LibRaw>();
    int rc = raw->open_buffer(buffer, size);
    if (rc != LIBRAW_SUCCESS) return rc;
    fill_metadata(*raw, &out->metadata);
    fill_color(*raw, out->camera_wb, out->xyz_to_camera, &out->has_matrix);
    return 0;
}

extern "C" int cp_read_metadata(const void *buffer, size_t size, cp_metadata *out) {
    auto raw = std::make_unique<LibRaw>();
    int rc = raw->open_buffer(buffer, size);
    if (rc != LIBRAW_SUCCESS) return rc;
    fill_metadata(*raw, out);
    return 0;
}

extern "C" int cp_decode_linear(const void *buffer, size_t size, cp_color_space space,
                                int half_size, cp_image *out,
                                char *error, size_t error_size) {
    std::memset(out, 0, sizeof(*out));
    auto raw = std::make_unique<LibRaw>();
    libraw_output_params_t &p = raw->imgdata.params;
    p.output_bps = 16;
    p.gamm[0] = 1.0;          // linear output
    p.gamm[1] = 1.0;
    p.no_auto_bright = 1;
    p.use_camera_wb = 1;
    p.output_color = static_cast<int>(space);
    p.half_size = half_size ? 1 : 0;
    p.highlight = 0;          // clip; highlight reconstruction belongs to the Metal pipeline

    int rc = raw->open_buffer(buffer, size);
    if (rc == LIBRAW_SUCCESS) rc = raw->unpack();
    if (rc == LIBRAW_SUCCESS) rc = raw->dcraw_process();
    if (rc != LIBRAW_SUCCESS) {
        copy_string(error, error_size, libraw_strerror(rc));
        return rc;
    }

    int mem_rc = 0;
    libraw_processed_image_t *img = raw->dcraw_make_mem_image(&mem_rc);
    if (!img) {
        copy_string(error, error_size, libraw_strerror(mem_rc));
        return mem_rc ? mem_rc : -1;
    }
    if (img->type != LIBRAW_IMAGE_BITMAP || img->colors != 3 || img->bits != 16) {
        LibRaw::dcraw_clear_mem(img);
        copy_string(error, error_size, "unexpected output format from LibRaw");
        return -1;
    }

    size_t count = static_cast<size_t>(img->width) * img->height * 3;
    out->pixels = static_cast<uint16_t *>(std::malloc(count * sizeof(uint16_t)));
    if (!out->pixels) {
        LibRaw::dcraw_clear_mem(img);
        copy_string(error, error_size, "out of memory");
        return -1;
    }
    std::memcpy(out->pixels, img->data, count * sizeof(uint16_t));
    out->width = img->width;
    out->height = img->height;
    out->channels = 3;
    fill_metadata(*raw, &out->metadata);
    LibRaw::dcraw_clear_mem(img);
    return 0;
}

extern "C" void cp_image_free(cp_image *image) {
    if (!image) return;
    std::free(image->pixels);
    image->pixels = nullptr;
}

extern "C" int cp_unpack_raw(const void *buffer, size_t size, cp_raw *out,
                             char *error, size_t error_size) {
    std::memset(out, 0, sizeof(*out));
    auto raw = std::make_unique<LibRaw>();
    int rc = raw->open_buffer(buffer, size);
    if (rc == LIBRAW_SUCCESS) rc = raw->unpack();
    if (rc != LIBRAW_SUCCESS) {
        copy_string(error, error_size, libraw_strerror(rc));
        return rc;
    }

    const libraw_data_t &d = raw->imgdata;
    const bool xtrans = d.idata.filters == 9;
    if ((!xtrans && d.idata.filters < 1000) || !d.rawdata.raw_image || raw->is_fuji_rotated()) {
        copy_string(error, error_size, "only Bayer and X-Trans raw files are supported");
        return -1;
    }

    // Color of each tile position, mapped through the color description.
    // COLOR() counts from the visible area's corner, as the copy below does.
    const int n = xtrans ? 6 : 2;
    out->pattern_size = n;
    for (int r = 0; r < n; r++) {
        for (int c = 0; c < n; c++) {
            int ci = raw->COLOR(r, c);
            char letter = (ci >= 0 && ci < 4) ? d.idata.cdesc[ci] : '?';
            uint8_t rgb;
            switch (letter) {
            case 'R': rgb = 0; break;
            case 'G': rgb = 1; break;
            case 'B': rgb = 2; break;
            default:
                copy_string(error, error_size, "unsupported color filter pattern");
                return -1;
            }
            out->cfa[r * n + c] = rgb;
            float black = static_cast<float>(d.color.black + d.color.cblack[ci]);
            unsigned ph = d.color.cblack[4], pw = d.color.cblack[5];
            if (ph && pw && 6 + ph * pw <= LIBRAW_CBLACK_SIZE) {
                black += d.color.cblack[6 + (r % ph) * pw + (c % pw)];
            }
            out->black[r * n + c] = black;
        }
    }
    out->white = static_cast<float>(d.color.maximum);

    fill_color(*raw, out->camera_wb, out->xyz_to_camera, &out->has_matrix);
    out->flip = d.sizes.flip;

    const int w = d.sizes.width, h = d.sizes.height;
    const size_t pitch = d.sizes.raw_pitch / sizeof(uint16_t);
    out->data = static_cast<uint16_t *>(std::malloc(static_cast<size_t>(w) * h * sizeof(uint16_t)));
    if (!out->data) {
        copy_string(error, error_size, "out of memory");
        return -1;
    }
    for (int row = 0; row < h; row++) {
        const uint16_t *src = d.rawdata.raw_image + (row + d.sizes.top_margin) * pitch + d.sizes.left_margin;
        std::memcpy(out->data + static_cast<size_t>(row) * w, src, w * sizeof(uint16_t));
    }
    out->width = w;
    out->height = h;
    fill_metadata(*raw, &out->metadata);
    return 0;
}

extern "C" void cp_raw_free(cp_raw *raw) {
    if (!raw) return;
    std::free(raw->data);
    raw->data = nullptr;
}
