// SwapTune preferences pane: the same knobs the tool writes, reachable from
// Settings. The rows store into the dev.pear.swaptune preferences domain, which
// apply/watch read; the protected-app list is the tool's own JSON file, so both
// sides always see the same list.
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSControlTableCell.h>
#import <Preferences/PSSwitchTableCell.h>
#import <Preferences/PSTableCell.h>

#import <objc/message.h>
#import <objc/runtime.h>

#import "STStore.h"
#import "STBand.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>

extern int proc_listallpids(void *buffer, int buffersize);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

// Where the kernel keeps its swap files. It creates one per slot it opens and
// never unlinks one, so the boots before this one leave theirs behind; the
// status rows below count them and `swaptune clean` removes them.
static NSString *const STPrefsSwapFolder = @"/private/var/vm";

// struct xsw_usage (sysctl vm.swapusage) on 64-bit Darwin.
struct st_prefs_swap_usage {
    uint64_t su_total;
    uint64_t su_avail;
    uint64_t su_used;
    uint32_t su_pagesize;
    int32_t su_encrypted;
};

// The bundle id an executable belongs to. Read from its Info.plist rather than
// NSBundle, which keeps an object per app it ever saw.
static NSString *STPrefsBundleIdentifierForExecutable(NSString *executable) {
    NSString *bundlePath = executable.stringByDeletingLastPathComponent;
    if (bundlePath.length == 0) {
        return nil;
    }
    NSDictionary *info = [NSDictionary
        dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *identifier = info[@"CFBundleIdentifier"];
    return [identifier isKindOfClass:NSString.class] && identifier.length ? identifier : nil;
}

#pragma mark - the protected list

// Every switch row of the picker asks for the protected list, and a device has
// a few hundred rows: the file is read once per appearance, not once per row.
// A write from this pane refreshes the cache itself; one made by `swaptune
// protect` from a shell shows up when the pane is opened again.
static NSArray<NSString *> *gProtectedList;
static double gProtectedListAt = -1;

static NSMutableArray<NSString *> *STPrefsReadProtected(void) {
    double now = CFAbsoluteTimeGetCurrent();
    if (gProtectedList == nil || !(now - gProtectedListAt >= 0 &&
                                   now - gProtectedListAt < 2.0)) {
        gProtectedList = STStoreProtected();
        gProtectedListAt = now;
    }
    // The callers add to and remove from what they get back, so each one gets
    // its own array.
    return [NSMutableArray arrayWithArray:gProtectedList];
}

static void STPrefsForgetProtectedList(void) {
    gProtectedList = nil;
    gProtectedListAt = -1;
}

static BOOL STPrefsWriteProtected(NSArray<NSString *> *identifiers) {
    if (!STStoreSetProtected(identifiers)) {
        return NO;
    }
    gProtectedList = [(identifiers ?: @[])
        sortedArrayUsingSelector:@selector(compare:)];
    gProtectedListAt = CFAbsoluteTimeGetCurrent();
    return YES;
}

#pragma mark - the stored switches

// The merged settings file this pane writes and the daemon reads, through the
// same store object the tool uses, so both sides agree on the layout.
static NSDictionary *STPrefsReadSettings(void) {
    return STStoreRead();
}

static int STPrefsSettingInt(NSString *key, int fallback) {
    id value = STPrefsReadSettings()[key];
    return [value isKindOfClass:NSNumber.class] ? [value intValue] : fallback;
}

static BOOL STPrefsWriteSetting(NSString *key, int value) {
    return STStoreSetSetting(key, @(value));
}

#pragma mark - the apps the picker lists

@interface STPrefsApp : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
// The bundle on disk, so the row can show the app's own icon.
@property (nonatomic, copy) NSString *path;
// The icon base names its Info.plist declared, read once with the plist.
@property (nonatomic, copy) NSArray<NSString *> *iconFiles;
@end

@implementation STPrefsApp
@end

// A rounded icon for one row, decoded once and kept in a cache: the list is
// rebuilt on every appearance, and a device has a few hundred apps.
static UIImage *STPrefsBuildAppIcon(STPrefsApp *app, CGFloat side);

static UIImage *STPrefsAppIcon(STPrefsApp *app) {
    static CGFloat const side = 29.0;
    // The list is rebuilt on every appearance and a device has a few hundred
    // apps: an icon decoded once is kept, and a bundle with none is remembered
    // as such so its directories are not scanned again.
    static NSCache<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 400;
    });
    id cached = [cache objectForKey:app.identifier];
    if (cached) {
        return cached == NSNull.null ? nil : cached;
    }
    UIImage *built = STPrefsBuildAppIcon(app, side);
    [cache setObject:built ?: NSNull.null forKey:app.identifier];
    return built;
}

