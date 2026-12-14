#ifndef DIRECTORY_SCAN_H
#define DIRECTORY_SCAN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <time.h>

enum {
    MS_KIND_FILE = 1,
    MS_KIND_DIRECTORY = 2,
    MS_KIND_SYMLINK = 3,
    MS_KIND_OTHER = 4,
};

typedef struct {
    uint64_t inode;
    int64_t size_bytes; // Negative for entries without a regular-file size.
    struct timespec modified;
    struct timespec changed;
    struct timespec accessed;
    int kind;
    bool hidden;
} ms_entry_info;

typedef void (*ms_entry_callback)(const char *name, size_t length,
                                  const ms_entry_info *info, void *context);

// Returns an errno if the descriptor no longer resolves to the requested path.
int ms_validate_path(int fd, const char *path);

int ms_root_info(const char *path, dev_t *device, uint64_t *inode, bool *local_apfs,
                 char *mount_path, size_t mount_capacity, char *share, size_t share_capacity);

// A nonzero errno invalidates all entries delivered by this call.
int ms_read_children(const char *path, dev_t device, bool bulk, ms_entry_callback callback,
                     void *context);

#endif
