/*
 * Host-executable unit tests for pure C++ classic ADB TCP/IP protocol helpers.
 */
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "adb_protocol.h"

namespace {

int gFailures = 0;

void Check(bool condition, const char *what)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", what);
        ++gFailures;
    }
}

uint32_t ReadLe32(const uint8_t *p)
{
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

// Reference Montgomery reduction MontMul(a, 1, n) = a * R^(-1) mod n (R = 2^2048)
// matching Android libcrypto_utils / mincrypt verification logic.
void MontReduceOne(const uint32_t a[64], const uint32_t n[64], uint32_t n0inv, uint32_t out[64])
{
    uint32_t t[65] = {0};
    for (size_t i = 0; i < 64; ++i) {
        t[i] = a[i];
    }
    for (size_t i = 0; i < 64; ++i) {
        uint32_t m = t[0] * n0inv;
        uint64_t carry = (static_cast<uint64_t>(t[0]) + static_cast<uint64_t>(m) * static_cast<uint64_t>(n[0])) >> 32;
        for (size_t j = 1; j < 64; ++j) {
            uint64_t acc = static_cast<uint64_t>(t[j]) +
                           static_cast<uint64_t>(m) * static_cast<uint64_t>(n[j]) + carry;
            t[j - 1] = static_cast<uint32_t>(acc & 0xffffffffULL);
            carry = acc >> 32;
        }
        uint64_t top = static_cast<uint64_t>(t[64]) + carry;
        t[63] = static_cast<uint32_t>(top & 0xffffffffULL);
        t[64] = static_cast<uint32_t>(top >> 32);
    }
    bool ge = (t[64] != 0);
    if (!ge) {
        for (int i = 63; i >= 0; --i) {
            if (t[i] != n[i]) {
                ge = t[i] > n[i];
                break;
            }
            if (i == 0) {
                ge = true;
            }
        }
    }
    if (ge) {
        uint64_t borrow = 0;
        for (size_t i = 0; i < 64; ++i) {
            uint64_t diff = static_cast<uint64_t>(t[i]) - static_cast<uint64_t>(n[i]) - borrow;
            out[i] = static_cast<uint32_t>(diff & 0xffffffffULL);
            borrow = (diff >> 63) & 1ULL;
        }
    } else {
        for (size_t i = 0; i < 64; ++i) {
            out[i] = t[i];
        }
    }
}

void TestHeaderAndStreamingFraming()
{
    const std::string banner = swshell::adb::BuildCnxnBanner();
    std::vector<uint8_t> frame1 = swshell::adb::EncodeMessage(
        swshell::adb::A_CNXN, swshell::adb::kAdbProtocolVersion,
        swshell::adb::kAdbMaxPayloadV2, banner);
    std::vector<uint8_t> frame2 = swshell::adb::EncodeMessage(
        swshell::adb::A_OPEN, 7U, 0U, std::string("shell:id\0", 9));

    Check(frame1.size() == swshell::adb::kAdbHeaderBytes + banner.size(), "frame1 total size");

    swshell::adb::AdbMessageHeader h;
    Check(swshell::adb::DecodeHeader(frame1.data(), frame1.size(), h), "DecodeHeader valid");
    Check(h.command == swshell::adb::A_CNXN, "command is A_CNXN");
    Check(h.magic == (swshell::adb::A_CNXN ^ 0xffffffffU), "magic matches ~command");
    Check(h.dataLength == banner.size(), "dataLength matches banner");

    // Half-packet + coalesced-packet test
    std::vector<uint8_t> rx;
    rx.insert(rx.end(), frame1.begin(), frame1.begin() + 10);
    swshell::adb::AdbMessage msg;
    bool protoErr = false;
    Check(!swshell::adb::TryPopMessage(rx, msg, protoErr) && !protoErr, "partial header waits cleanly");

    rx.insert(rx.end(), frame1.begin() + 10, frame1.end());
    rx.insert(rx.end(), frame2.begin(), frame2.end());

    Check(swshell::adb::TryPopMessage(rx, msg, protoErr) && !protoErr, "pop frame1");
    Check(msg.header.command == swshell::adb::A_CNXN, "popped frame1 command");
    Check(std::string(msg.payload.begin(), msg.payload.end()) == banner, "popped frame1 payload");

    Check(swshell::adb::TryPopMessage(rx, msg, protoErr) && !protoErr, "pop frame2");
    Check(msg.header.command == swshell::adb::A_OPEN && msg.header.arg0 == 7U, "popped frame2 header");
    Check(rx.empty(), "rx buffer drained");

    // Corrupted checksum rejected when verifyChecksum=true (legacy ADB 0x01000000)
    std::vector<uint8_t> bad = frame1;
    bad.back() ^= 0xffU;
    Check(!swshell::adb::TryPopMessage(bad, msg, protoErr, swshell::adb::kAdbMaxPayloadV2, true) && protoErr,
          "corrupted payload rejected when verifyChecksum=true");

    // Zeroed checksum accepted when verifyChecksum=false (modern ADB 0x01000001 A_VERSION_SKIP_CHECKSUM)
    std::vector<uint8_t> v2ZeroCrc = frame1;
    v2ZeroCrc[16] = 0;
    v2ZeroCrc[17] = 0;
    v2ZeroCrc[18] = 0;
    v2ZeroCrc[19] = 0;
    Check(swshell::adb::TryPopMessage(v2ZeroCrc, msg, protoErr, swshell::adb::kAdbMaxPayloadV2, false) && !protoErr,
          "zero checksum accepted when verifyChecksum=false");
}

void TestRsaPublicKey524Struct()
{
    // Synthetic odd 2048-bit modulus (256 bytes, MSB >= 0x80) with leading 0x00 ASN.1 sign byte
    std::vector<uint8_t> mod(257, 0x11U);
    mod[0] = 0x00U;
    mod[1] = 0xc3U;     // MSB >= 0x80 so R mod n == 2^2048 - n
    mod[256] = 0x03U;   // n0 = 0x11111103 (odd)

    std::vector<uint8_t> pub524;
    Check(swshell::adb::BuildAndroidRsaPublicKeyStruct(mod, 65537U, pub524), "BuildAndroidRsaPublicKeyStruct ok");
    Check(pub524.size() == swshell::adb::kAdbRsaPubKeyBytes, "RSAPublicKey is strictly 524 bytes");
    Check(ReadLe32(pub524.data() + 0) == 64U, "len == 64");
    Check(ReadLe32(pub524.data() + 8) == 0x11111103U, "n[0] little-endian word");
    Check(ReadLe32(pub524.data() + 520) == 65537U, "exponent == 65537");

    // Verify n0 * n0inv === -1 (mod 2^32)
    const uint32_t n0 = ReadLe32(pub524.data() + 8);
    const uint32_t n0inv = ReadLe32(pub524.data() + 4);
    Check(static_cast<uint32_t>(n0 * n0inv) == 0xffffffffU, "n0 * n0inv == -1 mod 2^32");

    // Verify rr == R^2 mod n by checking MontReduceOne(rr, n, n0inv) == R mod n == 2^2048 - n
    uint32_t nWords[64];
    uint32_t rrWords[64];
    for (size_t i = 0; i < 64; ++i) {
        nWords[i] = ReadLe32(pub524.data() + 8 + i * 4);
        rrWords[i] = ReadLe32(pub524.data() + 264 + i * 4);
    }
    uint32_t rModN[64];
    MontReduceOne(rrWords, nWords, n0inv, rModN);

    // Since 2^2047 < n < 2^2048, (R mod n) + n must equal 2^2048 exactly (all 64 words zero with carry out = 1).
    uint64_t carry = 0;
    bool sumIsR = true;
    for (size_t i = 0; i < 64; ++i) {
        uint64_t s = static_cast<uint64_t>(rModN[i]) + static_cast<uint64_t>(nWords[i]) + carry;
        if ((s & 0xffffffffULL) != 0ULL) {
            sumIsR = false;
        }
        carry = s >> 32;
    }
    Check(sumIsR && carry == 1ULL, "rr verified via Montgomery reduction: MontMul(rr, 1) == R mod n");

    // Even modulus must fail
    std::vector<uint8_t> evenMod = mod;
    evenMod[256] = 0x02U;
    Check(!swshell::adb::BuildAndroidRsaPublicKeyStruct(evenMod, 65537U, pub524), "even modulus rejected");

    // Base64 payload ends with null terminator
    std::string authPayload;
    Check(swshell::adb::BuildAuthPublicKeyPayload(mod, 65537U, "swai@harmony", authPayload), "auth payload ok");
    Check(!authPayload.empty() && authPayload.back() == '\0', "auth payload is null-terminated");
    Check(authPayload.find(" swai@harmony") != std::string::npos, "auth payload contains user@host");
}

void TestSyncFraming()
{
    const char *spec = "/data/local/tmp/a.txt,0644";
    auto req = swshell::adb::EncodeSyncRequest(swshell::adb::SYNC_SEND, spec);
    swshell::adb::SyncHeader sh;
    Check(swshell::adb::DecodeSyncHeader(req.data(), req.size(), sh), "DecodeSyncHeader ok");
    Check(sh.id == swshell::adb::SYNC_SEND, "sync id == SEND");
    Check(sh.arg == std::strlen(spec), "sync spec length matches");

    const uint8_t payload[] = { 'o', 'k', '!' };
    auto dataFrame = swshell::adb::EncodeSyncData(payload, sizeof(payload));
    Check(dataFrame.size() == 8 + 3, "sync DATA frame size");
    Check(swshell::adb::DecodeSyncHeader(dataFrame.data(), dataFrame.size(), sh) &&
          sh.id == swshell::adb::SYNC_DATA && sh.arg == 3U, "sync DATA header");

    auto doneFrame = swshell::adb::EncodeSyncDone(1700000000U);
    Check(swshell::adb::DecodeSyncHeader(doneFrame.data(), doneFrame.size(), sh) &&
          sh.id == swshell::adb::SYNC_DONE && sh.arg == 1700000000U, "sync DONE header");
}

}  // namespace

int main()
{
    TestHeaderAndStreamingFraming();
    TestRsaPublicKey524Struct();
    TestSyncFraming();
    if (gFailures == 0) {
        printf("PASS: adb_protocol_test\n");
        return 0;
    }
    fprintf(stderr, "FAILED: %d check(s)\n", gFailures);
    return 1;
}