static UIImage *STPrefsBuildAppIcon(STPrefsApp *app, CGFloat side) {
    NSString *bundlePath = app.path;
    // The last entry of CFBundleIconFiles is the largest one on iOS.
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSString *base in [app.iconFiles reverseObjectEnumerator]) {
        if (![base isKindOfClass:NSString.class] || base.length == 0) {
            continue;
        }
        for (NSString *scale in @[ @"@3x", @"@2x", @"" ]) {
            [candidates addObject:[base stringByAppendingString:scale]];
        }
    }
    // Bundles that name no icon at all still ship one under a conventional name.
    for (NSString *entry in [[NSFileManager defaultManager]
                                contentsOfDirectoryAtPath:bundlePath error:NULL]) {
        if ([entry hasSuffix:@".png"] &&
            ([entry hasPrefix:@"AppIcon"] || [entry hasPrefix:@"Icon"])) {
            [candidates addObject:[entry stringByDeletingPathExtension]];
        }
    }
    UIImage *image = nil;
    for (NSString *candidate in candidates) {
        NSString *file = [bundlePath stringByAppendingPathComponent:
                          [candidate stringByAppendingString:@".png"]];
        image = [UIImage imageWithContentsOfFile:file];
        if (image) {
            break;
        }
    }
    if (!image) {
        return nil;
    }
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 0);
    [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side)
                                cornerRadius:side * 0.22] addClip];
    [image drawInRect:CGRectMake(0, 0, side, side)];
    UIImage *scaled = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return scaled;
}

// The icon base names an Info.plist declares: the asset-catalog list first,
// then the flat list an older app still carries.
static NSArray<NSString *> *STPrefsIconFiles(NSDictionary *info) {
    NSMutableArray<NSString *> *bases = [NSMutableArray array];
    id icons = info[@"CFBundleIcons"];
    if ([icons isKindOfClass:NSDictionary.class]) {
        id primary = ((NSDictionary *)icons)[@"CFBundlePrimaryIcon"];
        if ([primary isKindOfClass:NSDictionary.class]) {
            id files = ((NSDictionary *)primary)[@"CFBundleIconFiles"];
            if ([files isKindOfClass:NSArray.class]) {
                [bases addObjectsFromArray:files];
            }
        }
    }
    id legacyFiles = info[@"CFBundleIconFiles"];
    if ([legacyFiles isKindOfClass:NSArray.class]) {
        [bases addObjectsFromArray:legacyFiles];
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id base in bases) {
        if ([base isKindOfClass:NSString.class] && [base length]) {
            [names addObject:base];
        }
    }
    return names;
}

