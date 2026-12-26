// SPDX-License-Identifier: Apache-2.0
#include "dsh_host.h"
#include <napi/native_api.h>
#include <cstdlib>
#include <cstring>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>
#include <hilog/log.h>

namespace {
// The JS UI thread is the only caller. Never restart node::Start in one process.
int browser[2] = {-1, -1};
// No filesystem name, TCP listener or shared authentication state. Only the
// embedded Node plugin and this UI thread hold the two ends of this socket.
int tools[2] = {-1, -1};
constexpr size_t kMaxPacket = 65536;
bool launched = false;
bool opened = false;
std::string category;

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
    // A device without a working tool channel can still open DSH for chat.
    if (socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, tools) == 0 &&
        setenv("SWAI_DSH_TOOL_FD", std::to_string(tools[1]).c_str(), 1) != 0) {
        close(tools[0]);
        close(tools[1]);
        tools[0] = tools[1] = -1;
    }
    if (setenv("SWAI_BROWSER_FD", std::to_string(browser[1]).c_str(), 1) != 0 ||
        !swshell::DshHost::GetInstance().Start(opts, error)) {
        close(browser[0]);
        close(browser[1]);
        if (tools[0] >= 0) {
            close(tools[0]);
            close(tools[1]);
            tools[0] = tools[1] = -1;
            unsetenv("SWAI_DSH_TOOL_FD");
        }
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
    if (n > 0 && n < sizeof(page) && page[0] == '!') {
        for (const char* label : {"EADDRINUSE","EACCES","EPERM","MODULE_NOT_FOUND","ERR_DLOPEN_FAILED",
                                  "ENOENT","SyntaxError","TypeError","ReferenceError","ERR_UNKNOWN_BUILTIN_MODULE"}) {
            if (strcmp(page + 1, label) == 0) category = label;
        }
        return Text(env, "");
    }
    if (n <= 0) {
        const auto snap = swshell::DshHost::GetInstance().GetSnapshot();
        if (snap.phase == "error") return Text(env, snap.error_code == "ERR_NODE_SYMBOL" ?
            "DSH 缺少 Node 入口" : "DSH 无法加载 libnode");
        if (snap.phase != "exited") return Text(env, "");
        OH_LOG_Print(LOG_APP, LOG_ERROR, 0x3201, "DSHHost", "Node exit=%{public}d hint=%{public}s",
                     snap.exit_code, category.c_str());
        return Text(env, ("DSH · Node 退出 " + std::to_string(snap.exit_code) + " " + category).c_str());
    }
    opened = true;
    close(browser[0]);
    close(browser[1]);
    unsetenv("SWAI_BROWSER_FD");
    constexpr char origin[] = "http://127.0.0.1:";
    if (n >= sizeof(page) || strncmp(page, origin, sizeof(origin)-1) != 0 ||
        strlen(page) != static_cast<size_t>(n) || strpbrk(page, "\r\n")) return Text(env, "DSH 本机地址无效");
    const char* port = page + sizeof(origin)-1;
    size_t digits = strspn(port, "0123456789");
    if (!digits || digits > 5 || *port == '0' || port[digits] != '/' || atoi(port) > 65535)
        return Text(env, "DSH 本机端口无效");
    OH_LOG_Print(LOG_APP, LOG_INFO, 0x3201, "DSHHost", "Local browser ready on port %{public}d", atoi(port));
    auto result = Text(env, page);
    memset(page, 0, sizeof(page));
    return result;
}

napi_value NextTool(napi_env env, napi_callback_info)
{
    if (!launched || tools[0] < 0) return Text(env, "");
    char packet[kMaxPacket + 1];
    ssize_t n = recv(tools[0], packet, sizeof(packet), MSG_DONTWAIT);
    if (n <= 0 || static_cast<size_t>(n) > kMaxPacket || memchr(packet, 0, n)) return Text(env, "");
    packet[n] = 0;
    return Text(env, packet);
}

napi_value ReplyTool(napi_env env, napi_callback_info info)
{
    size_t argc = 1, size = 0, copied = 0;
    napi_value arg, result;
    bool sent = false;
    if (launched && tools[0] >= 0 &&
        napi_get_cb_info(env, info, &argc, &arg, nullptr, nullptr) == napi_ok && argc == 1 &&
        napi_get_value_string_utf8(env, arg, nullptr, 0, &size) == napi_ok && size > 0 && size <= kMaxPacket) {
        std::vector<char> packet(size + 1);
        if (napi_get_value_string_utf8(env, arg, packet.data(), packet.size(), &copied) == napi_ok && copied == size) {
            sent = send(tools[0], packet.data(), size, MSG_DONTWAIT | MSG_NOSIGNAL) == static_cast<ssize_t>(size);
        }
    }
    napi_get_boolean(env, sent, &result);
    return result;
}

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor props[] = {
        {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"open", nullptr, Open, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"nextTool", nullptr, NextTool, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"replyTool", nullptr, ReplyTool, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props);
    return exports;
}
napi_module module = {1, 0, nullptr, Init, "swaidsh", nullptr, {nullptr}};
}
extern "C" __attribute__((constructor)) void RegisterDsh()
{
    napi_module_register(&module);
}
