//
//  KernelBoot.m — Fl0rk-style kernel boot
//
//  Main app: kexploit + KeepAlive + hidden ESP host (timer only).
//  Drawing: SpringBoard dedicated UIWindow via RemoteCall (all-apps).
//  No DirectOverlay / SBSAccessibility path.
//

#import "KernelBoot.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <unistd.h>
#import "../kexploit/kexploit_opa334.h"
#import "../kexploit/terminus_bridge.h"
#import "../kexploit/offsets.h"
#import "../kexploit/kutils.h"
#import "../kexploit/krw.h"
#import "../esp/DSMemory.h"
#import "../remote/SpringBoardOverlay.h"
#import "../remote/RemoteCall.h"
#import "../remote/VM.h"
#import "KeepAlive.h"
#import <mach/mach.h>
#import "sources/MDShield.h"
#import "../esp/esp/ESPPrefs.h"

// From app/sources/HUDHelper.mm. Declared here rather than included so the boot
// path does not pull the HUD helper's Objective-C surface in.
extern void StopESPSession(void);
extern BOOL IsHUDEnabled(void);
extern void SetHUDEnabled(BOOL isEnabled);

kernel_boot_log_fn kernelBootLog = NULL;

static BOOL  g_booting   = NO;
static BOOL  g_ready     = NO;
static volatile int32_t g_kbBootStage3Active = 0;
// A Start tapped while a boot already owns the queue. The tap cannot start a
// second boot, so it arms this and the in-flight boot runs stages 5 and 6 when
// it gets there. See the g_booting branch in kernelBootStartEx.
static BOOL  g_startESPAfterBoot = NO;
static dispatch_queue_t g_bootQueue;

static void L(NSString *fmt, ...) NS_FORMAT_FUNCTION(1,2);
static void L(NSString *fmt, ...) {
    if (!kernelBootLog) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    dispatch_async(dispatch_get_main_queue(), ^{ kernelBootLog(s); });
}

extern kern_return_t mach_vm_allocate(task_t task, mach_vm_address_t *addr, mach_vm_size_t size, int flags);
extern kern_return_t mach_vm_deallocate(task_t task, mach_vm_address_t addr, mach_vm_size_t size);
extern kern_return_t mach_vm_map(vm_map_t target_task, mach_vm_address_t *address, mach_vm_size_t size, mach_vm_offset_t mask, int flags, mem_entry_name_port_t object, memory_object_offset_t offset, boolean_t copy, vm_prot_t cur_protection, vm_prot_t max_protection, vm_inherit_t inheritance);

static BOOL kb_is_important_krw_line(NSString *line) {
    if (!line.length) return NO;
    return [line rangeOfString:@"fail" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@"error" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@"unsupported" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@"mismatch" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@"refusing" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line hasPrefix:@"ERR"] ||
           [line hasPrefix:@"WARN"];
}

