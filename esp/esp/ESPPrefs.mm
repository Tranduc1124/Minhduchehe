#import "ESPPrefs.h"
#import "AimbotMaintenance.h"
#import "../../app/sources/MDShield.h"
#import <Foundation/Foundation.h>

// Fixed suite + file so settings survive restart / reinstall of tipa better than
// process-local defaults alone. Legacy path is still read for migration.
static inline NSString *MDPrefsSuiteName(void) { return MD_OBF_STR("com.tranminhduc.ff.settings"); }
static inline NSString *MDPrefsFileName(void)  { return MD_OBF_STR("com.tranminhduc.ff.settings.plist"); }
static inline NSString *MDOldPrefsFileName(void) { return MD_OBF_STR("com.trminhduc.fifai.settings.plist"); }
static inline NSString *MDOldPrefsSuiteName(void) { return MD_OBF_STR("com.trminhduc.fifai.settings"); }
static inline NSString *MDLegacyPrefsPath(void) { return MD_OBF_STR("/var/mobile/Library/Preferences/com.hth.shared.plist"); }

static NSMutableDictionary *gCache = nil;
static NSUserDefaults *gSuite = nil;
static NSString *gPrimaryPath = nil;
static NSString *gBackupPath = nil;
static dispatch_once_t gLoadOnce;

// Modification date of the file gCache was last filled from. A value of nil
// means "never loaded", which is also what makes the first reload attempt do
// nothing rather than throw away writes made since the load.
static NSDate *gLoadedMtime = nil;

// Set while this process has writes that have not reached disk yet. A reload
// from disk during that window would discard them, because the cache is the
// authority until the file catches up.
static BOOL gHasUnflushedWrites = NO;

static NSArray<NSString *> *ESPPrefsCandidatePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    [paths addObject:[MD_OBF_STR("/var/mobile/Library/Preferences") stringByAppendingPathComponent:MDPrefsFileName()]];
    [paths addObject:[MD_OBF_STR("/var/mobile/Library/Preferences") stringByAppendingPathComponent:MDOldPrefsFileName()]];
    [paths addObject:MDLegacyPrefsPath()];

    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docs.count > 0) {
        [paths addObject:[docs.firstObject stringByAppendingPathComponent:MDPrefsFileName()]];
    }

    NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    if (caches.count > 0) {
        [paths addObject:[caches.firstObject stringByAppendingPathComponent:MDPrefsFileName()]];
    }

    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:MDPrefsFileName()];
    if (tmp.length > 0) {
        [paths addObject:tmp];
    }

    return paths;
}

static BOOL ESPPrefsEnsureParentDir(NSString *path) {
    if (path.length == 0) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    if (dir.length == 0) return NO;
    NSError *err = nil;
    BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                        withIntermediateDirectories:YES
                                                         attributes:nil
                                                              error:&err];
    return ok || [[NSFileManager defaultManager] fileExistsAtPath:dir];
}

static BOOL ESPPrefsCanUsePath(NSString *path) {
    if (path.length == 0) return NO;
    if ([path isEqualToString:MDLegacyPrefsPath()]) return NO;
    if (!ESPPrefsEnsureParentDir(path)) return NO;

    NSString *probe = [path stringByAppendingString:MD_OBF_STR(".writeprobe")];
    NSError *err = nil;
    BOOL wrote = [MD_OBF_STR("ok") writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (wrote) {
        [[NSFileManager defaultManager] removeItemAtPath:probe error:nil];
        return YES;
    }
    return NO;
}

static void ESPPrefsChoosePaths(void) {
    NSArray<NSString *> *candidates = ESPPrefsCandidatePaths();
    for (NSString *path in candidates) {
        if (ESPPrefsCanUsePath(path)) {
            gPrimaryPath = path;
            break;
        }
    }
    if (!gPrimaryPath) {
        // Last resort: still point at preferred location even if probe failed.
        gPrimaryPath = candidates.firstObject;
        ESPPrefsEnsureParentDir(gPrimaryPath);
    }

    // Backup in app Documents when primary is outside container.
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docs.count > 0) {
        gBackupPath = [docs.firstObject stringByAppendingPathComponent:MDPrefsFileName()];
        if ([gBackupPath isEqualToString:gPrimaryPath]) {
            gBackupPath = nil;
        } else {
            ESPPrefsEnsureParentDir(gBackupPath);
        }
    }
}

