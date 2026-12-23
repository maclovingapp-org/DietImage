// Part of Diet Image. Original implementation.

#include "png_chunks.h"

#include <cstring>

#include <zlib.h>

#include "common.h"

namespace imin {

namespace {

const uint8_t kSignature[8] = {137, 80, 78, 71, 13, 10, 26, 10};

uint32_t readU32(const uint8_t* p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

void putU32(std::vector<uint8_t>& out, uint32_t v) {
  out.push_back((uint8_t)(v >> 24));
  out.push_back((uint8_t)(v >> 16));
  out.push_back((uint8_t)(v >> 8));
  out.push_back((uint8_t)v);
}

bool isLetter(uint8_t c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'); }

[[noreturn]] void fail(const std::string& msg) { throw EngineError(kExitUnsupported, msg); }

bool validColorDepth(uint8_t ct, uint8_t bd) {
  switch (ct) {
    case 0: return bd == 1 || bd == 2 || bd == 4 || bd == 8 || bd == 16;
    case 2: case 4: case 6: return bd == 8 || bd == 16;
    case 3: return bd == 1 || bd == 2 || bd == 4 || bd == 8;
    default: return false;
  }
}

const std::set<std::string>& beforePLTETypes() {
  static const std::set<std::string> s = {"cHRM", "gAMA", "iCCP", "sBIT", "sRGB", "cICP", "mDCv", "cLLi"};
  return s;
}

const std::set<std::string>& beforeIDATTypes() {
  static const std::set<std::string> s = {"bKGD", "hIST", "pHYs", "sPLT", "eXIf", "oFFs", "pCAL", "sCAL", "sTER"};
  return s;
}

// Chunks that may appear at most once; later duplicates are dropped.
const std::set<std::string>& singleTypes() {
  static const std::set<std::string> s = {"cHRM", "gAMA", "iCCP", "sBIT", "sRGB", "cICP", "mDCv", "cLLi",
                                          "bKGD", "pHYs", "eXIf", "tIME", "oFFs", "pCAL", "sCAL", "sTER"};
  return s;
}

// Chunks that are never copied: they describe data we regenerate or would
// become invalid after re-encoding.
const std::set<std::string>& alwaysDropTypes() {
  static const std::set<std::string> s = {"hIST", "dSIG", "acTL", "fcTL", "fdAT"};
  return s;
}

void addUnique(std::vector<std::string>& list, const std::string& t) {
  for (const auto& x : list)
    if (x == t) return;
  list.push_back(t);
}

void writeChunk(std::vector<uint8_t>& out, const char* type, const uint8_t* data, size_t len) {
  putU32(out, (uint32_t)len);
  size_t crcStart = out.size();
  out.insert(out.end(), type, type + 4);
  if (len) out.insert(out.end(), data, data + len);
  uLong crc = crc32(0L, Z_NULL, 0);
  // crc32 takes a uInt length; chunks are < 2^31 so feed in pieces to be safe.
  const uint8_t* p = out.data() + crcStart;
  size_t remaining = len + 4;
  while (remaining > 0) {
    uInt piece = remaining > 0x40000000u ? 0x40000000u : (uInt)remaining;
    crc = crc32(crc, p, piece);
    p += piece;
    remaining -= piece;
  }
  putU32(out, (uint32_t)crc);
}

void writeChunk(std::vector<uint8_t>& out, const std::string& type, const std::vector<uint8_t>& data) {
  writeChunk(out, type.c_str(), data.data(), data.size());
}

}  // namespace

bool isTextChunk(const std::string& type) {
  return type == "tEXt" || type == "zTXt" || type == "iTXt";
}

std::string textKeyword(const std::vector<uint8_t>& data) {
  std::string k;
  for (size_t i = 0; i < data.size() && i < 80; ++i) {
    if (data[i] == 0) break;
    k.push_back((char)data[i]);
  }
  return k;
}

ChunkPolicy ChunkPolicy::defaults() {
  ChunkPolicy p;
  p.keep = {"iCCP", "sRGB", "gAMA", "cHRM", "cICP", "mDCv", "cLLi", "sBIT", "pHYs"};
  return p;
}

ParsedPNG parsePNG(const uint8_t* data, size_t size) {
  if (size < 8 || memcmp(data, kSignature, 8) != 0) fail("not a PNG file (bad signature)");
  ParsedPNG png;
  size_t pos = 8;
  bool sawIHDR = false, sawIDAT = false, sawIEND = false;
  bool idatEnded = false;
  while (pos < size) {
    if (size - pos < 12) fail("truncated PNG (incomplete chunk header)");
    uint32_t len = readU32(data + pos);
    if (len > 0x7FFFFFFFu) fail("corrupt PNG (invalid chunk length)");
    if ((size_t)len > size - pos - 12) fail("truncated PNG (chunk extends past end of file)");
    const uint8_t* typeBytes = data + pos + 4;
    for (int i = 0; i < 4; ++i)
      if (!isLetter(typeBytes[i])) fail("corrupt PNG (invalid chunk type)");
    std::string type((const char*)typeBytes, 4);
    const uint8_t* payload = data + pos + 8;
    uint32_t storedCrc = readU32(payload + len);
    uLong crc = crc32(0L, Z_NULL, 0);
    crc = crc32(crc, typeBytes, (uInt)(len + 4));
    pos += 12 + (size_t)len;
    if ((uint32_t)crc != storedCrc) {
      bool ancillaryChunk = (typeBytes[0] & 0x20) != 0;
      if (!ancillaryChunk || !sawIHDR || type == "tRNS")
        fail("corrupt PNG (CRC mismatch in " + type + " chunk)");
      png.corrupt.push_back(type);
      continue;
    }

    if (!sawIHDR) {
      if (type != "IHDR" || len != 13) fail("corrupt PNG (first chunk is not IHDR)");
      sawIHDR = true;
      png.width = readU32(payload);
      png.height = readU32(payload + 4);
      png.bitDepth = payload[8];
      png.colorType = payload[9];
      png.interlace = payload[12];
      if (png.width == 0 || png.height == 0 || png.width > 0x7FFFFFFFu || png.height > 0x7FFFFFFFu)
        fail("corrupt PNG (invalid dimensions)");
      if (!validColorDepth(png.colorType, png.bitDepth)) fail("corrupt PNG (invalid color type / bit depth)");
      if (payload[10] != 0 || payload[11] != 0 || png.interlace > 1) fail("corrupt PNG (invalid IHDR)");
      continue;
    }
    if (type == "IHDR") fail("corrupt PNG (duplicate IHDR)");
    if (type == "IEND") {
      sawIEND = true;
      break;  // anything after IEND is ignored
    }
    if (type == "IDAT") {
      if (idatEnded) fail("corrupt PNG (non-consecutive IDAT chunks)");
      sawIDAT = true;
      continue;
    }
    if (sawIDAT) idatEnded = true;
    if (type == "PLTE") {
      if (sawIDAT) fail("corrupt PNG (PLTE after IDAT)");
      if (png.hasPLTE) fail("corrupt PNG (duplicate PLTE)");
      if (len == 0 || len % 3 != 0 || len > 768) fail("corrupt PNG (invalid PLTE)");
      png.hasPLTE = true;
      png.plte.assign(payload, payload + len);
      continue;
    }
    bool ancillary = (typeBytes[0] & 0x20) != 0;
    if (!ancillary) fail("unsupported PNG (unknown critical chunk " + type + ")");
    if (type == "acTL" || type == "fcTL" || type == "fdAT") png.animated = true;
    if (type == "tRNS") {
      png.trns.assign(payload, payload + len);
      continue;
    }
    Chunk c;
    c.type = type;
    c.data.assign(payload, payload + len);
    c.pos = sawIDAT ? kPosAfterIDAT : (png.hasPLTE ? kPosBeforeIDAT : kPosBeforePLTE);
    png.ancillary.push_back(std::move(c));
  }
  if (!sawIHDR) fail("truncated PNG (no IHDR)");
  if (!sawIDAT) fail("corrupt PNG (no IDAT)");
  if (!sawIEND) fail("truncated PNG (missing IEND)");
  if (png.colorType == 3 && !png.hasPLTE) fail("corrupt PNG (palette image without PLTE)");
  return png;
}

ChunkPlan planChunks(const ParsedPNG& png, const ChunkPolicy& policy) {
  ChunkPlan plan;
  for (const auto& t : png.corrupt) addUnique(plan.removed, t);
  std::set<std::string> seenSingle;
  for (const Chunk& c : png.ancillary) {
    bool keep = policy.keepAll || policy.keep.count(c.type) > 0;
    if (!keep && isTextChunk(c.type) && !policy.textKeywords.empty()) {
      std::string k = textKeyword(c.data);
      for (auto& ch : k) ch = (char)((ch >= 'A' && ch <= 'Z') ? ch + 32 : ch);
      for (const auto& want : policy.textKeywords) {
        if (want == k) {
          keep = true;
          break;
        }
      }
    }
    if (alwaysDropTypes().count(c.type)) keep = false;
    if (keep && singleTypes().count(c.type)) {
      if (seenSingle.count(c.type)) keep = false;
      else seenSingle.insert(c.type);
    }
    if (!keep) {
      addUnique(plan.removed, c.type);
      continue;
    }
    addUnique(plan.kept, c.type);
    if (c.type == "sBIT") {
      plan.keepSBIT = true;
      plan.sbitRaw = c.data;
      continue;
    }
    if (c.type == "bKGD") {
      plan.keepBKGD = true;
      plan.bkgdRaw = c.data;
      continue;
    }
    if (c.type == "iCCP") plan.keepICCP = true;

    if (beforePLTETypes().count(c.type)) {
      plan.groupA.push_back(c);
    } else if (beforeIDATTypes().count(c.type)) {
      plan.groupB.push_back(c);
    } else if (c.pos == kPosAfterIDAT) {
      plan.groupC.push_back(c);
    } else if (c.pos == kPosBeforePLTE && png.hasPLTE && !isTextChunk(c.type) && c.type != "tIME") {
      // Unknown chunk that the input placed before PLTE: keep it there.
      plan.groupA.push_back(c);
    } else {
      plan.groupB.push_back(c);
    }
  }
  return plan;
}

std::vector<uint8_t> assemblePNG(const OutputHeader& hdr, const ChunkPlan& plan,
                                 const std::vector<uint8_t>& zlibStream) {
  std::vector<uint8_t> out;
  size_t estimate = 8 + 25 + hdr.plte.size() + hdr.trns.size() + zlibStream.size() + 64;
  for (const auto* g : {&plan.groupA, &plan.groupB, &plan.groupC})
    for (const auto& c : *g) estimate += c.data.size() + 12;
  out.reserve(estimate);
  out.insert(out.end(), kSignature, kSignature + 8);

  uint8_t ihdr[13];
  ihdr[0] = (uint8_t)(hdr.width >> 24); ihdr[1] = (uint8_t)(hdr.width >> 16);
  ihdr[2] = (uint8_t)(hdr.width >> 8);  ihdr[3] = (uint8_t)hdr.width;
  ihdr[4] = (uint8_t)(hdr.height >> 24); ihdr[5] = (uint8_t)(hdr.height >> 16);
  ihdr[6] = (uint8_t)(hdr.height >> 8);  ihdr[7] = (uint8_t)hdr.height;
  ihdr[8] = hdr.bitDepth;
  ihdr[9] = hdr.colorType;
  ihdr[10] = 0;  // compression
  ihdr[11] = 0;  // filter method
  ihdr[12] = 0;  // no interlace
  writeChunk(out, "IHDR", ihdr, 13);

  for (const auto& c : plan.groupA) writeChunk(out, c.type, c.data);
  if (!hdr.sbit.empty()) writeChunk(out, "sBIT", hdr.sbit.data(), hdr.sbit.size());
  if (!hdr.plte.empty()) writeChunk(out, "PLTE", hdr.plte.data(), hdr.plte.size());
  if (!hdr.trns.empty()) writeChunk(out, "tRNS", hdr.trns.data(), hdr.trns.size());
  if (!hdr.bkgd.empty()) writeChunk(out, "bKGD", hdr.bkgd.data(), hdr.bkgd.size());
  for (const auto& c : plan.groupB) writeChunk(out, c.type, c.data);

  const size_t kMaxIDAT = (size_t)1 << 30;
  size_t off = 0;
  do {
    size_t n = zlibStream.size() - off;
    if (n > kMaxIDAT) n = kMaxIDAT;
    writeChunk(out, "IDAT", zlibStream.data() + off, n);
    off += n;
  } while (off < zlibStream.size());

  for (const auto& c : plan.groupC) writeChunk(out, c.type, c.data);
  writeChunk(out, "IEND", nullptr, 0);
  return out;
}

}  // namespace imin
