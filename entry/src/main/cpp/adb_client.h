/*
 * Native classic ADB TCP/IP client over POSIX sockets and statically linked OpenSSL (libcrypto.a).
 * Supports persistent RSA-2048 keypair (`adbkey` / `adbkey.pub`), A_AUTH challenge-response
 * handshake, `shell:` commands, binary-safe `exec:` (`exec-out`) streaming to memory or file,
 * and `sync:` Pull/Push file transfer.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef SW_SHELL_ADB_CLIENT_H
#define SW_SHELL_ADB_CLIENT_H

#include <cstdint>
#include <string>
#include <vector>

namespace swshell {

struct AdbExecRequest {
    std::string host;
    int port = 5555;
    std::string keyDir;
    std::string command;
    std::string mode = "shell";       // "shell" | "exec-out" | "test"
    std::string outputFilePath;       // optional: stream raw output directly to this local file
    int timeoutSeconds = 30;
};

struct AdbExecResult {
    bool ok = false;
    int exitCode = -1;
    std::string output;
    std::string error;
    std::string reason;               // "ok" | "connect_error" | "connect_timeout" | "auth_timeout" |
                                      // "auth_rejected" | "key_error" | "protocol_error" |
                                      // "open_failed" | "io_error" | "timeout" | "error"
    std::string deviceBanner;
    uint64_t bytesTransferred = 0;
};

struct AdbSyncRequest {
    std::string host;
    int port = 5555;
    std::string keyDir;
    std::string direction;            // "pull" | "push"
    std::string remotePath;
    std::string localPath;
    uint32_t mode = 0644;             // POSIX permission bits used for "push"
    int timeoutSeconds = 60;
};

struct AdbSyncResult {
    bool ok = false;
    uint64_t bytesTransferred = 0;
    std::string error;
    std::string reason;
    std::string deviceBanner;
};

struct AdbAuthPublicKeyResult {
    bool ok = false;
    std::string payload;              // "<base64(524-byte RSAPublicKey)> swai@harmony" (without trailing NUL)
    std::string error;
};

struct AdbSignTokenResult {
    bool ok = false;
    std::vector<uint8_t> signature;   // 256-byte RSA PKCS#1 v1.5 SHA-1 signature over raw ADB token
    std::string error;
};

/** Executes a single shell/exec-out command or connectivity probe over classic ADB TCP/IP. */
AdbExecResult ExecuteAdbCommand(const AdbExecRequest &request);

/** Transfers a file over ADB `sync:` sub-protocol ("pull" or "push"). */
AdbSyncResult ExecuteAdbSync(const AdbSyncRequest &request);

/** Loads or generates the persisted RSA-2048 ADB keypair and returns the Android auth public key string. */
AdbAuthPublicKeyResult GetAdbAuthPublicKey(const std::string &keyDir);

/** Signs an ADB_AUTH_TOKEN challenge using the persisted RSA-2048 ADB private key. */
AdbSignTokenResult SignAdbToken(const std::string &keyDir, const std::vector<uint8_t> &token);

}  // namespace swshell

#endif /* SW_SHELL_ADB_CLIENT_H */
