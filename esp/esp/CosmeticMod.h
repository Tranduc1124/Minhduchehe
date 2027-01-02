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
bool CosmeticImportFromPasteboard(void);

#ifdef __OBJC__
bool CosmeticImportIdsFromText(NSString *rawText, NSString **outMsgEN, NSString **outMsgVI);
NSString *CosmeticCopyStatusText(bool vi);
NSString *CosmeticCopySummaryText(bool vi);
#endif

uint32_t CosmeticStatusRevision(void);

#ifdef __cplusplus
}
#endif
