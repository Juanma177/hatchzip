// The C interface of crates/ios (libhatchzip_ios.a). Every char* returned is
// a JSON document the caller frees with hz_string_free.
#ifndef HATCHZIP_H
#define HATCHZIP_H

#include <stdbool.h>
#include <stdint.h>

typedef struct HzProgress {
    // 0 idle, 1 opening, 2 checking volumes, 3 extracting.
    uint64_t phase;
    uint64_t done;
    uint64_t total;
    uint64_t archive_len;
    uint64_t reads_done;
    uint64_t reads_total;
} HzProgress;

void hz_progress(HzProgress *out);
void hz_stop(void);
void hz_string_free(char *s);

// Read only: what the archive holds and whether extracting it fits.
char *hz_inspect(const char *archive, const char *password, uint64_t keep_free);

// Blocking. existing: 0 refuse, 1 replace, 2 keep the files already there.
char *hz_extract(const char *archive, const char *password, bool keep_archive,
                 uint32_t existing, uint64_t keep_free);

#endif
