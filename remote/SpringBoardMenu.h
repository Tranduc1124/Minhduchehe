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
// Pass allowRemote=YES only when g_sbIoLock is held and the session is healthy.
void SBoardMenuForgetLocalState(void);
void SBoardMenuForgetLocalStateEx(BOOL allowRemote);

// Updates capture-exclusion mask on the SpringBoard menu window (while holding g_sbIoLock).
void SBoardMenuSyncCaptureHiddenLocked(BOOL hide);

// Shows or hides the SpringBoard floating menu window live (while holding g_sbIoLock).
void SBoardMenuSyncVisibleLocked(BOOL visible);

// Starts or stops the background UIKit event-poll & orientation-sync loop.
void SBoardMenuStartLoop(void);
void SBoardMenuStopLoop(void);

// Returns YES when the SpringBoard UIKit menu window is currently built and active.
BOOL SBoardMenuIsUp(void);

#ifdef __cplusplus
}
#endif
