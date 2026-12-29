// SPDX-License-Identifier: MIT
//
// One file for everything the pane stores and the daemon reads, plus the two
// files an earlier build kept apart (still read, never deleted).

#import "STStore.h"

#import <CoreFoundation/CoreFoundation.h>

#include <sys/stat.h>
#include <unistd.h>

static NSString *const STStoreNoteKey = @"_note";
static NSString *const STStoreNoteValue = @"不要删除";
static NSString *const STStoreProtectKey = @"protect";
static NSString *const STStoreStatusKey = @"status";

static NSString *STStoreLegacyProtectPath(void) {
    return @"/var/mobile/Library/Preferences/dev.pear.swaptune.protect.json";
}

static NSString *STStoreLegacyStatusPath(void) {
    return @"/var/mobile/Library/Preferences/dev.pear.swaptune.status.json";
}

NSString *STStorePath(void) {
    return @"/var/mobile/Library/Preferences/dev.pear.swaptune.settings.json";
}

static id STStoreJSON(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) {
        return nil;
    }
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

// A store that does not exist yet is seeded from what earlier builds left
// behind, so nothing a user chose before this file existed is lost.
NSMutableDictionary *STStoreRead(void) {
    id object = STStoreJSON(STStorePath());
    if ([object isKindOfClass:NSDictionary.class]) {
        return [(NSDictionary *)object mutableCopy];
    }
    NSMutableDictionary *store = [NSMutableDictionary dictionary];
    // Read as mobile, not as whoever runs this: the pane wrote these values and
    // the daemon runs as root, and only one of those two users has them.
    for (NSString *key in @[ @"capacity_mb", @"swap_all_apps" ]) {
        CFPropertyListRef value = CFPreferencesCopyValue(
            (__bridge CFStringRef)key, CFSTR("dev.pear.swaptune"),
            CFSTR("mobile"), kCFPreferencesAnyHost);
        if (value) {
            if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                store[key] = (__bridge NSNumber *)value;
            }
            CFRelease(value);
        }
    }
    id legacyProtect = STStoreJSON(STStoreLegacyProtectPath());
    if ([legacyProtect isKindOfClass:NSArray.class]) {
        store[STStoreProtectKey] = legacyProtect;
    }
    id legacyStatus = STStoreJSON(STStoreLegacyStatusPath());
    if ([legacyStatus isKindOfClass:NSDictionary.class]) {
        store[STStoreStatusKey] = legacyStatus;
    }
    return store;
}

BOOL STStoreWrite(NSMutableDictionary *store) {
    if (!store) {
        return NO;
    }
    // The file must say, in the file, that it is not to be deleted by hand.
    if (![store[STStoreNoteKey] isKindOfClass:NSString.class]) {
        store[STStoreNoteKey] = STStoreNoteValue;
    }
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:store
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    if (!data) {
        return NO;
    }
    NSString *path = STStorePath();
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *directory = path.stringByDeletingLastPathComponent;
    if (![manager fileExistsAtPath:directory]) {
        [manager createDirectoryAtPath:directory withIntermediateDirectories:YES
                            attributes:nil error:NULL];
    }
    BOOL wrote = [data writeToFile:path atomically:YES];
    if (!wrote) {
        // Root wrote it last and left it read-only for mobile: one mode fix.
        chmod(path.fileSystemRepresentation, 0644);
        wrote = [data writeToFile:path atomically:YES];
    }
    if (wrote) {
        chmod(path.fileSystemRepresentation, 0644);
        if (geteuid() == 0) {
            chown(path.fileSystemRepresentation, 501, 501);
        }
    }
    return wrote;
}

id STStoreSetting(NSString *key) {
    id value = STStoreRead()[key];
    return value;
}

BOOL STStoreSetSetting(NSString *key, id value) {
    if (!key) {
        return NO;
    }
    NSMutableDictionary *store = STStoreRead();
    if (value) {
        store[key] = value;
    } else {
        [store removeObjectForKey:key];
    }
    return STStoreWrite(store);
}

NSArray<NSString *> *STStoreProtected(void) {
    id list = STStoreRead()[STStoreProtectKey];
    if (![list isKindOfClass:NSArray.class]) {
        list = STStoreJSON(STStoreLegacyProtectPath());
    }
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    if ([list isKindOfClass:NSArray.class]) {
        for (id entry in (NSArray *)list) {
            if ([entry isKindOfClass:NSString.class]) {
                [identifiers addObject:entry];
            }
        }
    }
    return identifiers;
}

BOOL STStoreSetProtected(NSArray<NSString *> *identifiers) {
    // Sorted, so the pane and the tool write the same bytes for the same set
    // and a diff means a real change.
    NSArray *sorted = [(identifiers ?: @[]) sortedArrayUsingSelector:@selector(compare:)];
    NSMutableDictionary *store = STStoreRead();
    store[STStoreProtectKey] = sorted;
    return STStoreWrite(store);
}

NSDictionary *STStoreStatus(void) {
    id status = STStoreRead()[STStoreStatusKey];
    if (![status isKindOfClass:NSDictionary.class]) {
        status = STStoreJSON(STStoreLegacyStatusPath());
    }
    return [status isKindOfClass:NSDictionary.class] ? status : nil;
}

BOOL STStoreSetStatus(NSDictionary *status) {
    NSMutableDictionary *store = STStoreRead();
    if (status) {
        store[STStoreStatusKey] = status;
    } else {
        [store removeObjectForKey:STStoreStatusKey];
    }
    return STStoreWrite(store);
}