static BOOL ESPPrefsWriteDictionary(NSDictionary *dict, NSString *path) {
    if (!dict || path.length == 0) return NO;
    if (!ESPPrefsEnsureParentDir(path)) return NO;

    NSString *tmp = [path stringByAppendingString:MD_OBF_STR(".tmp")];
    if ([dict writeToFile:tmp atomically:YES]) {
        NSError *err = nil;
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        if ([[NSFileManager defaultManager] moveItemAtPath:tmp toPath:path error:&err]) {
            return YES;
        }
        // Fallback if move fails (cross-device rare on iOS).
        return [dict writeToFile:path atomically:YES];
    }
    return [dict writeToFile:path atomically:YES];
}

static void ESPPrefsRunOnMainAsync(dispatch_block_t block) {
    if (!block) return;
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

static void ESPPrefsLoadIfNeeded(void) {
    dispatch_once(&gLoadOnce, ^{
        gCache = [NSMutableDictionary dictionary];
        gSuite = [[NSUserDefaults alloc] initWithSuiteName:MDPrefsSuiteName()];
        if (!gSuite) {
            gSuite = [NSUserDefaults standardUserDefaults];
        }

        ESPPrefsChoosePaths();

        // 1) Load first non-empty file among candidates (new path, then legacy, then docs...)
        for (NSString *path in ESPPrefsCandidatePaths()) {
            NSDictionary *fileDict = [NSDictionary dictionaryWithContentsOfFile:path];
            if (fileDict.count > 0) {
                [gCache addEntriesFromDictionary:fileDict];
                break;
            }
        }

        // 2) Merge suite domain (survives in defaults database)
        NSDictionary *suiteDomain = [gSuite persistentDomainForName:MDPrefsSuiteName()];
        if (suiteDomain.count > 0) {
            [suiteDomain enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
                if (gCache[key] == nil) {
                    gCache[key] = obj;
                }
            }];
        }

        // 2b) Same for the previous bundle id's suite. Both merges are
        // first-wins, and the new suite is merged first, so a key that exists in
        // both keeps the new value and only keys the old id still has are picked
        // up from it. Without this a bundle id change silently resets every
        // setting, because the new suite is empty on the first run after it.
        NSUserDefaults *oldSuite = [[NSUserDefaults alloc] initWithSuiteName:MDOldPrefsSuiteName()];
        NSDictionary *oldDomain = oldSuite ? [oldSuite persistentDomainForName:MDOldPrefsSuiteName()] : nil;
        if (oldDomain.count > 0) {
            [oldDomain enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
                if (gCache[key] == nil) {
                    gCache[key] = obj;
                }
            }];
        }

        // 3) Merge standardUserDefaults for keys we already know about / common app keys.
        // Avoid dumping the entire Apple defaults domain into cache.
        NSArray<NSString *> *seedKeys = @[
            MD_OBF_STR("MenuLayoutStyle"), MD_OBF_STR("AppLanguageIsEnglish"), MD_OBF_STR("AppLanguage"), MD_OBF_STR("AppThemeMode"),
            MD_OBF_STR("AppAccentColor"), MD_OBF_STR("AppAccentMode"), MD_OBF_STR("AppAccentColorR"), MD_OBF_STR("AppAccentColorG"), MD_OBF_STR("AppAccentColorB"), MD_OBF_STR("AppAccentColorMode"),
            MD_OBF_STR("EnableHaptic"), MD_OBF_STR("StreamerMode"),
            MD_OBF_STR("Speed"), MD_OBF_STR("SpeedValue"),
            MD_OBF_STR("FastReload"), MD_OBF_STR("FastReloadSpeed"),
            MD_OBF_STR("AntiBanMax"), MD_OBF_STR("AutoCleanRAMPeriodic"), MD_OBF_STR("AutoVarCleanBeforeHUD"), MD_OBF_STR("AntiCrashRAM"),
            MD_OBF_STR("FloatingMenuBtnX"), MD_OBF_STR("FloatingMenuBtnY"), MD_OBF_STR("FloatingAimBtnX"), MD_OBF_STR("FloatingAimBtnY"),
            MD_OBF_STR("FloatingAimPosBtnX"), MD_OBF_STR("FloatingAimPosBtnY"), MD_OBF_STR("FloatAimBtn"), MD_OBF_STR("FloatAimPosBtn"), MD_OBF_STR("ShowFloatingMenu"), MD_OBF_STR("ShowMenuIcon"), MD_OBF_STR("LockMenuIcon"), MD_OBF_STR("MenuIconAutoRecovered"), MD_OBF_STR("MenuIconAutoRecovered_v2"), MD_OBF_STR("MenuIconForceShow_v3"),
            MD_OBF_STR("App_LocalHUDState"), MD_OBF_STR("App_LocalInAppHackState"), MD_OBF_STR("HideMenu1"),
            MD_OBF_STR("EnableESP"), MD_OBF_STR("EnableESP2"), MD_OBF_STR("Box"), MD_OBF_STR("BoxMode"), MD_OBF_STR("Bone"), MD_OBF_STR("Health"), MD_OBF_STR("Name"),
            MD_OBF_STR("Distance"), MD_OBF_STR("AimDistance"), MD_OBF_STR("Line"), MD_OBF_STR("EspBot"), MD_OBF_STR("Weapon"), MD_OBF_STR("Count"), MD_OBF_STR("Alert360"), MD_OBF_STR("AlertNum"),
            MD_OBF_STR("EspCheckVisible"),
            MD_OBF_STR("AimIgnoreBot"), MD_OBF_STR("AimOnBot"), MD_OBF_STR("AimIgnoreKnock"),
            MD_OBF_STR("AimBehindWall"),
            MD_OBF_STR("AimMaster"), MD_OBF_STR("AimTypeMode"), MD_OBF_STR("KillGameAA"),
            MD_OBF_STR("AimRage"), MD_OBF_STR("AimLegit"), MD_OBF_STR("Aimbot"), MD_OBF_STR("AimAssist"), MD_OBF_STR("AimSilent"), MD_OBF_STR("Aim360"), MD_OBF_STR("AimSphereMode"),
            MD_OBF_STR("AimMode"), MD_OBF_STR("TriggerMode"), MD_OBF_STR("AimPos"), MD_OBF_STR("AimTargetMode"), MD_OBF_STR("Fov"), MD_OBF_STR("AimSpeed"), MD_OBF_STR("ShowFovCircle"), MD_OBF_STR("FovSize"),
            MD_OBF_STR("SbCountText"),
            MD_OBF_STR("EspDistanceLimit"), MD_OBF_STR("Norecoil"), MD_OBF_STR("BrutalSpeed"), MD_OBF_STR("FloatingPanelX"), MD_OBF_STR("FloatingPanelY"), MD_OBF_STR("MenuLastTab"),
            MD_OBF_STR("WeaponNoRecoil"), MD_OBF_STR("DualWeapon"), MD_OBF_STR("FastWeaponSwitch"), MD_OBF_STR("FastMedkit"),
            MD_OBF_STR("CustomName"), MD_OBF_STR("SetName"),
            MD_OBF_STR("CustomToggleBtnX"), MD_OBF_STR("CustomToggleBtnY"), MD_OBF_STR("CustomToggleBtnState"),
            MD_OBF_STR("SelectedGameId")
        ];
        NSUserDefaults *std = [NSUserDefaults standardUserDefaults];
        for (NSString *key in seedKeys) {
            id obj = [std objectForKey:key];
            if (obj != nil && gCache[key] == nil) {
                gCache[key] = obj;
            }
            // Lite-suffixed copies
            NSString *liteKey = [key stringByAppendingString:MD_OBF_STR("_Lite")];
            id liteObj = [std objectForKey:liteKey];
            if (liteObj != nil && gCache[liteKey] == nil) {
                gCache[liteKey] = liteObj;
            }
        }

        // Persist merged view immediately so next cold start has a single source of truth.
        if (gCache.count > 0) {
            NSDictionary *initialSnap = [gCache copy];
            NSUserDefaults *initialSuite = gSuite;
            ESPPrefsWriteDictionary(initialSnap, gPrimaryPath);
            if (gBackupPath.length > 0) {
                ESPPrefsWriteDictionary(initialSnap, gBackupPath);
            }
            if (initialSuite && initialSnap) {
                ESPPrefsRunOnMainAsync(^{
                    [initialSuite setPersistentDomain:initialSnap forName:MDPrefsSuiteName()];
                    [initialSuite synchronize];
                });
            }
        }
    });
}

