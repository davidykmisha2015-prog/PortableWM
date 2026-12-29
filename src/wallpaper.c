#include "wallpaper.h"

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <jpeglib.h>
#include <png.h>
#include <webp/decode.h>

static void premultiply_bgra_to_xrgb(uint8_t *buf, int w, int h) {
    size_t count = (size_t)w * (size_t)h;
    for (size_t i = 0; i < count; i++) {
        uint8_t *p = buf + i * 4;
        uint8_t a = p[3];
        if (a < 255) {
            p[0] = (uint8_t)(((uint32_t)p[0] * a) / 255);
            p[1] = (uint8_t)(((uint32_t)p[1] * a) / 255);
            p[2] = (uint8_t)(((uint32_t)p[2] * a) / 255);
        }
        p[3] = 0xFF;
    }
}

static bool load_png(const char *path, uint8_t **out_data, int *out_w, int *out_h, size_t *out_stride) {
    png_image img;
    memset(&img, 0, sizeof(img));
    img.version = PNG_IMAGE_VERSION;

    if (!png_image_begin_read_from_file(&img, path)) {
        fprintf(stderr, "wallpaper(png): %s\n", img.message);
        return false;
    }

    img.format = PNG_FORMAT_BGRA;
    size_t size = PNG_IMAGE_SIZE(img);
    uint8_t *buf = malloc(size);
    if (!buf) {
        png_image_free(&img);
        return false;
    }

    if (!png_image_finish_read(&img, NULL, buf, 0, NULL)) {
        fprintf(stderr, "wallpaper(png): %s\n", img.message);
        free(buf);
        return false;
    }

    premultiply_bgra_to_xrgb(buf, (int)img.width, (int)img.height);
    *out_data = buf;
    *out_w = (int)img.width;
    *out_h = (int)img.height;
    *out_stride = (size_t)img.width * 4;
    return true;
}

struct jpeg_err_ctx {
    struct jpeg_error_mgr pub;
    jmp_buf env;
};

static void jpeg_err_exit(j_common_ptr cinfo) {
    struct jpeg_err_ctx *ctx = (struct jpeg_err_ctx *)cinfo->err;
    (*cinfo->err->output_message)(cinfo);
    longjmp(ctx->env, 1);
}

static bool load_jpeg(const char *path, uint8_t **out_data, int *out_w, int *out_h, size_t *out_stride) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return false;

    struct jpeg_decompress_struct cinfo;
    struct jpeg_err_ctx jerr;
    memset(&cinfo, 0, sizeof(cinfo));
    uint8_t *volatile dst = NULL;
    JSAMPROW volatile row = NULL;

    cinfo.err = jpeg_std_error(&jerr.pub);
    jerr.pub.error_exit = jpeg_err_exit;
    if (setjmp(jerr.env)) {
        free(row);
        free(dst);
        jpeg_destroy_decompress(&cinfo);
        fclose(fp);
        return false;
    }

    jpeg_create_decompress(&cinfo);
    jpeg_stdio_src(&cinfo, fp);
    jpeg_read_header(&cinfo, TRUE);
    cinfo.out_color_space = JCS_RGB;
    jpeg_start_decompress(&cinfo);

    int w = (int)cinfo.output_width;
    int h = (int)cinfo.output_height;
    if (w <= 0 || h <= 0 || w > 16384 || h > 16384) {
        jpeg_destroy_decompress(&cinfo);
        fclose(fp);
        return false;
    }
    size_t dst_stride = (size_t)w * 4;

    dst = malloc(dst_stride * (size_t)h);
    row = malloc((size_t)w * 3);
    if (!dst || !row) {
        free(row);
        free(dst);
        jpeg_destroy_decompress(&cinfo);
        fclose(fp);
        return false;
    }

    while (cinfo.output_scanline < cinfo.output_height) {
        int y = (int)cinfo.output_scanline;
        JSAMPROW row_ptr = row;
        jpeg_read_scanlines(&cinfo, &row_ptr, 1);
        uint8_t *drow = dst + (size_t)y * dst_stride;
        for (int x = 0; x < w; x++) {
            drow[x * 4 + 0] = row_ptr[x * 3 + 2]; // B
            drow[x * 4 + 1] = row_ptr[x * 3 + 1]; // G
            drow[x * 4 + 2] = row_ptr[x * 3 + 0]; // R
            drow[x * 4 + 3] = 0xFF;
        }
    }

    jpeg_finish_decompress(&cinfo);
    jpeg_destroy_decompress(&cinfo);
    free(row);
    fclose(fp);

    *out_data = dst;
    *out_w = w;
    *out_h = h;
    *out_stride = dst_stride;
    return true;
}

static bool load_webp(const char *path, uint8_t **out_data, int *out_w, int *out_h, size_t *out_stride) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return false;
    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        return false;
    }
    long fsize = ftell(fp);
    if (fsize <= 0 || fsize > 64 * 1024 * 1024) {
        fclose(fp);
        return false;
    }
    rewind(fp);

    uint8_t *file_buf = malloc((size_t)fsize);
    if (!file_buf) {
        fclose(fp);
        return false;
    }
    size_t n = fread(file_buf, 1, (size_t)fsize, fp);
    fclose(fp);

    int w = 0, h = 0;
    uint8_t *decoded = WebPDecodeBGRA(file_buf, n, &w, &h);
    free(file_buf);
    if (!decoded || w <= 0 || h <= 0) {
        if (decoded) WebPFree(decoded);
        return false;
    }

    size_t stride = (size_t)w * 4;
    size_t total = stride * (size_t)h;
    uint8_t *dst = malloc(total);
    if (!dst) {
        WebPFree(decoded);
        return false;
    }
    memcpy(dst, decoded, total);
    WebPFree(decoded);

    premultiply_bgra_to_xrgb(dst, w, h);
    *out_data = dst;
    *out_w = w;
    *out_h = h;
    *out_stride = stride;
    return true;
}

bool pwm_load_image(const char *path, uint8_t **out_data, int *out_w, int *out_h, size_t *out_stride) {
    if (!path || path[0] == '\0') return false;

    FILE *fp = fopen(path, "rb");
    if (!fp) return false;
    uint8_t magic[12] = {0};
    size_t n = fread(magic, 1, sizeof(magic), fp);
    fclose(fp);
    if (n < 4) return false;

    if (n >= 8 && memcmp(magic, "\x89PNG\r\n\x1a\n", 8) == 0) {
        return load_png(path, out_data, out_w, out_h, out_stride);
    }
    if (magic[0] == 0xFF && magic[1] == 0xD8 && magic[2] == 0xFF) {
        return load_jpeg(path, out_data, out_w, out_h, out_stride);
    }
    if (n >= 12 && memcmp(magic, "RIFF", 4) == 0 && memcmp(magic + 8, "WEBP", 4) == 0) {
        return load_webp(path, out_data, out_w, out_h, out_stride);
    }

    fprintf(stderr, "wallpaper: unsupported image format '%s' (supported: PNG, JPEG, WebP)\n", path);
    return false;
}
