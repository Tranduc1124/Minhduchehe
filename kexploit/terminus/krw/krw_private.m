#import "krw_api_internal.h"
#import "krw_private.h"

#pragma mark - Bundled demo operations

int krw_pid_hash_descriptor(uint64_t *address) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        uint64_t runtime = 0;
        if (!address) {
            return KRWAPISetError(KRWStatusInvalidArgument,
                                  @"missing PID-hash output");
        }
        if (!context.primitiveActive ||
            context->_target.socketPIDHashDescriptor == 0 ||
            __builtin_add_overflow(
                context->_target.socketPIDHashDescriptor,
                context.slide, &runtime)) {
            return KRWAPISetError(KRWStatusNotReady,
                @"resolved PID-hash descriptor is unavailable");
        }
        *address = runtime;
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

int krw_remotecall_stack_layout(KRWRemoteCallStackLayout *layout) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        uint64_t runtime = 0;
        int32_t spill = context ?
            (int32_t)context->_target.remoteCallTROSpillFromFP : 0;
        if (!layout) {
            return KRWAPISetError(KRWStatusInvalidArgument,
                                  @"missing RemoteCall layout output");
        }
        if (!context.primitiveActive ||
            context->_target.remoteCallTROLockReturn == 0 || spill == 0 ||
            context->_target.remoteCallThreadMutexOffset == 0 ||
            context->_target.remoteCallThreadCtidOffset == 0 ||
            context->_target.remoteCallThreadIPCActiveOffset == 0 ||
            context->_target.remoteCallThreadASTOffset == 0 ||
            context->_target.remoteCallTaskExcGuardOffset == 0 ||
            context->_target.remoteCallExceptionActionSize == 0 ||
            __builtin_add_overflow(
                context->_target.remoteCallTROLockReturn,
                context.slide, &runtime)) {
            return KRWAPISetError(KRWStatusNotReady,
                @"resolved RemoteCall stack layout is unavailable");
        }
        *layout = (KRWRemoteCallStackLayout){
            runtime,
            spill,
            context->_target.remoteCallThreadMutexOffset,
            context->_target.remoteCallThreadCtidOffset,
            context->_target.remoteCallThreadIPCActiveOffset,
            context->_target.remoteCallThreadASTOffset,
            context->_target.remoteCallTaskExcGuardOffset,
            context->_target.remoteCallExceptionActionSize,
        };
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

int krw_kread_bulk_session_begin(void) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        if (!context.primitiveActive) {
            return KRWAPISetError(KRWStatusNotReady,
                @"bulk session requested before KRW initialization");
        }
        NSError *error = nil;
        if (![context beginBulkReadSessionWithError:&error]) {
            return KRWAPISetError(KRWStatusPrimitiveFailed,
                error.localizedDescription ?: @"bulk session begin failed");
        }
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

int krw_kread_bulk_session_end(void) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        if (!context) {
            return KRWAPISetError(KRWStatusNotReady,
                @"bulk cleanup requested without a context");
        }
        NSError *error = nil;
        BOOL ended = [context endBulkReadSessionWithError:&error];
        if (!ended) {
            return KRWAPISetError(KRWStatusPrimitiveFailed,
                error.localizedDescription ?: @"bulk session cleanup failed");
        }
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

int krw_kmax64(uint64_t address, uint64_t value) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        if (!context.primitiveActive) {
            return KRWAPISetError(KRWStatusNotReady, @"kmax64 before krw_init");
        }
        if ([context isStableSocketCarrierActive] &&
            !context.isBulkReadSessionActive) {
            return KRWAPISetError(KRWStatusInvalidArgument,
                @"atomic kmax64 requires an open Demo bulk session");
        }
        NSError *error = nil;
        if (![context write64MaxAtAddress:address value:value
                                loadResult:NULL error:&error]) {
            return KRWAPISetError(KRWStatusPrimitiveFailed,
                [NSString stringWithFormat:@"kmax64 %@ failed: %@",
                    KRWHex64(address),
                    error.localizedDescription ?: context.lastError]);
        }
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

int krw_kwrite64_exact(uint64_t address, uint64_t value) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        if (!context.primitiveActive) {
            return KRWAPISetError(KRWStatusNotReady,
                                  @"kwrite64_exact before krw_init");
        }
        if ([context isStableSocketCarrierActive]) {
            return krw_kwritebuf(address, &value, sizeof(value));
        }
        NSError *error = nil;
        if (![context write64ExactAtAddress:address value:value error:&error]) {
            return KRWAPISetError(KRWStatusPrimitiveFailed,
                [NSString stringWithFormat:@"kwrite64_exact %@ failed: %@",
                    KRWHex64(address),
                    error.localizedDescription ?: context.lastError]);
        }
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

int krw_kwrite64_exact_noreadback(uint64_t address, uint64_t value) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        if (!context.primitiveActive ||
            ![context isStableSocketCarrierActive]) {
            return KRWAPISetError(KRWStatusNotReady,
                @"no-readback write requires the active socket carrier");
        }
        if ((address & 7) != 0) {
            return KRWAPISetError(KRWStatusInvalidArgument,
                @"no-readback write requires an aligned 8-byte address");
        }
        NSError *error = nil;
        if (![context socketCarrierStoreChunkAtAddress:address
                                                  input:&value
                                                   size:sizeof(value)
                                                  error:&error]) {
            return KRWAPISetError(KRWStatusPrimitiveFailed,
                [NSString stringWithFormat:
                    @"socket no-readback write %@ failed: %@",
                    KRWHex64(address),
                    error.localizedDescription ?: context.lastError]);
        }
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

BOOL krw_uses_socket_carrier(void) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        return context.primitiveActive &&
            [context isStableSocketCarrierActive];
    } @finally {
        [lock unlock];
    }
}

int krw_transport_quiesce(uint32_t timeout_ms) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        if (!context) {
            return KRWAPISetError(KRWStatusNotReady,
                @"transport quiesce requested without a context");
        }
        NSError *error = nil;
        NSTimeInterval timeout = (NSTimeInterval)timeout_ms / 1000.0;
        if (![context quiesceTransportWithTimeout:timeout error:&error]) {
            return KRWAPISetError(KRWStatusPrimitiveFailed,
                error.localizedDescription ?: @"ANE unload drain failed");
        }
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}

int krw_kwrite64_observed(uint64_t address, uint64_t value) {
    NSRecursiveLock *lock = KRWAPILock();
    [lock lock];
    @try {
        KRWContext *context = KRWAPIContext();
        int status = KRWAPIValidateBuffer(address, &value, sizeof(value),
                                          @"kwrite64_observed");
        if (status != KRWStatusOK) return status;
        if ((address & 7) != 0) {
            return KRWAPISetError(KRWStatusInvalidArgument,
                @"kwrite64_observed requires an aligned 8-byte address");
        }
        if (!context.isBulkReadSessionActive) {
            return KRWAPISetError(KRWStatusNotReady,
                @"kwrite64_observed requires an open bulk session");
        }
        NSError *error = nil;
        if (![context observedWrite64AtAddress:address value:value
                                          error:&error]) {
            return KRWAPISetError(KRWStatusPrimitiveFailed,
                [NSString stringWithFormat:
                    @"kwrite64_observed %@ failed: %@", KRWHex64(address),
                    error.localizedDescription ?: context.lastError]);
        }
        KRWAPIClearError();
        return KRWStatusOK;
    } @finally {
        [lock unlock];
    }
}
