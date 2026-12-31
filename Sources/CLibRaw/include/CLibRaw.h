// A plain C interface over LibRaw for Swift. Only this header is visible to
// Swift; LibRaw's own headers stay inside CLibRaw.cpp.
#ifndef CLIBRAW_H
#define CLIBRAW_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    CP_SPACE_SRGB = 1,
    CP_SPACE_ADOBE_RGB = 2,
    CP_SPACE_PROPHOTO = 4,
    CP_SPACE_ACES = 6,
    CP_SPACE_DISPLAY_P3 = 7,
    CP_SPACE_REC2020 = 8,
} cp_color_space;

typedef struct {
    char make[64];
    char model[64];
    char lens[128];
    float iso;
    float shutter_seconds;
    float aperture;
    float focal_length_mm;
    int64_t timestamp;          // capture time, seconds since 1970, camera local time
    int raw_width;
    int raw_height;
    float camera_wb[4];         // as-shot white balance multipliers
    int width;                  // the visible image, in sensor orientation
    int height;
    int flip;                   // LibRaw orientation: 0 none, 3 180°, 5 90° CCW, 6 90° CW
} cp_metadata;

typedef struct {
    int width;
    int height;
    int channels;               // always 3
    uint16_t *pixels;           // interleaved RGB, linear, 0...65535; free with cp_image_free
    cp_metadata metadata;
} cp_image;

// Reads metadata only. Returns 0 on success, a LibRaw error code otherwise.
int cp_read_metadata(const void *buffer, size_t size, cp_metadata *out);

// Decodes a raw file already in memory into linear 16-bit RGB using LibRaw's
// own processing, with as-shot white balance and no brightening. This is the
// baseline the Metal pipeline is compared against, not the app's renderer.
// Returns 0 on success; on failure writes a message into error.
int cp_decode_linear(const void *buffer, size_t size, cp_color_space space,
                     int half_size, cp_image *out,
                     char *error, size_t error_size);

void cp_image_free(cp_image *image);

// Undemosaiced sensor data from a Bayer or X-Trans raw, cropped to the
// visible area, plus what the color pipeline needs to process it.
typedef struct {
    int width;
    int height;
    uint16_t *data;             // one value per photosite, row-major; free with cp_raw_free
    int pattern_size;           // the color filter tile's side: 2 (Bayer) or 6 (X-Trans)
    uint8_t cfa[36];            // color of each tile position, row-major: 0 = R, 1 = G, 2 = B
    float black[36];            // black level per tile position
    float white;                // saturation level
    float camera_wb[3];         // as-shot white balance multipliers for R, G, B
    float xyz_to_camera[3][3];  // camera matrix (Adobe DNG style), rows = R, G, B
    int has_matrix;             // 0 when the camera has no matrix
    int flip;                   // LibRaw orientation: 0 none, 3 180°, 5 90° CCW, 6 90° CW
    cp_metadata metadata;
} cp_raw;

// What a raw's header gives without unpacking its photosites: enough for
// the photo's details and its as-shot white balance, from the start of the
// file alone in most raws.
typedef struct {
    float camera_wb[3];         // as-shot white balance multipliers for R, G, B
    float xyz_to_camera[3][3];  // camera matrix (Adobe DNG style), rows = R, G, B
    int has_matrix;             // 0 when the camera has no matrix
    cp_metadata metadata;
} cp_header;

// Returns 0 on success, a LibRaw error code otherwise (as when the buffer
// stops before something the header points to).
int cp_read_header(const void *buffer, size_t size, cp_header *out);

// Returns 0 on success. Fails for sensors that are neither Bayer nor X-Trans
// (Foveon, Fujifilm's older SuperCCD, linear DNGs), which the pipeline does
// not handle.
int cp_unpack_raw(const void *buffer, size_t size, cp_raw *out,
                  char *error, size_t error_size);

void cp_raw_free(cp_raw *raw);

#ifdef __cplusplus
}
#endif

#endif
