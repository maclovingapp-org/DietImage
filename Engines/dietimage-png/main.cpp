// Part of Diet Image. Original implementation.
//
// dietimage-png: command-line PNG optimizer (lossless `optimize` and lossy
// `quantize`). See README.md for the CLI contract.

#include <cerrno>
#include <climits>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <string>
#include <vector>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include "common.h"
#include "png_optimize.h"

using namespace imin;

namespace {

const char* kVersionLine = "dietimage-png 1.0.0 (lodepng ed6fe58, zopfli 34db040)";

// ---------------------------------------------------------------------------
// Temp-file cleanup on SIGINT / SIGTERM
// ---------------------------------------------------------------------------

char g_tmpPath[PATH_MAX + 1];
volatile sig_atomic_t g_tmpActive = 0;

extern "C" void onTerminate(int sig) {
  if (g_tmpActive) unlink(g_tmpPath);
  _exit(128 + sig);
}

void installSignalHandlers() {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = onTerminate;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGINT, &sa, nullptr);
  sigaction(SIGTERM, &sa, nullptr);
  sigaction(SIGHUP, &sa, nullptr);
  signal(SIGPIPE, SIG_IGN);
}

class SignalBlocker {
 public:
  SignalBlocker() {
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGINT);
    sigaddset(&set, SIGTERM);
    sigaddset(&set, SIGHUP);
    pthread_sigmask(SIG_BLOCK, &set, &old_);
  }
  ~SignalBlocker() { pthread_sigmask(SIG_SETMASK, &old_, nullptr); }

 private:
  sigset_t old_;
};

// ---------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------

void diag(const std::string& msg) {
  std::string m = msg;
  if (m.size() > 1000) m.resize(1000);
  fprintf(stderr, "dietimage-png: %s\n", m.c_str());
}

void printUsage(FILE* f) {
  fprintf(f,
          "usage: dietimage-png --version\n"
          "       dietimage-png optimize [options] <input.png> <output.png>\n"
          "       dietimage-png quantize [options] <input.png> <output.png>\n"
          "options:\n"
          "  --effort fast|normal|extra|max   (default normal)\n"
          "  --keep-chunks <list>             ancillary chunks to keep (default\n"
          "                                   iCCP,sRGB,gAMA,cHRM,cICP,mDCv,cLLi,sBIT,pHYs;\n"
          "                                   'all' or 'none' also accepted)\n"
          "  --keep-text-keywords <list>      keep text chunks with these keywords\n"
          "  --clean-transparent              allow changing RGB under alpha 0\n"
          "  --timeout-hint <seconds>         rough time budget\n"
          "  --json                           print one JSON line (always on)\n"
          "quantize only:\n"
          "  --quality MIN-MAX                (default 65-85)\n"
          "  --dither <0..1>                  (default 0.5)\n"
          "  --max-colors <2..256>            (default 256)\n");
}

