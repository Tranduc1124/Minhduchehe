//
//  SpringBoardMenu.h — Native UIKit floating icon & glass menu hosted in SpringBoard.
//  Zero -hud dependency; shares the active RemoteCall("SpringBoard") session
//  and g_sbIoLock owned by SpringBoardOverlay.m.
//
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// Called by SpringBoardOverlay.m inside SBoardStartOverlay() while holding g_sbIoLock.
void SBoardMenuBuildLocked(uint64_t windowScene, const double bounds[4]);

// Called by SpringBoardOverlay.m during SBoardStopOverlay / SBoardTeardownOverlayForExit
// while holding g_sbIoLock.
void SBoardMenuTeardownLocked(void);

// Called by SpringBoardOverlay.m whenever local paint/session state is discarded.
void SBoardMenuForgetLocalState(void);

// Updates capture-exclusion mask on the SpringBoard menu window (while holding g_sbIoLock).
void SBoardMenuSyncCaptureHiddenLocked(BOOL hide);

// Starts or stops the background UIKit event-poll & orientation-sync loop.
void SBoardMenuStartLoop(void);
void SBoardMenuStopLoop(void);

// Returns YES when the SpringBoard UIKit menu window is currently built and active.
BOOL SBoardMenuIsUp(void);

#ifdef __cplusplus
}
#endif