static BOOL boot_verify_local_vm_remap(void) {
    uint64_t selfTask = task_self();
    uint64_t selfMap = is_kaddr_valid(selfTask) ? task_get_vm_map(selfTask) : 0;
    if (!is_kaddr_valid(selfMap)) {
        L(@"ERR VM self-check skipped (selfMap=0x%llx)", (unsigned long long)selfMap);
        return NO;
    }

    mach_vm_address_t testBuf = 0;
    if (mach_vm_allocate(mach_task_self_, &testBuf, 0x8000ULL, VM_FLAGS_ANYWHERE) != KERN_SUCCESS || !testBuf) {
        L(@"ERR VM self-check alloc failed");
        return NO;
    }
    static const uint64_t kCanary1 = 0x4D44564D54455354ULL;
    static const uint64_t kCanary2 = 0xCAFEBABE12345678ULL;
    *(volatile uint64_t *)(uintptr_t)testBuf = kCanary1;
    *(volatile uint64_t *)(uintptr_t)(testBuf + 0x4000ULL) = kCanary2;

    struct VMShmem mapped1 = vm_map_remote_page(selfMap, (uint64_t)testBuf);
    uint64_t readback1 = mapped1.localAddress ? *(volatile uint64_t *)(uintptr_t)mapped1.localAddress : 0;
    BOOL ok1 = (mapped1.localAddress != 0 && readback1 == kCanary1);
    const char *why1 = ok1 ? "" : (vm_last_diag_error() ?: "unknown");
    if (mapped1.localAddress) mach_vm_deallocate(mach_task_self_, (mach_vm_address_t)mapped1.localAddress, 0x4000ULL);
    if (mapped1.port) mach_port_deallocate(mach_task_self_, (mach_port_name_t)mapped1.port);

    BOOL ok2 = NO;
    uint64_t readback2 = 0;
    const char *why2 = "";
    if (ok1) {
        mach_port_t memObj = MACH_PORT_NULL;
        memory_object_size_t meSz = 0x8000ULL;
        mach_vm_address_t aliasPage = 0;
        if (mach_make_memory_entry_64(mach_task_self_, &meSz, (memory_object_offset_t)testBuf,
                VM_PROT_READ | VM_PROT_WRITE, &memObj, MACH_PORT_NULL) == KERN_SUCCESS &&
            MACH_PORT_VALID(memObj) &&
            mach_vm_map(mach_task_self_, &aliasPage, 0x4000ULL, 0, VM_FLAGS_ANYWHERE,
                        memObj, 0x4000ULL, FALSE, VM_PROT_READ | VM_PROT_WRITE,
                        VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) == KERN_SUCCESS &&
            aliasPage != 0) {
            struct VMShmem mapped2 = vm_map_remote_page(selfMap, (uint64_t)aliasPage);
            readback2 = mapped2.localAddress ? *(volatile uint64_t *)(uintptr_t)mapped2.localAddress : 0;
            ok2 = (mapped2.localAddress != 0 && readback2 == kCanary2);
            if (!ok2) why2 = vm_last_diag_error() ?: "readback2 mismatch";
            if (mapped2.localAddress) mach_vm_deallocate(mach_task_self_, (mach_vm_address_t)mapped2.localAddress, 0x4000ULL);
            if (mapped2.port) mach_port_deallocate(mach_task_self_, (mach_port_name_t)mapped2.port);
            mach_vm_deallocate(mach_task_self_, aliasPage, 0x4000ULL);
        } else {
            why2 = "alias setup failed";
        }
        if (MACH_PORT_VALID(memObj)) mach_port_deallocate(mach_task_self_, memObj);
    }
    mach_vm_deallocate(mach_task_self_, testBuf, 0x8000ULL);

    BOOL ok3 = NO;
    uint64_t readback3 = 0;
    const char *why3 = "";
    if (ok1 && ok2) {
        static const uint64_t kConstCanary = 0x5249544D41444131ULL;
        uint64_t constAddr = (uint64_t)(uintptr_t)&kConstCanary;
        struct VMShmem mapped3 = vm_map_remote_page(selfMap, constAddr);
        readback3 = mapped3.localAddress
            ? *(volatile uint64_t *)(uintptr_t)(mapped3.localAddress + (constAddr & 0x3fffULL))
            : 0;
        ok3 = (mapped3.localAddress != 0 && readback3 == kConstCanary);
        if (!ok3) why3 = vm_last_diag_error() ?: "const remap mismatch";
        if (mapped3.localAddress) mach_vm_deallocate(mach_task_self_, (mach_vm_address_t)mapped3.localAddress, 0x4000ULL);
        if (mapped3.port) mach_port_deallocate(mach_task_self_, (mach_port_name_t)mapped3.port);
    }

    if (ok1 && ok2 && ok3) {
        return YES;
    }
    if (!ok1) {
        L(@"ERR VM remap self-check FAILED: %s (rb1=0x%llx)",
          (*why1) ? why1 : "unknown", (unsigned long long)readback1);
    } else if (!ok2) {
        L(@"ERR VM offset-remap check FAILED: %s (rb2=0x%llx)",
          (*why2) ? why2 : "unknown", (unsigned long long)readback2);
    } else {
        L(@"ERR VM const-remap check FAILED: %s (rb3=0x%llx)",
          (*why3) ? why3 : "unknown", (unsigned long long)readback3);
    }
    return NO;
}

static void boot_start_esp_host(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        extern int StartESPHost(void);
        StartESPHost();
        if (terminus_is_active()) {
            // On iOS 27+ Terminus without platformize, -hud cannot register
            // accessibility windows and an orphan -hud process turns app relaunch black.
            SetHUDEnabled(NO);
        } else {
            SetHUDEnabled(YES);
        }
        NSLog(@"[Boot] offscreen view host started");
    });
}

