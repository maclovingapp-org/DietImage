// Part of Diet Image. Original implementation.
//
// PNG container handling: chunk parsing/validation, the ancillary chunk
// keep/strip policy, and final file assembly.

#ifndef DIETIMAGE_PNG_CHUNKS_H
#define DIETIMAGE_PNG_CHUNKS_H

#include <cstdint>
#include <set>
#include <string>
#include <vector>

namespace imin {

// Where a chunk appeared in the input stream.
enum ChunkPos { kPosBeforePLTE = 0, kPosBeforeIDAT = 1, kPosAfterIDAT = 2 };

struct Chunk {
  std::string type;            // 4 ASCII letters
  std::vector<uint8_t> data;   // payload
  ChunkPos pos = kPosBeforePLTE;
};

struct ParsedPNG {
  uint32_t width = 0, height = 0;
  uint8_t bitDepth = 0, colorType = 0, interlace = 0;
  bool hasPLTE = false;
  bool animated = false;                 // acTL/fcTL/fdAT present
  std::vector<uint8_t> plte;             // original PLTE payload (if any)
  std::vector<uint8_t> trns;             // original tRNS payload (if any)
  std::vector<Chunk> ancillary;          // every ancillary chunk except tRNS, in file order
  std::vector<std::string> corrupt;      // ancillary chunk types dropped for a bad CRC
};

// Validates the container (signature, chunk lengths, CRCs, IHDR, IDAT, IEND)
// and extracts the chunks. Throws EngineError(kExitUnsupported) on failure.
// Like common decoders, an ancillary chunk with a bad CRC is dropped instead
// of failing the file (a critical chunk with a bad CRC is an error).
ParsedPNG parsePNG(const uint8_t* data, size_t size);

// Keep/strip policy for ancillary chunks.
struct ChunkPolicy {
  bool keepAll = false;
  std::set<std::string> keep;              // exact (case-sensitive) chunk types
  std::vector<std::string> textKeywords;   // lower-cased keywords
  static ChunkPolicy defaults();
};

bool isTextChunk(const std::string& type);

// Extracts the (Latin-1) keyword of a tEXt/zTXt/iTXt payload.
std::string textKeyword(const std::vector<uint8_t>& data);

// Result of applying the policy.
struct ChunkPlan {
  std::vector<Chunk> groupA;   // before PLTE
  std::vector<Chunk> groupB;   // after PLTE, before IDAT
  std::vector<Chunk> groupC;   // after IDAT
  std::vector<std::string> kept;     // unique types, first-seen order
  std::vector<std::string> removed;  // unique types, first-seen order
  bool keepICCP = false;
  bool keepSBIT = false;             // sBIT is re-encoded for the output color type
  bool keepBKGD = false;             // bKGD is re-encoded for the output color type
  std::vector<uint8_t> sbitRaw;      // original sBIT payload
  std::vector<uint8_t> bkgdRaw;      // original bKGD payload
};

ChunkPlan planChunks(const ParsedPNG& png, const ChunkPolicy& policy);

// Output description used to assemble the final file.
struct OutputHeader {
  uint32_t width = 0, height = 0;
  uint8_t colorType = 0, bitDepth = 0;
  std::vector<uint8_t> plte;   // PLTE payload (palette type only)
  std::vector<uint8_t> trns;   // tRNS payload (empty if none)
  std::vector<uint8_t> sbit;   // re-encoded sBIT payload (empty = omit)
  std::vector<uint8_t> bkgd;   // re-encoded bKGD payload (empty = omit)
};

std::vector<uint8_t> assemblePNG(const OutputHeader& hdr, const ChunkPlan& plan,
                                 const std::vector<uint8_t>& zlibStream);

}  // namespace imin

#endif  // DIETIMAGE_PNG_CHUNKS_H
