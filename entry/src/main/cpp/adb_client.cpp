/*
 * Native classic ADB TCP/IP client implementation using POSIX TCP sockets
 * and statically linked OpenSSL 1.1.1w (libcrypto.a).
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#include "adb_client.h"
#include "adb_protocol.h"

#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/err.h>
#include <openssl/objects.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <fstream>
#include <memory>
#include <mutex>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <vector>

namespace swshell {

namespace {

constexpr const char *kAdbPrivateKeyFile = "adbkey";
constexpr const char *kAdbPublicKeyFile = "adbkey.pub";
constexpr const char *kAdbUserAtHost = "swai@harmony";
constexpr size_t kMaxOutputCaptureBytes = 2U * 1024U * 1024U;  // 2 MiB text cap
constexpr uint32_t kDefaultLocalStreamId = 1U;

struct RsaDeleter {
    void operator()(RSA *p) const { if (p != nullptr) RSA_free(p); }
};
struct BnDeleter {
    void operator()(BIGNUM *p) const { if (p != nullptr) BN_free(p); }
};
struct BioDeleter {
    void operator()(BIO *p) const { if (p != nullptr) BIO_free(p); }
};

using RsaPtr = std::unique_ptr<RSA, RsaDeleter>;
using BnPtr = std::unique_ptr<BIGNUM, BnDeleter>;
using BioPtr = std::unique_ptr<BIO, BioDeleter>;

std::mutex gAdbKeyMutex;

std::string LastOpenSslError(const char *what)
{
    unsigned long code = ERR_get_error();
    if (code == 0) {
        return std::string(what) + " failed";
    }
    char buf[256] = {0};
    ERR_error_string_n(code, buf, sizeof(buf));
    return std::string(what) + " failed: " + buf;
}

bool ReadFileToString(const std::string &path, std::string &out)
{
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        return false;
    }
    out.assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
    return true;
}

bool WriteFileAtomic(const std::string &path, const void *data, size_t len, mode_t mode, std::string &outError)
{
    std::string tmpPath = path + ".tmp";
    int fd = open(tmpPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0) {
        outError = "Failed to open temp file " + tmpPath + ": " + std::strerror(errno);
        return false;
    }
    const uint8_t *bytes = static_cast<const uint8_t *>(data);
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, bytes + written, len - written);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            outError = "Failed to write temp file " + tmpPath + ": " + std::strerror(errno);
            close(fd);
            unlink(tmpPath.c_str());
            return false;
        }
        written += static_cast<size_t>(n);
    }
    if (close(fd) != 0) {
        outError = "Failed to close temp file " + tmpPath + ": " + std::strerror(errno);
        unlink(tmpPath.c_str());
        return false;
    }
    chmod(tmpPath.c_str(), mode);
    if (rename(tmpPath.c_str(), path.c_str()) != 0) {
        outError = "Failed to rename " + tmpPath + " to " + path + ": " + std::strerror(errno);
        unlink(tmpPath.c_str());
        return false;
    }
    return true;
}

bool WriteAllToFd(int fd, const uint8_t *data, size_t len, std::string &outError)
{
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, data + written, len - written);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            outError = std::string("File write error: ") + std::strerror(errno);
            return false;
        }
        written += static_cast<size_t>(n);
    }
    return true;
}

bool ExtractAdbPublicKeyPayload(RSA *rsa, std::string &outPayloadWithNull, std::string &outError)
{
    const BIGNUM *n = nullptr;
    const BIGNUM *e = nullptr;
    RSA_get0_key(rsa, &n, &e, nullptr);
    if (n == nullptr || e == nullptr) {
        outError = "RSA key is missing modulus or exponent";
        return false;
    }
    int modBytes = BN_num_bytes(n);
    if (modBytes <= 0 || modBytes > 256) {
        outError = "RSA key modulus must be 2048 bits";
        return false;
    }
    std::vector<uint8_t> modBigEndian(256, 0);
    if (BN_bn2binpad(n, modBigEndian.data(), 256) != 256) {
        outError = LastOpenSslError("BN_bn2binpad");
        return false;
    }
    uint32_t exponent = static_cast<uint32_t>(BN_get_word(e));
    if (exponent == 0 || exponent == 0xffffffffU) {
        outError = "Invalid RSA public exponent";
        return false;
    }
    if (!adb::BuildAuthPublicKeyPayload(modBigEndian, exponent, kAdbUserAtHost, outPayloadWithNull)) {
        outError = "Failed to encode Android 524-byte RSAPublicKey structure";
        return false;
    }
    return true;
}

bool LoadOrCreateAdbKeypair(const std::string &keyDir,
                            RsaPtr &outRsa,
                            std::string &outAuthPubPayloadWithNull,
                            std::string &outError)
{
    if (keyDir.empty()) {
        outError = "ADB key directory is not initialized (call init(keyDir) first)";
        return false;
    }

    std::lock_guard<std::mutex> lock(gAdbKeyMutex);
    mkdir(keyDir.c_str(), 0700);

    const std::string privPath = keyDir + "/" + kAdbPrivateKeyFile;
    const std::string pubPath = keyDir + "/" + kAdbPublicKeyFile;

    // 1. Try loading an existing persisted RSA-2048 private key.
    std::string pemData;
    if (ReadFileToString(privPath, pemData) && !pemData.empty()) {
        BioPtr bio(BIO_new_mem_buf(pemData.data(), static_cast<int>(pemData.size())));
        if (bio) {
            RsaPtr loaded(PEM_read_bio_RSAPrivateKey(bio.get(), nullptr, nullptr, nullptr));
            if (loaded && RSA_size(loaded.get()) == 256) {
                if (ExtractAdbPublicKeyPayload(loaded.get(), outAuthPubPayloadWithNull, outError)) {
                    outRsa = std::move(loaded);
                    return true;
                }
            }
        }
    }

    // 2. Generate a new RSA-2048 keypair and persist it atomically.
    BnPtr e(BN_new());
    if (!e || BN_set_word(e.get(), RSA_F4) != 1) {
        outError = LastOpenSslError("BN_set_word");
        return false;
    }
    RsaPtr rsa(RSA_new());
    if (!rsa || RSA_generate_key_ex(rsa.get(), 2048, e.get(), nullptr) != 1) {
        outError = LastOpenSslError("RSA_generate_key_ex");
        return false;
    }

    if (!ExtractAdbPublicKeyPayload(rsa.get(), outAuthPubPayloadWithNull, outError)) {
        return false;
    }

    BioPtr outBio(BIO_new(BIO_s_mem()));
    if (!outBio || PEM_write_bio_RSAPrivateKey(outBio.get(), rsa.get(), nullptr, nullptr, 0, nullptr, nullptr) != 1) {
        outError = LastOpenSslError("PEM_write_bio_RSAPrivateKey");
        return false;
    }
    char *pemPtr = nullptr;
    long pemLen = BIO_get_mem_data(outBio.get(), &pemPtr);
    if (pemPtr == nullptr || pemLen <= 0) {
        outError = "Generated RSA PEM buffer is empty";
        return false;
    }

    if (!WriteFileAtomic(privPath, pemPtr, static_cast<size_t>(pemLen), 0600, outError)) {
        return false;
    }

    // Write human-readable adbkey.pub alongside private key (without trailing NUL).
    std::string pubFileText = outAuthPubPayloadWithNull;
    if (!pubFileText.empty() && pubFileText.back() == '\0') {
        pubFileText.pop_back();
    }
    pubFileText.push_back('\n');
    std::string pubWriteErr;
    WriteFileAtomic(pubPath, pubFileText.data(), pubFileText.size(), 0644, pubWriteErr);

    outRsa = std::move(rsa);
    return true;
}

bool SignAdbAuthToken(RSA *rsa,
                      const std::vector<uint8_t> &token,
                      std::vector<uint8_t> &outSignature,
                      std::string &outError)
{
    if (rsa == nullptr || token.empty() || token.size() > 64) {
        outError = "Invalid ADB auth token for RSA signing";
        return false;
    }
    outSignature.assign(static_cast<size_t>(RSA_size(rsa)), 0);
    unsigned int sigLen = 0;
    // Android adbd verifies the 20-byte random token directly as a pre-hashed SHA-1 DigestInfo
    // with PKCS#1 v1.5 padding; OpenSSL RSA_sign(NID_sha1, ...) encodes DigestInfo without hashing.
    if (RSA_sign(NID_sha1, token.data(), static_cast<unsigned int>(token.size()),
                 outSignature.data(), &sigLen, rsa) != 1) {
        outError = LastOpenSslError("RSA_sign");
        return false;
    }
    outSignature.resize(sigLen);
    return true;
}

std::string NormalizeMode(const std::string &rawMode)
{
    std::string out;
    out.reserve(rawMode.size());
    for (char c : rawMode) {
        if (c >= 'A' && c <= 'Z') {
            out.push_back(static_cast<char>(c - 'A' + 'a'));
        } else if (c != ' ' && c != '\t' && c != '\r' && c != '\n') {
            out.push_back(c);
        }
    }
    return out.empty() ? "shell" : out;
}

std::string TrimTrailingNulls(const std::vector<uint8_t> &bytes)
{
    size_t len = bytes.size();
    while (len > 0 && bytes[len - 1] == 0) {
        --len;
    }
    return std::string(reinterpret_cast<const char *>(bytes.data()), len);
}

enum class IoStatus {
    kOk,
    kTimeout,
    kPeerClosed,
    kError
};

class AdbSocket {
public:
    ~AdbSocket() { Close(); }

    static void ConfigureKeepAlive(int sockFd)
    {
        if (sockFd < 0) {
            return;
        }
        int keepAlive = 1;
        setsockopt(sockFd, SOL_SOCKET, SO_KEEPALIVE, &keepAlive, sizeof(keepAlive));
#ifdef TCP_KEEPIDLE
        int idleSec = 15;
        setsockopt(sockFd, IPPROTO_TCP, TCP_KEEPIDLE, &idleSec, sizeof(idleSec));
#endif
#ifdef TCP_KEEPINTVL
        int intervalSec = 5;
        setsockopt(sockFd, IPPROTO_TCP, TCP_KEEPINTVL, &intervalSec, sizeof(intervalSec));
#endif
#ifdef TCP_KEEPCNT
        int cnt = 3;
        setsockopt(sockFd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
#endif
#ifdef TCP_NODELAY
        int noDelay = 1;
        setsockopt(sockFd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));
#endif
    }

    IoStatus Connect(const std::string &host,
                     int port,
                     std::chrono::steady_clock::time_point deadline,
                     std::string &outError)
    {
        struct addrinfo hints {};
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        struct addrinfo *res = nullptr;
        std::string portStr = std::to_string(port);
        int gaiErr = getaddrinfo(host.c_str(), portStr.c_str(), &hints, &res);
        if (gaiErr != 0 || res == nullptr) {
            outError = std::string("DNS resolution failed: ") + gai_strerror(gaiErr);
            return IoStatus::kError;
        }

        int lastErr = 0;
        for (struct addrinfo *rp = res; rp != nullptr; rp = rp->ai_next) {
            int s = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
            if (s < 0) {
                lastErr = errno;
                continue;
            }
            int flags = fcntl(s, F_GETFL, 0);
            fcntl(s, F_SETFL, flags | O_NONBLOCK);

            int rc = ::connect(s, rp->ai_addr, rp->ai_addrlen);
            if (rc == 0) {
                ConfigureKeepAlive(s);
                fd_ = s;
                break;
            }
            if (errno == EINPROGRESS) {
                auto remainingMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                    deadline - std::chrono::steady_clock::now()).count();
                if (remainingMs <= 0) {
                    close(s);
                    lastErr = ETIMEDOUT;
                    break;
                }
                struct pollfd pfd { s, POLLOUT, 0 };
                int pr = poll(&pfd, 1, static_cast<int>(remainingMs));
                if (pr > 0) {
                    int soErr = 0;
                    socklen_t len = sizeof(soErr);
                    getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &len);
                    if (soErr == 0) {
                        ConfigureKeepAlive(s);
                        fd_ = s;
                        break;
                    }
                    lastErr = soErr;
                } else {
                    lastErr = (pr == 0) ? ETIMEDOUT : errno;
                }
            } else {
                lastErr = errno;
            }
            close(s);
        }
        freeaddrinfo(res);

        if (fd_ < 0) {
            outError = "TCP connect to " + host + ":" + portStr + " failed: " + std::strerror(lastErr);
            return (lastErr == ETIMEDOUT) ? IoStatus::kTimeout : IoStatus::kError;
        }
        return IoStatus::kOk;
    }

    void Close()
    {
        if (fd_ >= 0) {
            close(fd_);
            fd_ = -1;
        }
    }

    IoStatus WriteAll(const uint8_t *data,
                      size_t len,
                      std::chrono::steady_clock::time_point deadline,
                      std::string &outError)
    {
        size_t sent = 0;
        while (sent < len) {
            auto remMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - std::chrono::steady_clock::now()).count();
            if (remMs <= 0) {
                outError = "ADB write timed out";
                return IoStatus::kTimeout;
            }
            struct pollfd pfd { fd_, POLLOUT, 0 };
            int pr = poll(&pfd, 1, static_cast<int>(std::min<int64_t>(remMs, 5000)));
            if (pr < 0) {
                if (errno == EINTR) continue;
                outError = std::string("Socket poll error: ") + std::strerror(errno);
                return IoStatus::kError;
            }
            if (pr == 0) continue;

            ssize_t n = send(fd_, data + sent, len - sent, MSG_NOSIGNAL);
            if (n < 0) {
                if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) continue;
                outError = std::string("Socket send error: ") + std::strerror(errno);
                return IoStatus::kError;
            }
            sent += static_cast<size_t>(n);
        }
        return IoStatus::kOk;
    }

    IoStatus ReadSome(std::vector<uint8_t> &rxBuf,
                      std::chrono::steady_clock::time_point deadline,
                      std::string &outError)
    {
        uint8_t tmp[16384];
        while (true) {
            auto remMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - std::chrono::steady_clock::now()).count();
            if (remMs <= 0) {
                outError = "ADB read timed out";
                return IoStatus::kTimeout;
            }
            struct pollfd pfd { fd_, POLLIN, 0 };
            int pr = poll(&pfd, 1, static_cast<int>(std::min<int64_t>(remMs, 5000)));
            if (pr < 0) {
                if (errno == EINTR) continue;
                outError = std::string("Socket poll error: ") + std::strerror(errno);
                return IoStatus::kError;
            }
            if (pr == 0) continue;

            ssize_t n = recv(fd_, tmp, sizeof(tmp), 0);
            if (n == 0) {
                outError = "Remote Android device closed ADB connection";
                return IoStatus::kPeerClosed;
            }
            if (n < 0) {
                if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) continue;
                outError = std::string("Socket recv error: ") + std::strerror(errno);
                return IoStatus::kError;
            }
            rxBuf.insert(rxBuf.end(), tmp, tmp + n);
            return IoStatus::kOk;
        }
    }

private:
    int fd_ = -1;
};

class AdbSession {
public:
    bool ConnectAndHandshake(const std::string &host,
                             int port,
                             const std::string &keyDir,
                             std::chrono::steady_clock::time_point deadline,
                             std::string &outBanner,
                             std::string &outReason,
                             std::string &outError)
    {
        if (host.empty()) {
            outReason = "error";
            outError = "Missing Android ADB host address";
            return false;
        }
        const int safePort = (port > 0 && port <= 65535) ? port : 5555;

        RsaPtr rsa;
        std::string authPubKeyPayload;
        if (!LoadOrCreateAdbKeypair(keyDir, rsa, authPubKeyPayload, outError)) {
            outReason = "key_error";
            return false;
        }

        IoStatus connStatus = sock_.Connect(host, safePort, deadline, outError);
        if (connStatus != IoStatus::kOk) {
            outReason = (connStatus == IoStatus::kTimeout) ? "connect_timeout" : "connect_error";
            return false;
        }

        // Send A_CNXN banner.
        std::vector<uint8_t> cnxnFrame = adb::EncodeMessage(
            adb::A_CNXN, adb::kAdbProtocolVersion, adb::kAdbMaxPayloadV2, adb::BuildCnxnBanner());
        IoStatus wrStatus = sock_.WriteAll(cnxnFrame.data(), cnxnFrame.size(), deadline, outError);
        if (wrStatus != IoStatus::kOk) {
            outReason = (wrStatus == IoStatus::kTimeout) ? "timeout" : "connect_error";
            return false;
        }

        bool sentSignature = false;
        bool sentPublicKey = false;
        // Before A_CNXN arrives, peer may speak 0x01000001 (checksum skipped = 0).
        verifyChecksum_ = false;

        for (int rounds = 0; rounds < 16; ++rounds) {
            adb::AdbMessage msg;
            IoStatus rdStatus = ReadNextMessage(msg, deadline, outReason, outError);
            if (rdStatus != IoStatus::kOk) {
                if (sentPublicKey && rdStatus == IoStatus::kTimeout) {
                    outReason = "auth_timeout";
                    outError = "Timed out waiting for USB debugging authorization on the Android device";
                } else if (sentPublicKey && rdStatus == IoStatus::kPeerClosed) {
                    outReason = "auth_rejected";
                    outError = "Android device closed ADB connection (debugging authorization denied or cancelled)";
                }
                return false;
            }

            if (msg.header.command == adb::A_CNXN) {
                peerVersion_ = msg.header.arg0;
                uint32_t peerMax = msg.header.arg1;
                if (peerMax < adb::kAdbMaxPayloadV1) {
                    peerMax = adb::kAdbMaxPayloadV1;
                } else if (peerMax > adb::kAdbMaxPayloadV2) {
                    peerMax = adb::kAdbMaxPayloadV2;
                }
                peerMaxData_ = peerMax;
                verifyChecksum_ = (peerVersion_ < adb::kAdbProtocolVersionSkipChecksum);
                outBanner = TrimTrailingNulls(msg.payload);
                outReason = "ok";
                return true;
            }

            if (msg.header.command == adb::A_STLS) {
                outReason = "protocol_error";
                outError = "Device requested ADB TLS (A_STLS); classic ADB TCP/IP (adb tcpip 5555) is required";
                return false;
            }

            if (msg.header.command == adb::A_AUTH) {
                if (msg.header.arg0 != adb::ADB_AUTH_TOKEN) {
                    outReason = "protocol_error";
                    outError = "Unexpected A_AUTH subtype from Android device";
                    return false;
                }
                if (!sentSignature) {
                    std::vector<uint8_t> signature;
                    if (!SignAdbAuthToken(rsa.get(), msg.payload, signature, outError)) {
                        outReason = "key_error";
                        return false;
                    }
                    std::vector<uint8_t> sigFrame = adb::EncodeMessage(
                        adb::A_AUTH, adb::ADB_AUTH_SIGNATURE, 0U, signature);
                    IoStatus st = sock_.WriteAll(sigFrame.data(), sigFrame.size(), deadline, outError);
                    if (st != IoStatus::kOk) {
                        outReason = (st == IoStatus::kTimeout) ? "timeout" : "connect_error";
                        return false;
                    }
                    sentSignature = true;
                } else if (!sentPublicKey) {
                    std::vector<uint8_t> pubFrame = adb::EncodeMessage(
                        adb::A_AUTH, adb::ADB_AUTH_RSAPUBLICKEY, 0U, authPubKeyPayload);
                    IoStatus st = sock_.WriteAll(pubFrame.data(), pubFrame.size(), deadline, outError);
                    if (st != IoStatus::kOk) {
                        outReason = (st == IoStatus::kTimeout) ? "timeout" : "connect_error";
                        return false;
                    }
                    sentPublicKey = true;
                } else {
                    outReason = "auth_rejected";
                    outError = "Android device rejected ADB RSA authentication";
                    return false;
                }
                continue;
            }

            // Ignore benign A_SYNC / A_CLSE frames during handshake.
            if (msg.header.command == adb::A_SYNC || msg.header.command == adb::A_CLSE) {
                continue;
            }

            outReason = "protocol_error";
            outError = "Unexpected ADB command received during handshake";
            return false;
        }

        outReason = "protocol_error";
        outError = "ADB handshake exceeded maximum packet rounds";
        return false;
    }

    bool OpenStream(const std::string &destination,
                    uint32_t localId,
                    std::chrono::steady_clock::time_point deadline,
                    uint32_t &outRemoteId,
                    std::string &outReason,
                    std::string &outError)
    {
        std::string destWithNull = destination;
        destWithNull.push_back('\0');
        std::vector<uint8_t> openFrame = adb::EncodeMessage(adb::A_OPEN, localId, 0U, destWithNull);
        IoStatus wrStatus = sock_.WriteAll(openFrame.data(), openFrame.size(), deadline, outError);
        if (wrStatus != IoStatus::kOk) {
            outReason = (wrStatus == IoStatus::kTimeout) ? "timeout" : "connect_error";
            return false;
        }

        while (true) {
            adb::AdbMessage msg;
            IoStatus rdStatus = ReadNextMessage(msg, deadline, outReason, outError);
            if (rdStatus != IoStatus::kOk) {
                return false;
            }
            if (msg.header.command == adb::A_OKAY && msg.header.arg1 == localId) {
                outRemoteId = msg.header.arg0;
                return true;
            }
            if (msg.header.command == adb::A_CLSE && msg.header.arg1 == localId) {
                outReason = "open_failed";
                outError = "Android adbd refused stream open for \"" + destination + "\"";
                return false;
            }
        }
    }

    bool SendChannelData(uint32_t localId,
                         uint32_t remoteId,
                         const uint8_t *data,
                         size_t len,
                         std::chrono::steady_clock::time_point deadline,
                         std::vector<uint8_t> &rxStreamBuf,
                         bool &outRemoteClosed,
                         std::string &outReason,
                         std::string &outError)
    {
        size_t offset = 0;
        while (offset < len) {
            const size_t chunkLen = std::min(len - offset, static_cast<size_t>(peerMaxData_));
            std::vector<uint8_t> wrteFrame = adb::EncodeMessage(
                adb::A_WRTE, localId, remoteId, data + offset, chunkLen);
            IoStatus wrStatus = sock_.WriteAll(wrteFrame.data(), wrteFrame.size(), deadline, outError);
            if (wrStatus != IoStatus::kOk) {
                outReason = (wrStatus == IoStatus::kTimeout) ? "timeout" : "connect_error";
                return false;
            }

            // Stop-and-wait flow control: wait for peer A_OKAY before sending the next A_WRTE.
            while (true) {
                adb::AdbMessage msg;
                IoStatus rdStatus = ReadNextMessage(msg, deadline, outReason, outError);
                if (rdStatus != IoStatus::kOk) {
                    return false;
                }
                if (msg.header.command == adb::A_OKAY &&
                    msg.header.arg0 == remoteId && msg.header.arg1 == localId) {
                    break;
                }
                if (msg.header.command == adb::A_WRTE && msg.header.arg1 == localId) {
                    rxStreamBuf.insert(rxStreamBuf.end(), msg.payload.begin(), msg.payload.end());
                    if (!SendOkay(localId, remoteId, deadline, outReason, outError)) {
                        return false;
                    }
                    continue;
                }
                if (msg.header.command == adb::A_CLSE && msg.header.arg1 == localId) {
                    outRemoteClosed = true;
                    return true;
                }
            }
            offset += chunkLen;
        }
        return true;
    }

    bool RecvChannelAll(uint32_t localId,
                        uint32_t remoteId,
                        std::chrono::steady_clock::time_point deadline,
                        const std::string &outputFilePath,
                        std::string &outText,
                        uint64_t &outBytes,
                        std::string &outReason,
                        std::string &outError)
    {
        outText.clear();
        outBytes = 0;

        int outFd = -1;
        std::string tmpPath;
        if (!outputFilePath.empty()) {
            tmpPath = outputFilePath + ".tmp";
            outFd = open(tmpPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (outFd < 0) {
                outReason = "io_error";
                outError = "Failed to open output file " + tmpPath + ": " + std::strerror(errno);
                return false;
            }
        }

        auto cleanupTemp = [&]() {
            if (outFd >= 0) {
                close(outFd);
                outFd = -1;
            }
            if (!tmpPath.empty()) {
                unlink(tmpPath.c_str());
            }
        };

        while (true) {
            adb::AdbMessage msg;
            IoStatus rdStatus = ReadNextMessage(msg, deadline, outReason, outError);
            if (rdStatus != IoStatus::kOk) {
                cleanupTemp();
                return false;
            }
            if (msg.header.command == adb::A_WRTE && msg.header.arg1 == localId) {
                if (!msg.payload.empty()) {
                    outBytes += msg.payload.size();
                    if (outFd >= 0) {
                        if (!WriteAllToFd(outFd, msg.payload.data(), msg.payload.size(), outError)) {
                            cleanupTemp();
                            outReason = "io_error";
                            return false;
                        }
                    } else if (outText.size() < kMaxOutputCaptureBytes) {
                        size_t canTake = std::min(msg.payload.size(), kMaxOutputCaptureBytes - outText.size());
                        outText.append(reinterpret_cast<const char *>(msg.payload.data()), canTake);
                    }
                }
                if (!SendOkay(localId, remoteId, deadline, outReason, outError)) {
                    cleanupTemp();
                    return false;
                }
                continue;
            }
            if (msg.header.command == adb::A_CLSE && msg.header.arg1 == localId) {
                SendCloseBestEffort(localId, remoteId, deadline);
                break;
            }
        }

        if (outFd >= 0) {
            if (close(outFd) != 0) {
                outFd = -1;
                unlink(tmpPath.c_str());
                outReason = "io_error";
                outError = "Failed to finalize output file " + outputFilePath + ": " + std::strerror(errno);
                return false;
            }
            outFd = -1;
            if (rename(tmpPath.c_str(), outputFilePath.c_str()) != 0) {
                unlink(tmpPath.c_str());
                outReason = "io_error";
                outError = "Failed to move temp file to " + outputFilePath + ": " + std::strerror(errno);
                return false;
            }
        }

        outReason = "ok";
        return true;
    }

    bool ReadSyncBytes(uint32_t localId,
                       uint32_t remoteId,
                       std::vector<uint8_t> &rxStreamBuf,
                       size_t needBytes,
                       std::chrono::steady_clock::time_point deadline,
                       std::vector<uint8_t> &outData,
                       std::string &outReason,
                       std::string &outError)
    {
        while (rxStreamBuf.size() < needBytes) {
            adb::AdbMessage msg;
            IoStatus rdStatus = ReadNextMessage(msg, deadline, outReason, outError);
            if (rdStatus != IoStatus::kOk) {
                return false;
            }
            if (msg.header.command == adb::A_WRTE && msg.header.arg1 == localId) {
                rxStreamBuf.insert(rxStreamBuf.end(), msg.payload.begin(), msg.payload.end());
                if (!SendOkay(localId, remoteId, deadline, outReason, outError)) {
                    return false;
                }
                continue;
            }
            if (msg.header.command == adb::A_CLSE && msg.header.arg1 == localId) {
                outReason = "sync_failed";
                outError = "ADB sync stream closed prematurely by remote device";
                return false;
            }
        }
        outData.assign(rxStreamBuf.begin(), rxStreamBuf.begin() + static_cast<std::ptrdiff_t>(needBytes));
        rxStreamBuf.erase(rxStreamBuf.begin(), rxStreamBuf.begin() + static_cast<std::ptrdiff_t>(needBytes));
        return true;
    }

    void SendSyncQuitBestEffort(uint32_t localId, uint32_t remoteId, std::chrono::steady_clock::time_point deadline)
    {
        std::vector<uint8_t> quitPayload = adb::EncodeSyncHeader(adb::SYNC_QUIT, 0U);
        std::vector<uint8_t> wrteFrame = adb::EncodeMessage(adb::A_WRTE, localId, remoteId, quitPayload);
        std::string ignoredErr;
        sock_.WriteAll(wrteFrame.data(), wrteFrame.size(), deadline, ignoredErr);
        SendCloseBestEffort(localId, remoteId, deadline);
    }

private:
    bool SendOkay(uint32_t localId,
                  uint32_t remoteId,
                  std::chrono::steady_clock::time_point deadline,
                  std::string &outReason,
                  std::string &outError)
    {
        std::vector<uint8_t> okay = adb::EncodeMessage(adb::A_OKAY, localId, remoteId, nullptr, 0);
        IoStatus st = sock_.WriteAll(okay.data(), okay.size(), deadline, outError);
        if (st != IoStatus::kOk) {
            outReason = (st == IoStatus::kTimeout) ? "timeout" : "connect_error";
            return false;
        }
        return true;
    }

    void SendCloseBestEffort(uint32_t localId, uint32_t remoteId, std::chrono::steady_clock::time_point deadline)
    {
        std::vector<uint8_t> clse = adb::EncodeMessage(adb::A_CLSE, localId, remoteId, nullptr, 0);
        std::string ignoredErr;
        sock_.WriteAll(clse.data(), clse.size(), deadline, ignoredErr);
    }

    IoStatus ReadNextMessage(adb::AdbMessage &outMsg,
                             std::chrono::steady_clock::time_point deadline,
                             std::string &outReason,
                             std::string &outError)
    {
        while (true) {
            bool protoErr = false;
            if (adb::TryPopMessage(rxBuf_, outMsg, protoErr, adb::kAdbMaxPayloadV2, verifyChecksum_)) {
                return IoStatus::kOk;
            }
            if (protoErr) {
                outReason = "protocol_error";
                outError = "Malformed ADB message header or checksum mismatch";
                return IoStatus::kError;
            }
            IoStatus st = sock_.ReadSome(rxBuf_, deadline, outError);
            if (st != IoStatus::kOk) {
                outReason = (st == IoStatus::kTimeout) ? "timeout" : "connect_error";
                return st;
            }
        }
    }

    AdbSocket sock_;
    std::vector<uint8_t> rxBuf_;
    uint32_t peerVersion_ = adb::kAdbProtocolVersionMin;
    uint32_t peerMaxData_ = adb::kAdbMaxPayloadV1;
    bool verifyChecksum_ = false;
};

}  // namespace

AdbExecResult ExecuteAdbCommand(const AdbExecRequest &request)
{
    AdbExecResult res;
    const int timeoutSec = std::clamp(request.timeoutSeconds > 0 ? request.timeoutSeconds : 30, 3, 300);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(timeoutSec);
    const std::string mode = NormalizeMode(request.mode);

    std::string destination;
    if (mode == "test") {
        std::string probeCmd = request.command.empty()
            ? "echo model=$(getprop ro.product.model); echo release=$(getprop ro.build.version.release); id"
            : request.command;
        destination = "shell:" + probeCmd;
    } else if (mode == "exec-out" || mode == "exec") {
        if (request.command.empty()) {
            res.reason = "error";
            res.error = "Missing command for ADB exec-out mode";
            return res;
        }
        destination = "exec:" + request.command;
    } else if (mode == "shell") {
        if (request.command.empty()) {
            res.reason = "error";
            res.error = "Missing command for ADB shell mode";
            return res;
        }
        destination = "shell:" + request.command;
    } else {
        res.reason = "error";
        res.error = "Unsupported ADB exec mode: " + mode;
        return res;
    }

    AdbSession session;
    if (!session.ConnectAndHandshake(request.host, request.port, request.keyDir, deadline,
                                     res.deviceBanner, res.reason, res.error)) {
        return res;
    }

    uint32_t remoteId = 0;
    if (!session.OpenStream(destination, kDefaultLocalStreamId, deadline, remoteId, res.reason, res.error)) {
        return res;
    }

    if (!session.RecvChannelAll(kDefaultLocalStreamId, remoteId, deadline,
                                request.outputFilePath, res.output, res.bytesTransferred,
                                res.reason, res.error)) {
        return res;
    }

    res.ok = true;
    res.exitCode = 0;
    res.reason = "ok";
    return res;
}

AdbSyncResult ExecuteAdbSync(const AdbSyncRequest &request)
{
    AdbSyncResult res;
    const int timeoutSec = std::clamp(request.timeoutSeconds > 0 ? request.timeoutSeconds : 60, 3, 300);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(timeoutSec);
    const std::string dir = NormalizeMode(request.direction);

    if (dir != "pull" && dir != "push") {
        res.reason = "error";
        res.error = "Invalid ADB sync direction (expected \"pull\" or \"push\")";
        return res;
    }
    if (request.remotePath.empty() || request.localPath.empty()) {
        res.reason = "error";
        res.error = "Both remotePath and localPath are required for ADB sync";
        return res;
    }

    struct stat pushStat {};
    if (dir == "push") {
        if (stat(request.localPath.c_str(), &pushStat) != 0 || !S_ISREG(pushStat.st_mode)) {
            res.reason = "io_error";
            res.error = "Local file does not exist or is not a regular file: " + request.localPath;
            return res;
        }
    }

    AdbSession session;
    if (!session.ConnectAndHandshake(request.host, request.port, request.keyDir, deadline,
                                     res.deviceBanner, res.reason, res.error)) {
        return res;
    }

    uint32_t remoteId = 0;
    if (!session.OpenStream("sync:", kDefaultLocalStreamId, deadline, remoteId, res.reason, res.error)) {
        return res;
    }

    std::vector<uint8_t> syncRxBuf;
    bool remoteClosed = false;

    if (dir == "pull") {
        std::vector<uint8_t> recvReq = adb::EncodeSyncRequest(adb::SYNC_RECV, request.remotePath);
        if (!session.SendChannelData(kDefaultLocalStreamId, remoteId, recvReq.data(), recvReq.size(),
                                     deadline, syncRxBuf, remoteClosed, res.reason, res.error)) {
            return res;
        }

        const std::string tmpPath = request.localPath + ".tmp";
        int outFd = open(tmpPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (outFd < 0) {
            res.reason = "io_error";
            res.error = "Failed to open local file " + tmpPath + ": " + std::strerror(errno);
            return res;
        }

        auto cleanupTemp = [&]() {
            if (outFd >= 0) {
                close(outFd);
                outFd = -1;
            }
            unlink(tmpPath.c_str());
        };

        while (true) {
            std::vector<uint8_t> hdrBytes;
            if (!session.ReadSyncBytes(kDefaultLocalStreamId, remoteId, syncRxBuf,
                                       adb::kAdbSyncHeaderBytes, deadline, hdrBytes, res.reason, res.error)) {
                cleanupTemp();
                return res;
            }
            adb::SyncHeader sh;
            if (!adb::DecodeSyncHeader(hdrBytes.data(), hdrBytes.size(), sh)) {
                cleanupTemp();
                res.reason = "protocol_error";
                res.error = "Failed to decode ADB sync response header";
                return res;
            }

            if (sh.id == adb::SYNC_DATA) {
                if (sh.arg > 0) {
                    std::vector<uint8_t> chunk;
                    if (!session.ReadSyncBytes(kDefaultLocalStreamId, remoteId, syncRxBuf,
                                               sh.arg, deadline, chunk, res.reason, res.error)) {
                        cleanupTemp();
                        return res;
                    }
                    if (!WriteAllToFd(outFd, chunk.data(), chunk.size(), res.error)) {
                        cleanupTemp();
                        res.reason = "io_error";
                        return res;
                    }
                    res.bytesTransferred += chunk.size();
                }
                continue;
            }

            if (sh.id == adb::SYNC_DONE) {
                if (close(outFd) != 0) {
                    outFd = -1;
                    unlink(tmpPath.c_str());
                    res.reason = "io_error";
                    res.error = "Failed to close local file " + tmpPath + ": " + std::strerror(errno);
                    return res;
                }
                outFd = -1;
                if (rename(tmpPath.c_str(), request.localPath.c_str()) != 0) {
                    unlink(tmpPath.c_str());
                    res.reason = "io_error";
                    res.error = "Failed to rename " + tmpPath + " to " + request.localPath + ": " + std::strerror(errno);
                    return res;
                }
                session.SendSyncQuitBestEffort(kDefaultLocalStreamId, remoteId, deadline);
                res.ok = true;
                res.reason = "ok";
                return res;
            }

            if (sh.id == adb::SYNC_FAIL) {
                std::string failMsg = "ADB sync pull failed";
                if (sh.arg > 0 && sh.arg <= 4096) {
                    std::vector<uint8_t> errBytes;
                    std::string ignReason, ignErr;
                    if (session.ReadSyncBytes(kDefaultLocalStreamId, remoteId, syncRxBuf,
                                              sh.arg, deadline, errBytes, ignReason, ignErr)) {
                        failMsg = std::string(errBytes.begin(), errBytes.end());
                    }
                }
                cleanupTemp();
                res.reason = "sync_failed";
                res.error = failMsg;
                return res;
            }

            cleanupTemp();
            res.reason = "protocol_error";
            res.error = "Unexpected ADB sync packet ID during pull";
            return res;
        }
    }

    // Push (`SYNC_SEND`)
    int inFd = open(request.localPath.c_str(), O_RDONLY);
    if (inFd < 0) {
        res.reason = "io_error";
        res.error = "Failed to open local file " + request.localPath + ": " + std::strerror(errno);
        return res;
    }

    const uint32_t fileMode = 0100000U | (request.mode & 0777U);
    const std::string sendSpec = request.remotePath + "," + std::to_string(fileMode);
    std::vector<uint8_t> sendReq = adb::EncodeSyncRequest(adb::SYNC_SEND, sendSpec);
    if (!session.SendChannelData(kDefaultLocalStreamId, remoteId, sendReq.data(), sendReq.size(),
                                 deadline, syncRxBuf, remoteClosed, res.reason, res.error)) {
        close(inFd);
        return res;
    }

    std::vector<uint8_t> readBuf(adb::kAdbSyncDataMaxBytes);
    while (!remoteClosed && syncRxBuf.empty()) {
        ssize_t n = read(inFd, readBuf.data(), readBuf.size());
        if (n < 0) {
            if (errno == EINTR) continue;
            close(inFd);
            res.reason = "io_error";
            res.error = "Failed reading local file " + request.localPath + ": " + std::strerror(errno);
            return res;
        }
        if (n == 0) {
            break;
        }
        std::vector<uint8_t> dataFrame = adb::EncodeSyncData(readBuf.data(), static_cast<size_t>(n));
        if (!session.SendChannelData(kDefaultLocalStreamId, remoteId, dataFrame.data(), dataFrame.size(),
                                     deadline, syncRxBuf, remoteClosed, res.reason, res.error)) {
            close(inFd);
            return res;
        }
        res.bytesTransferred += static_cast<uint64_t>(n);
    }
    close(inFd);

    if (!remoteClosed && syncRxBuf.empty()) {
        uint32_t mtime = pushStat.st_mtime > 0
            ? static_cast<uint32_t>(pushStat.st_mtime)
            : static_cast<uint32_t>(std::time(nullptr));
        std::vector<uint8_t> doneFrame = adb::EncodeSyncDone(mtime);
        if (!session.SendChannelData(kDefaultLocalStreamId, remoteId, doneFrame.data(), doneFrame.size(),
                                     deadline, syncRxBuf, remoteClosed, res.reason, res.error)) {
            return res;
        }
    }

    std::vector<uint8_t> respHdrBytes;
    if (!session.ReadSyncBytes(kDefaultLocalStreamId, remoteId, syncRxBuf,
                               adb::kAdbSyncHeaderBytes, deadline, respHdrBytes, res.reason, res.error)) {
        return res;
    }
    adb::SyncHeader respHdr;
    if (!adb::DecodeSyncHeader(respHdrBytes.data(), respHdrBytes.size(), respHdr)) {
        res.reason = "protocol_error";
        res.error = "Failed to decode ADB sync push response header";
        return res;
    }

    if (respHdr.id == adb::SYNC_OKAY) {
        session.SendSyncQuitBestEffort(kDefaultLocalStreamId, remoteId, deadline);
        res.ok = true;
        res.reason = "ok";
        return res;
    }

    if (respHdr.id == adb::SYNC_FAIL) {
        std::string failMsg = "ADB sync push failed";
        if (respHdr.arg > 0 && respHdr.arg <= 4096) {
            std::vector<uint8_t> errBytes;
            std::string ignReason, ignErr;
            if (session.ReadSyncBytes(kDefaultLocalStreamId, remoteId, syncRxBuf,
                                      respHdr.arg, deadline, errBytes, ignReason, ignErr)) {
                failMsg = std::string(errBytes.begin(), errBytes.end());
            }
        }
        res.reason = "sync_failed";
        res.error = failMsg;
        return res;
    }

    res.reason = "protocol_error";
    res.error = "Unexpected ADB sync packet ID after push";
    return res;
}

AdbAuthPublicKeyResult GetAdbAuthPublicKey(const std::string &keyDir)
{
    AdbAuthPublicKeyResult res;
    RsaPtr rsa;
    std::string authPubPayloadWithNull;
    if (!LoadOrCreateAdbKeypair(keyDir, rsa, authPubPayloadWithNull, res.error)) {
        res.ok = false;
        return res;
    }
    while (!authPubPayloadWithNull.empty() && authPubPayloadWithNull.back() == '\0') {
        authPubPayloadWithNull.pop_back();
    }
    res.payload = std::move(authPubPayloadWithNull);
    res.ok = true;
    return res;
}

AdbSignTokenResult SignAdbToken(const std::string &keyDir, const std::vector<uint8_t> &token)
{
    AdbSignTokenResult res;
    if (token.empty() || token.size() > 64) {
        res.ok = false;
        res.error = "Invalid ADB auth token length";
        return res;
    }
    RsaPtr rsa;
    std::string authPubPayloadWithNull;
    if (!LoadOrCreateAdbKeypair(keyDir, rsa, authPubPayloadWithNull, res.error)) {
        res.ok = false;
        return res;
    }
    if (!SignAdbAuthToken(rsa.get(), token, res.signature, res.error)) {
        res.ok = false;
        return res;
    }
    res.ok = true;
    return res;
}

}  // namespace swshell
