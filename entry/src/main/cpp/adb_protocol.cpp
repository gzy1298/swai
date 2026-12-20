/*
 * Pure C++ classic ADB TCP/IP wire framing, RSAPublicKey (524-byte) serializer,
 * and `sync:` sub-protocol helpers.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#include "adb_protocol.h"

#include <utility>

namespace swshell {
namespace adb {

namespace {

inline void AppendLe32(std::vector<uint8_t> &out, uint32_t v)
{
    out.push_back(static_cast<uint8_t>(v & 0xffU));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xffU));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xffU));
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xffU));
}

inline uint32_t ReadLe32(const uint8_t *p)
{
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

// Computes (-n0)^(-1) mod 2^32 using Newton-Raphson iteration (for odd n0).
uint32_t ComputeN0Inv(uint32_t n0)
{
    uint32_t inv = 1U;
    for (int i = 0; i < 5; ++i) {
        inv = inv * (2U - n0 * inv);
    }
    return 0U - inv;
}

// Fixed-width 2048-bit (64 little-endian 32-bit words) modular helpers to compute rr = (2^2048)^2 mod n.
using Big2048 = uint32_t[kAdbRsaNumWords];

int CmpBig(const Big2048 a, const Big2048 b)
{
    for (int i = static_cast<int>(kAdbRsaNumWords) - 1; i >= 0; --i) {
        if (a[i] != b[i]) {
            return a[i] < b[i] ? -1 : 1;
        }
    }
    return 0;
}

void SubBig(Big2048 a, const Big2048 b)
{
    uint64_t borrow = 0;
    for (size_t i = 0; i < kAdbRsaNumWords; ++i) {
        uint64_t diff = static_cast<uint64_t>(a[i]) - static_cast<uint64_t>(b[i]) - borrow;
        a[i] = static_cast<uint32_t>(diff & 0xffffffffULL);
        borrow = (diff >> 63) & 1ULL;
    }
}

void DoubleModBig(Big2048 a, const Big2048 n)
{
    uint32_t carry = 0;
    for (size_t i = 0; i < kAdbRsaNumWords; ++i) {
        uint32_t nextCarry = a[i] >> 31;
        a[i] = (a[i] << 1) | carry;
        carry = nextCarry;
    }
    if (carry != 0 || CmpBig(a, n) >= 0) {
        SubBig(a, n);
    }
}

// Computes R^2 mod n where R = 2^2048 by repeated doubling from 1 mod n (4096 steps).
void ComputeRR(Big2048 rr, const Big2048 n)
{
    for (size_t i = 0; i < kAdbRsaNumWords; ++i) {
        rr[i] = 0U;
    }
    rr[0] = 1U;
    for (int bit = 0; bit < 4096; ++bit) {
        DoubleModBig(rr, n);
    }
}

}  // namespace

uint32_t ComputePayloadChecksum(const uint8_t *data, size_t len)
{
    uint32_t sum = 0;
    if (data == nullptr || len == 0) {
        return 0;
    }
    for (size_t i = 0; i < len; ++i) {
        sum += data[i];
    }
    return sum;
}

uint32_t ComputePayloadChecksum(const std::vector<uint8_t> &payload)
{
    return ComputePayloadChecksum(payload.data(), payload.size());
}

std::vector<uint8_t> EncodeHeader(const AdbMessageHeader &header)
{
    std::vector<uint8_t> out;
    out.reserve(kAdbHeaderBytes);
    AppendLe32(out, header.command);
    AppendLe32(out, header.arg0);
    AppendLe32(out, header.arg1);
    AppendLe32(out, header.dataLength);
    AppendLe32(out, header.dataCrc32);
    AppendLe32(out, header.magic);
    return out;
}

bool DecodeHeader(const uint8_t *data, size_t len, AdbMessageHeader &outHeader)
{
    if (data == nullptr || len < kAdbHeaderBytes) {
        return false;
    }
    AdbMessageHeader h;
    h.command = ReadLe32(data + 0);
    h.arg0 = ReadLe32(data + 4);
    h.arg1 = ReadLe32(data + 8);
    h.dataLength = ReadLe32(data + 12);
    h.dataCrc32 = ReadLe32(data + 16);
    h.magic = ReadLe32(data + 20);
    if (h.magic != (h.command ^ 0xffffffffU)) {
        return false;
    }
    outHeader = h;
    return true;
}

std::vector<uint8_t> EncodeMessage(uint32_t command,
                                   uint32_t arg0,
                                   uint32_t arg1,
                                   const uint8_t *payload,
                                   size_t payloadLen)
{
    AdbMessageHeader h;
    h.command = command;
    h.arg0 = arg0;
    h.arg1 = arg1;
    h.dataLength = static_cast<uint32_t>(payloadLen);
    h.dataCrc32 = ComputePayloadChecksum(payload, payloadLen);
    h.magic = command ^ 0xffffffffU;

    std::vector<uint8_t> frame = EncodeHeader(h);
    if (payload != nullptr && payloadLen > 0) {
        frame.insert(frame.end(), payload, payload + payloadLen);
    }
    return frame;
}

std::vector<uint8_t> EncodeMessage(uint32_t command,
                                   uint32_t arg0,
                                   uint32_t arg1,
                                   const std::vector<uint8_t> &payload)
{
    return EncodeMessage(command, arg0, arg1, payload.data(), payload.size());
}

std::vector<uint8_t> EncodeMessage(uint32_t command,
                                   uint32_t arg0,
                                   uint32_t arg1,
                                   const std::string &payloadText)
{
    return EncodeMessage(command, arg0, arg1,
                         reinterpret_cast<const uint8_t *>(payloadText.data()),
                         payloadText.size());
}

bool TryPopMessage(std::vector<uint8_t> &rxBuf,
                   AdbMessage &outMsg,
                   bool &outProtocolError,
                   uint32_t maxPayloadBytes,
                   bool verifyChecksum)
{
    outProtocolError = false;
    if (rxBuf.size() < kAdbHeaderBytes) {
        return false;
    }
    AdbMessageHeader h;
    if (!DecodeHeader(rxBuf.data(), rxBuf.size(), h)) {
        outProtocolError = true;
        return false;
    }
    if (h.dataLength > maxPayloadBytes) {
        outProtocolError = true;
        return false;
    }
    const size_t totalLen = kAdbHeaderBytes + static_cast<size_t>(h.dataLength);
    if (rxBuf.size() < totalLen) {
        return false;
    }
    std::vector<uint8_t> payload;
    if (h.dataLength > 0) {
        payload.assign(rxBuf.begin() + static_cast<std::ptrdiff_t>(kAdbHeaderBytes),
                       rxBuf.begin() + static_cast<std::ptrdiff_t>(totalLen));
        if (verifyChecksum && ComputePayloadChecksum(payload) != h.dataCrc32) {
            outProtocolError = true;
            return false;
        }
    }
    rxBuf.erase(rxBuf.begin(), rxBuf.begin() + static_cast<std::ptrdiff_t>(totalLen));
    outMsg.header = h;
    outMsg.payload = std::move(payload);
    return true;
}

std::string BuildCnxnBanner(const std::string &identity)
{
    if (identity.empty()) {
        return "host::features=shell_v2,cmd,stat_v2";
    }
    return identity;
}

bool BuildAndroidRsaPublicKeyStruct(const std::vector<uint8_t> &modulusBigEndian,
                                    uint32_t exponent,
                                    std::vector<uint8_t> &outStruct524)
{
    // Strip leading zero padding bytes (e.g. ASN.1 positive sign byte).
    size_t start = 0;
    while (start < modulusBigEndian.size() && modulusBigEndian[start] == 0x00) {
        ++start;
    }
    const size_t modLen = modulusBigEndian.size() - start;
    if (modLen != kAdbRsaNumWords * 4) {
        return false;
    }

    Big2048 n;
    for (size_t i = 0; i < kAdbRsaNumWords; ++i) {
        const size_t offset = start + modLen - (i + 1) * 4;
        n[i] = (static_cast<uint32_t>(modulusBigEndian[offset + 0]) << 24) |
               (static_cast<uint32_t>(modulusBigEndian[offset + 1]) << 16) |
               (static_cast<uint32_t>(modulusBigEndian[offset + 2]) << 8) |
               static_cast<uint32_t>(modulusBigEndian[offset + 3]);
    }
    if ((n[0] & 1U) == 0U) {
        return false;  // RSA modulus must be odd.
    }

    const uint32_t n0inv = ComputeN0Inv(n[0]);
    Big2048 rr;
    ComputeRR(rr, n);

    outStruct524.clear();
    outStruct524.reserve(kAdbRsaPubKeyBytes);
    AppendLe32(outStruct524, static_cast<uint32_t>(kAdbRsaNumWords));
    AppendLe32(outStruct524, n0inv);
    for (size_t i = 0; i < kAdbRsaNumWords; ++i) {
        AppendLe32(outStruct524, n[i]);
    }
    for (size_t i = 0; i < kAdbRsaNumWords; ++i) {
        AppendLe32(outStruct524, rr[i]);
    }
    AppendLe32(outStruct524, exponent);
    return outStruct524.size() == kAdbRsaPubKeyBytes;
}

std::string Base64Encode(const uint8_t *data, size_t len)
{
    static const char kTable[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    if (data == nullptr || len == 0) {
        return "";
    }
    std::string out;
    out.reserve(((len + 2) / 3) * 4);
    for (size_t i = 0; i < len; i += 3) {
        const uint32_t b0 = data[i];
        const bool has1 = (i + 1) < len;
        const bool has2 = (i + 2) < len;
        const uint32_t b1 = has1 ? data[i + 1] : 0U;
        const uint32_t b2 = has2 ? data[i + 2] : 0U;
        const uint32_t triple = (b0 << 16) | (b1 << 8) | b2;
        out.push_back(kTable[(triple >> 18) & 0x3fU]);
        out.push_back(kTable[(triple >> 12) & 0x3fU]);
        out.push_back(has1 ? kTable[(triple >> 6) & 0x3fU] : '=');
        out.push_back(has2 ? kTable[triple & 0x3fU] : '=');
    }
    return out;
}

std::string Base64Encode(const std::vector<uint8_t> &data)
{
    return Base64Encode(data.data(), data.size());
}

bool BuildAuthPublicKeyPayload(const std::vector<uint8_t> &modulusBigEndian,
                               uint32_t exponent,
                               const std::string &userAtHost,
                               std::string &outPayloadWithNull)
{
    std::vector<uint8_t> pubStruct;
    if (!BuildAndroidRsaPublicKeyStruct(modulusBigEndian, exponent, pubStruct)) {
        return false;
    }
    outPayloadWithNull = Base64Encode(pubStruct);
    outPayloadWithNull.push_back(' ');
    outPayloadWithNull += userAtHost.empty() ? "swai@harmony" : userAtHost;
    outPayloadWithNull.push_back('\0');
    return true;
}

std::vector<uint8_t> EncodeSyncHeader(uint32_t id, uint32_t arg)
{
    std::vector<uint8_t> out;
    out.reserve(kAdbSyncHeaderBytes);
    AppendLe32(out, id);
    AppendLe32(out, arg);
    return out;
}

bool DecodeSyncHeader(const uint8_t *data, size_t len, SyncHeader &outHeader)
{
    if (data == nullptr || len < kAdbSyncHeaderBytes) {
        return false;
    }
    outHeader.id = ReadLe32(data);
    outHeader.arg = ReadLe32(data + 4);
    return true;
}

std::vector<uint8_t> EncodeSyncRequest(uint32_t id, const std::string &spec)
{
    std::vector<uint8_t> out = EncodeSyncHeader(id, static_cast<uint32_t>(spec.size()));
    out.insert(out.end(), spec.begin(), spec.end());
    return out;
}

std::vector<uint8_t> EncodeSyncData(const uint8_t *data, size_t len)
{
    std::vector<uint8_t> out = EncodeSyncHeader(SYNC_DATA, static_cast<uint32_t>(len));
    if (data != nullptr && len > 0) {
        out.insert(out.end(), data, data + len);
    }
    return out;
}

std::vector<uint8_t> EncodeSyncDone(uint32_t mtimeSeconds)
{
    return EncodeSyncHeader(SYNC_DONE, mtimeSeconds);
}

}  // namespace adb
}  // namespace swshell
