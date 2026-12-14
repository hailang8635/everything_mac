#include "DirectoryScan.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

int ms_validate_path(int fd, const char *path) {
    char actual[PATH_MAX];
    if (fcntl(fd, F_GETPATH, actual) == -1) {
        return errno;
    }
    if (strcmp(path, actual) == 0) {
        return 0;
    }

    // macOS may return the public path when a firmlink is opened through its Data-volume spelling.
    static const char data_prefix[] = "/System/Volumes/Data";
    const size_t prefix_length = sizeof(data_prefix) - 1;
    if (strncmp(path, data_prefix, prefix_length) == 0 && path[prefix_length] == '/' &&
        strcmp(path + prefix_length, actual) == 0) {
        return 0;
    }
    return ESTALE;
}

static int open_directory(const char *path, int *descriptor, struct stat *info) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) {
        return errno;
    }
    if (fstat(fd, info) != 0) {
        int error = errno;
        close(fd);
        return error;
    }

    // Reject a directory reached through a symlink introduced in an ancestor
    // while the scan was running. The root is canonicalized before it is added.
    int error = ms_validate_path(fd, path);
    if (error != 0) {
        close(fd);
        return error;
    }
    *descriptor = fd;
    return 0;
}

int ms_root_info(const char *path, dev_t *device, uint64_t *inode, bool *local_apfs,
                 char *mount_path, size_t mount_capacity, char *share, size_t share_capacity) {
    int fd;
    struct stat info;
    int error = open_directory(path, &fd, &info);
    if (error != 0) {
        return error;
    }
    struct statfs volume;
    if (fstatfs(fd, &volume) != 0) {
        error = errno;
    } else if (strlcpy(mount_path, volume.f_mntonname, mount_capacity) >= mount_capacity) {
        error = ENAMETOOLONG;
    } else {
        *device = info.st_dev;
        *inode = info.st_ino;
        if (!(volume.f_flags & MNT_LOCAL) &&
            (!strcmp(volume.f_fstypename, "smbfs") || !strcmp(volume.f_fstypename, "nfs") ||
             !strcmp(volume.f_fstypename, "afpfs") || !strcmp(volume.f_fstypename, "webdav"))) {
            if (strlcpy(share, volume.f_mntfromname, share_capacity) >= share_capacity) error = ENAMETOOLONG;
        }
        *local_apfs = (volume.f_flags & MNT_LOCAL) != 0 && strcmp(volume.f_fstypename, "apfs") == 0;
    }
    close(fd);
    return error;
}

static int vnode_kind(fsobj_type_t type) {
    switch (type) {
        case VREG: return MS_KIND_FILE;
        case VDIR: return MS_KIND_DIRECTORY;
        case VLNK: return MS_KIND_SYMLINK;
        default: return MS_KIND_OTHER;
    }
}

static int mode_kind(mode_t mode) {
    switch (mode & S_IFMT) {
        case S_IFREG: return MS_KIND_FILE;
        case S_IFDIR: return MS_KIND_DIRECTORY;
        case S_IFLNK: return MS_KIND_SYMLINK;
        default: return MS_KIND_OTHER;
    }
}

static bool finder_info_hidden(const unsigned char info[32]) {
    // The Finder flags are a big-endian word at offset eight; kIsInvisible is 0x4000.
    return (info[8] & 0x40) != 0;
}

static bool has_hidden_finder_info(int fd, const char *name) {
    struct attrlist attrs = { .bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_FNDRINFO };
    struct { uint32_t length; unsigned char info[32]; } result;
    return getattrlistat(fd, name, &attrs, &result, sizeof(result), FSOPT_NOFOLLOW) == 0 &&
           result.length == sizeof(result) && finder_info_hidden(result.info);
}

static int read_dirents(int fd, ms_entry_callback callback, void *context) {
    DIR *dir = fdopendir(fd);
    if (!dir) {
        int error = errno;
        close(fd);
        return error;
    }
    int error;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) {
            error = errno;
            break;
        }
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) {
            continue;
        }
        struct stat info;
        if (fstatat(dirfd(dir), entry->d_name, &info, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno == ENOENT) {
                continue; // Removed between enumeration and lookup.
            }
            error = errno;
            break;
        }
        ms_entry_info item = {
            .inode = info.st_ino,
            .size_bytes = S_ISREG(info.st_mode) ? info.st_size : -1,
            .modified = info.st_mtimespec,
            .changed = info.st_ctimespec,
            .accessed = info.st_atimespec,
            .kind = mode_kind(info.st_mode),
            .hidden = entry->d_name[0] == '.' || (info.st_flags & UF_HIDDEN) != 0 ||
                      has_hidden_finder_info(dirfd(dir), entry->d_name),
        };
        callback(entry->d_name, entry->d_namlen, &item, context);
    }
    closedir(dir);
    return error;
}

