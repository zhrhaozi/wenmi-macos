#include <sqlite3.h>
#include <stdint.h>
#include <stddef.h>
typedef struct { int64_t size, modified_ns, changed_ns; uint64_t device, inode; uint32_t flags, mode; int error; } WMFileInfo;
int wm_no_materialize(void);
WMFileInfo wm_file_info(const char *path);
int wm_volume_uuid(const char *path, uint64_t expected_device, char uuid_text[37]);
int wm_inflate(const unsigned char *src, size_t src_size, unsigned char *dst, size_t dst_size);
uint32_t wm_crc32(const unsigned char *data,size_t size);
uint64_t wm_resident_memory(int pid);
void wm_worker_limits(void);
int wm_extract_zip(const unsigned char *src,size_t src_size,const char *path,size_t expected,uint32_t expected_crc,int method);
void wm_release_memory(void);
