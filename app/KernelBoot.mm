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
#import <mach/mach.h>
#import "KeepAlive.h"
#import "sources/MDShield.h"
#import "../esp/esp/ESPPrefs.h"
#include "oxorany_include.h"

extern "C" {
#import "../kexploit/kexploit_opa334.h"
#import "../kexploit/terminus_bridge.h"
#import "../kexploit/offsets.h"
#import "../kexploit/kutils.h"
#import "../kexploit/krw.h"
#import "../esp/DSMemory.h"
#import "../remote/SpringBoardOverlay.h"
#import "../remote/RemoteCall.h"
#import "../remote/VM.h"

// From app/sources/HUDHelper.mm. Declared here rather than included so the boot
// path does not pull the HUD helper's Objective-C surface in.
void StopESPSession(void);
BOOL IsHUDEnabled(void);
void SetHUDEnabled(BOOL isEnabled);
int StartESPHost(void);

kern_return_t mach_vm_allocate(task_t task, mach_vm_address_t *addr, mach_vm_size_t size, int flags);
kern_return_t mach_vm_deallocate(task_t task, mach_vm_address_t addr, mach_vm_size_t size);
kern_return_t mach_vm_map(vm_map_t target_task, mach_vm_address_t *address, mach_vm_size_t size, mach_vm_offset_t mask, int flags, mem_entry_name_port_t object, memory_object_offset_t offset, boolean_t copy, vm_prot_t cur_protection, vm_prot_t max_protection, vm_inherit_t inheritance);
}

kernel_boot_log_fn kernelBootLog = NULL;

static BOOL  g_booting   = NO;
static BOOL  g_ready     = NO;
static volatile int32_t g_kbBootStage3Active = 0;
// A Start tapped while a boot already owns the queue. The tap cannot start a
// second boot, so it arms this and the in-flight boot runs stages 5 and 6 when
// it gets there. See the g_booting branch in kernelBootStartEx.
static BOOL  g_startESPAfterBoot = NO;
static dispatch_queue_t g_bootQueue;

static void L(NSString *fmt, ...);
static void L(NSString *fmt, ...) {
    if (!kernelBootLog) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    dispatch_async(dispatch_get_main_queue(), ^{ kernelBootLog(s); });
}

static BOOL kb_is_important_krw_line(NSString *line) {
    if (!line.length) return NO;
    return [line rangeOfString:MD_OBF_STR("fail") options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:MD_OBF_STR("error") options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:MD_OBF_STR("unsupported") options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:MD_OBF_STR("mismatch") options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:MD_OBF_STR("refusing") options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line hasPrefix:MD_OBF_STR("ERR")] ||
           [line hasPrefix:MD_OBF_STR("WARN")];
}

