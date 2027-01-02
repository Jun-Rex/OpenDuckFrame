#pragma once
#import "SPOfflinePolicy.hpp"
#include <sys/stat.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

namespace sp::offline {
inline NSDictionary *sourceRecord(NSURL *source) {
    struct stat st;
    if (stat(source.fileSystemRepresentation, &st)) return nil;
    return @{@"source":source.path, @"inode":@(st.st_ino), @"size":@(st.st_size),
             @"mtime":@(st.st_mtimespec.tv_sec), @"nsec":@(st.st_mtimespec.tv_nsec)};
}

inline NSDictionary *recipe(NSURL *source, NSURL *destination, SPOfflineRate rate, NSInteger slow,
                            double start, double duration, SPOfflineUpscale upscale, SPOfflineCodec codec,
                            SPOfflineCleanup cleanup = SPOfflineCleanupNone, bool animation = false,
                            NSString *fingerprint = nil, bool dynamic = false, bool portrait = false) {
    NSMutableDictionary *key = [sourceRecord(source) mutableCopy];
    [key addEntriesFromDictionary:@{@"target":destination.path, @"rate":@(rate),
             @"slow":@(slow), @"start":@(start), @"duration":@(duration), @"upscale":@(upscale), @"codec":@(codec), @"cleanup":@(cleanup)}];
    if (dynamic) key[@"dynamicMetadata"] = @YES;
    if (animation) key[@"animation"] = @YES; // Absent otherwise, so earlier checkpoints still match.
    if (portrait) key[@"portrait"] = @YES; // Parts saved through 0.32 flicker, are smaller or were enlarged another way.
    if (fingerprint.length) key[@"sourceSHA256"] = fingerprint;
    return key;
}

inline bool expired(double age) { return age >= 7 * 86400; }

inline NSDictionary *timeRecord(CMTime time) {
    return CFBridgingRelease(CMTimeCopyAsDictionary(time, nullptr));
}

inline CMTime recordedTime(NSDictionary *value) {
    return CMTimeMakeFromDictionary((__bridge CFDictionaryRef)value);
}

struct Checkpoints {
    NSURL *directory = nil;
    NSFileHandle *lease = nil;
    NSDictionary *settings = nil;
    NSMutableArray<NSDictionary *> *parts = nil;
    int64_t bytes = 0;

    NSURL *segment(NSUInteger index) const {
        return [directory URLByAppendingPathComponent:[NSString stringWithFormat:@"%lu.mov", (unsigned long)index]];
    }

    NSURL *metadata(NSUInteger index) const {
        return [segment(index).URLByDeletingPathExtension URLByAppendingPathExtension:@"dynamic"];
    }

    void removeSegment(NSUInteger index) const {
        [NSFileManager.defaultManager removeItemAtURL:segment(index) error:nil];
        [NSFileManager.defaultManager removeItemAtURL:metadata(index) error:nil];
    }

    CMTime next(CMTime start) const { return parts.count ? recordedTime(parts.lastObject[@"end"]) : start; }
    CMTime rewind(CMTime start) const { return parts.count ? recordedTime(parts.lastObject[@"rewind"]) : start; }
    bool complete() const { return [parts.lastObject[@"complete"] boolValue]; }
    bool dynamicMetadata() const {
        for (NSDictionary *part in parts) if ([part[@"dynamic"] boolValue]) return true;
        return false;
    }

    // Concurrent CLI exports and expiry must never claim a live job's directory.
    static NSFileHandle *claim(NSURL *url) {
        int fd = open(url.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) return nil;
        if (flock(fd, LOCK_EX | LOCK_NB)) { close(fd); return nil; }
        return [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    }

    // Removes what an export wrote. Anything else keeps its folder.
    static void discard(NSURL *folder) {
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSURL *url in [fm contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil options:0 error:nil])
            if ([url.lastPathComponent rangeOfString:@"^(\\d+\\.(mov|dynamic|ass|mks)|export\\.(mov|mp4)|progress\\.plist)$"
                                             options:NSRegularExpressionSearch].location != NSNotFound)
                [fm removeItemAtURL:url error:nil];
        rmdir(folder.fileSystemRepresentation);
    }