// Returned attributes are packed on four-byte boundaries, including file IDs.
static int emit_record(const unsigned char *record, size_t available, uint32_t *length,
                       ms_entry_callback callback, void *context) {
    attribute_set_t returned;
    attrreference_t reference;
    fsobj_type_t type;
    uint32_t flags;
    ms_entry_info item = { .size_bytes = -1 };
    size_t name_ref_offset = sizeof(*length) + sizeof(returned);
    size_t time_offset = name_ref_offset + sizeof(reference) + sizeof(type);
    size_t change_offset = time_offset + sizeof(item.modified);
    size_t access_offset = change_offset + sizeof(item.changed);
    size_t flags_offset = access_offset + sizeof(item.accessed);
    size_t fixed_size = flags_offset + sizeof(flags) + sizeof(item.inode);
    if (available < fixed_size) {
        return EIO;
    }
    memcpy(length, record, sizeof(*length));
    if (*length < fixed_size || *length > available) {
        return EIO;
    }
    memcpy(&returned, record + sizeof(*length), sizeof(returned));
    uint32_t required = ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME |
                        ATTR_CMN_ACCTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    if ((returned.commonattr & required) != required) {
        return ENOTSUP;
    }

    memcpy(&reference, record + name_ref_offset, sizeof(reference));
    memcpy(&type, record + name_ref_offset + sizeof(reference), sizeof(type));
    memcpy(&item.modified, record + time_offset, sizeof(item.modified));
    memcpy(&item.changed, record + change_offset, sizeof(item.changed));
    memcpy(&item.accessed, record + access_offset, sizeof(item.accessed));
    bool finder_hidden = false;
    if ((returned.commonattr & ATTR_CMN_FNDRINFO) != 0) {
        fixed_size += 32;
        if (*length < fixed_size) {
            return EIO;
        }
        finder_hidden = finder_info_hidden(record + flags_offset);
        flags_offset += 32;
    }
    memcpy(&flags, record + flags_offset, sizeof(flags));
    memcpy(&item.inode, record + flags_offset + sizeof(flags), sizeof(item.inode));
    item.kind = vnode_kind(type);
    if ((returned.fileattr & ATTR_FILE_DATALENGTH) != 0) {
        if (*length - fixed_size < sizeof(item.size_bytes)) {
            return EIO;
        }
        if (item.kind == MS_KIND_FILE) {
            memcpy(&item.size_bytes, record + fixed_size, sizeof(item.size_bytes));
        }
        fixed_size += sizeof(item.size_bytes);
    } else if (item.kind == MS_KIND_FILE) {
        return ENOTSUP;
    }
    int64_t name_offset = (int64_t)name_ref_offset + reference.attr_dataoffset;
    size_t name_size = reference.attr_length;
    if (name_offset < (int64_t)fixed_size || name_offset >= *length ||
        name_size < 2 || name_size > *length - (size_t)name_offset) {
        return EIO;
    }
    const char *name = (const char *)record + name_offset;
    if (name[name_size - 1] != '\0') {
        return EIO;
    }
    item.hidden = name[0] == '.' || (flags & UF_HIDDEN) != 0 || finder_hidden;
    callback(name, name_size - 1, &item, context);
    return 0;
}

int ms_read_children(const char *path, dev_t device, bool bulk, ms_entry_callback callback,
                     void *context) {
    int fd;
    struct stat info;
    int error = open_directory(path, &fd, &info);
    if (error != 0) {
        return error;
    }
    if (info.st_dev != device) {
        close(fd);
        return EXDEV;
    }
    if (!bulk) {
        return read_dirents(fd, callback, context);
    }

    struct attrlist attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME |
                      ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME |
                      ATTR_CMN_FNDRINFO | ATTR_CMN_FLAGS | ATTR_CMN_FILEID,
        .fileattr = ATTR_FILE_DATALENGTH,
    };
    const size_t buffer_size = 64 * 1024;
    unsigned char *buffer = malloc(buffer_size);
    if (!buffer) {
        close(fd);
        return ENOMEM;
    }

    for (;;) {
        int count = getattrlistbulk(fd, &attrs, buffer, buffer_size, 0);
        if (count < 0) {
            error = errno;
            break;
        }
        if (count == 0) {
            break;
        }
        size_t offset = 0;
        for (int item = 0; item < count; ++item) {
            uint32_t length;
            error = emit_record(buffer + offset, buffer_size - offset, &length,
                                callback, context);
            if (error != 0) {
                break;
            }
            offset += length;
        }
        if (error != 0) {
            break;
        }
    }

    free(buffer);
    close(fd);
    return error;
}
