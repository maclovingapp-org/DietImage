// Part of Diet Image. Original implementation.
//
// dietimage-webp — a small, bounded command-line front end to libwebp used by
// Diet Image. It never touches any path other than the input it is given and
// the output it is asked to produce, writes through a temporary sibling file,
// and prints a single JSON line on success.
//
// Subcommands:
//   info    <in.webp>
//   strip   [--keep icc,exif,xmp] <in.webp> <out.webp>
//   recode  (--lossless [--effort 0-9] [--exact] | --quality Q [--alpha-quality A] [--method 0-6])
//           [--keep icc,exif,xmp] <in.webp> <out.webp>
//   encode  (--lossless [--effort 0-9] [--exact] | --quality Q [--alpha-quality A] [--method 0-6])
//           --width W --height H [--icc F] [--exif F] [--xmp F] <in.rgba> <out.webp>
//
// Exit codes: 0 ok, 1 internal, 2 usage, 3 unsupported/corrupt input, 5 write failure.

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "webp/decode.h"
#include "webp/encode.h"
#include "webp/mux.h"

#define TOOL_VERSION "1.0.0"
#define MAX_INPUT_BYTES (512u * 1024u * 1024u)
#define MAX_PIXELS (16384u * 16384u)

enum { EXIT_OK = 0, EXIT_INTERNAL = 1, EXIT_USAGE = 2, EXIT_UNSUPPORTED = 3, EXIT_WRITE = 5 };

static volatile sig_atomic_t g_have_temp = 0;
static char g_temp_path[4096];

static void on_signal(int sig) {
  if (g_have_temp) unlink(g_temp_path);
  _exit(128 + sig);
}

static void fail(int code, const char *message) {
  fprintf(stderr, "dietimage-webp: %s\n", message);
  exit(code);
}

typedef struct {
  uint8_t *bytes;
  size_t size;
} Buffer;

static int read_file(const char *path, Buffer *out) {
  out->bytes = NULL;
  out->size = 0;
  int fd = open(path, O_RDONLY);
  if (fd < 0) return 0;
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 ||
      (unsigned long long)st.st_size > MAX_INPUT_BYTES) {
    close(fd);
    return 0;
  }
  size_t size = (size_t)st.st_size;
  uint8_t *bytes = (uint8_t *)malloc(size);
  if (!bytes) {
    close(fd);
    return 0;
  }
  size_t done = 0;
  while (done < size) {
    ssize_t n = read(fd, bytes + done, size - done);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) {
      free(bytes);
      close(fd);
      return 0;
    }
    done += (size_t)n;
  }
  close(fd);
  out->bytes = bytes;
  out->size = size;
  return 1;
}

// Writes `size` bytes to a temporary sibling of `path` and renames it into place.
static int write_file_atomically(const char *path, const uint8_t *bytes, size_t size) {
  int written = snprintf(g_temp_path, sizeof g_temp_path, "%s.partial-%d", path, (int)getpid());
  if (written <= 0 || (size_t)written >= sizeof g_temp_path) return 0;
  int fd = open(g_temp_path, O_WRONLY | O_CREAT | O_EXCL, 0644);
  if (fd < 0) return 0;
  g_have_temp = 1;
  size_t done = 0;
  while (done < size) {
    ssize_t n = write(fd, bytes + done, size - done);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) {
      close(fd);
      unlink(g_temp_path);
      g_have_temp = 0;
      return 0;
    }
    done += (size_t)n;
  }
  if (close(fd) != 0 || rename(g_temp_path, path) != 0) {
    unlink(g_temp_path);
    g_have_temp = 0;
    return 0;
  }
  g_have_temp = 0;
  return 1;
}

typedef struct {
  int keep_icc, keep_exif, keep_xmp;
} KeepSet;

static int parse_keep(const char *list, KeepSet *keep) {
  keep->keep_icc = keep->keep_exif = keep->keep_xmp = 0;
  if (!list || !*list) return 1;
  char *copy = strdup(list);
  if (!copy) return 0;
  int ok = 1;
  for (char *token = strtok(copy, ","); token; token = strtok(NULL, ",")) {
    if (strcmp(token, "icc") == 0) keep->keep_icc = 1;
    else if (strcmp(token, "exif") == 0) keep->keep_exif = 1;
    else if (strcmp(token, "xmp") == 0) keep->keep_xmp = 1;
    else if (strcmp(token, "none") == 0) continue;
    else ok = 0;
  }
  free(copy);
  return ok;
}