static BOOL boot_verify_local_vm_remap(void) {
    vm_clear_range_cache();
    uint64_t selfTask = task_self();
    uint64_t selfMap = is_kaddr_valid(selfTask) ? task_get_vm_map(selfTask) : 0;
    if (!is_kaddr_valid(selfMap)) {
        L(MD_OBF_STR("ERR VM self-check skipped (selfMap=0x%llx)"), (unsigned long long)selfMap);
        return NO;
    }

    mach_vm_address_t testBuf = 0;
    if (mach_vm_allocate(mach_task_self_, &testBuf, 0x8000ULL, VM_FLAGS_ANYWHERE) != KERN_SUCCESS || !testBuf) {
        L(MD_OBF_STR("ERR VM self-check alloc failed"));
        return NO;
    }
    static const uint64_t kCanary1 = 0x4D44564D54455354ULL;
    static const uint64_t kCanary2 = 0xCAFEBABE12345678ULL;
    *(volatile uint64_t *)(uintptr_t)testBuf = kCanary1;
    *(volatile uint64_t *)(uintptr_t)(testBuf + 0x4000ULL) = kCanary2;

    struct VMShmem mapped1 = vm_map_remote_page(selfMap, (uint64_t)testBuf);
    uint64_t readback1 = mapped1.localAddress ? *(volatile uint64_t *)(uintptr_t)mapped1.localAddress : 0;
    BOOL ok1 = (mapped1.localAddress != 0 && mapped1.port == 0 && readback1 == kCanary1);
    const char *why1 = ok1 ? "" : (vm_last_diag_error() ?: oxorany("unknown"));
    if (mapped1.localAddress) mach_vm_deallocate(mach_task_self_, (mach_vm_address_t)mapped1.localAddress, 0x4000ULL);
    if (mapped1.port) mach_port_deallocate(mach_task_self_, (mach_port_name_t)mapped1.port);

    BOOL ok4 = ok1;
    for (uint64_t iter = 0; ok4 && iter < 8; iter++) {
        uint64_t pageOff = (iter & 1ULL) * 0x4000ULL;
        uint64_t expect = (iter & 1ULL) ? (kCanary2 + iter) : (kCanary1 + iter);
        *(volatile uint64_t *)(uintptr_t)(testBuf + pageOff) = expect;
        struct VMShmem cycle = vm_map_remote_page(selfMap, (uint64_t)testBuf + pageOff);
        uint64_t got = cycle.localAddress ? *(volatile uint64_t *)(uintptr_t)cycle.localAddress : 0;
        if (!cycle.localAddress || cycle.port != 0 || got != expect) {
            ok4 = NO;
            why1 = vm_last_diag_error() ?: oxorany("remap cycle mismatch");
            readback1 = got;
        }
        if (cycle.localAddress) mach_vm_deallocate(mach_task_self_, (mach_vm_address_t)cycle.localAddress, 0x4000ULL);
        if (cycle.port) mach_port_deallocate(mach_task_self_, (mach_port_name_t)cycle.port);
    }
    *(volatile uint64_t *)(uintptr_t)testBuf = kCanary1;
    *(volatile uint64_t *)(uintptr_t)(testBuf + 0x4000ULL) = kCanary2;
    ok1 = ok4;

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
            if (!ok2) why2 = vm_last_diag_error() ?: oxorany("readback2 mismatch");
            if (mapped2.localAddress) mach_vm_deallocate(mach_task_self_, (mach_vm_address_t)mapped2.localAddress, 0x4000ULL);
            if (mapped2.port) mach_port_deallocate(mach_task_self_, (mach_port_name_t)mapped2.port);
            mach_vm_deallocate(mach_task_self_, aliasPage, 0x4000ULL);
        } else {
            why2 = oxorany("alias setup failed");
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
        if (!ok3) why3 = vm_last_diag_error() ?: oxorany("const remap mismatch");
        if (mapped3.localAddress) mach_vm_deallocate(mach_task_self_, (mach_vm_address_t)mapped3.localAddress, 0x4000ULL);
        if (mapped3.port) mach_port_deallocate(mach_task_self_, (mach_port_name_t)mapped3.port);
    }

    if (ok1 && ok2 && ok3) {
        vm_clear_range_cache();
        return YES;
    }
    vm_clear_range_cache();
    if (!ok1) {
        L(MD_OBF_STR("ERR VM remap self-check FAILED: %s (rb1=0x%llx)"),
          (*why1) ? why1 : oxorany("unknown"), (unsigned long long)readback1);
    } else if (!ok2) {
        L(MD_OBF_STR("ERR VM offset-remap check FAILED: %s (rb2=0x%llx)"),
          (*why2) ? why2 : oxorany("unknown"), (unsigned long long)readback2);
    } else {
        L(MD_OBF_STR("ERR VM const-remap check FAILED: %s (rb3=0x%llx)"),
          (*why3) ? why3 : oxorany("unknown"), (unsigned long long)readback3);
    }
    return NO;
}

