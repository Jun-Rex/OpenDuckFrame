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

// exFAT and some network volumes lack an exclusive rename.
template<class Rename = decltype(&renameatx_np)>
inline Placement placeExclusive(NSURL *from, NSURL *to, Rename move = renameatx_np) {
    const char *src = from.fileSystemRepresentation, *dst = to.fileSystemRepresentation;
    if (!move(AT_FDCWD, src, AT_FDCWD, dst, RENAME_EXCL)) return Placement::saved;
    if (errno == EEXIST) return Placement::occupied;
    return unsupportedRename(errno) ? reserveAndRename(src, dst) : Placement::failed;
}

struct OutputFiles {
    bool protectSubtitles = false;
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
    Placement placeMovie(NSURL *src, NSURL *dst, bool replace, Rename move = renameatx_np) {
        if (!replace) return placeExclusive(movie, dst, move);
        if (!stillApproved(src, dst)) return Placement::occupied;
        return rename(movie.fileSystemRepresentation, dst.fileSystemRepresentation) == 0
            ? Placement::saved : Placement::failed;
    }

    template<class Place>
    NSURL *publishGroup(NSURL *src, NSURL *dst, Place place) {
        NSURL *parent = dst.URLByDeletingLastPathComponent;
        // Players may load an old subtitle even when this export has no sidecars.
        // Protect both "movie.ass" and "movie.language[ 2].ass" (also MKS).
        NSMutableSet<NSString *> *taken = nil;
        if (protectSubtitles) {
            auto names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:parent.path error:nil];
            if (!names) return nil;
            taken = [NSMutableSet set];
            for (NSString *name in names) {
                NSString *ext = name.pathExtension.lowercaseString;
                if (![ext isEqual:@"ass"] && ![ext isEqual:@"mks"]) continue;
                NSString *stem = name.stringByDeletingPathExtension.lowercaseString;
                [taken addObject:stem];
                // A language suffix can contain a space ("zh 2"), which
                // Foundation doesn't treat as a path extension.
                NSRange dot = [stem rangeOfString:@"." options:NSBackwardsSearch];
                if (dot.location != NSNotFound) [taken addObject:[stem substringToIndex:dot.location]];
            }
        }
        const bool replace = destinationHandle && stillApproved(src, dst);
        const bool available = replace || publication(source, initial, identity(dst)) == Publication::exclusive;
        for (NSUInteger n = available ? 1 : 2; ; ++n) @autoreleasepool {
            NSURL *candidate = n == 1 ? dst : [parent URLByAppendingPathComponent:numberedName(dst.lastPathComponent, n)];
            if ([taken containsObject:candidate.lastPathComponent.stringByDeletingPathExtension.lowercaseString]) continue;
            switch (place(candidate, n == 1 && replace)) {
                case Placement::saved: return candidate;
                case Placement::occupied: continue;
                case Placement::failed: return nil;
            }
        }
    }

    template<class Rename = decltype(&renameatx_np)>
    NSURL *publish(NSURL *src, NSURL *dst, Rename move = renameatx_np) {
        return publishGroup(src, dst, [&](NSURL *candidate, bool replace) {
            return placeMovie(src, candidate, replace, move);
        });
    }
};
} // namespace sp::offline