[[noreturn]] void usageError(const std::string& msg) {
  diag("usage error: " + msg);
  printUsage(stderr);
  exit(kExitUsage);
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------

std::vector<std::string> splitList(const std::string& s) {
  std::vector<std::string> out;
  std::string cur;
  auto flush = [&]() {
    size_t a = cur.find_first_not_of(" \t");
    size_t b = cur.find_last_not_of(" \t");
    if (a != std::string::npos) out.push_back(cur.substr(a, b - a + 1));
    cur.clear();
  };
  for (char c : s) {
    if (c == ',') flush();
    else cur.push_back(c);
  }
  flush();
  return out;
}

bool parseDouble(const std::string& s, double* out) {
  if (s.empty()) return false;
  char* end = nullptr;
  errno = 0;
  double v = strtod(s.c_str(), &end);
  if (errno != 0 || !end || *end != '\0' || !std::isfinite(v)) return false;
  *out = v;
  return true;
}

bool parseInt(const std::string& s, long* out) {
  if (s.empty()) return false;
  char* end = nullptr;
  errno = 0;
  long v = strtol(s.c_str(), &end, 10);
  if (errno != 0 || !end || *end != '\0') return false;
  *out = v;
  return true;
}

struct Args {
  std::string mode;
  std::string input, output;
  EngineOptions opt;
};

Args parseArgs(int argc, char** argv) {
  Args a;
  a.mode = argv[1];
  a.opt.quantize = a.mode == "quantize";
  std::vector<std::string> positional;
  bool endOfOptions = false;
  bool sawQuantizeOnly = false;
  for (int i = 2; i < argc; ++i) {
    std::string arg = argv[i];
    if (endOfOptions || arg.size() < 2 || arg[0] != '-' || arg == "-") {
      positional.push_back(arg);
      continue;
    }
    if (arg == "--") {
      endOfOptions = true;
      continue;
    }
    if (arg.compare(0, 2, "--") != 0) usageError("unknown option " + arg);
    std::string name = arg.substr(2), value;
    bool hasInline = false;
    size_t eq = name.find('=');
    if (eq != std::string::npos) {
      value = name.substr(eq + 1);
      name = name.substr(0, eq);
      hasInline = true;
    }
    auto needValue = [&]() -> std::string {
      if (hasInline) return value;
      if (i + 1 >= argc) usageError("option --" + name + " requires a value");
      return std::string(argv[++i]);
    };
    auto noValue = [&]() {
      if (hasInline) usageError("option --" + name + " takes no value");
    };
    if (name == "effort") {
      std::string v = needValue();
      if (v == "fast") a.opt.effort = Effort::Fast;
      else if (v == "normal") a.opt.effort = Effort::Normal;
      else if (v == "extra") a.opt.effort = Effort::Extra;
      else if (v == "max") a.opt.effort = Effort::Max;
      else usageError("invalid --effort value '" + v + "'");
    } else if (name == "keep-chunks") {
      std::string v = needValue();
      ChunkPolicy p;
      p.textKeywords = a.opt.policy.textKeywords;
      for (const std::string& t : splitList(v)) {
        if (t == "all") {
          p.keepAll = true;
          continue;
        }
        if (t == "none") continue;
        bool ok = t.size() == 4;
        for (char c : t) ok = ok && ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'));
        if (!ok) usageError("invalid chunk type '" + t + "' in --keep-chunks");
        p.keep.insert(t);
      }
      a.opt.policy = p;
    } else if (name == "keep-text-keywords") {
      std::string v = needValue();
      a.opt.policy.textKeywords.clear();
      for (std::string k : splitList(v)) {
        for (auto& ch : k) ch = (char)((ch >= 'A' && ch <= 'Z') ? ch + 32 : ch);
        a.opt.policy.textKeywords.push_back(k);
      }
    } else if (name == "clean-transparent") {
      noValue();
      a.opt.cleanTransparent = true;
    } else if (name == "json") {
      noValue();
    } else if (name == "timeout-hint") {
      double v;
      if (!parseDouble(needValue(), &v) || v < 0) usageError("invalid --timeout-hint value");
      a.opt.timeoutHint = v;
    } else if (name == "quality") {
      sawQuantizeOnly = true;
      std::string v = needValue();
      size_t dash = v.find('-');
      long lo, hi;
      if (dash == std::string::npos || !parseInt(v.substr(0, dash), &lo) || !parseInt(v.substr(dash + 1), &hi) ||
          lo < 0 || hi > 100 || lo > hi)
        usageError("invalid --quality value '" + v + "' (expected MIN-MAX within 0-100)");
      a.opt.qualityMin = (int)lo;
      a.opt.qualityMax = (int)hi;
    } else if (name == "dither") {
      sawQuantizeOnly = true;
      double v;
      if (!parseDouble(needValue(), &v) || v < 0.0 || v > 1.0) usageError("invalid --dither value (expected 0.0-1.0)");
      a.opt.dither = v;
    } else if (name == "max-colors") {
      sawQuantizeOnly = true;
      long v;
      if (!parseInt(needValue(), &v) || v < 2 || v > 256) usageError("invalid --max-colors value (expected 2-256)");
      a.opt.maxColors = (int)v;
    } else {
      usageError("unknown option --" + name);
    }
  }
  if (sawQuantizeOnly && !a.opt.quantize) usageError("--quality, --dither and --max-colors apply to quantize only");
  if (positional.size() != 2) usageError("expected <input.png> <output.png>");
  a.input = positional[0];
  a.output = positional[1];
  if (a.input.empty() || a.output.empty()) usageError("empty path");
  return a;
}

// ---------------------------------------------------------------------------
// File I/O
// ---------------------------------------------------------------------------

std::vector<uint8_t> readInput(const std::string& path) {
  int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
  if (fd < 0) throw EngineError(kExitUnsupported, "cannot open input: " + std::string(strerror(errno)));
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
    close(fd);
    throw EngineError(kExitUnsupported, "input is not a regular file");
  }
  const off_t kMaxInput = (off_t)2 << 30;
  if (st.st_size > kMaxInput) {
    close(fd);
    throw EngineError(kExitUnsupported, "input file too large");
  }
  std::vector<uint8_t> data((size_t)st.st_size);
  size_t got = 0;
  while (got < data.size()) {
    ssize_t r = read(fd, data.data() + got, data.size() - got);
    if (r < 0) {
      if (errno == EINTR) continue;
      int e = errno;
      close(fd);
      throw EngineError(kExitUnsupported, "cannot read input: " + std::string(strerror(e)));
    }
    if (r == 0) break;
    got += (size_t)r;
  }
  close(fd);
  data.resize(got);
  return data;
}

