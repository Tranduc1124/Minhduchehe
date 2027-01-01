//
//  PAC.h
//  Cyanide
//
//  Created by seo on 4/4/26.
//

#import <stdbool.h>
#import <stdint.h>
#import <mach/mach.h>

uint64_t native_strip(uint64_t address);
uint64_t pacia(uint64_t ptr, uint64_t modifier);
uint64_t ptrauth_blend_discriminator_wrapper(uint64_t diver, uint64_t discriminator);
uint64_t ptrauth_string_discriminator_special(const char *name);
uint64_t find_pacia_gadget(void);
void pac_cleanup(mach_port_t pacThread, mach_port_t exceptionPort, void *stack);
void pac_invalidate_thread_keys(void);
bool pac_is_local_active(void);
bool pac_remote_oracle_ready(void);
bool pac_probe_ios17_slot_with_mask(uint32_t flagOff, uint32_t clearMask);
bool pac_probe_ios17_slot_pair(uint32_t flagOff1, uint32_t clearMask1, uint32_t flagOff2, uint32_t clearMask2);
bool pac_probe_disable_user_jop_candidates(const uint32_t *offs, const uint32_t *masks, int count,
                                           uint32_t *outOff, uint32_t *outMask);
bool pac_probe_disable_user_jop_slot(uint32_t flagOff, uint32_t bitMask);
const char *pac_last_probe_diag(void);
bool pac_verify_jop_offset_causal(uint64_t remoteThreadAddr, uint32_t candRopOff, uint32_t candJopOff,
                                  const char **outStage, int *outKr, uint64_t *outMutX16, uint64_t *outCtrl);
