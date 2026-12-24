// Part of Diet Image. Original implementation.
//
// dietimage-jxl: JPEG XL engine built on libjxl 0.13.0 (BSD-3-Clause).
//
//   transcode  <in.jpg> <out.jxl>   lossless JPEG recompression; the result is
//                                   verified by rebuilding the JPEG from it and
//                                   comparing every byte with the input
//   encode     <in.png> <out.jxl>   PNG pixels to JPEG XL (lossless or lossy)
//   recompress <in.jxl> <out.jxl>   re-encode a JPEG XL file: re-transcodes from
//                                   JPEG reconstruction data when present,
//                                   otherwise decodes and re-encodes the pixels
//
// One JSON line is printed on success. Exit codes match the other engines:
// 0 ok, 1 internal, 2 usage, 3 unsupported input, 5 write failure.

#include <jxl/decode.h>
#include <jxl/decode_cxx.h>
#include <jxl/encode.h>
#include <jxl/encode_cxx.h>
#include <jxl/thread_parallel_runner.h>
#include <jxl/thread_parallel_runner_cxx.h>

#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "lodepng.h"

namespace {

const char* kVersionLine = "dietimage-jxl 1.0.0 (libjxl 0.13.0)";

enum ExitCode { kExitOK = 0, kExitInternal = 1, kExitUsage = 2, kExitUnsupported = 3, kExitWrite = 5 };

struct EngineError : std::runtime_error {
  int code;
  EngineError(int c, const std::string& m) : std::runtime_error(m), code(c) {}
};

using Bytes = std::vector<uint8_t>;

struct Options {
  std::string command, input, output;
  int effort = 7;
  bool lossless = true;
  float distance = 1.0f;
  bool keepMetadata = false;
  int orientation = 1;  // EXIF orientation of encode input (1-8)
};

[[noreturn]] void usage(const std::string& message) {
  if (!message.empty()) fprintf(stderr, "dietimage-jxl: %s\n", message.c_str());
  fprintf(stderr,
          "usage: dietimage-jxl --version\n"
          "       dietimage-jxl transcode  [--effort 1-10] <input.jpg> <output.jxl>\n"
          "       dietimage-jxl encode     [--effort 1-10] [--lossless | --distance D] [--orientation 1-8]\n"
          "                                  <input.png> <output.jxl>\n"
          "       dietimage-jxl recompress [--effort 1-10] [--lossless | --distance D] [--keep-metadata]\n"
          "                                  <input.jxl> <output.jxl>\n");
  exit(kExitUsage);
}

Bytes readFile(const std::string& path) {
  FILE* f = fopen(path.c_str(), "rb");
  if (!f) throw EngineError(kExitUnsupported, "cannot open input: " + std::string(strerror(errno)));
  Bytes data;
  uint8_t buffer[1 << 16];
  size_t n;
  while ((n = fread(buffer, 1, sizeof buffer, f)) > 0) data.insert(data.end(), buffer, buffer + n);
  bool failed = ferror(f);
  fclose(f);
  if (failed) throw EngineError(kExitUnsupported, "cannot read input");
  if (data.empty()) throw EngineError(kExitUnsupported, "input is empty");
  return data;
}

void writeFile(const std::string& path, const Bytes& data) {
  FILE* f = fopen(path.c_str(), "wb");
  if (!f) throw EngineError(kExitWrite, "cannot create output: " + std::string(strerror(errno)));
  bool ok = fwrite(data.data(), 1, data.size(), f) == data.size();
  ok = (fclose(f) == 0) && ok;
  if (!ok) throw EngineError(kExitWrite, "cannot write output");
}

/// Threads from Diet Image's resource policy (DIETIMAGE_THREADS), else the
/// hardware count, at most 8.
size_t threadCount() {
  size_t n = std::thread::hardware_concurrency();
  if (const char* budget = getenv("DIETIMAGE_THREADS")) {
    long requested = strtol(budget, nullptr, 10);
    if (requested >= 1 && requested <= 64) n = (size_t)requested;
  }
  if (n < 1) n = 1;
  if (n > 8) n = 8;
  return n;
}

JxlThreadParallelRunnerPtr makeRunner() { return JxlThreadParallelRunnerMake(nullptr, threadCount()); }

/// Drains the encoder into a byte vector.
Bytes finishEncoding(JxlEncoder* enc) {
  JxlEncoderCloseInput(enc);
  Bytes out(1 << 16);
  uint8_t* next = out.data();
  size_t avail = out.size();
  for (;;) {
    JxlEncoderStatus status = JxlEncoderProcessOutput(enc, &next, &avail);
    if (status == JXL_ENC_SUCCESS) break;
    if (status != JXL_ENC_NEED_MORE_OUTPUT) throw EngineError(kExitInternal, "JPEG XL encoding failed");
    size_t used = next - out.data();
    out.resize(out.size() * 2);
    next = out.data() + used;
    avail = out.size() - used;
  }
  out.resize(next - out.data());
  return out;
}

JxlEncoderFrameSettings* frameSettings(JxlEncoder* enc, const Options& o, bool lossless) {
  JxlEncoderFrameSettings* fs = JxlEncoderFrameSettingsCreate(enc, nullptr);
  if (JxlEncoderFrameSettingsSetOption(fs, JXL_ENC_FRAME_SETTING_EFFORT, o.effort) != JXL_ENC_SUCCESS)
    throw EngineError(kExitInternal, "cannot set effort");
  if (lossless) {
    if (JxlEncoderSetFrameLossless(fs, JXL_TRUE) != JXL_ENC_SUCCESS) throw EngineError(kExitInternal, "cannot set lossless");
  } else if (JxlEncoderSetFrameDistance(fs, o.distance) != JXL_ENC_SUCCESS) {
    throw EngineError(kExitUsage, "invalid distance");
  }
  return fs;
}

/// Lossless JPEG recompression with reconstruction data.
Bytes transcodeJPEG(const Bytes& jpeg, const Options& o) {
  auto enc = JxlEncoderMake(nullptr);
  auto runner = makeRunner();
  JxlEncoderSetParallelRunner(enc.get(), JxlThreadParallelRunner, runner.get());
  JxlEncoderUseContainer(enc.get(), JXL_TRUE);
  if (JxlEncoderStoreJPEGMetadata(enc.get(), JXL_TRUE) != JXL_ENC_SUCCESS)
    throw EngineError(kExitInternal, "cannot store JPEG reconstruction data");
  JxlEncoderFrameSettings* fs = JxlEncoderFrameSettingsCreate(enc.get(), nullptr);
  JxlEncoderFrameSettingsSetOption(fs, JXL_ENC_FRAME_SETTING_EFFORT, o.effort);
  if (JxlEncoderAddJPEGFrame(fs, jpeg.data(), jpeg.size()) != JXL_ENC_SUCCESS)
    throw EngineError(kExitUnsupported, "this JPEG can't be recompressed losslessly (unsupported coding or structure)");
  return finishEncoding(enc.get());
}

constexpr size_t kMaxBoxBytes = (size_t)256 << 20;

struct Decoded {
  JxlBasicInfo info{};
  JxlPixelFormat format{};
  Bytes pixels;
  Bytes icc;
  Bytes jpeg;  // reconstructed JPEG, when the file carries reconstruction data
  struct Box {
    char type[4];
    Bytes data;
  };
  std::vector<Box> boxes;
};

Decoded decodeJXL(const Bytes& data, bool wantJPEG, bool wantPixels, bool wantBoxes) {
  Decoded d;
  auto dec = JxlDecoderMake(nullptr);
  auto runner = makeRunner();
  JxlDecoderSetParallelRunner(dec.get(), JxlThreadParallelRunner, runner.get());
  int events = JXL_DEC_BASIC_INFO | JXL_DEC_COLOR_ENCODING;
  if (wantPixels) events |= JXL_DEC_FULL_IMAGE;
  if (wantJPEG) events |= JXL_DEC_JPEG_RECONSTRUCTION | JXL_DEC_FULL_IMAGE;
  if (wantBoxes) {
    events |= JXL_DEC_BOX;
    JxlDecoderSetDecompressBoxes(dec.get(), JXL_TRUE);
  }
  if (JxlDecoderSubscribeEvents(dec.get(), events) != JXL_DEC_SUCCESS) throw EngineError(kExitInternal, "decoder setup failed");
  JxlDecoderSetKeepOrientation(dec.get(), JXL_TRUE);
  JxlDecoderSetInput(dec.get(), data.data(), data.size());
  JxlDecoderCloseInput(dec.get());

  bool reconstructing = false;
  Bytes boxBuffer;
  bool inBox = false;
  auto finishBox = [&]() {
    if (!inBox) return;
    size_t remaining = JxlDecoderReleaseBoxBuffer(dec.get());
    boxBuffer.resize(boxBuffer.size() - remaining);
    d.boxes.back().data = boxBuffer;
    inBox = false;
  };
  auto finishJPEG = [&]() {
    if (!reconstructing) return;
    size_t remaining = JxlDecoderReleaseJPEGBuffer(dec.get());
    d.jpeg.resize(d.jpeg.size() - remaining);
    reconstructing = false;
  };

  for (;;) {
    JxlDecoderStatus status = JxlDecoderProcessInput(dec.get());
    switch (status) {
      case JXL_DEC_ERROR:
        throw EngineError(kExitUnsupported, "the JPEG XL file is damaged or not supported");
      case JXL_DEC_NEED_MORE_INPUT:
        throw EngineError(kExitUnsupported, "the JPEG XL file is truncated");
      case JXL_DEC_BASIC_INFO: {
        JxlDecoderGetBasicInfo(dec.get(), &d.info);
        if (d.info.have_animation) throw EngineError(kExitUnsupported, "animated JPEG XL is not recompressed");
        uint32_t expectedExtra = d.info.alpha_bits ? 1 : 0;
        if (d.info.num_extra_channels > expectedExtra)
          throw EngineError(kExitUnsupported, "JPEG XL with extra channels (depth, spot colors) is not recompressed");
        JxlDataType type = d.info.exponent_bits_per_sample > 0 ? JXL_TYPE_FLOAT
                           : d.info.bits_per_sample > 8         ? JXL_TYPE_UINT16
                                                                : JXL_TYPE_UINT8;
        d.format = {d.info.num_color_channels + (d.info.alpha_bits ? 1u : 0u), type, JXL_NATIVE_ENDIAN, 0};
        break;
      }
      case JXL_DEC_COLOR_ENCODING: {
        size_t size = 0;
        if (JxlDecoderGetICCProfileSize(dec.get(), JXL_COLOR_PROFILE_TARGET_DATA, &size) == JXL_DEC_SUCCESS && size) {
          d.icc.resize(size);
          JxlDecoderGetColorAsICCProfile(dec.get(), JXL_COLOR_PROFILE_TARGET_DATA, d.icc.data(), size);
        }
        break;
      }
      case JXL_DEC_JPEG_RECONSTRUCTION:
        reconstructing = true;
        d.jpeg.resize(1 << 20);
        JxlDecoderSetJPEGBuffer(dec.get(), d.jpeg.data(), d.jpeg.size());
        break;
      case JXL_DEC_JPEG_NEED_MORE_OUTPUT: {
        size_t remaining = JxlDecoderReleaseJPEGBuffer(dec.get());
        size_t used = d.jpeg.size() - remaining;
        d.jpeg.resize(d.jpeg.size() * 2);
        JxlDecoderSetJPEGBuffer(dec.get(), d.jpeg.data() + used, d.jpeg.size() - used);
        break;
      }
      case JXL_DEC_NEED_IMAGE_OUT_BUFFER: {
        size_t size = 0;
        if (JxlDecoderImageOutBufferSize(dec.get(), &d.format, &size) != JXL_DEC_SUCCESS)
          throw EngineError(kExitInternal, "cannot size the output buffer");
        d.pixels.resize(size);
        JxlDecoderSetImageOutBuffer(dec.get(), &d.format, d.pixels.data(), size);
        break;
      }
      case JXL_DEC_BOX: {
        finishBox();
        Decoded::Box box{};
        JxlDecoderGetBoxType(dec.get(), box.type, JXL_TRUE);
        bool keep = !memcmp(box.type, "Exif", 4) || !memcmp(box.type, "xml ", 4) || !memcmp(box.type, "jumb", 4);
        if (keep) {
          d.boxes.push_back(box);
          boxBuffer.assign(1 << 16, 0);
          JxlDecoderSetBoxBuffer(dec.get(), boxBuffer.data(), boxBuffer.size());
          inBox = true;
        }
        break;
      }
      case JXL_DEC_BOX_NEED_MORE_OUTPUT: {
        size_t remaining = JxlDecoderReleaseBoxBuffer(dec.get());
        size_t used = boxBuffer.size() - remaining;
        // Brotli-compressed boxes can expand a few bytes into gigabytes.
        if (boxBuffer.size() >= kMaxBoxBytes) throw EngineError(kExitUnsupported, "the metadata is too large");
        boxBuffer.resize(boxBuffer.size() * 2);
        JxlDecoderSetBoxBuffer(dec.get(), boxBuffer.data() + used, boxBuffer.size() - used);
        break;
      }
      case JXL_DEC_FULL_IMAGE:
        finishJPEG();
        break;
      case JXL_DEC_SUCCESS:
        finishBox();
        finishJPEG();
        return d;
      default:
        break;
    }
  }
}

/// Every byte of the rebuilt JPEG must equal the input.
bool verifyTranscode(const Bytes& jxl, const Bytes& jpeg) {
  Decoded d = decodeJXL(jxl, true, false, false);
  return d.jpeg == jpeg;
}

Bytes encodePixels(const JxlBasicInfo& sourceInfo, const JxlPixelFormat& format, const Bytes& pixels, const Bytes& icc,
                   const std::vector<Decoded::Box>& boxes, const Options& o, bool lossless) {
  auto enc = JxlEncoderMake(nullptr);
  auto runner = makeRunner();
  JxlEncoderSetParallelRunner(enc.get(), JxlThreadParallelRunner, runner.get());
  JxlBasicInfo info = sourceInfo;
  info.have_preview = JXL_FALSE;
  info.have_animation = JXL_FALSE;
  info.uses_original_profile = lossless ? JXL_TRUE : JXL_FALSE;
  if (JxlEncoderSetBasicInfo(enc.get(), &info) != JXL_ENC_SUCCESS) throw EngineError(kExitUnsupported, "unsupported image layout");
  if (!icc.empty()) {
    if (JxlEncoderSetICCProfile(enc.get(), icc.data(), icc.size()) != JXL_ENC_SUCCESS)
      throw EngineError(kExitUnsupported, "unsupported color profile");
  } else {
    JxlColorEncoding color;
    JxlColorEncodingSetToSRGB(&color, info.num_color_channels == 1 ? JXL_TRUE : JXL_FALSE);
    JxlEncoderSetColorEncoding(enc.get(), &color);
  }
  if (!boxes.empty()) {
    JxlEncoderUseBoxes(enc.get());
    for (const auto& box : boxes) JxlEncoderAddBox(enc.get(), box.type, box.data.data(), box.data.size(), JXL_FALSE);
    JxlEncoderCloseBoxes(enc.get());
  }
  JxlEncoderFrameSettings* fs = frameSettings(enc.get(), o, lossless);
  if (JxlEncoderAddImageFrame(fs, &format, pixels.data(), pixels.size()) != JXL_ENC_SUCCESS)
    throw EngineError(kExitInternal, "JPEG XL encoding failed");
  return finishEncoding(enc.get());
}

/// PNG input via lodepng, keeping bit depth, gray/color, alpha and ICC.
Bytes encodePNG(const Bytes& png, const Options& o) {
  lodepng::State state;
  unsigned w = 0, h = 0;
  if (lodepng_inspect(&w, &h, &state, png.data(), png.size()) != 0) throw EngineError(kExitUnsupported, "not a valid PNG");
  const LodePNGColorMode& mode = state.info_png.color;
  bool gray = mode.colortype == LCT_GREY || mode.colortype == LCT_GREY_ALPHA;
  bool alpha = lodepng_can_have_alpha(&mode);
  unsigned depth = mode.bitdepth > 8 ? 16 : 8;
  state.info_raw.colortype = gray ? (alpha ? LCT_GREY_ALPHA : LCT_GREY) : (alpha ? LCT_RGBA : LCT_RGB);
  state.info_raw.bitdepth = depth;
  std::vector<unsigned char> pixels;
  if (lodepng::decode(pixels, w, h, state, png) != 0) throw EngineError(kExitUnsupported, "the PNG could not be decoded");
  Bytes icc;
  if (state.info_png.iccp_defined) icc.assign(state.info_png.iccp_profile, state.info_png.iccp_profile + state.info_png.iccp_profile_size);

  JxlBasicInfo info;
  JxlEncoderInitBasicInfo(&info);
  info.xsize = w;
  info.ysize = h;
  info.bits_per_sample = depth;
  info.exponent_bits_per_sample = 0;
  info.num_color_channels = gray ? 1 : 3;
  info.num_extra_channels = alpha ? 1 : 0;
  info.alpha_bits = alpha ? depth : 0;
  info.orientation = (JxlOrientation)o.orientation;
  JxlPixelFormat format = {info.num_color_channels + (alpha ? 1u : 0u), depth == 16 ? JXL_TYPE_UINT16 : JXL_TYPE_UINT8,
                           JXL_BIG_ENDIAN, 0};
  return encodePixels(info, format, Bytes(pixels.begin(), pixels.end()), icc, {}, o, o.lossless);
}

std::string json(const Options& o, const char* mode, size_t inputBytes, size_t outputBytes, bool lossless, bool verified,
                 bool reconstruction, double seconds) {
  char buffer[512];
  snprintf(buffer, sizeof buffer,
           "{\"mode\":\"%s\",\"inputBytes\":%zu,\"bytes\":%zu,\"effort\":%d,\"lossless\":%s,\"distance\":%.3f,"
           "\"verified\":%s,\"jpegReconstruction\":%s,\"seconds\":%.3f}",
           mode, inputBytes, outputBytes, o.effort, lossless ? "true" : "false", lossless ? 0.0 : (double)o.distance,
           verified ? "true" : "false", reconstruction ? "true" : "false", seconds);
  return buffer;
}

Options parse(int argc, char** argv) {
  Options o;
  std::vector<std::string> positional;
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto value = [&]() -> std::string {
      if (i + 1 >= argc) usage(a + " needs a value");
      return argv[++i];
    };
    if (a == "--effort") {
      o.effort = atoi(value().c_str());
      if (o.effort < 1 || o.effort > 10) usage("--effort must be 1-10");
    } else if (a == "--lossless") {
      o.lossless = true;
    } else if (a == "--distance") {
      o.distance = (float)atof(value().c_str());
      o.lossless = false;
      if (o.distance < 0.05f || o.distance > 25.0f) usage("--distance must be between 0.05 and 25");
    } else if (a == "--orientation") {
      o.orientation = atoi(value().c_str());
      if (o.orientation < 1 || o.orientation > 8) usage("--orientation must be 1-8");
    } else if (a == "--keep-metadata") {
      o.keepMetadata = true;
    } else if (a == "--json") {
    } else if (!a.empty() && a[0] == '-') {
      usage("unknown option " + a);
    } else {
      positional.push_back(a);
    }
  }
  if (positional.size() != 3) usage("expected a command, an input and an output");
  o.command = positional[0];
  o.input = positional[1];
  o.output = positional[2];
  return o;
}

