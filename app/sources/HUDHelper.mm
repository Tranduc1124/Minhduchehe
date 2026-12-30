
#import <cstdint>
#import <spawn.h>
#import <notify.h>
#import "rootless.h"
#import <mach-o/dyld.h>

#import "HUDHelper.h"
#import "MDShield.h"
#include "oxorany_include.h"

// Real headers, not forward declarations. This is a .mm, so anything declared
// here without extern "C" gets C++ linkage and the symbol does not match the
// one the linker found in DirectOverlay.mm / SpringBoardOverlay.m. All three
// headers already wrap their declarations.
#import "ESPPrefs.h"
#import "DirectOverlay.h"
#import "SpringBoardOverlay.h"
#import "../esp/DSMemory.h"
#import "../esp/menu.h"
#import "../../kexploit/kexploit_opa334.h"
#import "../../kexploit/kutils.h"
#import "../../platformize.h"

extern "C" char **environ;

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern "C" int posix_spawnattr_set_persona_np(const posix_spawnattr_t* __restrict, uid_t, uint32_t);
extern "C" int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t* __restrict, uid_t);
extern "C" int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t* __restrict, uid_t);

BOOL IsHUDEnabled(void)
{
    NSString *path = ROOT_PATH_NS(PID_PATH);
    NSString *pidString = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!pidString.length)
        return NO;
    pid_t pid = (pid_t)[pidString intValue];
    int k = kill(pid, 0);
    return (k == 0);
}

void SetHUDEnabled(BOOL isEnabled)
{
    if (isEnabled)
    {
        if (!g_kexploit_ready) return;
        if (IsHUDEnabled()) return;

        static char *executablePath = NULL;
        if (!executablePath) {
            uint32_t executablePathSize = 0;
            _NSGetExecutablePath(NULL, &executablePathSize);
            if (executablePathSize == 0) return;
            executablePath = (char *)calloc(1, executablePathSize);
            if (!executablePath) return;
            _NSGetExecutablePath(executablePath, &executablePathSize);
        }

        pid_t task_pid = 0;
        const char *args[] = { executablePath, oxorany("-hud"), NULL };
        if (posix_spawn(&task_pid, executablePath, NULL, NULL, (char **)args, environ) == 0 && task_pid > 0) {
            uint64_t hud_proc = proc_find(task_pid);
            if (hud_proc && hud_proc != (uint64_t)-1) {
                platformize_self(hud_proc);
            }
        }
    }
    else
    {
        notify_post(NOTIFY_DESTROY_HUD);
        NSString *pidString = [NSString stringWithContentsOfFile:ROOT_PATH_NS(PID_PATH)
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];

        if (pidString)
        {
            pid_t pid = (pid_t)[pidString intValue];
            if (pid > 0) kill(pid, SIGKILL);
            unlink([ROOT_PATH_NS(PID_PATH) UTF8String]);
        }
    }
}

void RequestExitHUD(void)
{
    const char *path = [ROOT_PATH_NS(PID_PATH) UTF8String];
    if (path) unlink(path);
    exit(0);
}

BOOL ESPRealSessionRunning(void)
{
    // Only the three signals that report something that is actually running.
    // No pref: a pref survives the process that wrote it, so it describes the
    // last launch rather than this one.
    return ESPHostIsRunning() || SBoardOverlayIsOn() || IsHUDEnabled();
}

BOOL IsESPSessionRunning(void)
{
    if (ESPRealSessionRunning()) return YES;
    // The pref is a deliberate optimistic flag so the row turns into a stop
    // button the instant it is tapped instead of waiting for a poll. It is
    // also the one thing here that can be left over from a previous launch,
    // which is why MainApplicationDelegate clears it at start when nothing is
    // running, and why StopESPSession clears it too. Reading it without that
    // pair made the Game tab show "Active" after a kernel-only boot, so the
    // first tap killed a session that did not exist and the second one started
    // the real one.
    return ESPPrefsBool(MD_OBF_STR("App_LocalHUDState"), NO);
}

void StopESPSession(void)
{
    // Three separate sessions have to be told, in this order: the local host
    // first so nothing republishes a frame, then full SpringBoard overlay
    // teardown (pthread_exit on the synthetic trojan thread + port cleanup so
    // background kill/swipe cannot escalate 0x401 into SpringBoard SIGBUS),
    // then the -hud process.
    StopESPHost();
    SBoardTeardownOverlayForExit();
    SetHUDEnabled(NO);
    ds_detach();
    // The optimistic flag, cleared with the real session. Left set, it made the
    // next launch open on a Stop button for a session that had ended a
    // hundred launches earlier.
    ESPPrefsSetBool(MD_OBF_STR("App_LocalHUDState"), NO);
    ESPPrefsSync();
}