void writeOutput(const std::string& outPath, const std::vector<uint8_t>& data) {
  std::string dir = ".";
  size_t slash = outPath.rfind('/');
  if (slash != std::string::npos) dir = slash == 0 ? "/" : outPath.substr(0, slash);
  std::string tmpl = dir + (dir == "/" ? "" : "/") + ".dietimage-png-XXXXXX";
  if (tmpl.size() > PATH_MAX) throw EngineError(kExitWrite, "output path too long");
  std::vector<char> buf(tmpl.begin(), tmpl.end());
  buf.push_back('\0');
  int fd;
  {
    SignalBlocker block;
    fd = mkstemp(buf.data());
    if (fd >= 0) {
      memcpy(g_tmpPath, buf.data(), buf.size());
      g_tmpActive = 1;
    }
  }
  if (fd < 0) throw EngineError(kExitWrite, "cannot create temporary file next to output: " + std::string(strerror(errno)));
  auto failWith = [&](const std::string& what, int e) {
    close(fd);
    {
      SignalBlocker block;
      unlink(g_tmpPath);
      g_tmpActive = 0;
    }
    throw EngineError(kExitWrite, what + ": " + std::string(strerror(e)));
  };
  mode_t mask = umask(0);
  umask(mask);
  if (fchmod(fd, 0666 & ~mask) != 0) failWith("cannot set output permissions", errno);
  size_t off = 0;
  while (off < data.size()) {
    ssize_t w = write(fd, data.data() + off, data.size() - off);
    if (w < 0) {
      if (errno == EINTR) continue;
      failWith("cannot write output", errno);
    }
    off += (size_t)w;
  }
  if (close(fd) != 0) {
    int e = errno;
    SignalBlocker block;
    unlink(g_tmpPath);
    g_tmpActive = 0;
    throw EngineError(kExitWrite, "cannot write output: " + std::string(strerror(e)));
  }
  SignalBlocker block;
  if (rename(g_tmpPath, outPath.c_str()) != 0) {
    int e = errno;
    unlink(g_tmpPath);
    g_tmpActive = 0;
    throw EngineError(kExitWrite, "cannot move output into place: " + std::string(strerror(e)));
  }
  g_tmpActive = 0;
}

// ---------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------