static const char *format_name(int format) {
  switch (format) {
    case 1: return "lossy";
    case 2: return "lossless";
    default: return "mixed";
  }
}

// Counts frames and reports whether metadata chunks exist, using the mux API.
static void describe_container(const Buffer *input, int *frames, int *has_icc, int *has_exif, int *has_xmp) {
  *frames = 1;
  *has_icc = *has_exif = *has_xmp = 0;
  WebPData data = {input->bytes, input->size};
  WebPMux *mux = WebPMuxCreate(&data, 0);
  if (!mux) return;
  int count = 0;
  if (WebPMuxNumChunks(mux, WEBP_CHUNK_ANMF, &count) == WEBP_MUX_OK && count > 0) *frames = count;
  WebPData chunk;
  *has_icc = WebPMuxGetChunk(mux, "ICCP", &chunk) == WEBP_MUX_OK;
  *has_exif = WebPMuxGetChunk(mux, "EXIF", &chunk) == WEBP_MUX_OK;
  *has_xmp = WebPMuxGetChunk(mux, "XMP ", &chunk) == WEBP_MUX_OK;
  WebPMuxDelete(mux);
}

static int command_info(const char *in_path) {
  Buffer input;
  if (!read_file(in_path, &input)) fail(EXIT_UNSUPPORTED, "cannot read input");
  WebPBitstreamFeatures features;
  if (WebPGetFeatures(input.bytes, input.size, &features) != VP8_STATUS_OK) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "not a decodable WebP file");
  }
  int frames, has_icc, has_exif, has_xmp;
  describe_container(&input, &frames, &has_icc, &has_exif, &has_xmp);
  printf("{\"engine\":\"dietimage-webp\",\"mode\":\"info\",\"width\":%d,\"height\":%d,\"hasAlpha\":%s,"
         "\"animated\":%s,\"format\":\"%s\",\"frames\":%d,\"hasICC\":%s,\"hasEXIF\":%s,\"hasXMP\":%s,"
         "\"inputBytes\":%zu}\n",
         features.width, features.height, features.has_alpha ? "true" : "false",
         features.has_animation ? "true" : "false", format_name(features.format), frames,
         has_icc ? "true" : "false", has_exif ? "true" : "false", has_xmp ? "true" : "false", input.size);
  free(input.bytes);
  return EXIT_OK;
}

// Rebuilds the container keeping only the requested metadata chunks. Image data
// (including every animation frame) is carried over bit-for-bit.
static int command_strip(const char *in_path, const char *out_path, const KeepSet *keep) {
  Buffer input;
  if (!read_file(in_path, &input)) fail(EXIT_UNSUPPORTED, "cannot read input");
  WebPBitstreamFeatures features;
  if (WebPGetFeatures(input.bytes, input.size, &features) != VP8_STATUS_OK) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "not a decodable WebP file");
  }
  WebPData data = {input.bytes, input.size};
  WebPMux *mux = WebPMuxCreate(&data, 1);
  if (!mux) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "malformed WebP container");
  }
  int removed = 0;
  if (!keep->keep_icc && WebPMuxDeleteChunk(mux, "ICCP") == WEBP_MUX_OK) removed++;
  if (!keep->keep_exif && WebPMuxDeleteChunk(mux, "EXIF") == WEBP_MUX_OK) removed++;
  if (!keep->keep_xmp && WebPMuxDeleteChunk(mux, "XMP ") == WEBP_MUX_OK) removed++;
  WebPData assembled;
  WebPDataInit(&assembled);
  WebPMuxError err = WebPMuxAssemble(mux, &assembled);
  WebPMuxDelete(mux);
  if (err != WEBP_MUX_OK) {
    free(input.bytes);
    fail(EXIT_INTERNAL, "failed to assemble WebP container");
  }
  if (!write_file_atomically(out_path, assembled.bytes, assembled.size)) {
    WebPDataClear(&assembled);
    free(input.bytes);
    fail(EXIT_WRITE, "cannot write output");
  }
  printf("{\"engine\":\"dietimage-webp\",\"mode\":\"strip\",\"width\":%d,\"height\":%d,\"animated\":%s,"
         "\"chunksRemoved\":%d,\"inputBytes\":%zu,\"outputBytes\":%zu}\n",
         features.width, features.height, features.has_animation ? "true" : "false", removed, input.size,
         assembled.size);
  WebPDataClear(&assembled);
  free(input.bytes);
  return EXIT_OK;
}