static void boot_start_sb_overlay(BOOL withESPHost) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL vmOK = boot_verify_local_vm_remap();
        int rcSelf = rc_run_local_self_test();
        if (!vmOK || rcSelf != 0) {
            const char *rcDiag = (rcSelf != 0) ? remote_call_last_diag() : NULL;
            if (rcDiag && rcDiag[0]) {
                L(@"ERR Local self-check failed (vm=%d rc=%d: %s) — host untouched.",
                  (int)vmOK, rcSelf, rcDiag);
            } else {
                L(@"ERR Local self-check failed (vm=%d rc=%d) — host untouched.",
                  (int)vmOK, rcSelf);
            }
            return;
        }
        if (withESPHost) {
            boot_start_esp_host();
        }

        static const useconds_t delaysUS[] = {0, 500000, 1500000, 2500000}; // 0s, 0.5s, 2.0s, 4.5s cumulative
        for (int attempt = 0; attempt < 4; attempt++) {
            if (delaysUS[attempt] > 0) usleep(delaysUS[attempt]);
            int sbret = SBoardStartOverlay();
            if (sbret == 0) {
                NSLog(@"[BOOT] Host overlay OK attempt %d", attempt + 1);
                L(@"OK Host overlay live (attempt %d).", attempt + 1);
                return;
            }
            RemoteCallInitFailure fail = remote_call_last_init_failure();
            const char *why = remote_call_init_failure_description(fail);
            const char *diag = remote_call_last_diag();
            NSString *whyStr = why ? [NSString stringWithUTF8String:why] : @"?";
            NSLog(@"[BOOT] Host overlay attempt %d failed rc=%d fail=%@ code=%d diag=%s",
                  attempt + 1, sbret, whyStr, (int)fail, diag ?: "");
            if (attempt == 0 && diag && diag[0]) {
                L(@"WARN Host overlay attempt %d rc=%d (%@ | %s)",
                  attempt + 1, sbret, whyStr, diag);
            } else {
                L(@"WARN Host overlay attempt %d rc=%d (%@)",
                  attempt + 1, sbret, whyStr);
            }
        }
        L(@"ERR Host overlay failed after 4 attempts.");
    });
}

