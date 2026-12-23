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

} // namespace localtools