typedef struct {
  int lossless;
  int effort;         // 0..9, lossless preset level
  int exact;
  float quality;      // lossy quality 0..100
  int alpha_quality;  // 0..100
  int method;         // 0..6 lossy speed/quality trade-off
} EncodeOptions;

static int configure(WebPConfig *config, const EncodeOptions *options) {
  if (!WebPConfigInit(config)) return 0;
  if (options->lossless) {
    if (!WebPConfigLosslessPreset(config, options->effort)) return 0;
    config->exact = options->exact;
  } else {
    config->lossless = 0;
    config->quality = options->quality;
    config->alpha_quality = options->alpha_quality;
    config->method = options->method;
    config->use_sharp_yuv = 1;
  }
  config->thread_level = 0;
  return WebPValidateConfig(config);
}

static int encode_rgba(const uint8_t *rgba, int width, int height, const EncodeOptions *options,
                       WebPMemoryWriter *writer) {
  WebPConfig config;
  if (!configure(&config, options)) return 0;
  WebPPicture picture;
  if (!WebPPictureInit(&picture)) return 0;
  picture.use_argb = options->lossless ? 1 : 0;
  picture.width = width;
  picture.height = height;
  if (!WebPPictureImportRGBA(&picture, rgba, width * 4)) {
    WebPPictureFree(&picture);
    return 0;
  }
  WebPMemoryWriterInit(writer);
  picture.writer = WebPMemoryWrite;
  picture.custom_ptr = writer;
  int ok = WebPEncode(&config, &picture);
  WebPPictureFree(&picture);
  if (!ok) WebPMemoryWriterClear(writer);
  return ok;
}

// Adds metadata chunks to a freshly encoded still image and writes it out.
static int finish_with_metadata(const char *out_path, WebPMemoryWriter *writer, const WebPData *icc,
                                const WebPData *exif, const WebPData *xmp, size_t *out_size) {
  WebPData encoded = {writer->mem, writer->size};
  if (!icc && !exif && !xmp) {
    *out_size = writer->size;
    return write_file_atomically(out_path, writer->mem, writer->size) ? EXIT_OK : EXIT_WRITE;
  }
  WebPMux *mux = WebPMuxCreate(&encoded, 1);
  if (!mux) return EXIT_INTERNAL;
  if (icc && WebPMuxSetChunk(mux, "ICCP", icc, 1) != WEBP_MUX_OK) goto internal;
  if (exif && WebPMuxSetChunk(mux, "EXIF", exif, 1) != WEBP_MUX_OK) goto internal;
  if (xmp && WebPMuxSetChunk(mux, "XMP ", xmp, 1) != WEBP_MUX_OK) goto internal;
  WebPData assembled;
  WebPDataInit(&assembled);
  if (WebPMuxAssemble(mux, &assembled) != WEBP_MUX_OK) goto internal;
  WebPMuxDelete(mux);
  *out_size = assembled.size;
  int ok = write_file_atomically(out_path, assembled.bytes, assembled.size);
  WebPDataClear(&assembled);
  return ok ? EXIT_OK : EXIT_WRITE;
internal:
  WebPMuxDelete(mux);
  return EXIT_INTERNAL;
}

