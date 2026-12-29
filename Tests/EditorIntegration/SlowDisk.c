// 응답이 느린 디스크 흉내. 이름에 "vr-slow-disk"가 든 경로를 메인 스레드에서 확인하면 기록하고 그만큼 늦춥니다.
// SlowDisk 검사에만 DYLD_INSERT_LIBRARIES로 끼웁니다.
#include <execinfo.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <unistd.h>

static volatile int armed, delay_ms, hits;

__attribute__((visibility("default"))) void slow_disk_arm(int on, int ms) { hits = 0; delay_ms = ms; armed = on; }
__attribute__((visibility("default"))) int slow_disk_hits(void) { return hits; }

static void touch(const char *call, const char *path) {
    if (!armed || !path || !pthread_main_np() || !strstr(path, "vr-slow-disk")) return;
    armed = 0;  // 기록하는 동안의 호출은 세지 않습니다.
    hits++;
    void *frames[128];
    int n = backtrace(frames, 128), shown = 0;
    char **names = backtrace_symbols(frames, n);
    printf("   메인 스레드 %s %s\n", call, strrchr(path, '/'));
    for (int i = 0; names && i < n && shown < 4; i++)
        if (strstr(names[i], "VAutoLang") || strstr(names[i], "VideoLingoCore")) { printf("      %s\n", names[i] + 4); shown++; }
    free(names);
    if (delay_ms) usleep(delay_ms * 1000);
    armed = 1;
}

#define SWAP(mine, real) __attribute__((used)) static struct { const void *a, *b; } swap_##real \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)mine, (const void *)real };
static int my_faccessat(int d, const char *p, int m, int f) { touch("faccessat", p); return faccessat(d, p, m, f); }
SWAP(my_faccessat, faccessat)
static int my_access(const char *p, int m) { touch("access", p); return access(p, m); }
SWAP(my_access, access)
static int my_stat(const char *p, struct stat *s) { touch("stat", p); return stat(p, s); }
SWAP(my_stat, stat)
static int my_lstat(const char *p, struct stat *s) { touch("lstat", p); return lstat(p, s); }
SWAP(my_lstat, lstat)
static int my_getattrlist(const char *p, void *a, void *b, size_t n, unsigned int o) { touch("getattrlist", p); return getattrlist(p, a, b, n, o); }
SWAP(my_getattrlist, getattrlist)