static NSArray<STPrefsApp *> *STPrefsScanInstalledApps(void) {
    NSMutableDictionary<NSString *, STPrefsApp *> *byIdentifier = [NSMutableDictionary dictionary];

    NSMutableArray<NSString *> *appPaths = [NSMutableArray array];
    for (NSString *entry in [[NSFileManager defaultManager]
                                contentsOfDirectoryAtPath:@"/Applications" error:NULL]) {
        if ([entry hasSuffix:@".app"]) {
            [appPaths addObject:[@"/Applications" stringByAppendingPathComponent:entry]];
        }
    }
    for (NSString *container in [[NSFileManager defaultManager]
                                    contentsOfDirectoryAtPath:@"/var/containers/Bundle/Application"
                                                        error:NULL]) {
        NSString *containerPath =
            [@"/var/containers/Bundle/Application" stringByAppendingPathComponent:container];
        for (NSString *entry in [[NSFileManager defaultManager]
                                    contentsOfDirectoryAtPath:containerPath error:NULL]) {
            if ([entry hasSuffix:@".app"]) {
                [appPaths addObject:[containerPath stringByAppendingPathComponent:entry]];
            }
        }
    }

    for (NSString *path in appPaths) {
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                              [path stringByAppendingPathComponent:@"Info.plist"]];
        NSString *identifier = info[@"CFBundleIdentifier"];
        if (![identifier isKindOfClass:NSString.class] || identifier.length == 0) {
            continue;
        }
        NSString *name = info[@"CFBundleDisplayName"];
        if (![name isKindOfClass:NSString.class] || name.length == 0) {
            name = info[@"CFBundleName"];
        }
        if (![name isKindOfClass:NSString.class] || name.length == 0) {
            name = identifier;
        }
        STPrefsApp *app = [STPrefsApp new];
        app.identifier = identifier;
        app.name = name;
        app.path = path;
        app.iconFiles = STPrefsIconFiles(info);
        byIdentifier[identifier] = app;
    }

    return [byIdentifier.allValues sortedArrayUsingComparator:^NSComparisonResult(
                STPrefsApp *a, STPrefsApp *b) {
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
}

// The picker rebuilds its rows on every appearance, and scanning ~200 bundles
// plus their Info.plists is the expensive part of that. A list a few seconds
// old is good enough: an app installed in the meantime shows up on the next
// look or after Settings is opened again.
static NSArray<STPrefsApp *> *STPrefsInstalledApps(void) {
    static NSArray<STPrefsApp *> *cached;
    static double cachedAt = -1;
    double now = CFAbsoluteTimeGetCurrent();
    if (cached && now - cachedAt >= 0 && now - cachedAt < 3.0) {
        return cached;
    }
    cached = STPrefsScanInstalledApps();
    cachedAt = now;
    return cached;
}

#pragma mark - the picker

@interface STProtectListController : PSListController
@end

// The two views a protected row carries besides its switch: the app's icon and
// its bundle id. They are attached to the cell rather than rebuilt, because a
// table cell is reused as the list scrolls.
static char const STProtectIconViewKey;
static char const STProtectNameLabelKey;
static char const STProtectIDLabelKey;

static UIImageView *STProtectIconView(UITableViewCell *cell) {
    UIImageView *view = objc_getAssociatedObject(cell, &STProtectIconViewKey);
    if (!view) {
        view = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        view.contentMode = UIViewContentModeScaleAspectFit;
        view.userInteractionEnabled = NO;
        [cell.contentView addSubview:view];
        objc_setAssociatedObject(cell, &STProtectIconViewKey, view,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return view;
}

static UILabel *STProtectLabel(UITableViewCell *cell, const void *key, UIFont *font,
                               UIColor *colour) {
    UILabel *label = objc_getAssociatedObject(cell, key);
    if (!label) {
        label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        label.font = font;
        label.textColor = colour;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.userInteractionEnabled = NO;
        [cell.contentView addSubview:label];
        objc_setAssociatedObject(cell, key, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return label;
}

// Where the switch ends is what the text has to stay left of. The switch is the
// cell's own control on this iOS; if a build moves it to the accessory view,
// that edge is used instead.
static CGFloat STProtectRowRightEdge(UITableViewCell *cell) {
    UIView *control = nil;
    if ([cell isKindOfClass:PSControlTableCell.class]) {
        control = [(PSControlTableCell *)cell control];
    }
    if (!control) {
        control = cell.accessoryView;
    }
    CGFloat width = cell.contentView.bounds.size.width;
    if (width <= 0) {
        width = cell.bounds.size.width;
    }
    // A switch that has not been placed yet reports a zero frame: keep the
    // default trailing space rather than squeezing the text to nothing.
    if (!control || control.frame.size.width <= 0.0) {
        return width - 62.0;
    }
    return MIN(control.frame.origin.x - 8.0, width);
}

// A frame or a hidden flag is only written when it actually differs: a value
// written back unchanged still marks the cell for layout on a build that pins
// its views with constraints, and that would be a layout loop.
static void STProtectHide(UIView *view, BOOL hidden) {
    if (view && view.hidden != hidden) {
        view.hidden = hidden;
    }
}

static void STProtectPlace(UIView *view, CGFloat x, CGFloat y, CGFloat width,
                           CGFloat height) {
    if (!view) {
        return;
    }
    CGRect frame = view.frame;
    if (frame.origin.x == x && frame.origin.y == y && frame.size.width == width &&
        frame.size.height == height) {
        return;
    }
    view.frame = CGRectMake(x, y, width, height);
}

// Places the icon, the app name and the bundle id, and hides them again for a
// row that is not one of ours (the group header). The name is drawn here rather
// than through the cell's own title label: that label keeps its own layout, and
// on a build that pins it with constraints, moving its frame would not take.
static void STProtectDecorateRow(UITableViewCell *cell, UIImage *icon,
                                 NSString *name, NSString *identifier) {
    BOOL ours = [identifier isKindOfClass:NSString.class] && identifier.length > 0;
    if (!ours) {
        // The group header, or a row of another controller: nothing of ours is
        // allocated for it, and whatever a reused cell still carries is hidden.
        STProtectHide(objc_getAssociatedObject(cell, &STProtectIconViewKey), YES);
        STProtectHide(objc_getAssociatedObject(cell, &STProtectNameLabelKey), YES);
        STProtectHide(objc_getAssociatedObject(cell, &STProtectIDLabelKey), YES);
        if ([cell isKindOfClass:PSTableCell.class]) {
            STProtectHide([(PSTableCell *)cell titleLabel], NO);
        }
        return;
    }
    UIImageView *iconView = STProtectIconView(cell);
    UILabel *nameLabel = STProtectLabel(cell, &STProtectNameLabelKey,
                                       [UIFont systemFontOfSize:17], UIColor.labelColor);
    UILabel *idLabel = STProtectLabel(cell, &STProtectIDLabelKey,
                                      [UIFont systemFontOfSize:11],
                                      [UIColor secondaryLabelColor]);
    idLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    UILabel *builtInTitle = nil;
    if ([cell isKindOfClass:PSTableCell.class]) {
        builtInTitle = [(PSTableCell *)cell titleLabel];
    }
    if (!builtInTitle) {
        builtInTitle = cell.textLabel;
    }
    // The cell's own title is the name Preferences took from the specifier;
    // keep it as the source, then draw the pair ourselves.
    NSString *text = builtInTitle.text.length ? builtInTitle.text : name;
    STProtectHide(builtInTitle, YES);
    if (![nameLabel.text isEqualToString:text]) {
        nameLabel.text = text;
    }
    STProtectHide(nameLabel, NO);
    if (iconView.image != icon) {
        iconView.image = icon;
    }
    STProtectHide(iconView, icon == nil);
    if (![idLabel.text isEqualToString:identifier]) {
        idLabel.text = identifier;
    }
    STProtectHide(idLabel, NO);

    CGFloat const side = 29.0;
    CGFloat const left = 15.0;
    CGFloat const gap = 10.0;
    CGFloat const height = cell.contentView.bounds.size.height;
    CGFloat rightEdge = STProtectRowRightEdge(cell);
    CGFloat textLeft = left + (icon ? side + gap : 0.0);
    CGFloat textWidth = MAX(rightEdge - textLeft, 60.0);
    STProtectPlace(iconView, left, (height - side) / 2.0, side, side);
    // Two lines in the 44 pt row the switch cell uses: name above, bundle id
    // below in the same left column, so they read as one block.
    STProtectPlace(nameLabel, textLeft, 5.0, textWidth, 20.0);
    STProtectPlace(idLabel, textLeft, 24.0, textWidth, 14.0);
}

// A switch cell that carries them. It lays them out itself, after the switch
// has been placed, so a layout pass driven by the pane cannot undo it.
@interface STProtectCell : PSSwitchTableCell
@end

@implementation STProtectCell

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    STProtectDecorateRow(self, [specifier propertyForKey:@"stIcon"],
                         specifier.name, [specifier propertyForKey:@"identifier"]);
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    PSSpecifier *specifier = self.specifier;
    STProtectDecorateRow(self, [specifier propertyForKey:@"stIcon"], specifier.name,
                         [specifier propertyForKey:@"identifier"]);
}

@end

@implementation STProtectListController

// Rescan on every appearance: an app installed since the last look belongs in
// the list too, and the rows are cheap to build.
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _specifiers = nil;
    [self reloadSpecifiers];
}

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        NSArray<STPrefsApp *> *apps = STPrefsInstalledApps();
        NSMutableArray *list = [NSMutableArray array];
        PSSpecifier *group = [PSSpecifier groupSpecifierWithName:
            [NSString stringWithFormat:@"受保护应用（%lu 个可选）", (unsigned long)apps.count]];
        [group setProperty:[NSString stringWithFormat:
            @"已勾选 %lu 个。勾选后立即写入保护列表；守护进程在 15 秒内把运行中进程的 "
            @"jetsam 档位提升至 band %u，新启动的进程同样生效。",
            (unsigned long)STPrefsReadProtected().count, ST_PROTECT_BAND]
                 forKey:@"footerText"];
        [list addObject:group];

        for (STPrefsApp *app in apps) {
            PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:app.name
                                                              target:self
                                                                 set:@selector(setAppEnabled:specifier:)
                                                                 get:@selector(appEnabled:)
                                                              detail:nil
                                                                cell:PSSwitchCell
                                                                edit:nil];
            [row setProperty:app.identifier forKey:@"identifier"];
            // The row class that draws the icon and the bundle id below.
            [row setProperty:NSStringFromClass(STProtectCell.class) forKey:@"cellClass"];
            // The icon and the bundle id ride on the specifier, so a row's
            // decoration never looks anything up again.
            UIImage *icon = STPrefsAppIcon(app);
            if (icon) {
                [row setProperty:icon forKey:@"stIcon"];
            }
            [list addObject:row];
        }
        _specifiers = list;
    }
    return _specifiers;
}