static int command_recode(const char *in_path, const char *out_path, const EncodeOptions *options,
                          const KeepSet *keep) {
  Buffer input;
  if (!read_file(in_path, &input)) fail(EXIT_UNSUPPORTED, "cannot read input");
  WebPBitstreamFeatures features;
  if (WebPGetFeatures(input.bytes, input.size, &features) != VP8_STATUS_OK) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "not a decodable WebP file");
  }
  if (features.has_animation) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "animated WebP cannot be re-encoded; use strip");
  }
  if ((unsigned long long)features.width * (unsigned long long)features.height > MAX_PIXELS) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "image dimensions exceed limits");
  }
  int width = 0, height = 0;
  uint8_t *rgba = WebPDecodeRGBA(input.bytes, input.size, &width, &height);
  if (!rgba) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "failed to decode WebP");
  }
  WebPMemoryWriter writer;
  if (!encode_rgba(rgba, width, height, options, &writer)) {
    WebPFree(rgba);
    free(input.bytes);
    fail(EXIT_INTERNAL, "WebP encoding failed");
  }
  WebPFree(rgba);

  WebPData icc_data, exif_data, xmp_data;
  const WebPData *icc = NULL, *exif = NULL, *xmp = NULL;
  WebPData container = {input.bytes, input.size};
  WebPMux *source_mux = WebPMuxCreate(&container, 0);
  if (source_mux) {
    if (keep->keep_icc && WebPMuxGetChunk(source_mux, "ICCP", &icc_data) == WEBP_MUX_OK) icc = &icc_data;
    if (keep->keep_exif && WebPMuxGetChunk(source_mux, "EXIF", &exif_data) == WEBP_MUX_OK) exif = &exif_data;
    if (keep->keep_xmp && WebPMuxGetChunk(source_mux, "XMP ", &xmp_data) == WEBP_MUX_OK) xmp = &xmp_data;
  }
  size_t out_size = 0;
  int status = finish_with_metadata(out_path, &writer, icc, exif, xmp, &out_size);
  if (source_mux) WebPMuxDelete(source_mux);
  WebPMemoryWriterClear(&writer);
  if (status != EXIT_OK) {
    free(input.bytes);
    fail(status, status == EXIT_WRITE ? "cannot write output" : "failed to attach metadata");
  }
  printf("{\"engine\":\"dietimage-webp\",\"mode\":\"recode\",\"width\":%d,\"height\":%d,\"sourceFormat\":\"%s\","
         "\"lossless\":%s,\"quality\":%.1f,\"inputBytes\":%zu,\"outputBytes\":%zu}\n",
         width, height, format_name(features.format), options->lossless ? "true" : "false",
         options->lossless ? 100.0 : options->quality, input.size, out_size);
  free(input.bytes);
  return EXIT_OK;
}

static int load_optional(const char *path, Buffer *buffer, WebPData *data, const WebPData **slot) {
  *slot = NULL;
  if (!path) return 1;
  if (!read_file(path, buffer)) return 0;
  data->bytes = buffer->bytes;
  data->size = buffer->size;
  *slot = data;
  return 1;
}

static int command_encode(const char *in_path, const char *out_path, const EncodeOptions *options, int width,
                          int height, const char *icc_path, const char *exif_path, const char *xmp_path) {
  if (width <= 0 || height <= 0 || width > WEBP_MAX_DIMENSION || height > WEBP_MAX_DIMENSION)
    fail(EXIT_USAGE, "invalid --width/--height");
  Buffer input;
  if (!read_file(in_path, &input)) fail(EXIT_UNSUPPORTED, "cannot read raw RGBA input");
  if (input.size != (size_t)width * (size_t)height * 4u) {
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "raw RGBA size does not match dimensions");
  }
  WebPMemoryWriter writer;
  if (!encode_rgba(input.bytes, width, height, options, &writer)) {
    free(input.bytes);
    fail(EXIT_INTERNAL, "WebP encoding failed");
  }
  Buffer icc_buffer = {0}, exif_buffer = {0}, xmp_buffer = {0};
  WebPData icc_data, exif_data, xmp_data;
  const WebPData *icc = NULL, *exif = NULL, *xmp = NULL;
  if (!load_optional(icc_path, &icc_buffer, &icc_data, &icc) ||
      !load_optional(exif_path, &exif_buffer, &exif_data, &exif) ||
      !load_optional(xmp_path, &xmp_buffer, &xmp_data, &xmp)) {
    WebPMemoryWriterClear(&writer);
    free(input.bytes);
    fail(EXIT_UNSUPPORTED, "cannot read metadata file");
  }
  size_t out_size = 0;
  int status = finish_with_metadata(out_path, &writer, icc, exif, xmp, &out_size);
  WebPMemoryWriterClear(&writer);
  free(icc_buffer.bytes);
  free(exif_buffer.bytes);
  free(xmp_buffer.bytes);
  free(input.bytes);
  if (status != EXIT_OK) fail(status, status == EXIT_WRITE ? "cannot write output" : "failed to attach metadata");
  printf("{\"engine\":\"dietimage-webp\",\"mode\":\"encode\",\"width\":%d,\"height\":%d,\"lossless\":%s,"
         "\"quality\":%.1f,\"outputBytes\":%zu}\n",
         width, height, options->lossless ? "true" : "false", options->lossless ? 100.0 : options->quality,
         out_size);
  return EXIT_OK;
}

