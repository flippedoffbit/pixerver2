/* libpng read/write glue for pixerver2.
 *
 * libpng signals errors with longjmp, which must not unwind through Nim
 * frames, so every libpng call happens in this file behind a setjmp. */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <setjmp.h>
#include <png.h>

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
#define PX_PNG_SWAP_16 1
#else
#define PX_PNG_SWAP_16 0
#endif

typedef struct {
  char message[256];
} px_png_error;

static void px_png_error_fn(png_structp png, png_const_charp msg) {
  px_png_error* err = (px_png_error*)png_get_error_ptr(png);
  if (err != NULL) {
    snprintf(err->message, sizeof err->message, "%s", msg ? msg : "libpng error");
  }
  png_longjmp(png, 1);
}

static void px_png_warning_fn(png_structp png, png_const_charp msg) {
  (void)png;
  (void)msg;
}

static void px_png_copy_error(const char* msg, char* out, size_t out_len) {
  if (out == NULL || out_len == 0) return;
  snprintf(out, out_len, "%s", (msg && msg[0]) ? msg : "libpng error");
}

/* ---------------------------------------------------------------- decode */

typedef struct {
  const uint8_t* data;
  size_t size;
  size_t pos;
} px_png_source;

static void px_png_read_fn(png_structp png, png_bytep out, size_t len) {
  px_png_source* src = (px_png_source*)png_get_io_ptr(png);
  if (src->size - src->pos < len) png_error(png, "unexpected end of PNG data");
  memcpy(out, src->data + src->pos, len);
  src->pos += len;
}

typedef struct pixerver2_png_decoder {
  png_structp png;
  png_infop info;
  px_png_source src;
  px_png_error err;
  uint32_t width;
  uint32_t height;
} pixerver2_png_decoder;

void pixerver2_png_decoder_close(pixerver2_png_decoder* dec) {
  if (dec == NULL) return;
  if (dec->png != NULL) png_destroy_read_struct(&dec->png, &dec->info, NULL);
  free(dec);
}

/* Parses the header and configures transforms so rows come out as RGBA with
 * 8 or 16 bits per channel (16-bit in native byte order). */
pixerver2_png_decoder* pixerver2_png_decoder_open(
    const uint8_t* data, size_t size,
    uint32_t* width, uint32_t* height, int* depth, int* has_alpha, int* srgb,
    char* err_out, size_t err_len) {
  pixerver2_png_decoder* dec;
  int color_type, bit_depth;

  if (data == NULL || size < 8 || png_sig_cmp((png_const_bytep)data, 0, 8) != 0) {
    px_png_copy_error("input is not a PNG file", err_out, err_len);
    return NULL;
  }
  dec = (pixerver2_png_decoder*)calloc(1, sizeof *dec);
  if (dec == NULL) {
    px_png_copy_error("out of memory", err_out, err_len);
    return NULL;
  }
  dec->src.data = data;
  dec->src.size = size;
  dec->png = png_create_read_struct(PNG_LIBPNG_VER_STRING, &dec->err,
                                    px_png_error_fn, px_png_warning_fn);
  if (dec->png == NULL) {
    px_png_copy_error("could not allocate PNG reader", err_out, err_len);
    free(dec);
    return NULL;
  }
  dec->info = png_create_info_struct(dec->png);
  if (dec->info == NULL) {
    px_png_copy_error("could not allocate PNG info", err_out, err_len);
    pixerver2_png_decoder_close(dec);
    return NULL;
  }
  if (setjmp(png_jmpbuf(dec->png))) {
    px_png_copy_error(dec->err.message, err_out, err_len);
    pixerver2_png_decoder_close(dec);
    return NULL;
  }

  png_set_read_fn(dec->png, &dec->src, px_png_read_fn);
  png_read_info(dec->png, dec->info);

  color_type = png_get_color_type(dec->png, dec->info);
  bit_depth = png_get_bit_depth(dec->png, dec->info);
  *has_alpha = ((color_type & PNG_COLOR_MASK_ALPHA) != 0) ||
               png_get_valid(dec->png, dec->info, PNG_INFO_tRNS) != 0;

  png_set_expand(dec->png); /* palette -> RGB, low-bit gray -> 8, tRNS -> alpha */
  if (color_type == PNG_COLOR_TYPE_GRAY || color_type == PNG_COLOR_TYPE_GRAY_ALPHA)
    png_set_gray_to_rgb(dec->png);
  if (!*has_alpha) png_set_add_alpha(dec->png, 0xffff, PNG_FILLER_AFTER);
  if (bit_depth == 16 && PX_PNG_SWAP_16) png_set_swap(dec->png);
  png_set_interlace_handling(dec->png);
  png_read_update_info(dec->png, dec->info);

  dec->width = png_get_image_width(dec->png, dec->info);
  dec->height = png_get_image_height(dec->png, dec->info);
  *depth = png_get_bit_depth(dec->png, dec->info);
  if (png_get_channels(dec->png, dec->info) != 4 || (*depth != 8 && *depth != 16)) {
    png_error(dec->png, "unsupported PNG layout after expansion");
  }
  *width = dec->width;
  *height = dec->height;
  {
    int intent;
    *srgb = png_get_sRGB(dec->png, dec->info, &intent) != 0;
  }
  return dec;
}

/* Returns the embedded ICC profile (owned by the decoder), if any. */
void pixerver2_png_decoder_icc(pixerver2_png_decoder* dec,
                               const uint8_t** icc, uint32_t* icc_size) {
  png_charp name;
  int compression;
  png_bytep profile;
  png_uint_32 len;

  *icc = NULL;
  *icc_size = 0;
  if (dec == NULL) return;
  if (setjmp(png_jmpbuf(dec->png))) return;
  if (png_get_iCCP(dec->png, dec->info, &name, &compression, &profile, &len)) {
    *icc = profile;
    *icc_size = len;
  }
}

