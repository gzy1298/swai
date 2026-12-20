/*
 * Pure C++ classic ADB TCP/IP wire framing, RSAPublicKey (524-byte) serializer,
 * and `sync:` sub-protocol helpers.
 * Intentionally free of HarmonyOS/OpenSSL-only headers so it can be unit-tested on the host.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef SW_SHELL_ADB_PROTOCOL_H
#define SW_SHELL_ADB_PROTOCOL_H

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace swshell {
namespace adb {

constexpr uint32_t kAdbProtocolVersionMin = 0x01000000U;
constexpr uint32_t kAdbProtocolVersionSkipChecksum = 0x01000001U;
constexpr uint32_t kAdbProtocolVersion = kAdbProtocolVersionSkipChecksum;
constexpr uint32_t kAdbMaxPayloadV1 = 4096U;
constexpr uint32_t kAdbMaxPayloadV2 = 256U * 1024U;  // 256 KiB
constexpr size_t kAdbHeaderBytes = 24;
constexpr size_t kAdbRsaNumWords = 64;                // 2048-bit modulus = 64 * uint32_t
constexpr size_t kAdbRsaPubKeyBytes = 524;            // 4 + 4 + 256 + 256 + 4
constexpr size_t kAdbSyncHeaderBytes = 8;
constexpr size_t kAdbSyncDataMaxBytes = 64U * 1024U;

constexpr uint32_t MakeFourCC(char a, char b, char c, char d)
{
    return static_cast<uint32_t>(static_cast<uint8_t>(a)) |
           (static_cast<uint32_t>(static_cast<uint8_t>(b)) << 8) |
           (static_cast<uint32_t>(static_cast<uint8_t>(c)) << 16) |
           (static_cast<uint32_t>(static_cast<uint8_t>(d)) << 24);
}

enum AdbCommand : uint32_t {
    A_SYNC = MakeFourCC('S', 'Y', 'N', 'C'),
    A_CNXN = MakeFourCC('C', 'N', 'X', 'N'),
    A_AUTH = MakeFourCC('A', 'U', 'T', 'H'),
    A_OPEN = MakeFourCC('O', 'P', 'E', 'N'),
    A_OKAY = MakeFourCC('O', 'K', 'A', 'Y'),
    A_CLSE = MakeFourCC('C', 'L', 'S', 'E'),
    A_WRTE = MakeFourCC('W', 'R', 'T', 'E'),
    A_STLS = MakeFourCC('S', 'T', 'L', 'S'),
};

enum AdbAuthType : uint32_t {
    ADB_AUTH_TOKEN = 1,
    ADB_AUTH_SIGNATURE = 2,
    ADB_AUTH_RSAPUBLICKEY = 3,
};

enum SyncId : uint32_t {
    SYNC_STAT = MakeFourCC('S', 'T', 'A', 'T'),
    SYNC_LIST = MakeFourCC('L', 'I', 'S', 'T'),
    SYNC_SEND = MakeFourCC('S', 'E', 'N', 'D'),
    SYNC_RECV = MakeFourCC('R', 'E', 'C', 'V'),
    SYNC_DENT = MakeFourCC('D', 'E', 'N', 'T'),
    SYNC_DONE = MakeFourCC('D', 'O', 'N', 'E'),
    SYNC_DATA = MakeFourCC('D', 'A', 'T', 'A'),
    SYNC_OKAY = MakeFourCC('O', 'K', 'A', 'Y'),
    SYNC_FAIL = MakeFourCC('F', 'A', 'I', 'L'),
    SYNC_QUIT = MakeFourCC('Q', 'U', 'I', 'T'),
};

struct AdbMessageHeader {
    uint32_t command = 0;
    uint32_t arg0 = 0;
    uint32_t arg1 = 0;
    uint32_t dataLength = 0;
    uint32_t dataCrc32 = 0;
    uint32_t magic = 0;
};

struct AdbMessage {
    AdbMessageHeader header;
    std::vector<uint8_t> payload;
};

struct SyncHeader {
    uint32_t id = 0;
    uint32_t arg = 0;  // data length, mode, or mtime depending on id
};

/** Computes ADB's legacy payload checksum (sum of all bytes modulo 2^32). */
uint32_t ComputePayloadChecksum(const uint8_t *data, size_t len);
uint32_t ComputePayloadChecksum(const std::vector<uint8_t> &payload);