// A cell class named on the specifier is what Preferences instantiates, so the
// rows above carry STProtectCell. If a build ever ignores that key, this
// decorates the plain switch cell instead; the two never both touch one cell.
- (void)tableView:(UITableView *)tableView
      willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    // PSListController uses this callback itself (it applies a specifier's cell
    // properties there), so it runs first and the decoration goes on after.
    SEL selector = @selector(tableView:willDisplayCell:forRowAtIndexPath:);
    Class parentClass = class_getSuperclass([self class]);
    if (class_respondsToSelector(parentClass, selector)) {
        struct objc_super parent = { self, parentClass };
        ((void (*)(struct objc_super *, SEL, UITableView *, UITableViewCell *, NSIndexPath *))objc_msgSendSuper)(
            &parent, selector, tableView, cell, indexPath);
    }
    if ([cell isKindOfClass:STProtectCell.class]) {
        return;
    }
    PSSpecifier *specifier = [self specifierAtIndexPath:indexPath];
    NSString *identifier = [specifier propertyForKey:@"identifier"];
    STProtectDecorateRow(cell, [specifier propertyForKey:@"stIcon"], specifier.name,
                         identifier);
}

- (id)appEnabled:(PSSpecifier *)specifier {
    NSString *identifier = [specifier propertyForKey:@"identifier"];
    return @([STPrefsReadProtected() containsObject:identifier]);
}

