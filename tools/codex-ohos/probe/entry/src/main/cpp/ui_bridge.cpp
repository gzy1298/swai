// SPDX-License-Identifier: Apache-2.0
// The UI can request one approved action. No command, IP or file path comes from the model.
#include <napi/native_api.h>
#include "device_session.h"
#include <atomic>
#include <algorithm>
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
    if (home.empty()) return false;
    int fd = open((home + "/probe.log").c_str(), O_WRONLY|O_APPEND|O_CREAT|O_NOFOLLOW|O_CLOEXEC, 0600);
    if (fd < 0) return false;
    std::string line = std::to_string(time(nullptr)) + " ui." + action + " " + event + "\n";
    bool ok = write(fd,line.data(),line.size()) == static_cast<ssize_t>(line.size());
    return close(fd)==0 && ok;
}
using Clock = std::chrono::steady_clock;
Clock::time_point started;
unsigned sequence = 0, taskId = 0;
std::string phase, history;
std::mutex traceLock;

// Only internal stage labels, counters and elapsed times. No command, path or UI content.
void Trace(const std::string &stage, const std::string &event, bool begin=false)
{
    std::lock_guard<std::mutex> lock(traceLock);
    if (begin) {
        started=Clock::now();
        ++sequence;
    }
    phase=stage;
    const auto ms=std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now()-started).count();
    std::string line="#"+std::to_string(sequence)+" +"+std::to_string(ms)+"ms "+stage+" "+event;
    Audit("stage",line.c_str());
    history+=line+"\n";
    while (history.size()>1900) history.erase(0,history.find('\n')+1);
}
std::string Phase()
{
    std::lock_guard<std::mutex> lock(traceLock);
    return phase;
}
napi_value Diagnostics(napi_env env,napi_callback_info)
{
    std::lock_guard<std::mutex> lock(traceLock);
    return Text(env,history);
}
napi_value Mark(napi_env env,napi_callback_info info)
{
    napi_value arg;
    size_t count=1;
    int32_t code=-1;
    const char *labels[]={"解析开始","解析完成","解析失败","解析超时","展示成功","展示失败","展示超时","授权超时","执行总超时","用户停止","回传读取开始","回传读取完成","回传读取失败","回传读取超时","模型请求开始","模型请求超时","模型请求返回","申请","已获准","申请失败","已释放","释放失败，请检查系统通知","保活超时","模拟定位","模拟下载","关闭","下载通知不可用","后台定位未授予","定位释放失败","匹配开始","唯一匹配","没有匹配","存在歧义","回喂开始","回喂完成","回喂超时","模型未确认","窗口或节点变化","匹配超时"};
    if (napi_get_cb_info(env,info,&count,&arg,nullptr,nullptr)==napi_ok && count==1 &&
        napi_get_value_int32(env,arg,&code)==napi_ok && code>=0 && code<static_cast<int32_t>(sizeof(labels)/sizeof(labels[0]))) {
        const char *stage=code<=3?"解析":code<=6?"展示":code==7?"连接":code>=29?"节点定位":code>=17?"后台传输":code>=14?"模型请求":code>=10?"本地回传":nullptr;
        Trace(stage?stage:Phase(),labels[code],code==14);
    }
    return Text(env,"");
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
        if (home.empty()) home=dir;
        if (home!=dir) return Text(env,"沙箱目录不一致");
        connection="connecting";
        Trace("连接","开始",true);
    }
    Session().ConnectAsync("127.0.0.1",port,dir,[](const swshell::ConnectResult &r) {
        std::lock_guard<std::mutex> lock(mutex);
        if (connection!="connecting") return;
        if (r.ok) connection="connected";
        else if(r.reason=="connect_timeout") connection="调试握手超时（15 秒）";
        else if(r.reason=="auth_rejected") connection="系统拒绝调试授权";
        else if(r.reason=="unsupported_auth") connection="不支持此授权方式";
        else if(r.reason=="key_error") connection="本机调试密钥不可用";
        else if(r.reason=="not_running") connection="端口未提供无线调试服务";
        else connection="无线调试连接失败";
        Trace("连接",connection);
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

struct Failure { std::string reason; };
[[noreturn]] void Fail(const std::string &reason)
{
    const auto stage=Phase();
    Trace(stage,reason);
    throw Failure{stage+" · "+reason};
}
std::string Exec(const char *step,const std::string &cmd,unsigned timeout)
{
    Trace(step,"开始");
    if (cancelled) Fail("已停止");
    if (!Session().IsReady()) Fail("调试连接已断开");
    swshell::ExecResult r;
    const bool ok=Session().Exec(cmd,"",r,timeout);
    if (cancelled) Fail("已停止");
    if (!ok) {
        if (r.exitCode==-125) Fail("发送排队超时（10 秒）");
        if (r.exitCode==-124) Fail("命令超时（"+std::to_string(timeout)+" 秒）");
        if (r.exitCode==-130) Fail("已中断");
        if (!Session().IsReady()) Fail("调试连接已断开");
        Fail("通道发送失败");
    }
    Trace(step,"通道返回");
    return std::move(r.output);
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
                              t.action=="home" || t.action=="back" || t.action=="tree" || t.action=="screenshot" || t.action=="verify_tree" || t.action=="node_click");
}
int Focus(const Task &t, const char *step)
{
    std::string data=Exec(step,"id -u; pidof "+t.bundle+"; hidumper -s WindowManagerService -a '-a'",20);
    std::istringstream lines(data);
    std::string line;
    int uid=-1,pid=-1,focus=-1;
    if (!(lines>>uid) || uid!=2000) Fail("调试身份不是 uid 2000");
    if (!(lines>>pid) || pid<=0) Fail("目标包名未对应到运行中的进程");
    struct Window { int id,w,h; };
    std::vector<Window> matches;
    bool found=false;
    while (std::getline(lines,line)) {
        if (sscanf(line.c_str(),"Focus window: %d",&focus)==1) continue;
        int display,owner,win,type,mode,flag,z,orientation,x,y,w,h;
        if (sscanf(line.c_str(),"%*s %d %d %d %d %d %d %d %d [ %d %d %d %d",
            &display,&owner,&win,&type,&mode,&flag,&z,&orientation,&x,&y,&w,&h)!=12) continue;
        if (owner!=pid) continue;
        found=true;
        if (display==0 && type==1 && mode==1 && x==0 && y==0 && z>=0)
            matches.push_back({win,w,h});
    }
    if (focus<=0) Fail("无法识别前台焦点");
    if (!found) Fail("目标进程没有可识别窗口");
    if (matches.empty()) Fail("目标窗口未全屏显示");
    for (const auto &v:matches) if (v.id==focus) {
        if (t.x>=v.w || t.y>=v.h || t.ex>=v.w || t.ey>=v.h) Fail("坐标超出屏幕");
        return focus;
    }
    Fail("当前前台不是指定应用");
}
// Only the single native worker accesses the previous tree's window.
int treeWindow=-1;
std::string treeBundle;
std::string Execute(const Task &t)
{
    const bool follow=t.action=="verify_tree" || t.action=="node_click";
    if (!follow) { treeWindow=-1; treeBundle.clear(); }
    for(int i=0;!follow && i<60 && !cancelled;++i) std::this_thread::sleep_for(100ms);
    if (cancelled) return "已停止";
    int win=Focus(t,"前台核对");
    if (follow && (win!=treeWindow || treeBundle!=t.bundle)) Fail("目标窗口已变化，未点击");
    if (t.action=="tree" || t.action=="verify_tree" || t.action=="screenshot") {
        bool tree=t.action!="screenshot";
        auto stamp=std::chrono::system_clock::now().time_since_epoch().count();
        std::string path="/data/local/tmp/swai_ui_"+std::to_string(getpid())+"_"+std::to_string(stamp)+(tree?".json":".png");
        std::string cmd=tree ? "uitest dumpLayout -b "+t.bundle+" -p " : "uitest screenCap -p ";
        const auto response=Exec(tree?"控件树采集":"截图采集",
            "umask 077; if test -e "+path+"; then echo exists; elif "+cmd+path+
            " >/dev/null 2>&1; then if test -s "+path+"; then wc -c < "+path+
            "; else echo empty; fi; else echo failed; fi",90);
        if (response.find("exists")!=std::string::npos) Fail("输出路径已存在");
        if (response.find("failed")!=std::string::npos) Fail("uitest 命令失败");
        if (response.find("empty")!=std::string::npos) Fail("采集文件为空");
        size_t bytes=0;
        if (!(std::istringstream(response)>>bytes) || bytes==0) Fail("无法确认采集大小");
        if (bytes>8388608) Fail("采集超过 8 MiB");
        if (Focus(t,"采集后核对")!=win) Fail("窗口已切换，结果不显示");
        auto out=Exec("回传",std::string(tree?"cat ":"base64 -w 0 ")+path,120);
        if (out.empty()) Fail("未收到数据");
        if (!tree) {
            out.erase(std::remove_if(out.begin(),out.end(),[](char c){return c=='\n'||c=='\r';}),out.end());
            if (out.size()!=4*((bytes+2)/3)) Fail("截图数据长度不符");
        } else if (out.size()<bytes) Fail("控件树数据不完整");
        if (tree) { treeWindow=win; treeBundle=t.bundle; }
        return (tree?"tree:":"png:")+out;
    }
    std::string xy=std::to_string(t.x)+" "+std::to_string(t.y);
    std::string op;
    if(t.action=="input") op="text '"+t.text+"'";
    else if(t.action=="home") op="keyEvent Home";
    else if(t.action=="back") op="keyEvent Back";
    else if(t.action=="click" || t.action=="node_click") op="click "+xy;
    else op="swipe "+xy+" "+std::to_string(t.ex)+" "+std::to_string(t.ey)+" 900";
    auto out=Exec("手势或输入","uitest uiInput "+op+" && echo SWAI_UI_OK",30);
    if(out.find("SWAI_UI_OK")==std::string::npos || out.find("Error")!=std::string::npos)
        Fail("未收到系统确认，请核对目标界面");
    return "ok:系统已接收操作，请核对目标应用";
}
void Worker(Task t)
{
    std::string output;
    try { output=Execute(t); }
    catch(const Failure &e) { output=e.reason; }
    catch(...) { output=Phase()+" · 本机异常"; }
    std::lock_guard<std::mutex> lock(mutex);
    bool ok=output.rfind("ok:",0)==0 || output.rfind("png:",0)==0 || output.rfind("tree:",0)==0;
    if (!Audit(t.action,cancelled?"stop":ok?"received":"failed")) output="无法写入结束记录";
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
    ++taskId;
    if (t.action=="node_click" || t.action=="verify_tree") Trace("实时复核",t.action);
    else Trace("切换等待",t.action,true);
    running=true;
    cancelled=false;
    result.clear();
    try { std::thread(Worker,std::move(t)).detach(); } catch(...) { running=false; return Text(env,"无法启动 UI 任务"); }
    return Text(env,"");
}
napi_value Progress(napi_env env,napi_callback_info)
{
    std::lock_guard<std::mutex> lock(mutex);
    return Text(env,running?Phase():"ready:"+std::to_string(taskId));
}
napi_value Poll(napi_env env,napi_callback_info info)
{
    size_t count=1;
    napi_value arg;
    uint32_t id=0;
    if(napi_get_cb_info(env,info,&count,&arg,nullptr,nullptr)!=napi_ok || count!=1 ||
       napi_get_value_uint32(env,arg,&id)!=napi_ok) return Text(env,"");
    std::string output;
    {
        std::lock_guard<std::mutex> lock(mutex);
        if(running || cancelled || id!=taskId) return Text(env,"");
        output.swap(result);
    }
    return Text(env,output);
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
// Explicitly approved read-only fallback for a persisted document folder.
// Never run arbitrary commands, traverse links or read outside public documents.
napi_value ReadGranted(napi_env env,napi_callback_info info)
{
    napi_value args[2];
    size_t count=2;
    std::string dir,name;
    if(napi_get_cb_info(env,info,&count,args,nullptr,nullptr)!=napi_ok || count!=2 ||
       !Read(env,args[0],dir) || !Read(env,args[1],name) || name.empty() ||
       dir.rfind("/storage/Users/currentUser/",0)!=0 || name.find('/')!=std::string::npos ||
       name.front()=='.' || dir.find("/.")!=std::string::npos) return Text(env,"调试读取仅限已授权公共目录下的单个文件");
    std::string full=dir+"/"+name;
    for(unsigned char c:full) if(c<128 && !isalnum(c) && std::string(" /_.-").find(c)==std::string::npos)
        return Text(env,"文件名不适用于调试读取");
    if(!Session().IsReady()) return Text(env,"只读兜底未连接无线调试");
    swshell::ExecResult r;
    const std::string cmd="cd '"+dir+"' && test \"$(pwd -P)\" = '"+dir+"' && f='./"+name+
        "' && test -f \"$f\" && test ! -L \"$f\" && test \"$(wc -c < \"$f\")\" -le 65536 && printf 'SWAI_READ_OK:' && head -c 65536 \"$f\"";
    if(!Session().Exec(cmd,"",r,20)) return Text(env,r.exitCode==-124?"调试读取超时":"调试通道失败");
    if(r.output.rfind("SWAI_READ_OK:",0)!=0 || r.output.find('\0')!=std::string::npos)
        return Text(env,"只读兜底无法确认文件或内容过长");
    return Text(env,"ok:"+r.output.substr(13));
}
napi_value Init(napi_env env,napi_value exports)
{
    napi_property_descriptor props[]={
        {"readGranted",nullptr,ReadGranted,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"connect",nullptr,Connect,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"state",nullptr,State,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"schedule",nullptr,Schedule,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"poll",nullptr,Poll,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"progress",nullptr,Progress,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"mark",nullptr,Mark,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"diagnostics",nullptr,Diagnostics,nullptr,nullptr,nullptr,napi_default,nullptr},
        {"stop",nullptr,Stop,nullptr,nullptr,nullptr,napi_default,nullptr}
    };
    napi_define_properties(env,exports,9,props);
    return exports;
}
napi_module module={1,0,nullptr,Init,"swaiui",nullptr,{nullptr}};
}
extern "C" __attribute__((constructor)) void RegisterSwaiUi() { napi_module_register(&module); }