int run(int argc, char** argv) {
  if (argc == 2 && (!strcmp(argv[1], "--version") || !strcmp(argv[1], "-V"))) {
    printf("%s\n", kVersionLine);
    return kExitOK;
  }
  Options o = parse(argc, argv);
  auto start = std::chrono::steady_clock::now();
  auto seconds = [&]() { return std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count(); };
  Bytes input = readFile(o.input);
  Bytes output;
  bool lossless = o.lossless, verified = false, reconstruction = false;
  const char* mode = o.command.c_str();

  if (o.command == "transcode") {
    output = transcodeJPEG(input, o);
    verified = verifyTranscode(output, input);
    if (!verified) throw EngineError(kExitUnsupported, "the rebuilt JPEG did not match the original; not converted");
    lossless = reconstruction = true;
  } else if (o.command == "encode") {
    output = encodePNG(input, o);
  } else if (o.command == "recompress") {
    // With a JPEG buffer set the decoder returns the JPEG instead of pixels, so
    // only ask for it when recompressing losslessly.
    Decoded d = decodeJXL(input, o.lossless, true, o.keepMetadata);
    if (!d.jpeg.empty() && o.lossless) {
      // Recompress from the original JPEG data: still byte-exact reconstructible.
      output = transcodeJPEG(d.jpeg, o);
      verified = verifyTranscode(output, d.jpeg);
      if (!verified) throw EngineError(kExitUnsupported, "the rebuilt JPEG did not match; not recompressed");
      reconstruction = true;
    } else {
      if (d.pixels.empty()) throw EngineError(kExitUnsupported, "no image data");
      output = encodePixels(d.info, d.format, d.pixels, d.icc, d.boxes, o, o.lossless);
    }
  } else {
    usage("unknown command " + o.command);
  }
  writeFile(o.output, output);
  printf("%s\n", json(o, mode, input.size(), output.size(), lossless, verified, reconstruction, seconds()).c_str());
  return kExitOK;
}

}  // namespace

int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  try {
    return run(argc, argv);
  } catch (const EngineError& e) {
    fprintf(stderr, "dietimage-jxl: %s\n", e.what());
    return e.code;
  } catch (const std::bad_alloc&) {
    fprintf(stderr, "dietimage-jxl: out of memory\n");
    return kExitInternal;
  } catch (const std::exception& e) {
    fprintf(stderr, "dietimage-jxl: %s\n", e.what());
    return kExitInternal;
  }
}
