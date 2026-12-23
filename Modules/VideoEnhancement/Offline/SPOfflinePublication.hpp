#pragma once
#import "SPOfflinePolicy.hpp"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace sp::offline {
inline std::optional<FileID> identity(NSURL *url, bool follow = false) {
    struct stat st;
    if ((follow ? stat : lstat)(url.fileSystemRepresentation, &st)) return {};
    return FileID{st.st_dev, st.st_ino};
}

inline bool unsupportedRename(int error) {
    return error == ENOTSUP || error == EINVAL;
}

enum class Placement { saved, occupied, failed };

inline Placement reserveAndRename(const char *from, const char *to) {
    int fd = open(to, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return errno == EEXIST ? Placement::occupied : Placement::failed;

    struct stat reserved;
    bool identified = !fstat(fd, &reserved);
    bool closed = close(fd) == 0;
    if (!identified) return Placement::failed;

    // The name can be exchanged or written after close. Only replace or remove
    // the empty regular file that we created with O_EXCL.
    auto isPlaceholder = [&](const struct stat &current) {
        return S_ISREG(current.st_mode) && current.st_size == 0 &&
               current.st_dev == reserved.st_dev && current.st_ino == reserved.st_ino;
    };
    struct stat current;
    if (lstat(to, &current)) return errno == ENOENT ? Placement::occupied : Placement::failed;
    if (!isPlaceholder(current)) return Placement::occupied;
    if (closed && !rename(from, to)) return Placement::saved;
    if (!lstat(to, &current) && isPlaceholder(current)) unlink(to);
    return Placement::failed;
}

struct OutputFiles {
    FileID source{};
    std::optional<FileID> initial;
    NSFileHandle *destinationHandle = nil;
    NSURL *directory = nil;
    NSURL *movie = nil;

    NSError *snapshot(SPOfflineRequest *request);
    NSError *prepare(SPOfflineRequest *request);

    bool stillApproved(NSURL *src, NSURL *dst) const {
        struct stat approved;
        if (fstat(destinationHandle.fileDescriptor, &approved) || !S_ISREG(approved.st_mode)) return false;
        FileID pinned{approved.st_dev, approved.st_ino};
        return pinned == initial && pinned != source && pinned != identity(src, true) && pinned == identity(dst);
    }

    template<class Rename = decltype(&renameatx_np)>
    NSURL *publish(NSURL *src, NSURL *dst, Rename move = renameatx_np) {
        const char *from = movie.fileSystemRepresentation;
        if (destinationHandle && stillApproved(src, dst))
            return rename(from, dst.fileSystemRepresentation) == 0 ? dst : nil;
        // Every other name must be new. exFAT and network volumes lack an exclusive rename.
        const bool free = publication(source, initial, identity(dst)) == Publication::exclusive;
        NSURL *parent = dst.URLByDeletingLastPathComponent;
        for (NSUInteger n = free ? 1 : 2; ; ++n) @autoreleasepool {
            NSURL *candidate = n == 1 ? dst : [parent URLByAppendingPathComponent:numberedName(dst.lastPathComponent, n)];
            const char *path = candidate.fileSystemRepresentation;
            if (!move(AT_FDCWD, from, AT_FDCWD, path, RENAME_EXCL)) return candidate;
            if (errno == EEXIST) continue;
            if (!unsupportedRename(errno)) return nil;
            switch (reserveAndRename(from, path)) {
                case Placement::saved: return candidate;
                case Placement::occupied: continue;
                case Placement::failed: return nil;
            }
        }
    }
};
} // namespace sp::offline
