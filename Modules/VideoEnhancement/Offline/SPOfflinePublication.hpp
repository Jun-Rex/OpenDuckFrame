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
    NSArray<NSString *> *subtitleSuffixes = nil;
    FileID source{};
    std::optional<FileID> initial;
    NSFileHandle *destinationHandle = nil;
    NSNumber *(^reservedSibling)(NSURL *) = nil;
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
        // A player can load an old track even when this export has no sidecars.
        // Keep the boundaries and longest-movie rule in sync with Origin and
        // SPSubtitleAutoload. "Trip 2.zh.srt" belongs to "Trip 2.mkv" if present.
        NSMutableSet<NSString *> *taken = nil;
        NSMutableSet<NSString *> *owners = nil;
        NSMutableSet<NSString *> *otherContainers = nil;
        static NSCharacterSet *boundary = [NSCharacterSet characterSetWithCharactersInString:@".-_ ([（【"];
        if (protectSubtitles) {
            auto names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:parent.path error:nil];
            if (!names) return nil;
            NSString *prefix = dst.lastPathComponent.stringByDeletingPathExtension.lowercaseString.precomposedStringWithCanonicalMapping;
            static NSSet *movies = [NSSet setWithArray:[@"mkv mp4 m4v mov webm avi ts m2ts mts flv wmv mpg mpeg 3gp rm rmvb mxf dv av1 obu vvc h266 cavs dnxhd dnxhr" componentsSeparatedByString:@" "]];
            static NSSet *tracks = [NSSet setWithArray:@[@"ass", @"ssa", @"srt", @"vtt", @"mks"]];
            owners = [NSMutableSet set];
            otherContainers = [NSMutableSet set];
            NSMutableArray<NSString *> *subtitles = [NSMutableArray array];
            taken = [NSMutableSet set];
            auto regular = [parent](NSString *name) {
                struct stat st;
                return !stat([parent URLByAppendingPathComponent:name].fileSystemRepresentation, &st) && S_ISREG(st.st_mode);
            };
            for (NSString *name in names) {
                if ([name hasPrefix:@"."]) continue;
                NSString *lower = name.lowercaseString.precomposedStringWithCanonicalMapping;
                if (![lower hasPrefix:prefix]) continue;
                if ([movies containsObject:lower.pathExtension] && regular(name)) {
                    [owners addObject:lower.stringByDeletingPathExtension];
                    if (![lower.pathExtension isEqual:dst.pathExtension.lowercaseString])
                        [otherContainers addObject:lower.stringByDeletingPathExtension];
                }
                if (![tracks containsObject:lower.pathExtension]) continue;
                // Captions generated for a different container carry the full source filename.
                NSString *base = name.stringByDeletingPathExtension;
                NSRange ai = [base rangeOfString:@".ai." options:NSBackwardsSearch | NSCaseInsensitiveSearch];
                if ([lower.pathExtension isEqual:@"srt"] && ai.location != NSNotFound) {
                    NSString *owner = [base substringToIndex:ai.location];
                    if ([movies containsObject:owner.pathExtension.lowercaseString]) {
                        NSArray *tags = [[base substringFromIndex:NSMaxRange(ai)].lowercaseString componentsSeparatedByString:@"."];
                        static NSSet *languages = [NSSet setWithArray:NSLocale.ISOLanguageCodes];
                        bool valid = tags.count <= 2;
                        for (NSString *tag in tags)
                            valid &= [languages containsObject:tag] || [tag isEqual:@"zh-hans"] || [tag isEqual:@"zh-hant"];
                        if (valid) {
                            if ([owner.pathExtension.lowercaseString isEqual:dst.pathExtension.lowercaseString])
                                [taken addObject:owner.stringByDeletingPathExtension.lowercaseString.precomposedStringWithCanonicalMapping];
                            continue;
                        }
                    }
                }
                [subtitles addObject:lower.stringByDeletingPathExtension];
            }
            for (NSString * __strong stem in subtitles) {
                while (stem.length >= prefix.length) {
                    [taken addObject:stem];
                    if ([owners containsObject:stem]) break;
                    NSRange sep = [stem rangeOfCharacterFromSet:boundary options:NSBackwardsSearch];
                    if (sep.location == NSNotFound) break;
                    stem = [stem substringToIndex:sep.location];
                }
            }
        }
        const bool replace = destinationHandle && stillApproved(src, dst);
        const bool available = replace || publication(source, initial, identity(dst)) == Publication::exclusive;
        for (NSUInteger n = available ? 1 : 2; ; ++n) @autoreleasepool {
            NSURL *candidate = n == 1 ? dst : [parent URLByAppendingPathComponent:numberedName(dst.lastPathComponent, n)];
            NSString *base = candidate.lastPathComponent.stringByDeletingPathExtension.lowercaseString.precomposedStringWithCanonicalMapping;
            if ([taken containsObject:base] || (subtitleSuffixes.count && [otherContainers containsObject:base])) continue;
            // A new Film.en.ass would belong to an existing Film.en.mkv.
            // Select one free stem for the whole group before writing any files.
            bool shadowed = false;
            for (NSString *suffix in subtitleSuffixes) {
                NSString *track = [base stringByAppendingFormat:@".%@", suffix.stringByDeletingPathExtension.lowercaseString.precomposedStringWithCanonicalMapping];
                while (track.length > base.length) {
                    if ([owners containsObject:track]) { shadowed = true; break; }
                    NSRange sep = [track rangeOfCharacterFromSet:boundary options:NSBackwardsSearch];
                    track = [track substringToIndex:sep.location];
                }
                if (shadowed) break;
            }
            if (shadowed) continue;
            if (n > 1 && reservedSibling) {
                if (identity(candidate)) continue;
                NSNumber *held = reservedSibling(candidate);
                if (!held) return nil;
                if (held.boolValue) continue;
            }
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