NSString *ESPPrefsPath(void) {
    ESPPrefsLoadIfNeeded();
    return gPrimaryPath ?: MDLegacyPrefsPath();
}

BOOL ESPPrefsAnyESPEnabled(void) {
    return ESPPrefsBool(MD_OBF_STR("EnableESP"), NO) || ESPPrefsBool(MD_OBF_STR("EnableESP2"), NO);
}

BOOL ESPPrefsStreamerEnabled(void) {
    return ESPPrefsBool(MD_OBF_STR("StreamerMode"), NO);
}

static BOOL IsGlobalKey(NSString *key) {
    static NSSet *globalKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        globalKeys = [NSSet setWithArray:@[
            MD_OBF_STR("MenuLayoutStyle"),
            MD_OBF_STR("AppLanguageIsEnglish"),
            MD_OBF_STR("AppLanguage"),
            MD_OBF_STR("AppThemeMode"),
            MD_OBF_STR("AppAccentColor"),
            MD_OBF_STR("AppAccentMode"),
            MD_OBF_STR("AppAccentColorR"),
            MD_OBF_STR("AppAccentColorG"),
            MD_OBF_STR("AppAccentColorB"),
            MD_OBF_STR("AppAccentColorMode"),
            MD_OBF_STR("EnableHaptic"),
            MD_OBF_STR("StreamerMode"),
            MD_OBF_STR("Speed"),
            MD_OBF_STR("SpeedValue"),
            MD_OBF_STR("FastReload"),
            MD_OBF_STR("FastReloadSpeed"),
            MD_OBF_STR("WeaponNoRecoil"),
            MD_OBF_STR("DualWeapon"),
            MD_OBF_STR("FastWeaponSwitch"),
            MD_OBF_STR("FastMedkit"),
            MD_OBF_STR("AntiBanMax"),
            MD_OBF_STR("AutoCleanRAMPeriodic"),
            MD_OBF_STR("AutoVarCleanBeforeHUD"),
            MD_OBF_STR("AntiCrashRAM"),
            MD_OBF_STR("FloatingMenuBtnX"), MD_OBF_STR("FloatingMenuBtnY"),
            MD_OBF_STR("FloatingAimBtnX"), MD_OBF_STR("FloatingAimBtnY"),
            MD_OBF_STR("FloatingAimPosBtnX"), MD_OBF_STR("FloatingAimPosBtnY"),
            MD_OBF_STR("FloatAimBtn"),
            MD_OBF_STR("FloatAimPosBtn"),
            MD_OBF_STR("ShowMenuIcon"),
            MD_OBF_STR("LockMenuIcon"),
            MD_OBF_STR("MenuIconAutoRecovered"),
            MD_OBF_STR("MenuIconAutoRecovered_v2"),
            MD_OBF_STR("MenuIconForceShow_v3"),
            MD_OBF_STR("App_LocalHUDState"),
            MD_OBF_STR("App_LocalInAppHackState"),
            MD_OBF_STR("HideMenu1"),
            MD_OBF_STR("FloatingPanelX"),
            MD_OBF_STR("FloatingPanelY"),
            MD_OBF_STR("CustomName"),
            MD_OBF_STR("SetName"),
            MD_OBF_STR("CustomToggleBtnX"),
            MD_OBF_STR("CustomToggleBtnY"),
            MD_OBF_STR("CustomToggleBtnState"),
            MD_OBF_STR("SelectedGameId")
        ]];
    });
    return [globalKeys containsObject:key];
}