static void boot_start_esp_host(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        StartESPHost();
        // Interactive UIKit menu is hosted directly inside SpringBoard via SpringBoardMenu;
        // do not spawn -hud (unsupported jailed/iOS 27 and causes orphan black-screen state).
        SetHUDEnabled(NO);
        NSLog(MD_OBF_STR("[Boot] offscreen view host started"));
    });
}

static void boot_start_sb_overlay(BOOL withESPHost) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL vmOK = boot_verify_local_vm_remap();
        int rcSelf = rc_run_local_self_test();
        if (!vmOK || rcSelf != 0) {
            const char *rcDiag = (rcSelf != 0) ? remote_call_last_diag() : NULL;
            if (rcDiag && rcDiag[0]) {
                L(MD_OBF_STR("ERR Local self-check failed (vm=%d rc=%d: %s) — host untouched."),
                  (int)vmOK, rcSelf, rcDiag);
            } else {
                L(MD_OBF_STR("ERR Local self-check failed (vm=%d rc=%d) — host untouched."),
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
                NSLog(MD_OBF_STR("[BOOT] Host overlay OK attempt %d"), attempt + 1);
                L(MD_OBF_STR("OK Host overlay live (attempt %d)."), attempt + 1);
                return;
            }
            RemoteCallInitFailure fail = remote_call_last_init_failure();
            const char *why = remote_call_init_failure_description(fail);
            const char *diag = remote_call_last_diag();
            NSString *whyStr = why ? [NSString stringWithUTF8String:why] : @"?";
            NSLog(MD_OBF_STR("[BOOT] Host overlay attempt %d failed rc=%d fail=%@ code=%d diag=%s"),
                  attempt + 1, sbret, whyStr, (int)fail, diag ?: "");
            if (attempt < 2 && diag && diag[0]) {
                L(MD_OBF_STR("WARN Host overlay attempt %d rc=%d (%@ | %s)"),
                  attempt + 1, sbret, whyStr, diag);
            } else {
                L(MD_OBF_STR("WARN Host overlay attempt %d rc=%d (%@)"),
                  attempt + 1, sbret, whyStr);
            }
        }
        L(MD_OBF_STR("ERR Host overlay failed after 4 attempts."));
    });
}