- (void)setAppEnabled:(id)value specifier:(PSSpecifier *)specifier {
    NSString *identifier = [specifier propertyForKey:@"identifier"];
    NSMutableArray<NSString *> *identifiers = STPrefsReadProtected();
    if ([value boolValue]) {
        if (![identifiers containsObject:identifier]) {
            [identifiers addObject:identifier];
        }
    } else {
        [identifiers removeObject:identifier];
    }
    if (!STPrefsWriteProtected(identifiers)) {
        // The switch must not claim a change that never reached the file.
        [self reloadSpecifier:specifier];
    }
}

@end

#pragma mark - the capacity picker

// PSListItemsController crashes on this iOS when it prepares its metadata for a
// LinkList row, so the capacities are a list of our own: one switch per size,
// only one on at a time, stored in the package's preferences domain.
@interface STCapacityListController : PSListController
@end

static NSArray<NSNumber *> *STCapacityValues(void) {
    // One swap file is 128 MiB on this line of iOS and the original tool allows
    // up to 4 GB, so the sizes go up to 32 files.
    return @[ @128, @256, @384, @512, @640, @768, @896, @1024,
              @1280, @1536, @2048, @3072, @4096 ];
}

// swapfile17 → 17. Anything else in the folder is not a swap file, and must
// not be counted as one.
static BOOL STPrefsSwapFileIndex(NSString *name, unsigned *index) {
    static NSString *const prefix = @"swapfile";
    if (![name hasPrefix:prefix]) {
        return NO;
    }
    NSString *digits = [name substringFromIndex:prefix.length];
    if (digits.length == 0 || digits.length > 6) {
        return NO;
    }
    unsigned value = 0;
    for (NSUInteger position = 0; position < digits.length; position++) {
        unichar character = [digits characterAtIndex:position];
        if (character < '0' || character > '9') {
            return NO;
        }
        value = value * 10 + (unsigned)(character - '0');
    }
    if (index) {
        *index = value;
    }
    return YES;
}

typedef struct {
    unsigned index;
    unsigned long long size;
    time_t modified;
} STPrefsSwapEntry;

typedef struct {
    BOOL folderReadable;
    BOOL usageReadable;
    unsigned count;
    unsigned stale;
    unsigned filesInUse;
    unsigned long long bytes;
    unsigned long long staleBytes;
    unsigned long long perFileBytes;
    unsigned long long totalBytes;
    unsigned long long usedBytes;
} STPrefsSwapState;

// Everything the swap rows need, in one walk of the folder and two sysctls: how
// many files there are, how big they are, how many the kernel has open, and
// which ones an earlier boot left behind. A file the running kernel uses was
// written this boot and is numbered below the files vm.swapusage counts — the
// same two tests `swaptune clean` applies before it removes one.
static STPrefsSwapState STPrefsScanSwapFiles(void) {
    STPrefsSwapState state;
    memset(&state, 0, sizeof(state));

    struct st_prefs_swap_usage usage;
    memset(&usage, 0, sizeof(usage));
    size_t usageSize = sizeof(usage);
    if (sysctlbyname("vm.swapusage", &usage, &usageSize, NULL, 0) == 0 &&
        usageSize == sizeof(usage)) {
        state.usageReadable = YES;
        state.totalBytes = usage.su_total;
        state.usedBytes = usage.su_used;
    }

    time_t bootTime = 0;
    struct timeval boot;
    size_t bootSize = sizeof(boot);
    if (sysctlbyname("kern.boottime", &boot, &bootSize, NULL, 0) == 0 &&
        bootSize == sizeof(boot)) {
        bootTime = boot.tv_sec;
    }

    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [manager contentsOfDirectoryAtPath:STPrefsSwapFolder
                                                              error:NULL];
    if (names == nil) {
        return state;
    }
    state.folderReadable = YES;

    STPrefsSwapEntry entries[128];
    int entryCount = 0;
    unsigned lowest = UINT_MAX;
    for (NSString *name in names) {
        unsigned index = 0;
        if (!STPrefsSwapFileIndex(name, &index)) {
            continue;
        }
        NSDictionary *attributes =
            [manager attributesOfItemAtPath:[STPrefsSwapFolder
                                                stringByAppendingPathComponent:name]
                                      error:NULL];
        if (attributes == nil) {
            continue;
        }
        NSDate *modified = attributes.fileModificationDate;
        unsigned long long size = attributes.fileSize;
        state.count++;
        state.bytes += size;
        if (index <= lowest) {
            lowest = index;
            if (size > 0) {
                state.perFileBytes = size;
            }
        }
        if (entryCount < (int)(sizeof(entries) / sizeof(entries[0]))) {
            STPrefsSwapEntry *entry = &entries[entryCount++];
            entry->index = index;
            entry->size = size;
            entry->modified = modified ? (time_t)modified.timeIntervalSince1970 : 0;
        }
    }

    // The kernel's own file size, so a device whose swap file is not 128 MiB is
    // counted right; 128 MiB is this line's size and the fallback for a boot
    // that has no swap file yet, where nothing is in use either.
    unsigned long long perFile = state.perFileBytes ?: (128ull << 20);
    state.filesInUse = state.totalBytes
        ? (unsigned)((state.totalBytes + perFile - 1) / perFile) : 0;

    for (int slot = 0; slot < entryCount; slot++) {
        STPrefsSwapEntry *entry = &entries[slot];
        if (bootTime > 0 && entry->modified > 0 && entry->modified < bootTime &&
            entry->index >= state.filesInUse) {
            state.stale++;
            state.staleBytes += entry->size;
        }
    }
    return state;
}