static void kernelBootStartEx(BOOL kernelOnly) {
    if (!MDShieldInlineGateCheck() || !MDShieldVerifyLive(kernelOnly ? 0x4001u : 0x4002u)) {
        L(@"ERR Stage 0 check failed (0xE0).");
        StopESPSession();
        return;
    }
    if (g_booting) {
        // The launch-time boot is already on the queue. Returning here used to
        // drop the tap on the floor, and the caller had already recorded the
        // session as running before it got here -- markSessionRunning:YES and
        // SetHUDEnabled(YES) both run ahead of this call. So the Game tab went
        // to "Active" with nothing drawing and nothing queued to draw it.
        //
        // Arm the request instead. Whoever owns the queue reads it at the
        // kernel-only exit, and a plain boot needs no handling because it is
        // already going to run stages 5 and 6.
        if (!kernelOnly) {
            g_startESPAfterBoot = YES;
            L(@"WAIT Boot already running — the overlay and ESP start when it finishes.");
        }
        return;
    }
    if (g_ready) {
        L(@"OK Already booted — re-establishing SpringBoard overlay + ESP host.");
        [[KeepAlive shared] startAndWait:1.5];
        // A kernel-only boot after the fact must not drag the overlay back up.
        if (kernelOnly) {
            L(@"OK Kernel already ready — nothing else to do.");
            return;
        }
        boot_start_sb_overlay(YES);
        return;
    }

    g_booting = YES;
    if (!g_bootQueue) {
        g_bootQueue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    }

    dispatch_async(g_bootQueue, ^{
        L(@"RUN 1/6 Authorizing protected ESP access");
        if (!MDShieldInlineGateCheck() || !MDShieldVerifyLive(0x4003u)) {
            L(@"ERR 1/6 Verification failed (0xE1).");
            g_startESPAfterBoot = NO;
            g_booting = NO;
            StopESPSession();
            return;
        }
        L(@"OK Access verified.");

        L(@"RUN 2/6 Cleaning previous runtime state");
        ds_detach();
        L(@"DONE Cleanup complete.");

        L(@"RUN 3/6 Initializing kernel r/w primitives.");
        int kret = -1;
        if (SYSTEM_VERSION_GREATER_THAN_OR_EQUAL_TO(@"27.0.1")) {
            L(@"KRW Starting iOS 27 backend...");
            offsets_init();
            g_kbBootStage3Active = 1;
            kret = terminus_kexploit_init(^(NSString *line) {
                if (g_kbBootStage3Active) {
                    NSLog(@"[Terminus] %@", line);
                    if (kb_is_important_krw_line(line)) {
                        L(@"KRW %@", line);
                    }
                    return;
                }
                if (kb_is_important_krw_line(line)) {
                    static CFAbsoluteTime s_lastRuntimeKrwLog = 0;
                    CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
                    if (nowT - s_lastRuntimeKrwLog >= 5.0) {
                        s_lastRuntimeKrwLog = nowT;
                        NSLog(@"[Terminus] %@", line);
                        L(@"WARN %@", line);
                    }
                }
            });
            g_kbBootStage3Active = 0;
            if (kret == 0) {
                g_kexploit_ready = true;
                L(@"[verify] backend=ios27 target=%@", terminus_profile_summary() ?: @"unknown");
                L(@"[verify] slide=0x%llx kbase=0x%llx pidhash=0x%llx",
                  terminus_kernel_slide(), terminus_kernel_base(), terminus_pid_hash_addr());
            }
        } else {
            L(@"KRW Racing TCP socket zone allocator...");
            kret = kexploit_opa334();
            extern uint64_t g_dbg_rwSocketPcb;
            extern uint64_t g_dbg_socket;
            extern uint64_t g_dbg_thread;
            L(@"[verify] rwSocketPcb=0x%llx", g_dbg_rwSocketPcb);
            L(@"[verify] socket=0x%llx", g_dbg_socket);
            L(@"[verify] thread=0x%llx", g_dbg_thread);
        }
        if (kret != 0) {
            L(@"ERR Kernel exploit failed (%d)", kret);
            L(@"DONE Boot aborted at stage 3/6.");
            // Nothing is left to run the deferred stages 5 and 6, so drop the
            // request rather than let the next boot pick it up and start an ESP
            // nobody is watching for.
            g_startESPAfterBoot = NO;
            g_booting = NO;
            return;
        }
        L(@"OK Kernel memory r/w acquired.");

        L(@"RUN 4/6 Initializing Background KeepAlive");
        [[KeepAlive shared] startAndWait:1.5];
        L(@"OK KeepAlive started.");

        // Everything below this point is what puts the box on screen. A
        // kernel-only boot stops here: the exploit, the sandbox and KeepAlive
        // are ready, and nothing is drawn until the user asks for it.
        //
        // The one exception is a Start that arrived while this boot was already
        // running. That is g_startESPAfterBoot, and when it is set the request
        // wins over the kernel-only mode: the user asked for the ESP, so the boot
        // carries on into stages 5 and 6 instead of stopping here and reporting
        // "Kernel ready — ESP off" for a session the Game tab already calls live.
        if (kernelOnly && !g_startESPAfterBoot) {
            // "Kernel only" has to mean only, or the Game tab lies.
            //
            // ESPRealSessionRunning() is ESPHostIsRunning() ||
            // SBoardOverlayIsOn() || IsHUDEnabled(), and the last of those reads
            // a pid file and kill(pid, 0) — a -hud process from an earlier session
            // outlives this app, because it is spawned with posix_spawn and never
            // waited on. So a launch that did nothing but the exploit still
            // reported "ESP is on", and it was not only the report: that process
            // really was alive and really was drawing.
            //
            // Stopped here, after sandbox_escape, because unlinking the pid file
            // needs the filesystem escape and the kill does not; doing it earlier
            // would silently leave the pid file behind and IsHUDEnabled() would
            // keep answering yes.
            {
                const BOOL hadLeftover = IsHUDEnabled();
                StopESPSession();
                ESPPrefsSync();
                if (hadLeftover) {
                    L(@"OK Stopped a leftover ESP session from a previous run — "
                      @"this launch is kernel only.");
                }
                L(@"OK Kernel ready — ESP off (not started).");
            }
            g_ready = YES;
            g_booting = NO;
            return;
        }

        L(@"RUN 5/6 Opening SpringBoard dedicated overlay (staged)");
        if (g_startESPAfterBoot) {
            // Only reachable from a boot that started as kernel-only. Say so,
            // because the console is showing a six-stage log for a boot that was
            // asked to stop at four.
            L(@"RUN Start requested while booting — continuing past kernel-only.");
            g_startESPAfterBoot = NO;
        }
        boot_start_sb_overlay(YES);
        L(@"OK SpringBoard session pending (background).");

        L(@"RUN 6/6 Starting hidden ESP host (mirror → SpringBoard)");
        L(@"OK ESP host scheduled after local verification.");
        g_startESPAfterBoot = NO;
        g_ready = YES;
        g_booting = NO;
    });
}

void kernelBootStart(void) { kernelBootStartEx(NO); }
void kernelBootStartKernelOnly(void) { kernelBootStartEx(YES); }

BOOL kernelBootReady(void) { return g_ready; }