    bool openFor(NSURL *target, NSDictionary *key) {
        if (!key) return false;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *parent = target.URLByDeletingLastPathComponent;
        settings = key;
        for (NSURL *url in [fm contentsOfDirectoryAtURL:parent includingPropertiesForKeys:nil options:0 error:nil]) {
            NSString *name = url.lastPathComponent;
            if (![name hasPrefix:@".odf-"] || ![name hasSuffix:@".progress"] || name.length != 50) continue;
            // A part someone saved from an interrupted export can itself be the source.
            if ([key[@"source"] hasPrefix:[url.path stringByAppendingString:@"/"]]) continue;
            NSFileHandle *owner = claim(url);
            if (!owner) continue;
            NSURL *record = [url URLByAppendingPathComponent:@"progress.plist"];
            NSDictionary *state = [NSDictionary dictionaryWithContentsOfURL:record error:nil];
            NSDictionary *saved = state[@"settings"];
            NSDate *date = [fm attributesOfItemAtPath:url.path error:nil].fileModificationDate;
            bool same = [saved[@"target"] isEqual:key[@"target"]];
            if (expired(-date.timeIntervalSinceNow) || (same && ![saved isEqual:key])) {
                discard(url);
                continue;
            }
            if (!same || directory) continue;
            directory = url;
            lease = owner;
            parts = [state[@"parts"] mutableCopy];
            // Include a possible uncommitted segment after the recorded tail.
            removeSegment(parts.count);
            for (NSUInteger i = 0; i < parts.count; ++i) {
                int64_t length = [fm attributesOfItemAtPath:segment(i).path error:nil].fileSize;
                uint64_t side = [parts[i][@"metadataBytes"] unsignedLongLongValue];
                if (!length || length != [parts[i][@"bytes"] longLongValue] ||
                    (side && side != [fm attributesOfItemAtPath:metadata(i).path error:nil].fileSize) ||
                    ([parts[i][@"dynamic"] boolValue] && !parts[i][@"metadataBytes"])) {
                    if (!discardFrom(i)) return false;
                    break;
                }
                bytes += length + side;
            }
        }
        if (directory) return true;
        NSString *name = [NSString stringWithFormat:@".odf-%@.progress", NSUUID.UUID.UUIDString];
        NSURL *url = [parent URLByAppendingPathComponent:name isDirectory:YES];
        if (![fm createDirectoryAtURL:url withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:nil])
            return false;
        directory = url;
        lease = claim(url);
        parts = [NSMutableArray array];
        return lease && save();
    }

    bool discardFrom(NSUInteger index) {
        for (NSUInteger i = index; i < parts.count; ++i)
            removeSegment(i);
        [parts removeObjectsInRange:NSMakeRange(index, parts.count-index)];
        bytes = 0;
        for (NSDictionary *part in parts) bytes += [part[@"bytes"] longLongValue] + [part[@"metadataBytes"] longLongValue];
        return save();
    }

    bool save() const {
        NSURL *record = [directory URLByAppendingPathComponent:@"progress.plist"];
        if (![@{@"settings":settings, @"parts":parts} writeToURL:record atomically:YES]) return false;
        // Flush the new index after its segment so a power loss cannot advance only the index.
        int fd = open(record.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
        if (fd < 0) return false;
        bool flushed = !fsync(fd);
        close(fd);
        return flushed;
    }

    static int64_t flush(NSURL *url) {
        int fd = open(url.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
        if (fd < 0) return 0;
        struct stat st;
        bool flushed = !fsync(fd) && !fstat(fd, &st);
        close(fd);
        return flushed ? st.st_size : 0;
    }

    bool commit(CMTime start, CMTime end, CMTime rewind, bool complete, bool dropped = false, bool hasMetadata = false) {
        int64_t length = flush(segment(parts.count));
        int64_t side = hasMetadata ? flush(metadata(parts.count)) : 0;
        if (!length || (hasMetadata && !side)) return false;
        [parts addObject:@{@"start":timeRecord(start), @"end":timeRecord(end), @"rewind":timeRecord(rewind),
                           @"complete":@(complete), @"bytes":@(length), @"dynamic":@(dropped), @"metadataBytes":@(side)}];
        bytes += length + side;
        return save();
    }
};
}