// Three rows of this pane ask about the same folder, one after another: a
// second of cache turns three walks into one per appearance.
static STPrefsSwapState STPrefsSwapStateNow(void) {
    static STPrefsSwapState cached;
    static double cachedAt = -1;
    static BOOL valid;
    double now = CFAbsoluteTimeGetCurrent();
    if (valid && now - cachedAt >= 0 && now - cachedAt < 1.0) {
        return cached;
    }
    cached = STPrefsScanSwapFiles();
    cachedAt = now;
    valid = YES;
    return cached;
}

// One swap file's size on this device, measured from the lowest-numbered
// swapfileN the kernel has open. 128 MiB is this line's size and the fallback
// for a boot that has no swap file yet, where no capacity is booked either.
static unsigned long long STPrefsSwapFileMB(void) {
    unsigned long long perFile = STPrefsSwapStateNow().perFileBytes;
    return perFile ? perFile >> 20 : 128;
}

static int STCapacityCurrent(void) {
    return STPrefsSettingInt(@"capacity_mb", 1024);
}

@implementation STCapacityListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        NSMutableArray *list = [NSMutableArray array];
        PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"容量档位"];
        [group setProperty:[NSString stringWithFormat:
                                @"当前 %d MB，单文件 %llu MiB。选择后由守护进程立即套用；"
                                @"缩容后既有 swap 文件需重启才回落，遗留文件在下次开机"
                                @"由守护进程清理。",
                                STCapacityCurrent(), STPrefsSwapFileMB()]
                   forKey:@"footerText"];
        [list addObject:group];

        for (NSNumber *size in STCapacityValues()) {
            PSSpecifier *row = [PSSpecifier
                preferenceSpecifierNamed:[NSString stringWithFormat:@"%@ MB", size]
                                  target:self
                                     set:@selector(setCapacity:specifier:)
                                     get:@selector(capacity:)
                                  detail:nil
                                    cell:PSSwitchCell
                                    edit:nil];
            [row setProperty:size forKey:@"capacity"];
            [list addObject:row];
        }
        _specifiers = list;
    }
    return _specifiers;
}

- (id)capacity:(PSSpecifier *)specifier {
    NSNumber *size = [specifier propertyForKey:@"capacity"];
    return @(size.intValue == STCapacityCurrent());
}

- (void)setCapacity:(id)value specifier:(PSSpecifier *)specifier {
    if (![value boolValue]) {
        // Turning the current one off would leave no choice; put it back.
        [self reloadSpecifier:specifier];
        return;
    }
    NSNumber *size = [specifier propertyForKey:@"capacity"];
    if (!STPrefsWriteSetting(@"capacity_mb", size.intValue)) {
        // The switch must not claim a change that never reached the file.
        [self reloadSpecifiers];
        return;
    }
    // The footer quotes the chosen size, so the rows are built again from
    // scratch; reloadSpecifiers alone would keep the old text.
    _specifiers = nil;
    [self reloadSpecifiers];
}

@end

#pragma mark - the root pane

// Both status rows ask the process list something, and the pane shows them one
// after another: one walk answers both, and a second of the same second reuses
// it. `swaptune watch` is the only process of that binary that stays alive, so
// one process whose executable is swaptune means the daemon is up.
typedef struct {
    BOOL daemonRunning;
    int protectedRunning;
} STPrefsProcessState;

