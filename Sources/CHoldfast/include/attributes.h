#ifndef HF_ATTRIBUTES_H
#define HF_ATTRIBUTES_H
#include <stdint.h>
#include <time.h>

/// Bytes that deleting this file would free (excludes blocks shared with APFS clones), or -1 if unknown.
int64_t hf_private_size(const char *path);

/// Sets the creation date. Returns 0 or errno.
int hf_set_creation_time(int fd, struct timespec created);

/// Makes reads of iCloud-style placeholder files fail instead of downloading them. Returns 0 or errno.
int hf_never_download_placeholders(void);
#endif
