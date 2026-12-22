// SPDX-License-Identifier: Apache-2.0
// The UI can request one approved action. No command, IP or file path comes from the model.
#include <napi/native_api.h>
#include "device_session.h"
#include <atomic>
#include <chrono>
#include <ctime>
#include <fcntl.h>
#include <mutex>
#include <sstream>
#include <thread>
#include <unistd.h>

namespace {
using namespace std::chrono_literals;
swshell::DeviceSession& Session()
{
    static auto *session = new swshell::DeviceSession();
    return *session;
}
std::mutex mutex;
std::atomic_bool cancelled{false};
bool running = false;
std::string home, result, connection;

napi_value Text(napi_env env, const std::string &s)
{
    napi_value value;
    napi_create_string_utf8(env, s.data(), s.size(), &value);
    return value;
}
bool Read(napi_env env, napi_value value, std::string &s)
{
    char b[1024]{};
    size_t n = 0;
    if (napi_get_value_string_utf8(env, value, b, sizeof(b), &n) != napi_ok || n >= sizeof(b)-1) return false;
    s.assign(b, n);
    return s.find('\0') == std::string::npos;
}
bool Audit(const std::string &action, const char *event)
{
    int fd = open((home + "/probe.log").c_str(), O_WRONLY|O_APPEND|O_CREAT|O_NOFOLLOW|O_CLOEXEC, 0600);
    if (fd < 0) return false;
    std::string line = std::to_string(time(nullptr)) + " ui." + action + " " + event + "\n";
    bool ok = write(fd,line.data(),line.size()) == static_cast<ssize_t>(line.size());
    return close(fd)==0 && ok;
}
napi_value Connect(napi_env env, napi_callback_info info)
{
    size_t count = 2;
    napi_value args[2];
    std::string dir;
    int32_t port;
    if (napi_get_cb_info(env,info,&count,args,nullptr,nullptr)!=napi_ok || count!=2 ||
        !Read(env,args[0],dir) || dir.empty() || dir[0]!='/' ||
        napi_get_value_int32(env,args[1],&port)!=napi_ok || port<1 || port>65535)
        return Text(env,"无线调试端口无效");
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (running || connection=="connecting") return Text(env,"操作尚未结束");
        home=dir;
        connection="connecting";
    }
    Session().ConnectAsync("127.0.0.1",port,dir,[](const swshell::ConnectResult &r) {
        std::lock_guard<std::mutex> lock(mutex);
        connection=r.ok ? "connected" : "连接失败，请核对无线调试端口和系统授权";
    });
    return Text(env,"");
}
napi_value State(napi_env env,napi_callback_info)
{
    auto s=Session().GetSessionState();
    std::lock_guard<std::mutex> lock(mutex);
    if (s.awaitingAuth) return Text(env,"auth");
    if (connection=="connected" && !s.connected) return Text(env,"无线调试已断开");
    return Text(env,connection);
}
bool Exec(const std::string &cmd, std::string &out)
{
    if (cancelled) return false;
    swshell::ExecResult r;
    if (!Session().Exec(cmd,"",r,12) || cancelled) return false;
    out=std::move(r.output);
    return true;
}
struct Task {
    std::string action, bundle, text;
    int32_t x=0,y=0,ex=0,ey=0;
};
bool Valid(const Task &t)
{
    const auto &b=t.bundle;
    if (b.size()<3 || b.size()>128 || b.find('.')==std::string::npos ||
        !isalpha(static_cast<unsigned char>(b[0])) ||
        b.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.")!=std::string::npos ||
        b=="com.gzy1298.swaicodexprobe" || b=="com.shuwei.shellbridge") return false;
    for (auto n : {t.x,t.y,t.ex,t.ey}) if (n<0 || n>16383) return false;
    if (t.action=="input") {
        if (t.text.empty() || t.text.size()>400) return false;
        for (unsigned char c:t.text)
            if (c<128 && !isalnum(c) && std::string(" .,_-!?").find(c)==std::string::npos) return false;
        return true;
    }
    return t.text.empty() && (t.action=="click" || t.action=="swipe" ||
                              t.action=="tree" || t.action=="screenshot");
}
int Focus(const Task &t)
{
    // Match the exact pid of the selected bundle against the focused full-screen window.
    std::string data;
    if (!Exec("id -u; pidof "+t.bundle+"; hidumper -s WindowManagerService -a '-a'",data)) return -1;
    std::istringstream lines(data);
    std::string line;
    int uid=-1,pid=-1,focus=-1;
    if (!(lines>>uid>>pid) || uid!=2000 || pid<=0) return -1;
    struct Window { int id,w,h; };
    std::vector<Window> matches;
    while (std::getline(lines,line)) {
        if (sscanf(line.c_str(),"Focus window: %d",&focus)==1) continue;
        int display,owner,win,type,mode,flag,z,orientation,x,y,w,h;
        if (sscanf(line.c_str(),"%*s %d %d %d %d %d %d %d %d [ %d %d %d %d",
            &display,&owner,&win,&type,&mode,&flag,&z,&orientation,&x,&y,&w,&h)!=12) continue;
        if (display==0 && owner==pid && type==1 && mode==1 && x==0 && y==0 && z>=0)
            matches.push_back({win,w,h});
    }
    for (auto v:matches) if (v.id==focus && focus>0 && t.x<v.w && t.y<v.h && t.ex<v.w && t.ey<v.h) return focus;
    return -1;
}
std::string Execute(const Task &t)
{
    for(int i=0;i<60 && !cancelled;++i) std::this_thread::sleep_for(100ms);
    if (cancelled) return "已停止";
    int win=Focus(t);
    if(win<0) return "目标应用未全屏聚焦、坐标越界或调试连接不可用，未执行";
    std::string out;
    if (t.action=="tree" || t.action=="screenshot") {
        bool tree=t.action=="tree";
        auto stamp=std::chrono::system_clock::now().time_since_epoch().count();
        std::string path="/data/local/tmp/swai_ui_"+std::to_string(getpid())+"_"+std::to_string(stamp)+(tree?".json":".png");
        std::string cmd=tree ? "uitest dumpLayout -b "+t.bundle+" -p " : "uitest screenCap -p ";
        if(!Exec("umask 077; test ! -e "+path+" && "+cmd+path+" >/dev/null 2>&1 && test -s "+path+" && echo captured",out)
            || out.find("captured")==std::string::npos) return "未生成有效截图或控件树";
        if (Focus(t)!=win) return "前台已改变，未展示采集结果";
        if(!Exec("test $(wc -c < "+path+") -lt 8388608 && "+(tree?"cat ":"base64 -w 0 ")+path,out) || out.empty())
            return "读取失败或采集结果超过 8 MiB";
        return (tree?"tree:":"png:")+out;
    }
    std::string xy=std::to_string(t.x)+" "+std::to_string(t.y);
    std::string op;
    if(t.action=="input") op="text '"+t.text+"'";
    else if(t.action=="click") op="click "+xy;
    else op="swipe "+xy+" "+std::to_string(t.ex)+" "+std::to_string(t.ey)+" 900";
    if(!Exec("uitest uiInput "+op+" && echo SWAI_UI_OK",out) ||
       out.find("SWAI_UI_OK")==std::string::npos || out.find("Error")!=std::string::npos) return "系统未确认操作，请查看目标界面";
    return "ok:系统已接收操作，请核对目标应用";
}
void Worker(Task t)
{
    std::string output;
    try { output=Execute(t); } catch(...) { output="执行中断"; }
    std::lock_guard<std::mutex> lock(mutex);
    bool ok=output.rfind("ok:",0)==0 || output.rfind("png:",0)==0 || output.rfind("tree:",0)==0;
    if (!Audit(t.action,cancelled?"stop":ok?"complete":"failed")) output="无法写入结束记录";
    result=cancelled?"已停止":std::move(output);
    running=false;
}
napi_value Schedule(napi_env env,napi_callback_info info)
{
    size_t count=8;
    napi_value args[8];
    Task t;
    bool approved=false;
    if(napi_get_cb_info(env,info,&count,args,nullptr,nullptr)!=napi_ok || count!=8 ||
       !Read(env,args[0],t.action) || !Read(env,args[1],t.bundle) || !Read(env,args[2],t.text) ||
       napi_get_value_int32(env,args[3],&t.x)!=napi_ok || napi_get_value_int32(env,args[4],&t.y)!=napi_ok ||
       napi_get_value_int32(env,args[5],&t.ex)!=napi_ok || napi_get_value_int32(env,args[6],&t.ey)!=napi_ok ||
       napi_get_value_bool(env,args[7],&approved)!=napi_ok || !Valid(t)) return Text(env,"UI 参数无效");
    std::lock_guard<std::mutex> lock(mutex);
    if(running || home.empty()) return Text(env,"UI 尚未就绪");
    if(!Audit(t.action,approved?"approved":"denied")) return Text(env,"无法记录审批，未执行");
    if(!approved) return Text(env,"已取消本次操作");
    running=true;
    cancelled=false;
    result.clear();
    try { std::thread(Worker,std::move(t)).detach(); } catch(...) { running=false; return Text(env,"无法启动 UI 任务"); }
    return Text(env,"");
}
napi_value Poll(napi_env env,napi_callback_info)
{
    std::lock_guard<std::mutex> lock(mutex);
    auto value=Text(env,result);
    result.clear();
    return value;
}
napi_value Stop(napi_env env,napi_callback_info)
{
    cancelled=true;
    Session().Abort();
    Session().CancelPendingConnect();
    std::lock_guard<std::mutex> lock(mutex);
    if(connection=="connecting") connection.clear();
    result.clear();
    return Text(env,"");
}
napi_value Init(napi_env env,napi_value exports)
{
    napi_property_descriptor props[]={
        {"connect",nullptr,Connect,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"state",nullptr,State,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"schedule",nullptr,Schedule,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"poll",nullptr,Poll,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"stop",nullptr,Stop,nullptr,nullptr,nullptr,napi_default,nullptr}
    };
    napi_define_properties(env,exports,5,props);
    return exports;
}
napi_module module={1,0,nullptr,Init,"swaiui",nullptr,{nullptr}};
}
extern "C" __attribute__((constructor)) void RegisterSwaiUi() { napi_module_register(&module); }
