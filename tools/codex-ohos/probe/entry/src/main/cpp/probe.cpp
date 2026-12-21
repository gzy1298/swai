// SPDX-License-Identifier: Apache-2.0
#include <napi/native_api.h>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <ctime>
#include <cstdio>
#include <dlfcn.h>
#include <fcntl.h>
#include <mutex>
#include <spawn.h>
#include <string>
#include <sys/stat.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

namespace {
std::mutex guard;
bool busy = false;
bool cancel = false;
std::string result;

napi_value Text(napi_env env, const std::string &s)
{
    napi_value value;
    napi_create_string_utf8(env, s.c_str(), s.size(), &value);
    return value;
}

void Record(const std::string &home, const std::string &status)
{
    int fd = open((home + "/probe.log").c_str(), O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return;
    std::string line = std::to_string(time(nullptr)) + " codex --version " + status + "\n";
    (void)write(fd, line.data(), line.size());
    close(fd);
}

std::string Executable()
{
    Dl_info info{};
    if (dladdr(reinterpret_cast<void *>(&Executable), &info) && info.dli_fname) {
        std::string path(info.dli_fname);
        if (!path.empty() && path[0] == '/' && path.find('!') == std::string::npos) {
            std::string adjacent = path.substr(0, path.rfind('/') + 1) + "libcodex.so";
            if (access(adjacent.c_str(), F_OK) == 0) return adjacent;
        }
    }
    return "/data/storage/el1/bundle/libs/arm64/libcodex.so";
}

std::string Error(const char *stage, int code)
{
    return std::string(stage) + " errno=" + std::to_string(code);
}

std::string Run(const std::string &home)
{
    const auto path = Executable();
    struct stat st{};
    if (stat(path.c_str(), &st) != 0) return Error("stat", errno);
    const int xerr = access(path.c_str(), X_OK) == 0 ? 0 : errno;
    char info[160]{};
    snprintf(info, sizeof(info), "uid=%u mode=%04o bytes=%lld X_OK errno=%d",
             static_cast<unsigned>(getuid()), static_cast<unsigned>(st.st_mode & 0777),
             static_cast<long long>(st.st_size), xerr);
    Record(home, info);
    int p[2];
    if (pipe2(p, O_CLOEXEC | O_NONBLOCK) != 0) return Error("pipe", errno);
    std::string h = "HOME=" + home, c = "CODEX_HOME=" + home + "/.codex";
    char name[] = "codex", version[] = "--version";
    char *argv[] = {name, version, nullptr};
    char *envp[] = {h.data(), c.data(), nullptr};
    pid_t pid = -1;
    posix_spawn_file_actions_t actions;
    bool attempted = false;
    int err = posix_spawn_file_actions_init(&actions);
    if (!err) {
        err = posix_spawn_file_actions_adddup2(&actions, p[1], STDOUT_FILENO);
        if (!err) err = posix_spawn_file_actions_adddup2(&actions, p[1], STDERR_FILENO);
        if (!err) {
            attempted = true;
            err = posix_spawn(&pid, path.c_str(), &actions, nullptr, argv, envp);
        }
        posix_spawn_file_actions_destroy(&actions);
    }
    close(p[1]);
    if (err) {
        close(p[0]);
        return Error(attempted ? "posix_spawn" : "file_actions", err) + "\n" + info;
    }
    int status = 0;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(20);
    std::string reason;
    for (;;) {
        pid_t done = waitpid(pid, &status, WNOHANG);
        if (done == pid) break;
        if (done < 0) {
            if (errno == EINTR) continue;
            reason = Error("waitpid", errno);
            break;
        }
        {
            std::lock_guard<std::mutex> lock(guard);
            if (cancel) reason = "已停止";
        }
        if (std::chrono::steady_clock::now() >= deadline) reason = "运行超时";
        if (!reason.empty()) {
            kill(pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    char out[128]{};
    ssize_t n = read(p[0], out, sizeof(out) - 1);
    close(p[0]);
    if (!reason.empty()) return reason;
    if (WIFSIGNALED(status)) return "signal=" + std::to_string(WTERMSIG(status));
    if (!WIFEXITED(status)) return "未知退出状态";
    if (WEXITSTATUS(status)) return "exit=" + std::to_string(WEXITSTATUS(status));
    std::string line(out, n > 0 ? n : 0);
    const std::string prefix = "codex-cli ";
    if (line.rfind(prefix, 0) != 0) return "exit=0，未识别版本号";
    const auto end = line.find_first_not_of("0123456789.", prefix.size());
    auto v = line.substr(prefix.size(), end - prefix.size());
    if (v.empty() || v.size() > 30) return "exit=0，版本格式异常";
    return "运行成功 · " + prefix + v + " · exit=0";
}

napi_value Start(napi_env env, napi_callback_info info)
{
    size_t count = 1, len = 0;
    napi_value arg;
    char dir[1024]{};
    if (napi_get_cb_info(env, info, &count, &arg, nullptr, nullptr) != napi_ok || count != 1 ||
        napi_get_value_string_utf8(env, arg, dir, sizeof(dir), &len) != napi_ok ||
        !len || len >= sizeof(dir)-1 || dir[0] != '/') return Text(env, "沙箱目录不可用");
    std::lock_guard<std::mutex> lock(guard);
    if (busy) return Text(env, "已有检查正在运行");
    busy = true;
    cancel = false;
    result.clear();
    std::thread([home = std::string(dir)] {
        Record(home, "start");
        auto message = Run(home);
        Record(home, message);
        std::lock_guard<std::mutex> lock(guard);
        result = message;
        busy = false;
    }).detach();
    return Text(env, "");
}

napi_value Poll(napi_env env, napi_callback_info)
{
    std::lock_guard<std::mutex> lock(guard);
    return Text(env, result);
}

napi_value Stop(napi_env env, napi_callback_info)
{
    std::lock_guard<std::mutex> lock(guard);
    cancel = true;
    return Text(env, "");
}

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor props[] = {
        {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"poll", nullptr, Poll, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, 3, props);
    return exports;
}
napi_module module = {1, 0, nullptr, Init, "swaiprobe", nullptr, {nullptr}};
}

extern "C" __attribute__((constructor)) void RegisterProbe()
{
    napi_module_register(&module);
}
