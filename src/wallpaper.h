#ifndef PORTABLEWM_WALLPAPER_H
#define PORTABLEWM_WALLPAPER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Decode any image supported by gdk-pixbuf (PNG, JPG, WebP, BMP, etc.)
// into a newly malloc'd DRM_FORMAT_XRGB8888 pixel buffer.
// Caller must free(*out_data) when done.
bool pwm_load_image(const char *path, uint8_t **out_data, int *out_w, int *out_h, size_t *out_stride);

#endif