static NSString *ResolveKey(NSString *originalKey) {
    if (originalKey.length == 0) return originalKey ?: @"";
    if (IsGlobalKey(originalKey)) {
        return originalKey;
    }

    // Menu layout is global and must not itself be Lite-suffixed.
    int menuStyle = 0;
    id styleVal = nil;
    @synchronized (gCache ?: [NSNull null]) {
        styleVal = gCache[MD_OBF_STR("MenuLayoutStyle")];
    }
    if (styleVal != nil) {
        menuStyle = [styleVal intValue];
    } else {
        menuStyle = (int)[[NSUserDefaults standardUserDefaults] floatForKey:MD_OBF_STR("MenuLayoutStyle")];
    }

    if (menuStyle == 1) {
        return [NSString stringWithFormat:MD_OBF_STR("%@_Lite"), originalKey];
    }
    return originalKey;
}

static dispatch_queue_t ESPPrefsIOQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create(MD_OBF_STR("com.tranminhduc.ff.espprefs.io").UTF8String, DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

// Flush disk writes off the main thread. Memory/cache updates stay sync so
// ESPSyncFromPrefs sees toggles immediately.
static void ESPPrefsPersistAsync(BOOL forceNow) {
    ESPPrefsLoadIfNeeded();

    static dispatch_block_t sPendingBlock = nil;
    static NSObject *sPendingLock = nil;
    static dispatch_once_t lockOnce;
    dispatch_once(&lockOnce, ^{
        sPendingLock = [[NSObject alloc] init];
    });

    void (^flush)(void) = ^{
        NSDictionary *snap = nil;
        NSString *primary = nil;
        NSString *backup = nil;
        NSUserDefaults *suite = nil;
        @synchronized (gCache) {
            snap = [gCache copy];
            primary = gPrimaryPath;
            backup = gBackupPath;
            suite = gSuite;
        }
        if (!snap) return;

        ESPPrefsWriteDictionary(snap, primary);
        if (backup.length > 0) {
            ESPPrefsWriteDictionary(snap, backup);
        }
        // NSUserDefaultsDomain changes post NSUserDefaultsDidChangeNotification
        // synchronously on the caller's thread. Keeping the plist writes on
        // ESPPrefsIOQueue while dispatching NSUserDefaults domain sync to the
        // main queue prevents background-thread UIKit observer crashes.
        if (suite) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [suite setPersistentDomain:snap forName:MDPrefsSuiteName()];
                [suite synchronize];
            });
        }
        // Avoid blocking main-thread UI on every toggle with standard synchronize.
    };

    if (forceNow) {
        @synchronized (sPendingLock) {
            if (sPendingBlock) {
                dispatch_block_cancel(sPendingBlock);
                sPendingBlock = nil;
            }
        }
        // Always hop to IO queue so file writes never hit the UI thread.
        if (strcmp(dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL),
                   dispatch_queue_get_label(ESPPrefsIOQueue())) == 0) {
            flush();
        } else {
            dispatch_sync(ESPPrefsIOQueue(), flush);
        }
        return;
    }

    @synchronized (sPendingLock) {
        if (sPendingBlock) {
            dispatch_block_cancel(sPendingBlock);
            sPendingBlock = nil;
        }
        sPendingBlock = dispatch_block_create(DISPATCH_BLOCK_ASSIGN_CURRENT, ^{
            @synchronized (sPendingLock) {
                sPendingBlock = nil;
            }
            flush();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       ESPPrefsIOQueue(),
                       sPendingBlock);
    }
}

