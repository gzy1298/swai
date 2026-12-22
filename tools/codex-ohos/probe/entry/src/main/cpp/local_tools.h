// SPDX-License-Identifier: Apache-2.0
// All model paths are relative. Walk each directory by fd and never follow symlinks.
#include <dirent.h>
#include <sys/stat.h>
#include <sstream>
#include <thread>
#include <chrono>
#include <vector>
#include <algorithm>

namespace localtools {
struct Fd {
    int value;
    explicit Fd(int v):value(v) {}
    Fd(const Fd&)=delete;
    ~Fd(){ if(value>=0) close(value); }
    void reset(int v){ if(value>=0) close(value); value=v; }
};
bool Arg(napi_env env,napi_value arg,std::string &s)
{
    size_t n=0,got=0;
    if(napi_get_value_string_utf8(env,arg,nullptr,0,&n)!=napi_ok || n>16384) return false;
    std::vector<char> buf(n+1);
    if(napi_get_value_string_utf8(env,arg,buf.data(),buf.size(),&got)!=napi_ok || got!=n) return false;
    s.assign(buf.data(),n);
    return s.find('\0')==std::string::npos;
}
bool SafeName(const std::string &name)
{
    if(name.empty() || name[0]=='.' || name.size()>255 || name.find_first_of("/\\*?")!=std::string::npos) return false;
    std::string lower=name;
    for(char &c:lower) {
        if((unsigned char)c<32 || c==127) return false;
        if(c>='A' && c<='Z') c+=32;
    }
    for(auto word:{"auth.json","credential","token","id_rsa","id_ed25519",".pem",".p12",".key","password","cookie","secret"})
        if(lower.find(word)!=std::string::npos) return false;
    return true;
}
std::string Error(int code) { return "err:文件系统错误 "+std::to_string(code); }
using Sink = void (*)(const std::string &);
std::string Access(const std::string &root,const std::string &path,const std::string &op,const std::string &data,Sink emit=nullptr)
{
    if(root.empty() || root[0]!='/' || path.size()>1024 || (!path.empty() && (path[0]=='/' || path.back()=='/')))
        return "err:路径不符合要求";
    const int dirFlags=O_DIRECTORY|O_RDONLY|O_CLOEXEC|O_NOFOLLOW;
    Fd fd(open(root.c_str(),dirFlags));
    if(fd.value<0) return Error(errno);
    std::istringstream parts(path);
    std::string name;
    while(std::getline(parts,name,'/')) {
        if(!SafeName(name)) return "err:路径包含受限文件或无效分段";
        if(parts.eof() && op!="list") break;
        int sub=openat(fd.value,name.c_str(),dirFlags);
        if(sub<0) return Error(errno);
        fd.reset(sub);
    }
    if(op=="list") {
        DIR *d=fdopendir(fd.value);
        if(!d) return Error(errno);
        fd.value=-1;
        std::string out;
        int entries=0;
        for(;;) {
            errno=0;
            auto *item=readdir(d);
            if(!item) {
                int code=errno;
                closedir(d);
                if(code) return Error(code);
                break;
            }
            if(!SafeName(item->d_name) || item->d_type==DT_LNK) continue;
            if(++entries>100) { out+="…仅前100项"; closedir(d); break; }
            std::string row=std::string(item->d_name)+(item->d_type==DT_DIR?"/\n":"\n");
            if(emit) emit(row); else out+=row;
        }
        return "ok:"+(entries?out:"目录为空或无可显示项");
    }
    if(!SafeName(name)) return "err:请指定单个文件";
    if(op=="mkdir") return mkdirat(fd.value,name.c_str(),0700)==0?"ok:已新建目录":Error(errno);
    std::string backupName;
    const bool replace=op=="overwrite";
    if(op=="delete" || replace) {
        struct stat st{};
        if(fstatat(fd.value,name.c_str(),&st,AT_SYMLINK_NOFOLLOW)!=0) return Error(errno);
        if(!S_ISREG(st.st_mode) || st.st_nlink!=1) return "err:只能处理单个普通文件";
        if(replace && st.st_size>65536) return "err:不能覆盖超过64KiB的文件";
        // Move to a fresh sibling backup; never recursively unlink or clobber an old backup.
        auto stamp=std::chrono::system_clock::now().time_since_epoch().count();
        std::string folder=".swai-backup-"+std::to_string(stamp);
        if(mkdirat(fd.value,folder.c_str(),0700)!=0) return Error(errno);
        Fd backup(openat(fd.value,folder.c_str(),dirFlags));
        if(backup.value<0) return Error(errno);
        struct stat latest{};
        if(fstatat(fd.value,name.c_str(),&latest,AT_SYMLINK_NOFOLLOW)!=0 ||
           latest.st_dev!=st.st_dev || latest.st_ino!=st.st_ino || !S_ISREG(latest.st_mode))
            return "err:文件已变化，操作取消";
        if(renameat(fd.value,name.c_str(),backup.value,name.c_str())!=0) return Error(errno);
        if(!replace) return "ok:已移入同级备份目录 "+folder;
        backupName=folder;
    }
    if(op=="create" || replace) {
        Fd file(openat(fd.value,name.c_str(),O_WRONLY|O_CLOEXEC|O_NOFOLLOW|O_CREAT|O_EXCL,0600));
        if(file.value<0 && replace) return "err:新文件创建失败，原件在同级 "+backupName;
        if(file.value<0) return errno==EEXIST?"err:文件已存在，未覆盖":Error(errno);
        size_t off=0;
        while(off<data.size()) {
            ssize_t n=write(file.value,data.data()+off,data.size()-off);
            if(n<0 && errno==EINTR) continue;
            if(n<=0) return "err:写入未完成，已保留部分文件 "+backupName;
            off+=(size_t)n;
        }
        if(replace) return "ok:已覆盖，原件在同级 "+backupName;
        return "ok:已新建 "+name+" · "+std::to_string(off)+" 字节";
    }
    if(op!="read") return "err:不支持该操作";
    Fd file(openat(fd.value,name.c_str(),O_RDONLY|O_NONBLOCK|O_CLOEXEC|O_NOFOLLOW));
    if(file.value<0) return Error(errno);
    struct stat st{};
    if(fstat(file.value,&st)!=0 || !S_ISREG(st.st_mode) || st.st_nlink>1) return "err:仅支持普通文件";
    if(st.st_size>65536) return "err:文本超过64 KiB";
    std::string out;
    char buf[4096];
    for(;;) {
        ssize_t n=read(file.value,buf,sizeof(buf));
        if(n<0 && errno==EINTR) continue;
        if(n<0) return Error(errno);
        if(!n) break;
        out.append(buf,n);
        if(out.size()>65536 || out.find('\0')!=std::string::npos) return "err:非文本或内容过长";
    }
    return "ok:"+out;
}

napi_value File(napi_env env,napi_callback_info info)
{
    size_t count=4;
    napi_value args[4];
    std::string root,path,op,data;
    if(napi_get_cb_info(env,info,&count,args,nullptr,nullptr)!=napi_ok || count!=4 ||
       !Arg(env,args[0],root)||!Arg(env,args[1],path)||!Arg(env,args[2],op)||!Arg(env,args[3],data))
        return Text(env,"err:参数无效");
    return Text(env,Access(root,path,op,data));
}

std::mutex termLock;
std::atomic_bool halted{false};
bool active=false;
std::string pending;
void Emit(const std::string &piece)
{
    std::lock_guard<std::mutex> guard(termLock);
    if(pending.size()<65536) pending+=piece;
}
// Recheck the complete script at the native boundary. An unattended start
// must never reach a write, even if the page misclassifies a command.
bool Pipeline(std::string &line, std::vector<std::string> &filters)
{
    if(line.rfind("write ",0)==0) return true;
    auto cut=line.find('|');
    if(cut==std::string::npos) return true;
    if(line.back()=='|' || !(line.rfind("ls",0)==0 || line.rfind("cat ",0)==0 || line.rfind("echo ",0)==0)) return false;
    std::istringstream tail(line.substr(cut+1));
    line.erase(cut);
    line.erase(line.find_last_not_of(' ')+1);
    std::string f;
    while(std::getline(tail,f,'|')) {
        auto pos=f.find_first_not_of(' ');
        if(pos==std::string::npos || filters.size()>=6) return false;
        f.erase(0,pos);
        f.erase(f.find_last_not_of(' ')+1);
        if(f.rfind("head ",0)==0 || f.rfind("tail ",0)==0) {
            auto n=f.substr(5);
            if(n.empty() || n.size()>3 || n.find_first_not_of("0123456789")!=std::string::npos || atoi(n.c_str())<1) return false;
        } else if(f!="wc -l" && f!="sort" && f!="uniq" && f.rfind("grep ",0)!=0) return false;
        filters.push_back(f);
    }
    return true;
}
std::string Filter(std::string input,const std::string &f)
{
    std::istringstream stream(input);
    std::string row;
    std::vector<std::string> rows;
    while(std::getline(stream,row)) {
        if(f.rfind("grep ",0)!=0 || row.find(f.substr(5))!=std::string::npos) rows.push_back(row);
    }
    if(f=="wc -l") return std::to_string(rows.size());
    if(f=="sort") std::sort(rows.begin(),rows.end());
    if(f=="uniq") rows.erase(std::unique(rows.begin(),rows.end()),rows.end());
    if(f.rfind("head ",0)==0 || f.rfind("tail ",0)==0) {
        const auto n=static_cast<size_t>(atoi(f.c_str()+5));
        if(rows.size()>n) {
            if(f[0]=='h') rows.resize(n);
            else rows.erase(rows.begin(),rows.end()-n);
        }
    }
    std::string out;
    for(const auto &s:rows) out+=s+"\n";
    return out;
}
std::string limited(const std::string &s)
{
    if(s.size()<=8192) return s;
    size_t n=8192;
    while(n && (s[n]&0xc0)==0x80) --n;
    return s.substr(0,n)+"\n[输出已截断]";
}
int code=0;
std::string errorOutput;
std::chrono::steady_clock::time_point commandStart;
bool AllowedScript(const std::string &script, bool mayWrite)
{
    std::istringstream lines(script);
    std::string line;
    unsigned steps=0, writes=0;
    while(std::getline(lines,line)) {
        if(line.empty() || ++steps>12) return false;
        for(unsigned char c:line) if(c<32 || c==127) return false;
        std::vector<std::string> filters;
        if(!Pipeline(line,filters)) return false;
        const auto i=line.find(' ');
        const auto op=line.substr(0,i);
        const auto arg=i==std::string::npos?"":line.substr(i+1);
        if(op=="echo" || line=="pwd" || line=="ls" || line=="ls .") continue;
        if(op=="sleep") {
            if(arg.empty() || arg.size()>2 || arg.find_first_not_of("0123456789")!=std::string::npos ||
               atoi(arg.c_str())<1 || atoi(arg.c_str())>20) return false;
            continue;
        }
        if(op=="mkdir" || op=="touch" || op=="write") {
            if(!mayWrite || ++writes>1) return false;
        } else if(op!="ls" && op!="cat") return false;
        const auto split=arg.find(' ');
        if(op=="write" && (split==std::string::npos || split+1==arg.size())) return false;
        const auto path=op=="write"?arg.substr(0,split):arg;
        if(path.empty() || path.back()=='/' || path.size()>1024 ||
           path.find_first_of("<>;&|`$\"'")!=std::string::npos) return false;
        std::istringstream parts(path);
        std::string name;
        while(std::getline(parts,name,'/')) if(!SafeName(name)) return false;
    }
    return steps!=0 && (mayWrite ? writes==1 : writes==0);
}
void Terminal(std::string home,std::string script)
{
    const auto root=home+"/workspace";
    std::istringstream lines(script);
    std::string line;
    int steps=0;
    bool failed=false;
    while(!halted && std::getline(lines,line)) {
        if(line.empty()) continue;
        if(++steps>12) { Emit("最多12行\n"); failed=true; break; }
        std::vector<std::string> filters;
        if(!Pipeline(line,filters)) {failed=true; break;}
        {std::lock_guard<std::mutex> lock(termLock); commandStart=std::chrono::steady_clock::now();}
        const size_t i=line.find(' ');
        const auto op=line.substr(0,i);
        const auto arg=i==std::string::npos?"":line.substr(i+1);
        // op is allowlisted. Never log arguments, paths, file names or output.
        if(!Audit(Job{home,"","",15},op.c_str())) {
            errorOutput="终端日志不可用，未继续执行";
            failed=true;
            break;
        }
        if(halted) break;
        std::string result;
        if(op=="pwd" && arg.empty()) result="ok:"+root;
        else if(op=="echo") result="ok:"+arg;
        else if(op=="ls") {
            result=Access(root,arg=="."?"":arg,"list","");
            if(result=="ok:目录为空或无可显示项") result="ok:";
        }
        else if(op=="cat") result=Access(root,arg,"read","");
        else if(op=="mkdir") result=Access(root,arg,"mkdir","");
        else if(op=="touch") result=Access(root,arg,"create","");
        else if(op=="write" && arg.find(' ')!=std::string::npos)
            result=Access(root,arg.substr(0,arg.find(' ')),"create",arg.substr(arg.find(' ')+1));
        else if(op=="sleep" && !arg.empty() && arg.size()<=2 && arg.find_first_not_of("0123456789")==std::string::npos) {
            const int seconds=atoi(arg.c_str());
            if(seconds>20) result="err:单次等待不能超过20秒";
            else {
                for(int k=0;k<seconds*10 && !halted;++k) std::this_thread::sleep_for(std::chrono::milliseconds(100));
                continue;
            }
        } else result="err:不支持的命令或参数";
        failed=result.rfind("err:",0)==0;
        if(failed) { errorOutput=limited(result.substr(4)); break; }
        auto out=result.substr(3);
        for(const auto &f:filters) out=Filter(out,f);
        if(!filters.empty() && filters.back().rfind("grep ",0)==0 && out.empty()) {
            failed=true;errorOutput="未找到匹配";break;
        }
        if(!out.empty()) Emit(limited(out)+(out.back()=='\n'?"":"\n"));
    }
    std::lock_guard<std::mutex> lock(termLock);
    if(code!=124) code=halted?130:failed?1:0;
    active=false;
}
napi_value Term(napi_env env,napi_callback_info info)
{
    size_t count=3;
    napi_value args[3];
    std::string op,dir,script;
    if(napi_get_cb_info(env,info,&count,args,nullptr,nullptr)!=napi_ok || count!=3 ||
       !Arg(env,args[0],op)||!Arg(env,args[1],dir)||!Arg(env,args[2],script)) return Text(env,"终端参数无效");
    std::lock_guard<std::mutex> lock(termLock);
    if(op=="stop") { halted=true; return Text(env,""); }
    if(op=="error") return Text(env,active?"":errorOutput);
    if(op=="poll") {
        if(active && std::chrono::steady_clock::now()-commandStart>std::chrono::seconds(25)) {
            halted=true; code=124;
            return Text(env,"124:单条命令超时");
        }
        std::string chunk;
        chunk.swap(pending);
        return Text(env,(active?"run:":std::to_string(code)+":")+chunk);
    }
    if(active || (op!="start" && op!="startWrite") || dir.empty() || dir[0]!='/' || script.empty()) return Text(env,"终端忙或参数无效");
    if(!AllowedScript(script,op=="startWrite")) return Text(env,"命令或审批范围不符，整次未执行");
    pending.clear();
    commandStart=std::chrono::steady_clock::now();
    errorOutput.clear();
    code=0;
    active=true;
    halted=false;
    try { std::thread(Terminal,dir,script).detach(); }
    catch(...) { active=false; return Text(env,"无法启动终端线程"); }
    return Text(env,"");
}
} // namespace localtools