static int parse_int(const char *text, int low, int high, int *out) {
  char *end = NULL;
  long value = strtol(text, &end, 10);
  if (!end || *end != '\0' || value < low || value > high) return 0;
  *out = (int)value;
  return 1;
}

static void usage(void) {
  fprintf(stderr,
          "usage: dietimage-webp info <in.webp>\n"
          "       dietimage-webp strip [--keep icc,exif,xmp] <in.webp> <out.webp>\n"
          "       dietimage-webp recode (--lossless [--effort N] [--exact] | --quality Q) [--keep ...] <in> <out>\n"
          "       dietimage-webp encode (--lossless|--quality Q) --width W --height H [--icc F] [--exif F] "
          "[--xmp F] <in.rgba> <out.webp>\n");
  exit(EXIT_USAGE);
}

int main(int argc, char **argv) {
  signal(SIGTERM, on_signal);
  signal(SIGINT, on_signal);
  if (argc >= 2 && strcmp(argv[1], "--version") == 0) {
    int v = WebPGetEncoderVersion();
    printf("dietimage-webp %s (libwebp %d.%d.%d)\n", TOOL_VERSION, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff);
    return EXIT_OK;
  }
  if (argc < 3) usage();
  const char *command = argv[1];

  EncodeOptions options = {.lossless = 0, .effort = 6, .exact = 0, .quality = 80.0f, .alpha_quality = 100,
                           .method = 6};
  int mode_chosen = 0, width = 0, height = 0;
  KeepSet keep = {0, 0, 0};
  const char *icc_path = NULL, *exif_path = NULL, *xmp_path = NULL;
  const char *positional[2] = {NULL, NULL};
  int positional_count = 0;

  for (int i = 2; i < argc; i++) {
    const char *arg = argv[i];
    const char *value = (i + 1 < argc) ? argv[i + 1] : NULL;
    if (strcmp(arg, "--json") == 0) continue;
    if (strcmp(arg, "--lossless") == 0) {
      options.lossless = 1;
      mode_chosen = 1;
    } else if (strcmp(arg, "--exact") == 0) {
      options.exact = 1;
    } else if (strcmp(arg, "--effort") == 0 && value) {
      if (!parse_int(value, 0, 9, &options.effort)) usage();
      i++;
    } else if (strcmp(arg, "--quality") == 0 && value) {
      int q;
      if (!parse_int(value, 0, 100, &q)) usage();
      options.quality = (float)q;
      mode_chosen = 1;
      i++;
    } else if (strcmp(arg, "--alpha-quality") == 0 && value) {
      if (!parse_int(value, 0, 100, &options.alpha_quality)) usage();
      i++;
    } else if (strcmp(arg, "--method") == 0 && value) {
      if (!parse_int(value, 0, 6, &options.method)) usage();
      i++;
    } else if (strcmp(arg, "--keep") == 0 && value) {
      if (!parse_keep(value, &keep)) usage();
      i++;
    } else if (strcmp(arg, "--width") == 0 && value) {
      if (!parse_int(value, 1, WEBP_MAX_DIMENSION, &width)) usage();
      i++;
    } else if (strcmp(arg, "--height") == 0 && value) {
      if (!parse_int(value, 1, WEBP_MAX_DIMENSION, &height)) usage();
      i++;
    } else if (strcmp(arg, "--icc") == 0 && value) {
      icc_path = value;
      i++;
    } else if (strcmp(arg, "--exif") == 0 && value) {
      exif_path = value;
      i++;
    } else if (strcmp(arg, "--xmp") == 0 && value) {
      xmp_path = value;
      i++;
    } else if (arg[0] == '-' && arg[1] == '-') {
      usage();
    } else {
      if (positional_count >= 2) usage();
      positional[positional_count++] = arg;
    }
  }

  if (strcmp(command, "info") == 0) {
    if (positional_count != 1) usage();
    return command_info(positional[0]);
  }
  if (positional_count != 2) usage();
  if (strcmp(command, "strip") == 0) return command_strip(positional[0], positional[1], &keep);
  if (!mode_chosen) usage();
  if (strcmp(command, "recode") == 0) return command_recode(positional[0], positional[1], &options, &keep);
  if (strcmp(command, "encode") == 0)
    return command_encode(positional[0], positional[1], &options, width, height, icc_path, exif_path, xmp_path);
  usage();
  return EXIT_USAGE;
}