static void ESPPrefsPersist(void) {
    ESPPrefsPersistAsync(YES);
}

static void ESPPrefsSetValueEx(NSString *key, id value, BOOL schedulePersist) {
    if (key.length == 0) return;
    ESPPrefsLoadIfNeeded();

    NSString *realKey = ResolveKey(key);

    // Aimbot is disabled in this build. Refuse the write at the single point
    // every setter funnels through, so no UI path (ModMenu, ESPAim, floating
    // AIM button) can arm the camera pipeline behind the maintenance notice.
    // The key may be Lite-suffixed by ResolveKey, so both forms are checked.
    if (value != nil && value != [NSNull null] &&
        ([realKey isEqualToString:MD_OBF_STR("Aimbot")] || [realKey isEqualToString:MD_OBF_STR("Aimbot_Lite")]) &&
        ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) &&
        [value boolValue]) {
        AimbotShowMaintenanceAlert();
        value = @NO;
    }

    NSUserDefaults *suiteForWrite = gSuite;
    BOOL changed = NO;
    @synchronized (gCache) {
        if (value != nil && value != [NSNull null]) {
            // Skip no-op writes completely so periodic sync callers never trigger
            // UserDefaults churn or disk plist write/reload loops.
            id old = gCache[realKey];
            if (old != nil && [old isEqual:value]) {
                return;
            }
            gCache[realKey] = value;
            changed = YES;
            // Live drag (schedulePersist=NO): cache only — no UserDefaults / suite writes.
            // Commit path (schedulePersist=YES): sync suite + standard for other readers.
            if (schedulePersist) {
                ESPPrefsRunOnMainAsync(^{
                    [suiteForWrite setObject:value forKey:realKey];
                    [[NSUserDefaults standardUserDefaults] setObject:value forKey:realKey];
                });
            }
        } else {
            if (gCache[realKey] == nil) {
                return;
            }
            [gCache removeObjectForKey:realKey];
            changed = YES;
            if (schedulePersist) {
                ESPPrefsRunOnMainAsync(^{
                    [suiteForWrite removeObjectForKey:realKey];
                    [[NSUserDefaults standardUserDefaults] removeObjectForKey:realKey];
                });
            }
        }
    }

    if (changed && schedulePersist) {
        // Debounced disk write — UI / ESP flags update from cache immediately.
        gHasUnflushedWrites = YES;
        ESPPrefsPersistAsync(NO);
    }
}