static STPrefsProcessState STPrefsScanProcesses(NSArray<NSString *> *identifiers) {
    STPrefsProcessState state;
    state.daemonRunning = NO;
    state.protectedRunning = 0;

    int capacity = 4096;
    pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
    if (!pids) {
        return state;
    }
    int count = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    if (count > capacity) {
        count = capacity;
    }

    // One Info.plist per bundle, not per process: several processes of the same
    // app share it.
    NSMutableDictionary<NSString *, NSString *> *identifierByBundle =
        [NSMutableDictionary dictionary];
    for (int index = 0; index < count; index++) {
        pid_t pid = pids[index];
        if (pid <= 0) {
            continue;
        }
        char path[4096];
        memset(path, 0, sizeof(path));
        if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
            continue;
        }
        NSString *executable = @(path);
        if ([executable hasSuffix:@"/swaptune"]) {
            state.daemonRunning = YES;
        }
        if (identifiers.count == 0) {
            continue;
        }
        NSString *bundlePath = executable.stringByDeletingLastPathComponent;
        if (bundlePath.length == 0) {
            continue;
        }
        NSString *identifier = identifierByBundle[bundlePath];
        if (!identifier) {
            identifier = STPrefsBundleIdentifierForExecutable(executable) ?: @"";
            identifierByBundle[bundlePath] = identifier;
        }
        if (identifier.length > 0 && [identifiers containsObject:identifier]) {
            state.protectedRunning++;
        }
    }
    free(pids);
    return state;
}

// The two status rows ask the process list something, and the pane shows them
// one after another: one walk answers both, and a second of the same second
// reuses it. The cache is dropped whenever the pane comes back into view.
static STPrefsProcessState gProcessState;
static double gProcessStateAt = -1;
static BOOL gProcessStateValid;

static void STPrefsForgetProcessState(void) {
    gProcessStateValid = NO;
    gProcessStateAt = -1;
}

static STPrefsProcessState STPrefsProcessStateFor(NSArray<NSString *> *identifiers) {
    double now = CFAbsoluteTimeGetCurrent();
    if (gProcessStateValid && now - gProcessStateAt >= 0 && now - gProcessStateAt < 1.0) {
        return gProcessState;
    }
    gProcessState = STPrefsScanProcesses(identifiers);
    gProcessStateAt = now;
    gProcessStateValid = YES;
    return gProcessState;
}

@interface STPrefsRootListController : PSListController
@end

// 04:15 from the ISO-8601 stamp the daemon writes.
static NSString *STPrefsShortTime(id text) {
    if (![text isKindOfClass:NSString.class]) {
        return @"?";
    }
    static NSISO8601DateFormatter *iso;
    static NSDateFormatter *shortFormat;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        iso = [[NSISO8601DateFormatter alloc] init];
        shortFormat = [[NSDateFormatter alloc] init];
        shortFormat.dateFormat = @"HH:mm";
    });
    NSDate *date = [iso dateFromString:text];
    return date ? [shortFormat stringFromDate:date] : @"?";
}

@implementation STPrefsRootListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

// The status rows say what the tool will find, so refresh them whenever the
// pane comes back into view (after the picker saved a change, say).
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    STPrefsForgetProcessState();
    // A list changed by `swaptune protect` from a shell is picked up here too.
    STPrefsForgetProtectedList();
    [self reloadSpecifiers];
}

- (id)capacityText:(PSSpecifier *)specifier {
    int capacity = STCapacityCurrent();
    unsigned long long perMB = STPrefsSwapFileMB();
    long long files = perMB
        ? ((long long)MAX(capacity, 0) + (long long)perMB - 1) / (long long)perMB
        : 0;
    files = files < 1 ? 1 : (files > 32 ? 32 : files);
    return [NSString stringWithFormat:@"%d MB · %lld 个 swap 文件", capacity, files];
}

// What the kernel has of swap right now: the daemon's capacity choice shows up
// here as the file count, and the used part says how hard it is working.
- (id)swapUsageText:(PSSpecifier *)specifier {
    STPrefsSwapState state = STPrefsSwapStateNow();
    if (!state.usageReadable) {
        return @"无法读取 vm.swapusage";
    }
    double used = (double)state.usedBytes / 1048576.0;
    double total = (double)state.totalBytes / 1048576.0;
    int percent = state.totalBytes ? (int)(used * 100.0 / total + 0.5) : 0;
    return [NSString stringWithFormat:@"%.0f / %.0f MB（%d%%）", used, total, percent];
}

// The stored switch beside what the kernel holds: the two differ only until the
// daemon's next pass applies the change.
- (id)kernelSwapAllText:(PSSpecifier *)specifier {
    int32_t value = -1;
    size_t size = sizeof(value);
    if (sysctlbyname("kern.memorystatus_swap_all_apps", &value, &size, NULL, 0) != 0 ||
        size != sizeof(value)) {
        return @"无法读取";
    }
    BOOL wanted = STPrefsSettingInt(@"swap_all_apps", 1) != 0;
    BOOL actual = value != 0;
    return actual == wanted
        ? [NSString stringWithFormat:@"%d · 已生效", actual ? 1 : 0]
        : [NSString stringWithFormat:@"%d · 待生效（设置值 %d）", actual ? 1 : 0,
                                     wanted ? 1 : 0];
}