/* Reads every row into dst, rows stride bytes apart. Returns 1 on success. */
int pixerver2_png_decoder_read(pixerver2_png_decoder* dec, uint8_t* dst,
                               size_t stride, char* err_out, size_t err_len) {
  png_bytep* rows;
  uint32_t y;

  if (dec == NULL || dst == NULL) {
    px_png_copy_error("invalid PNG read arguments", err_out, err_len);
    return 0;
  }
  rows = (png_bytep*)malloc(sizeof(png_bytep) * (dec->height ? dec->height : 1));
  if (rows == NULL) {
    px_png_copy_error("out of memory", err_out, err_len);
    return 0;
  }
  for (y = 0; y < dec->height; y++) rows[y] = dst + (size_t)y * stride;
  if (setjmp(png_jmpbuf(dec->png))) {
    free(rows);
    px_png_copy_error(dec->err.message, err_out, err_len);
    return 0;
  }
  png_read_image(dec->png, rows);
  png_read_end(dec->png, NULL);
  free(rows);
  return 1;
}

/* ---------------------------------------------------------------- encode */

typedef struct {
  uint8_t* data;
  size_t size;
  size_t cap;
} px_png_sink;

static void px_png_write_fn(png_structp png, png_bytep in, size_t len) {
  px_png_sink* sink = (px_png_sink*)png_get_io_ptr(png);
  if (sink->cap - sink->size < len) {
    size_t cap = sink->cap ? sink->cap : 65536;
    uint8_t* grown;
    while (cap - sink->size < len) {
      if (cap > SIZE_MAX / 2) png_error(png, "PNG output too large");
      cap *= 2;
    }
    grown = (uint8_t*)realloc(sink->data, cap);
    if (grown == NULL) png_error(png, "out of memory");
    sink->data = grown;
    sink->cap = cap;
  }
  memcpy(sink->data + sink->size, in, len);
  sink->size += len;
}

static void px_png_flush_fn(png_structp png) {
  (void)png;
}

void pixerver2_png_free(void* p) {
  free(p);
}

/* Encodes RGBA rows (8 or 16 bits per channel, native byte order). When
 * write_alpha is 0 the alpha channel is stripped and an RGB PNG is written.
 * Returns the encoded size; *out_data must be released with
 * pixerver2_png_free. Returns 0 on failure. */
size_t pixerver2_png_encode(
    const uint8_t* pixels, uint32_t width, uint32_t height, size_t stride,
    int depth, int write_alpha, int compression_level,
    const uint8_t* icc, size_t icc_size,
    uint8_t** out_data, char* err_out, size_t err_len) {
  png_structp png;
  png_infop info;
  png_bytep* rows;
  px_png_sink sink;
  px_png_error err;
  uint32_t y;

  if (out_data == NULL) return 0;
  *out_data = NULL;
  if (pixels == NULL || width == 0 || height == 0 || (depth != 8 && depth != 16)) {
    px_png_copy_error("invalid PNG encode arguments", err_out, err_len);
    return 0;
  }
  memset(&sink, 0, sizeof sink);
  memset(&err, 0, sizeof err);

  rows = (png_bytep*)malloc(sizeof(png_bytep) * height);
  if (rows == NULL) {
    px_png_copy_error("out of memory", err_out, err_len);
    return 0;
  }
  for (y = 0; y < height; y++) rows[y] = (png_bytep)(pixels + (size_t)y * stride);

  png = png_create_write_struct(PNG_LIBPNG_VER_STRING, &err,
                                px_png_error_fn, px_png_warning_fn);
  if (png == NULL) {
    free(rows);
    px_png_copy_error("could not allocate PNG writer", err_out, err_len);
    return 0;
  }
  info = png_create_info_struct(png);
  if (info == NULL) {
    png_destroy_write_struct(&png, NULL);
    free(rows);
    px_png_copy_error("could not allocate PNG info", err_out, err_len);
    return 0;
  }
  if (setjmp(png_jmpbuf(png))) {
    png_destroy_write_struct(&png, &info);
    free(rows);
    free(sink.data);
    px_png_copy_error(err.message, err_out, err_len);
    return 0;
  }

  /* An ICC profile libpng considers malformed is dropped with a warning
   * instead of failing the whole encode. */
  png_set_benign_errors(png, 1);
  png_set_write_fn(png, &sink, px_png_write_fn, px_png_flush_fn);
  png_set_IHDR(png, info, width, height, depth,
               write_alpha ? PNG_COLOR_TYPE_RGB_ALPHA : PNG_COLOR_TYPE_RGB,
               PNG_INTERLACE_NONE, PNG_COMPRESSION_TYPE_DEFAULT,
               PNG_FILTER_TYPE_DEFAULT);
  png_set_compression_level(png, compression_level);
  if (icc != NULL && icc_size > 0) {
    png_set_iCCP(png, info, "ICC profile", PNG_COMPRESSION_TYPE_BASE,
                 (png_const_bytep)icc, (png_uint_32)icc_size);
  }
  png_write_info(png, info);
  if (!write_alpha) png_set_filler(png, 0, PNG_FILLER_AFTER); /* strip alpha */
  if (depth == 16 && PX_PNG_SWAP_16) png_set_swap(png);
  png_write_image(png, rows);
  png_write_end(png, NULL);

  png_destroy_write_struct(&png, &info);
  free(rows);
  *out_data = sink.data;
  return sink.size;
}