// The ESP no longer runs in the app process. The UI writes prefs here and the
// engine that reads them lives in SpringBoard, which has its own copy of this
// cache and its own dispatch_once, so a key it read once stayed at that value
// for the lifetime of the process. That is why every mode control in the app
// looked like it did nothing: the change reached the file and never came back.
//
// So this re-reads the file when another process has touched it. The guard is
// the modification date, and a stat is cheap enough to sit on the one-second
// tick ESPSyncFromPrefs already runs on.
//
// Flushes first, so a process that writes then reads cannot have its own
// unwritten changes pulled back out from under it by its own flush.
void ESPPrefsReloadIfChanged(void)
{
    ESPPrefsLoadIfNeeded();
    if (!gPrimaryPath) return;

    if (gHasUnflushedWrites) {
        ESPPrefsSync();
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDate *mtime = [[fm attributesOfItemAtPath:gPrimaryPath error:NULL]
                        objectForKey:NSFileModificationDate];
    if (!mtime) return;
    if (gLoadedMtime && [mtime isEqualToDate:gLoadedMtime]) return;

    // Another process wrote. Clear the cache first and repopulate while
    // holding it, so a concurrent reader sees neither the stale keys nor a
    // half-filled dictionary.
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:gPrimaryPath];
    @synchronized (gCache) {
        [gCache removeAllObjects];
        if (disk.count) [gCache addEntriesFromDictionary:disk];
    }
    gLoadedMtime = mtime;
    gHasUnflushedWrites = NO;
}

static void ESPPrefsSetValue(NSString *key, id value) {
    ESPPrefsSetValueEx(key, value, YES);
}

static id ESPPrefsGetValue(NSString *key) {
    if (key.length == 0) return nil;
    ESPPrefsLoadIfNeeded();

    NSString *realKey = ResolveKey(key);
    @synchronized (gCache) {
        id cached = gCache[realKey];
        if (cached != nil) return cached;
    }

    id suiteVal = [gSuite objectForKey:realKey];
    if (suiteVal != nil) {
        @synchronized (gCache) {
            gCache[realKey] = suiteVal;
        }
        return suiteVal;
    }

    id stdVal = [[NSUserDefaults standardUserDefaults] objectForKey:realKey];
    if (stdVal != nil) {
        @synchronized (gCache) {
            gCache[realKey] = stdVal;
        }
        return stdVal;
    }

    return nil;
}

void ESPPrefsSetBool(NSString *key, BOOL value) {
    ESPPrefsSetValue(key, @(value));
}

void ESPPrefsSetFloat(NSString *key, float value) {
    ESPPrefsSetValue(key, @(value));
}

void ESPPrefsSetBoolLive(NSString *key, BOOL value) {
    ESPPrefsSetValueEx(key, @(value), NO);
}

void ESPPrefsSetFloatLive(NSString *key, float value) {
    ESPPrefsSetValueEx(key, @(value), NO);
}

void ESPPrefsSync(void) {
    // Force pending writes out now (background close / HUD launch / drag end).
    ESPPrefsPersistAsync(YES);
}

BOOL ESPPrefsBool(NSString *key, BOOL defaultValue) {
    id value = ESPPrefsGetValue(key);
    if (value == nil) return defaultValue;
    if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) {
        return [value boolValue];
    }
    return defaultValue;
}

float ESPPrefsFloat(NSString *key, float defaultValue) {
    id value = ESPPrefsGetValue(key);
    if (value == nil) return defaultValue;
    if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) {
        return [value floatValue];
    }
    return defaultValue;
}

id AppSettingsObjectForKey(NSString *key) {
    return ESPPrefsGetValue(key);
}

void AppSettingsSetObject(NSString *key, id value) {
    ESPPrefsSetValue(key, value);
}

void AppSettingsRemoveKeys(NSArray<NSString *> *keys) {
    if (keys.count == 0) return;
    ESPPrefsLoadIfNeeded();

    NSMutableArray<NSString *> *resolvedKeys = [NSMutableArray arrayWithCapacity:keys.count];
    @synchronized (gCache) {
        for (NSString *k in keys) {
            NSString *realKey = ResolveKey(k);
            [resolvedKeys addObject:realKey];
            [gCache removeObjectForKey:realKey];
        }
    }
    NSUserDefaults *suiteForRemove = gSuite;
    ESPPrefsRunOnMainAsync(^{
        for (NSString *realKey in resolvedKeys) {
            [suiteForRemove removeObjectForKey:realKey];
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:realKey];
        }
    });
    ESPPrefsPersist();
}
