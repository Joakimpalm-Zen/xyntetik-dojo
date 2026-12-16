#define _GNU_SOURCE
#include "CBockaLinux.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>

int bocka_rename_exclusive(const char *from, const char *to) {
    if (renameat2(AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) == 0) {
        return 0;
    }

    int error = errno;
    return (error == ENOSYS || error == EINVAL) ? ENOTSUP : error;
}
