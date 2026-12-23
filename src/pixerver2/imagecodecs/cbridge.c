#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <webp/encode.h>
#include <avif/avif.h>

void pixerver2_free_c_buffer(void* p) {
  free(p);
}

size_t pixerver2_webp_encode_rgba(
    uint8_t* rgba,
    int width,
    int height,
    int stride,
    float quality,
    int lossless,
    int method,
    int alpha_quality,
    int exact,
    int thread_level,
    uint8_t** out_data) {
  WebPConfig config;
  WebPPicture picture;
  WebPMemoryWriter writer;
  size_t output_size;

  if (out_data == NULL) return 0;
  *out_data = NULL;
  if (rgba == NULL || width <= 0 || height <= 0 || stride <= 0) return 0;
  if (!WebPConfigInit(&config)) return 0;

  config.quality = quality;
  config.lossless = lossless ? 1 : 0;
  config.method = method;
  config.alpha_quality = alpha_quality;
  config.exact = exact ? 1 : 0;
  config.thread_level = thread_level ? 1 : 0;
  if (!WebPValidateConfig(&config)) return 0;

  if (!WebPPictureInit(&picture)) return 0;
  picture.width = width;
  picture.height = height;
  picture.use_argb = lossless ? 1 : 0;

  WebPMemoryWriterInit(&writer);
  picture.writer = WebPMemoryWrite;
  picture.custom_ptr = &writer;

  if (!WebPPictureImportRGBA(&picture, rgba, stride)) {
    WebPMemoryWriterClear(&writer);
    WebPPictureFree(&picture);
    return 0;
  }

  if (!WebPEncode(&config, &picture)) {
    WebPMemoryWriterClear(&writer);
    WebPPictureFree(&picture);
    return 0;
  }

  output_size = writer.size;
  if (output_size > 0) {
    *out_data = (uint8_t*)malloc(output_size);
    if (*out_data == NULL) {
      WebPMemoryWriterClear(&writer);
      WebPPictureFree(&picture);
      return 0;
    }
    memcpy(*out_data, writer.mem, output_size);
  }

  WebPMemoryWriterClear(&writer);
  WebPPictureFree(&picture);
  return output_size;
}

void pixerver2_avif_configure_encoder(
    avifEncoder* encoder,
    int quality,
    int quality_alpha,
    int speed,
    int max_threads,
    int tile_rows_log2,
    int tile_cols_log2,
    int auto_tiling) {
  if (encoder == NULL) return;
  encoder->quality = quality;
  encoder->qualityAlpha = quality_alpha;
  encoder->speed = speed;
  encoder->maxThreads = max_threads;
  encoder->tileRowsLog2 = tile_rows_log2;
  encoder->tileColsLog2 = tile_cols_log2;
  encoder->autoTiling = auto_tiling ? AVIF_TRUE : AVIF_FALSE;
}

void pixerver2_avif_configure_image_for_rgb_lossless(avifImage* image) {
  if (image == NULL) return;
  image->yuvRange = AVIF_RANGE_FULL;
  image->matrixCoefficients = AVIF_MATRIX_COEFFICIENTS_IDENTITY;
}
