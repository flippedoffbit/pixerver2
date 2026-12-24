#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <webp/encode.h>
#include <webp/mux.h>
#include <avif/avif.h>
#include <jxl/cms.h>
#include <jxl/decode.h>
#include <jxl/encode.h>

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

/* ICC profiles and display orientation. Buffers returned through `out` are
 * malloc'ed; release them with pixerver2_free_c_buffer. */

static size_t copy_out(const uint8_t* data, size_t size, uint8_t** out) {
  *out = NULL;
  if (data == NULL || size == 0) return 0;
  *out = (uint8_t*)malloc(size);
  if (*out == NULL) return 0;
  memcpy(*out, data, size);
  return size;
}

size_t pixerver2_webp_with_icc(
    uint8_t* webp,
    size_t webp_size,
    uint8_t* icc,
    size_t icc_size,
    uint8_t** out) {
  WebPData image = {webp, webp_size};
  WebPData profile = {icc, icc_size};
  WebPData assembled;
  size_t size = 0;
  WebPMux* mux = WebPMuxNew();
  *out = NULL;
  if (mux == NULL) return 0;
  WebPDataInit(&assembled);
  if (WebPMuxSetImage(mux, &image, 0) == WEBP_MUX_OK &&
      WebPMuxSetChunk(mux, "ICCP", &profile, 0) == WEBP_MUX_OK &&
      WebPMuxAssemble(mux, &assembled) == WEBP_MUX_OK) {
    size = copy_out(assembled.bytes, assembled.size, out);
  }
  WebPDataClear(&assembled);
  WebPMuxDelete(mux);
  return size;
}

size_t pixerver2_webp_icc(uint8_t* webp, size_t webp_size, uint8_t** out) {
  WebPData file = {webp, webp_size};
  WebPData chunk;
  size_t size = 0;
  WebPMux* mux = WebPMuxCreate(&file, 0);
  *out = NULL;
  if (mux == NULL) return 0;
  if (WebPMuxGetChunk(mux, "ICCP", &chunk) == WEBP_MUX_OK) {
    size = copy_out(chunk.bytes, chunk.size, out);
  }
  WebPMuxDelete(mux);
  return size;
}

size_t pixerver2_avif_icc(avifImage* image, uint8_t** out) {
  return copy_out(image->icc.data, image->icc.size, out);
}

/* Size of the picture, known after avifDecoderParse. */
void pixerver2_avif_parsed_size(avifDecoder* decoder, uint32_t* width, uint32_t* height) {
  *width = decoder->image ? decoder->image->width : 0;
  *height = decoder->image ? decoder->image->height : 0;
}

/* EXIF orientation equivalent to the image's irot and imir properties. */
int pixerver2_avif_orientation(avifImage* image) {
  const int angle = (image->transformFlags & AVIF_TRANSFORM_IROT) ? (image->irot.angle & 3) : 0;
  /* Indexed by [mirroring][anti-clockwise quarter turns]; irot applies first. */
  static const int plain[4] = {1, 8, 3, 6};
  static const int top_bottom[4] = {4, 5, 2, 7};
  static const int left_right[4] = {2, 7, 4, 5};
  if (!(image->transformFlags & AVIF_TRANSFORM_IMIR)) return plain[angle];
  return image->imir.axis == 0 ? top_bottom[angle] : left_right[angle];
}

void pixerver2_avif_set_orientation(avifImage* image, int orientation) {
  /* Indexed by EXIF orientation: {turns anti-clockwise, mirror axis or -1}. */
  static const int map[9][2] = {{0, -1}, {0, -1}, {0, 1}, {2, -1}, {0, 0},
                                {1, 0},  {3, -1}, {3, 0}, {1, -1}};
  if (orientation < 1 || orientation > 8) return;
  if (map[orientation][0] != 0) {
    image->transformFlags |= AVIF_TRANSFORM_IROT;
    image->irot.angle = (uint8_t)map[orientation][0];
  }
  if (map[orientation][1] >= 0) {
    image->transformFlags |= AVIF_TRANSFORM_IMIR;
    image->imir.axis = (uint8_t)map[orientation][1];
  }
}

int pixerver2_jxl_set_icc(JxlEncoder* encoder, uint8_t* icc, size_t icc_size) {
  const JxlCmsInterface* cms = JxlGetDefaultCms();
  if (cms == NULL) return 0;
  JxlEncoderSetCms(encoder, *cms);
  return JxlEncoderSetICCProfile(encoder, icc, icc_size) == JXL_ENC_SUCCESS;
}

/* Profile of the decoded pixels; 0 when they are plain sRGB. Valid after
 * JXL_DEC_COLOR_ENCODING. */
size_t pixerver2_jxl_icc(JxlDecoder* decoder, uint8_t** out) {
  JxlColorEncoding color;
  size_t size = 0;
  *out = NULL;
  if (JxlDecoderGetColorAsEncodedProfile(decoder, JXL_COLOR_PROFILE_TARGET_DATA, &color) ==
          JXL_DEC_SUCCESS &&
      color.white_point == JXL_WHITE_POINT_D65 &&
      color.primaries == JXL_PRIMARIES_SRGB &&
      color.transfer_function == JXL_TRANSFER_FUNCTION_SRGB) {
    return 0;
  }
  if (JxlDecoderGetICCProfileSize(decoder, JXL_COLOR_PROFILE_TARGET_DATA, &size) !=
          JXL_DEC_SUCCESS || size == 0) {
    return 0;
  }
  *out = (uint8_t*)malloc(size);
  if (*out == NULL) return 0;
  if (JxlDecoderGetColorAsICCProfile(decoder, JXL_COLOR_PROFILE_TARGET_DATA, *out, size) !=
      JXL_DEC_SUCCESS) {
    free(*out);
    *out = NULL;
    return 0;
  }
  return size;
}

/* Prepares an 8-bit 4:2:0 image for an external encoder: video range, and
 * the BT.601 matrix that the file will name. Call before RGB conversion. */
void pixerver2_avif_use_video_range(avifImage *image) {
  image->yuvRange = AVIF_RANGE_LIMITED;
  image->matrixCoefficients = AVIF_MATRIX_COEFFICIENTS_BT601;
}

/* Copies the planes of such an image one after the other, without padding.
 * `out` holds width * height * 3 / 2 bytes; both sizes are even. */
void pixerver2_avif_copy_yuv420(const avifImage *image, uint8_t *out) {
  for (int plane = 0; plane < 3; plane++) {
    const uint32_t width = plane == 0 ? image->width : image->width / 2;
    const uint32_t height = plane == 0 ? image->height : image->height / 2;
    for (uint32_t y = 0; y < height; y++) {
      memcpy(out, image->yuvPlanes[plane] + (size_t)y * image->yuvRowBytes[plane], width);
      out += width;
    }
  }
}