static void kernelBootStartEx(BOOL kernelOnly) {
    if (!MDShieldInlineGateCheck() || !MDShieldVerifyLive(kernelOnly ? 0x4001u : 0x4002u)) {
        L(MD_OBF_STR("ERR Stage 0 check failed (0xE0)."));
        StopESPSession();
        return;
    }
    if (g_booting) {
        if (!kernelOnly) {
            g_startESPAfterBoot = YES;
            L(MD_OBF_STR("WAIT Boot already running — the overlay and ESP start when it finishes."));
        }
        return;
    }
    if (g_ready) {
        L(MD_OBF_STR("OK Already booted — re-establishing SpringBoard overlay + ESP host."));
        [[KeepAlive shared] startAndWait:1.5];
        if (kernelOnly) {
            L(MD_OBF_STR("OK Kernel already ready — nothing else to do."));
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
        L(MD_OBF_STR("RUN 1/6 Authorizing protected ESP access"));
        if (!MDShieldInlineGateCheck() || !MDShieldVerifyLive(0x4003u)) {
            L(MD_OBF_STR("ERR 1/6 Verification failed (0xE1)."));
            g_startESPAfterBoot = NO;
            g_booting = NO;
            StopESPSession();
            return;
        }
        L(MD_OBF_STR("OK Access verified."));

        L(MD_OBF_STR("RUN 2/6 Cleaning previous runtime state"));
        ds_detach();
        L(MD_OBF_STR("DONE Cleanup complete."));

        L(MD_OBF_STR("RUN 3/6 Initializing kernel r/w primitives."));
        int kret = -1;
        if (SYSTEM_VERSION_GREATER_THAN_OR_EQUAL_TO(MD_OBF_STR("27.0.1"))) {
            L(MD_OBF_STR("KRW Starting iOS 27 backend..."));
            offsets_init();
            g_kbBootStage3Active = 1;
            kret = terminus_kexploit_init(^(NSString *line) {
                if (g_kbBootStage3Active) {
                    NSLog(MD_OBF_STR("[Terminus] %@"), line);
                    if (kb_is_important_krw_line(line)) {
                        L(MD_OBF_STR("KRW %@"), line);
                    }
                    return;
                }
                if (kb_is_important_krw_line(line)) {
                    static CFAbsoluteTime s_lastRuntimeKrwLog = 0;
                    CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
                    if (nowT - s_lastRuntimeKrwLog >= 5.0) {
                        s_lastRuntimeKrwLog = nowT;
                        NSLog(MD_OBF_STR("[Terminus] %@"), line);
                        L(MD_OBF_STR("WARN %@"), line);
                    }
                }
            });
            g_kbBootStage3Active = 0;
            if (kret == 0) {
                g_kexploit_ready = true;
                L(MD_OBF_STR("[verify] backend=ios27 target=%@"), terminus_profile_summary() ?: MD_OBF_STR("unknown"));
                L(MD_OBF_STR("[verify] slide=0x%llx kbase=0x%llx pidhash=0x%llx"),
                  terminus_kernel_slide(), terminus_kernel_base(), terminus_pid_hash_addr());
            }
        } else {
            L(MD_OBF_STR("KRW Racing TCP socket zone allocator..."));
            kret = kexploit_opa334();
            extern uint64_t g_dbg_rwSocketPcb;
            extern uint64_t g_dbg_socket;
            extern uint64_t g_dbg_thread;
            L(MD_OBF_STR("[verify] rwSocketPcb=0x%llx"), g_dbg_rwSocketPcb);
            L(MD_OBF_STR("[verify] socket=0x%llx"), g_dbg_socket);
            L(MD_OBF_STR("[verify] thread=0x%llx"), g_dbg_thread);
        }
        if (kret != 0) {
            L(MD_OBF_STR("ERR Kernel exploit failed (%d)"), kret);
            L(MD_OBF_STR("DONE Boot aborted at stage 3/6."));
            g_startESPAfterBoot = NO;
            g_booting = NO;
            return;
        }
        L(MD_OBF_STR("OK Kernel memory r/w acquired."));

        L(MD_OBF_STR("RUN 4/6 Initializing Background KeepAlive"));
        [[KeepAlive shared] startAndWait:1.5];
        L(MD_OBF_STR("OK KeepAlive started."));

        if (kernelOnly && !g_startESPAfterBoot) {
            {
                const BOOL hadLeftover = IsHUDEnabled();
                StopESPSession();
                ESPPrefsSync();
                if (hadLeftover) {
                    L(MD_OBF_STR("OK Stopped a leftover ESP session from a previous run — this launch is kernel only."));
                }
                L(MD_OBF_STR("OK Kernel ready — ESP off (not started)."));
            }
            g_ready = YES;
            g_booting = NO;
            return;
        }

        L(MD_OBF_STR("RUN 5/6 Opening SpringBoard dedicated overlay (staged)"));
        if (g_startESPAfterBoot) {
            L(MD_OBF_STR("RUN Start requested while booting — continuing past kernel-only."));
            g_startESPAfterBoot = NO;
        }
        boot_start_sb_overlay(YES);
        L(MD_OBF_STR("OK SpringBoard session pending (background)."));

        L(MD_OBF_STR("RUN 6/6 Starting hidden ESP host (mirror → SpringBoard)"));
        L(MD_OBF_STR("OK ESP host scheduled after local verification."));
        g_startESPAfterBoot = NO;
        g_ready = YES;
        g_booting = NO;
    });
}

void kernelBootStart(void) { kernelBootStartEx(NO); }
void kernelBootStartKernelOnly(void) { kernelBootStartEx(YES); }

BOOL kernelBootReady(void) { return g_ready; }