- (id)daemonText:(PSSpecifier *)specifier {
    return STPrefsProcessStateFor(STPrefsReadProtected()).daemonRunning ? @"运行中" : @"未运行";
}

// The "iPad 式整 App 换出" switch: the value is the pane's own file, not a
// preferences domain, so the daemon sees it the moment it is written.
- (id)swapAllApps:(PSSpecifier *)specifier {
    return @(STPrefsSettingInt(@"swap_all_apps", 1) != 0);
}

- (void)setSwapAllApps:(id)value specifier:(PSSpecifier *)specifier {
    if (!STPrefsWriteSetting(@"swap_all_apps", [value boolValue] ? 1 : 0)) {
        // The switch must not claim a change that never reached the file.
        [self reloadSpecifier:specifier];
        return;
    }
    // The stored switch and the kernel row below it are two views of one value.
    [self reloadSpecifiers];
}

- (id)protectedRunningText:(PSSpecifier *)specifier {
    NSArray<NSString *> *identifiers = STPrefsReadProtected();
    if (identifiers.count == 0) {
        return @"未勾选";
    }
    STPrefsProcessState state = STPrefsProcessStateFor(identifiers);
    return [NSString stringWithFormat:@"%d / %lu", state.protectedRunning,
                                      (unsigned long)identifiers.count];
}

// The band the daemon raises protected apps to, on the pane's own page: the
// one number a user checks after an update.
- (id)protectBandText:(PSSpecifier *)specifier {
    return [NSString stringWithFormat:@"band %u", ST_PROTECT_BAND];
}

// The daemon's own account of its last pass. Two rows read it, so one read
// answers both, and the numbers stay consistent within one appearance.
static NSDictionary *STPrefsStatusNow(void) {
    static NSDictionary *cached;
    static double cachedAt = -1;
    double now = CFAbsoluteTimeGetCurrent();
    if (cached != nil && now - cachedAt >= 0 && now - cachedAt < 1.0) {
        return cached;
    }
    cached = STStoreStatus();
    cachedAt = now;
    return cached;
}

// The daemon's last pass as it wrote it down: the state the kernel was left in,
// not the rows this pane just stored.
- (id)applyStatusText:(PSSpecifier *)specifier {
    NSDictionary *status = STPrefsStatusNow();
    if (status == nil) {
        return @"尚无记录";
    }
    int applied = [status[@"applied"] intValue];
    int pending = [status[@"pending"] intValue];
    int unknown = [status[@"unknown"] intValue];
    int failures = [status[@"failures"] intValue];
    int total = applied + pending + unknown;
    NSString *when = STPrefsShortTime(status[@"takenAt"]);
    if (failures > 0) {
        return [NSString stringWithFormat:@"%d 项失败 · %d/%d 已生效 · %@", failures,
                                          applied, total, when];
    }
    if (pending > 0) {
        return [NSString stringWithFormat:@"%d/%d 已生效，%d 待生效 · %@", applied, total,
                                          pending, when];
    }
    if (unknown > 0) {
        return [NSString stringWithFormat:@"%d/%d 已生效，%d 无法读取 · %@", applied,
                                          total, unknown, when];
    }
    return [NSString stringWithFormat:@"%d/%d 已生效 · %@", applied, total, when];
}

// Which build the daemon is running, so a report can say what "最近套用结果"
// came from. The status block is written by that build, after every apply.
- (id)versionText:(PSSpecifier *)specifier {
    NSDictionary *status = STPrefsStatusNow();
    NSString *version = [status[@"version"] isKindOfClass:NSString.class]
        ? status[@"version"] : nil;
    NSString *build = [status[@"build"] isKindOfClass:NSString.class]
        ? status[@"build"] : nil;
    if (version.length == 0) {
        return @"尚无记录";
    }
    if (build.length > 8) {
        build = [build substringToIndex:8];
    }
    return build.length ? [NSString stringWithFormat:@"%@ (%@)", version, build] : version;
}

// The swap files on disk: one per slot the kernel has opened, the kernel never
// unlinking one — so the boots before this one leave theirs behind until the
// daemon's start-up clean removes them. Only a file this boot never wrote and
// numbered above the ones in use counts as left over, the same rule the tool
// uses before it deletes one.
- (id)swapFilesText:(PSSpecifier *)specifier {
    STPrefsSwapState state = STPrefsSwapStateNow();
    if (!state.folderReadable) {
        return [NSString stringWithFormat:@"无法读取 %@", STPrefsSwapFolder];
    }
    if (state.count == 0) {
        return @"尚无 swap 文件";
    }
    if (state.stale == 0) {
        return [NSString stringWithFormat:@"%u 个 · %llu MB", state.count,
                                          state.bytes >> 20];
    }
    return [NSString stringWithFormat:@"%u 个 · %llu MB（上次启动遗留 %u 个 · %llu MB）",
                                      state.count, state.bytes >> 20, state.stale,
                                      state.staleBytes >> 20];
}

@end
