// SPDX-License-Identifier: Apache-2.0
#include "dsh_host.h"
#include <napi/native_api.h>
#include <cstdlib>
#include <cstring>
#include <sys/socket.h>
#include <unistd.h>

namespace {
// The JS UI thread is the only caller. Never restart node::Start in one process.
int browser[2] = {-1, -1};
bool launched = false;
bool opened = false;

napi_value Text(napi_env env, const char* value)
{
    napi_value result;
    napi_create_string_utf8(env, value, NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value Start(napi_env env, napi_callback_info info)
{
    if (launched) return Text(env, "");
    size_t argc = 2, size = 0;
    napi_value args[2];
    char runtime[1024]{}, home[1024]{};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2 ||
        napi_get_value_string_utf8(env, args[0], runtime, sizeof(runtime), &size) != napi_ok ||
        size >= sizeof(runtime)-1 || runtime[0] != '/' ||
        napi_get_value_string_utf8(env, args[1], home, sizeof(home), &size) != napi_ok ||
        size >= sizeof(home)-1 || home[0] != '/') return Text(env, "目录不可用");
    if (socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0, browser) != 0) return Text(env, "浏览器通道不可用");
    swshell::DshHostOptions opts;
    opts.runtime_root = runtime;
    opts.workspace_root = std::string(home) + "/dsh-workspace";
    std::string error;
    if (setenv("SWAI_BROWSER_FD", std::to_string(browser[1]).c_str(), 1) != 0 ||
        !swshell::DshHost::GetInstance().Start(opts, error)) {
        close(browser[0]);
        close(browser[1]);
        return Text(env, "DSH 启动失败");
    }
    launched = true;
    return Text(env, "");
}

napi_value Open(napi_env env, napi_callback_info)
{
    if (!launched || opened) return Text(env, "");
    char page[2049]{};
    ssize_t n = recv(browser[0], page, sizeof(page), MSG_DONTWAIT);
    if (n <= 0) {
        auto phase = swshell::DshHost::GetInstance().GetSnapshot().phase;
        return Text(env, phase == "error" || phase == "exited" ? "failed" : "");
    }
    opened = true;
    close(browser[0]);
    close(browser[1]);
    unsetenv("SWAI_BROWSER_FD");
    constexpr char origin[] = "http://127.0.0.1:38927/";
    if (n >= sizeof(page) || strncmp(page, origin, sizeof(origin)-1) != 0 ||
        strlen(page) != static_cast<size_t>(n) || strpbrk(page, "\r\n")) return Text(env, "failed");
    auto result = Text(env, page);
    memset(page, 0, sizeof(page));
    return result;
}

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor props[] = {
        {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"open", nullptr, Open, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, 2, props);
    return exports;
}
napi_module module = {1, 0, nullptr, Init, "swaidsh", nullptr, {nullptr}};
}
extern "C" __attribute__((constructor)) void RegisterDsh()
{
    napi_module_register(&module);
}
