// SPDX-License-Identifier: Apache-2.0
#include <napi/native_api.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sstream>
#include <thread>
#include <chrono>
#include <vector>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <ctime>
#include <cstdlib>
#include <dlfcn.h>
#include <fcntl.h>
#include <mutex>
#include <memory>
#include <netdb.h>
#include <pthread.h>
#include <string>
#include <unistd.h>

namespace {
using Notify = void (*)(const char *);
using Run = void (*)(const char *, const char *, int, Notify, bool (*)(), Notify);
std::mutex guard;
std::atomic_bool cancelled{false};
bool busy = false;
std::string status;
std::string prompt, quota, usage, summary;
struct Job {
    std::string home;
    std::string ca;
    std::string input;
    int action;
};

bool Audit(const Job &job, const char *event)
{
    // Never log the device prompt, errors from auth, nor any account state.
    int fd = open((job.home + "/probe.log").c_str(),
                  O_CREAT | O_APPEND | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return false;
    const char *names[] = {"core", "tls", "device_flow", "chat", "files_request", "ui_request", "calendar_request", "file_request", "files", "calendar.query", "calendar.create", "files.list", "files.read", "files.create", "folder", "terminal", "files.debug_read","files.overwrite","files.delete","translate","buddy.info"};
    std::string line = std::to_string(time(nullptr)) + " " + names[job.action==8 && job.input.size() ? 3 : job.action==9 && job.input.size() ? 19 : job.action] + " " + event + "\n";
    bool ok = write(fd, line.data(), line.size()) == static_cast<ssize_t>(line.size());
    return close(fd) == 0 && ok;
}

bool Cancelled() { return cancelled.load(); }

void OnReport(const char *text)
{
    std::lock_guard<std::mutex> lock(guard);
    if (Cancelled() || !text) return;
    std::string value(text);
    if (value.rfind("quota:",0)==0) quota = value.substr(6);
    if (value.rfind("usage:",0)==0) usage = value.substr(6);
    if (value.rfind("summary:",0)==0 && summary.size()+value.size() < 12000) summary += value.substr(8);
}

void OnPrompt(const char *text)
{
    std::lock_guard<std::mutex> lock(guard);
    if (!Cancelled()) prompt = text;
}

void OnFinish(const char *text)
{
    std::lock_guard<std::mutex> lock(guard);
    prompt.clear();
    status = text;
}

void *Worker(void *data)
{
    std::unique_ptr<Job> owner(static_cast<Job *>(data));
    auto &job = *owner;
    Audit(job, "start");
    // Keep the Rust runtime loaded for the lifetime of the app process.
    static void *module = dlopen("libcodex_ohos.so", RTLD_NOW | RTLD_LOCAL);
    static auto run = module ? reinterpret_cast<Run>(dlsym(module, "swai_codex_run")) : nullptr;
    if (!module) {
        const char *err = dlerror();
        std::string detail = err ? err : "unknown";
        OnFinish(("共享库加载失败 " + detail.substr(0, 180)).c_str());
    } else if (!run) {
        OnFinish("缺少 swai_codex_run");
    } else if (job.action && (job.ca.empty() || job.ca[0] != '/' ||
               setenv("SSL_CERT_DIR", job.ca.c_str(), 1) != 0)) {
        OnFinish("系统 CA 目录不可用");
    } else {
        int resolver = 0;
        if (job.action == 1) {
            addrinfo hints{};
            hints.ai_socktype = SOCK_STREAM;
            addrinfo *addresses = nullptr;
            resolver = getaddrinfo("auth.openai.com", nullptr, &hints, &addresses);
            if (addresses) freeaddrinfo(addresses);
        }
        run(job.home.c_str(), job.input.c_str(), job.action, job.action == 2 ? OnPrompt : OnReport, Cancelled, OnFinish);
        if (job.action == 5 && !Cancelled()) {
            std::lock_guard<std::mutex> lock(guard);
            if (status == "操作超时") {
                status = "模型请求超时（120 秒），未执行 UI 操作";
                Audit(job, "model_timeout");
            }
        }
        if (job.action == 1 && !Cancelled()) {
            std::lock_guard<std::mutex> lock(guard);
            status += "\ngetaddrinfo=" + std::to_string(resolver);
        }
    }
    Audit(job, Cancelled() ? "stop" : "finish");
    std::lock_guard<std::mutex> lock(guard);
    busy = false;
    return nullptr;
}

napi_value Text(napi_env env, const std::string &s)
{
    napi_value value;
    napi_create_string_utf8(env, s.c_str(), s.size(), &value);
    return value;
}

napi_value Start(napi_env env, napi_callback_info info)
{
    size_t count = 4, len = 0;
    napi_value args[4];
    char dir[1024]{}, ca[1024]{};
    std::vector<char> input(196609);
    int32_t action = -1;
    if (napi_get_cb_info(env, info, &count, args, nullptr, nullptr) != napi_ok || count != 4 ||
        napi_get_value_string_utf8(env, args[0], dir, sizeof(dir), &len) != napi_ok ||
        len >= sizeof(dir)-1 || dir[0] != '/' ||
        napi_get_value_int32(env, args[1], &action) != napi_ok || action < 0 || action > 9 ||
        napi_get_value_string_utf8(env, args[2], ca, sizeof(ca), &len) != napi_ok ||
        len >= sizeof(ca)-1 ||
        napi_get_value_string_utf8(env, args[3], nullptr, 0, &len) != napi_ok || len >= input.size() ||
        napi_get_value_string_utf8(env, args[3], input.data(), input.size(), &len) != napi_ok ||
        std::string(input.data()).size() != len) return Text(env, "参数错误");
    std::lock_guard<std::mutex> lock(guard);
    if (busy) return Text(env, "上一项操作仍在结束");
    busy = true;
    cancelled = false;
    status.clear();
    quota.clear(); usage.clear(); summary.clear();
    prompt.clear();
    auto *job = new Job{dir, ca, input.data(), action};
    pthread_attr_t attr;
    pthread_t thread;
    int rc = pthread_attr_init(&attr);
    if (!rc) {
        rc = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (!rc) rc = pthread_attr_setstacksize(&attr, 16 * 1024 * 1024);
        if (!rc) rc = pthread_create(&thread, &attr, Worker, job);
        pthread_attr_destroy(&attr);
    }
    if (rc) {
        delete job;
        busy = false;
        return Text(env, "后台线程未启动");
    }
    return Text(env, "");
}

napi_value Report(napi_env env, napi_callback_info)
{
    std::lock_guard<std::mutex> lock(guard);
    return Text(env, quota + "\n" + usage + "\n" + summary);
}

napi_value Poll(napi_env env, napi_callback_info)
{
    std::lock_guard<std::mutex> lock(guard);
    return Text(env, busy ? "" : status);
}

napi_value DevicePrompt(napi_env env, napi_callback_info)
{
    std::lock_guard<std::mutex> lock(guard);
    auto value = Text(env, prompt);
    prompt.clear();
    return value;
}

napi_value Stop(napi_env env, napi_callback_info)
{
    std::lock_guard<std::mutex> lock(guard);
    cancelled = true;
    prompt.clear();
    return Text(env, "");
}

napi_value AuditFiles(napi_env env, napi_callback_info info)
{
    napi_value args[3];
    size_t count = 3, len = 0;
    int32_t event = -1, tool = 8;
    char dir[1024]{};
    const char *events[] = {"start", "success", "failed", "stop", "approved", "denied", "auto_read"};
    if (napi_get_cb_info(env, info, &count, args, nullptr, nullptr) != napi_ok || (count != 2 && count != 3) ||
        (count == 3 && (napi_get_value_int32(env, args[2], &tool) != napi_ok || tool < 8 || tool > 20)) ||
        napi_get_value_string_utf8(env, args[0], dir, sizeof(dir), &len) != napi_ok ||
        len >= sizeof(dir)-1 || dir[0] != '/' ||
        napi_get_value_int32(env, args[1], &event) != napi_ok || event < 0 || event > 6)
        return Text(env, "参数错误");
    return Text(env, Audit(Job{dir, "", "", tool}, events[event]) ? "" : "工具日志不可用");
}

#include "local_tools.h"
napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor props[] = {
        {"file", nullptr, localtools::File, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"term", nullptr, localtools::Term, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"auditFiles", nullptr, AuditFiles, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"report", nullptr, Report, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"poll", nullptr, Poll, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"devicePrompt", nullptr, DevicePrompt, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, 8, props);
    return exports;
}
napi_module module = {1, 0, nullptr, Init, "swaiprobe", nullptr, {nullptr}};
}

extern "C" __attribute__((constructor)) void RegisterProbe()
{
    napi_module_register(&module);
}
