#include "attributes.h"
#include <errno.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/resource.h>
#include <unistd.h>

int64_t hf_private_size(const char *path) {
    struct attrlist request;
    memset(&request, 0, sizeof request);
    request.bitmapcount = ATTR_BIT_MAP_COUNT;
    request.commonattr = ATTR_CMN_RETURNED_ATTRS;
    request.forkattr = ATTR_CMNEXT_PRIVATESIZE;
    struct __attribute__((packed, aligned(4))) {
        uint32_t length;
        attribute_set_t returned;
        int64_t size;
    } reply;
    memset(&reply, 0, sizeof reply);
    if (getattrlist(path, &request, &reply, sizeof reply, FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW) != 0) return -1;
    if (!(reply.returned.forkattr & ATTR_CMNEXT_PRIVATESIZE)) return -1;
    return reply.size;
}

int hf_set_creation_time(int fd, struct timespec created) {
    struct attrlist request;
    memset(&request, 0, sizeof request);
    request.bitmapcount = ATTR_BIT_MAP_COUNT;
    request.commonattr = ATTR_CMN_CRTIME;
    return fsetattrlist(fd, &request, &created, sizeof created, 0) == 0 ? 0 : errno;
}

int hf_never_download_placeholders(void) {
    return setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                          IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 ? 0 : errno;
}
