#pragma once

#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

void CosmeticSyncFromPrefs(void);
bool CosmeticModNeedsFrame(void);
void CosmeticModResetProcessState(void);
void CosmeticModTick(uint64_t moduleBase, uint64_t localPawn, bool inMatch);

void CosmeticRequestCapture(void);
void CosmeticRequestApply(void);
void CosmeticRequestRestore(void);
void CosmeticRequestScanCatalog(void);
bool CosmeticImportFromPasteboard(void);

#ifdef __OBJC__
bool CosmeticImportIdsFromText(NSString *rawText, NSString **outMsgEN, NSString **outMsgVI);
NSString *CosmeticCopyStatusText(bool vi);
NSString *CosmeticCopySummaryText(bool vi);

// Full game wardrobe catalog (extracted from live AvatarWardrobeDataManager + CSSharedItemDataManager + LocManager).
// categoryFilter:
//   0  = All
//   12 = Bundle / Set
//   3  = Top
//   4  = Bottom
//   5  = Shoes
//   11 = Hair
//   1  = Hat / Head+ (1, 14)
//   8  = Mask / Eye (7, 8)
//   13 = Bag / Hands / Waist (2, 6, 13)
NSArray<NSDictionary *> *CosmeticLoadCatalogItems(NSInteger categoryFilter, NSString *searchQuery, BOOL vi);
NSInteger CosmeticCatalogTotalCount(void);
BOOL CosmeticCatalogIsScanning(void);
void CosmeticApplyCatalogItem(NSDictionary *itemDict, BOOL clearOtherSlotsForSet);
NSString *CosmeticSlotDisplayName(NSInteger slotId, BOOL vi);
#endif

uint32_t CosmeticStatusRevision(void);

#ifdef __cplusplus
}
#endif