/** Encodes a 24-byte ADB message header in little-endian order. */
std::vector<uint8_t> EncodeHeader(const AdbMessageHeader &header);

/** Decodes and validates a 24-byte ADB message header (verifies magic == command ^ 0xffffffff). */
bool DecodeHeader(const uint8_t *data, size_t len, AdbMessageHeader &outHeader);

/** Encodes a full ADB frame (24-byte header + optional payload). Always populates legacy checksum for v1/v2 compatibility. */
std::vector<uint8_t> EncodeMessage(uint32_t command,
                                   uint32_t arg0,
                                   uint32_t arg1,
                                   const uint8_t *payload,
                                   size_t payloadLen);
std::vector<uint8_t> EncodeMessage(uint32_t command,
                                   uint32_t arg0,
                                   uint32_t arg1,
                                   const std::vector<uint8_t> &payload);
std::vector<uint8_t> EncodeMessage(uint32_t command,
                                   uint32_t arg0,
                                   uint32_t arg1,
                                   const std::string &payloadText);

/**
 * Attempts to consume one complete ADB message from a streaming receive buffer.
 * Returns true if a full message was popped from `rxBuf`, false if more bytes are needed.
 * Sets `outProtocolError = true` if header magic, max payload length, or checksum validation fails.
 * Set `verifyChecksum = false` once peer negotiates protocol version >= 0x01000001 (A_VERSION_SKIP_CHECKSUM).
 */
bool TryPopMessage(std::vector<uint8_t> &rxBuf,
                   AdbMessage &outMsg,
                   bool &outProtocolError,
                   uint32_t maxPayloadBytes = kAdbMaxPayloadV2,
                   bool verifyChecksum = true);

/** Builds the standard A_CNXN host banner payload ("host::features=..."). */
std::string BuildCnxnBanner(const std::string &identity = "host::features=shell_v2,cmd,stat_v2");

/**
 * Converts a big-endian RSA-2048 modulus `n` (256 bytes, optional leading 0x00 stripped)
 * and exponent `e` (typically 65537) into Android adbd's 524-byte little-endian RSAPublicKey struct:
 *   uint32_t len (64), uint32_t n0inv, uint32_t n[64], uint32_t rr[64], uint32_t exponent
 */
bool BuildAndroidRsaPublicKeyStruct(const std::vector<uint8_t> &modulusBigEndian,
                                    uint32_t exponent,
                                    std::vector<uint8_t> &outStruct524);

/** Standard Base64 encoder (no line wraps) for ADB_AUTH_RSAPUBLICKEY payloads. */
std::string Base64Encode(const uint8_t *data, size_t len);
std::string Base64Encode(const std::vector<uint8_t> &data);

/** Builds the null-terminated ADB_AUTH_RSAPUBLICKEY payload: "<base64(struct524)> <userAtHost>\0". */
bool BuildAuthPublicKeyPayload(const std::vector<uint8_t> &modulusBigEndian,
                               uint32_t exponent,
                               const std::string &userAtHost,
                               std::string &outPayloadWithNull);

/** Encodes an 8-byte `sync:` frame header (4-byte id + 4-byte little-endian arg). */
std::vector<uint8_t> EncodeSyncHeader(uint32_t id, uint32_t arg);

/** Decodes an 8-byte `sync:` frame header. */
bool DecodeSyncHeader(const uint8_t *data, size_t len, SyncHeader &outHeader);

/** Encodes a `sync:` request with a UTF-8 path/spec (e.g. SEND "/sdcard/a.apk,0644" or RECV "/sdcard/a"). */
std::vector<uint8_t> EncodeSyncRequest(uint32_t id, const std::string &spec);

/** Encodes a `sync:` DATA chunk frame (`DATA` + len + bytes). */
std::vector<uint8_t> EncodeSyncData(const uint8_t *data, size_t len);

/** Encodes a `sync:` DONE frame (`DONE` + mtime). */
std::vector<uint8_t> EncodeSyncDone(uint32_t mtimeSeconds);

}  // namespace adb
}  // namespace swshell

#endif /* SW_SHELL_ADB_PROTOCOL_H */