std::string jsonString(const std::string& s) {
  std::string o = "\"";
  for (unsigned char c : s) {
    if (c == '"' || c == '\\') {
      o.push_back('\\');
      o.push_back((char)c);
    } else if (c < 0x20) {
      char b[8];
      snprintf(b, sizeof b, "\\u%04x", c);
      o += b;
    } else {
      o.push_back((char)c);
    }
  }
  return o + "\"";
}

std::string jsonList(const std::vector<std::string>& v) {
  std::string o = "[";
  for (size_t i = 0; i < v.size(); ++i) {
    if (i) o += ",";
    o += jsonString(v[i]);
  }
  return o + "]";
}

std::string buildJSON(const Args& a, const EngineResult& r, size_t inputBytes, double elapsed) {
  char num[64];
  std::string j = "{";
  j += "\"engine\":\"dietimage-png\"";
  j += ",\"mode\":" + jsonString(a.mode);
  j += ",\"effort\":" + jsonString(effortName(a.opt.effort));
  j += ",\"width\":" + std::to_string(r.width);
  j += ",\"height\":" + std::to_string(r.height);
  j += ",\"inputBytes\":" + std::to_string(inputBytes);
  j += ",\"outputBytes\":" + std::to_string(r.png.size());
  j += ",\"colorType\":" + jsonString(r.colorType);
  j += ",\"bitDepth\":" + std::to_string(r.bitDepth);
  j += ",\"filter\":" + jsonString(r.filter);
  j += ",\"deflate\":" + jsonString(r.deflate);
  j += ",\"chunksKept\":" + jsonList(r.chunksKept);
  j += ",\"chunksRemoved\":" + jsonList(r.chunksRemoved);
  j += std::string(",\"exact\":") + (r.exact ? "true" : "false");
  if (a.opt.quantize) {
    j += ",\"colors\":" + std::to_string(r.colors);
    j += ",\"quality\":" + std::to_string((int)r.quality);
    snprintf(num, sizeof num, "%.4f", r.mse);
    j += std::string(",\"mse\":") + num;
  }
  j += ",\"elapsedMs\":" + std::to_string((long)std::llround(elapsed * 1000.0));
  j += "}";
  return j;
}

int run(int argc, char** argv) {
  Clock::time_point t0 = Clock::now();
  if (argc < 2) usageError("missing command");
  std::string cmd = argv[1];
  if (cmd == "--version" || cmd == "-V" || cmd == "version") {
    if (argc != 2) usageError("--version takes no arguments");
    printf("%s\n", kVersionLine);
    return kExitOK;
  }
  if (cmd == "--help" || cmd == "-h" || cmd == "help") {
    printUsage(stdout);
    return kExitOK;
  }
  if (cmd != "optimize" && cmd != "quantize") usageError("unknown command '" + cmd + "'");
  Args args = parseArgs(argc, argv);

  // Refuse to overwrite the input file.
  struct stat si, so;
  if (stat(args.input.c_str(), &si) == 0 && stat(args.output.c_str(), &so) == 0 && si.st_dev == so.st_dev &&
      si.st_ino == so.st_ino)
    usageError("output must not be the input file");

  std::vector<uint8_t> input = readInput(args.input);
  EngineResult res = runEngine(input, args.opt);
  writeOutput(args.output, res.png);
  std::string json = buildJSON(args, res, res.inputBytes, secondsSince(t0));
  printf("%s\n", json.c_str());
  fflush(stdout);
  return kExitOK;
}

}  // namespace

int main(int argc, char** argv) {
  installSignalHandlers();
  try {
    return run(argc, argv);
  } catch (const EngineError& e) {
    diag(std::string("error: ") + e.what());
    return e.code;
  } catch (const std::bad_alloc&) {
    diag("error: out of memory");
    return kExitInternal;
  } catch (const std::exception& e) {
    diag(std::string("internal error: ") + e.what());
    return kExitInternal;
  } catch (...) {
    diag("internal error");
    return kExitInternal;
  }
}
