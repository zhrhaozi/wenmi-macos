#include "CPlatform.h"
#include <sys/stat.h>
#include <sys/attr.h>
#include <uuid/uuid.h>
#include <sys/resource.h>
#include <libproc.h>
#include <errno.h>
#include <zlib.h>
#include <unistd.h>
int wm_no_materialize(void) { return setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF); }
WMFileInfo wm_file_info(const char *path) {
    struct stat s; WMFileInfo r = {0};
    if (lstat(path, &s) != 0) { r.error = errno; return r; }
    r.size = s.st_size; r.modified_ns = s.st_mtimespec.tv_sec * 1000000000LL + s.st_mtimespec.tv_nsec;
    r.changed_ns = s.st_ctimespec.tv_sec * 1000000000LL + s.st_ctimespec.tv_nsec;
    r.device = s.st_dev; r.inode = s.st_ino; r.flags = s.st_flags; r.mode = s.st_mode;
    return r;
}
int wm_volume_uuid(const char *path, uint64_t expected_device, char uuid_text[37]) {
    struct attrlist attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_DEVID,
        .volattr = ATTR_VOL_INFO | ATTR_VOL_UUID
    };
    struct { uint32_t length; dev_t device; uuid_t uuid; } reply = {0};
    if (getattrlist(path, &attrs, &reply, sizeof(reply), FSOPT_NOFOLLOW) != 0 ||
        reply.length != sizeof(reply) || (uint64_t)reply.device != expected_device ||
        uuid_is_null(reply.uuid)) return 0;
    uuid_unparse_lower(reply.uuid, uuid_text);
    return 1;
}
int wm_inflate(const unsigned char *src, size_t src_size, unsigned char *dst, size_t dst_size) {
    z_stream z = {0}; z.next_in = (Bytef *)src; z.avail_in = (uInt)src_size; z.next_out = dst; z.avail_out = (uInt)dst_size;
    if (inflateInit2(&z, -MAX_WBITS) != Z_OK) return -1;
    int result = inflate(&z, Z_FINISH); inflateEnd(&z);
    return result == Z_STREAM_END && z.total_out == dst_size ? 0 : -1;
}
uint32_t wm_crc32(const unsigned char *data,size_t size) {return (uint32_t)crc32(0,data,(uInt)size);}
uint64_t wm_resident_memory(int pid) {
    struct proc_taskinfo t; int n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, sizeof(t));
    uint64_t total = n == sizeof(t) ? t.pti_resident_size : 0;
    int children[128]; int count = proc_listchildpids(pid, children, sizeof(children));
    if (count > 0) for (int i = 0; i < count / (int)sizeof(int) && i < 128; i++) if (children[i] > 0 && children[i] != pid) total += wm_resident_memory(children[i]);
    return total;
}
void wm_worker_limits(void) {
    wm_no_materialize(); setpriority(PRIO_PROCESS, 0, 15);
    struct rlimit cpu = {120, 125}; setrlimit(RLIMIT_CPU, &cpu);
    struct rlimit files = {384ULL*1024*1024, 384ULL*1024*1024}; setrlimit(RLIMIT_FSIZE, &files);
}
#include <stdio.h>
#include <malloc/malloc.h>
int wm_extract_zip(const unsigned char *src,size_t src_size,const char *path,size_t expected,uint32_t expected_crc,int method) {
    FILE *f=fopen(path,"wb"); if(!f) return -1;
    unsigned char buffer[65536]; size_t total=0; uLong crc=crc32(0,NULL,0); int result=0;
    if(method==0) {
        if(src_size!=expected) result=-2;
        for(size_t i=0;!result && i<src_size;i+=sizeof(buffer)) {
            size_t n=src_size-i<sizeof(buffer)?src_size-i:sizeof(buffer);
            if(fwrite(src+i,1,n,f)!=n) {result=-1;break;}
            crc=crc32(crc,src+i,(uInt)n);total+=n;
        }
    } else if(method==8) {
        z_stream z={0};z.next_in=(Bytef *)src;z.avail_in=(uInt)src_size;
        if(inflateInit2(&z,-MAX_WBITS)!=Z_OK) result=-2;
        else {
            int code=Z_OK;
            while(code==Z_OK) {
                z.next_out=buffer;z.avail_out=sizeof(buffer);code=inflate(&z,Z_NO_FLUSH);
                size_t n=sizeof(buffer)-z.avail_out;total+=n;
                if(total>expected) {result=-2;break;}
                if(fwrite(buffer,1,n,f)!=n) {result=-1;break;}
                crc=crc32(crc,buffer,(uInt)n);
            }
            if(code!=Z_STREAM_END || z.total_in!=src_size) result=-2;
            inflateEnd(&z);
        }
    } else result=-2;
    if(total!=expected || crc!=expected_crc) result=-2;
    if(fclose(f)!=0) result=-1;
    if(result) unlink(path);
    return result;
}
void wm_release_memory(void) {malloc_zone_pressure_relief(NULL,0);}
