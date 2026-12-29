// SPDX-License-Identifier: MIT
//
// STStore — 一个 json 存全部运行时状态：
//   dev.pear.swaptune.settings.json
//     { "capacity_mb":…, "swap_all_apps":…,
//       "protect": [bundle id …],
//       "status": { 上一次 apply 的结果 },
//       "_note": "不要删除" }
// 旧的 protect.json / status.json 只作回退读取，不删；dev.pear.swaptune.plist
// （老的偏好域）同样只读不写。

#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSString *STStorePath(void);
FOUNDATION_EXPORT NSMutableDictionary *STStoreRead(void);
FOUNDATION_EXPORT BOOL STStoreWrite(NSMutableDictionary *store);

FOUNDATION_EXPORT id STStoreSetting(NSString *key);
FOUNDATION_EXPORT BOOL STStoreSetSetting(NSString *key, id value);

FOUNDATION_EXPORT NSArray<NSString *> *STStoreProtected(void);
FOUNDATION_EXPORT BOOL STStoreSetProtected(NSArray<NSString *> *identifiers);

FOUNDATION_EXPORT NSDictionary *STStoreStatus(void);
FOUNDATION_EXPORT BOOL STStoreSetStatus(NSDictionary *status);
