#define _DARWIN_C_SOURCE

#include "kernel_layout.h"

#include <mach-o/loader.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define KRW_LC_DYLD_CHAINED_FIXUPS 0x80000034u
#define KRW_LC_FILESET_ENTRY 0x80000035u
#define KRW_CHAINED_PTR_64_KERNEL_CACHE 8u
#define KRW_MAX_SEGMENTS 32u
#define KRW_MAX_STRING_HITS 8u

typedef struct {
    const uint8_t *bytes;
    size_t length;
} KRWReader;

typedef struct {
    char name[17];
    uint64_t vmaddr;
    uint64_t vmsize;
    uint64_t fileoff;
    uint64_t filesize;
    int32_t initprot;
    size_t commandOffset;
    uint32_t sectionCount;
} KRWSegment;

typedef struct {
    KRWSegment segments[KRW_MAX_SEGMENTS];
    size_t segmentCount;
} KRWImage;

typedef struct {
    uint64_t address;
    uint64_t size;
} KRWSection;

typedef struct {
    KRWImage root;
    KRWImage kernel;
    KRWImage graphics;
    KRWImage ane;
    uint32_t aneGeneration;
} KRWCollection;

typedef struct {
    uint64_t control;
    uint64_t dataFromCode;
} KRWHostStats;

typedef struct {
    uint64_t countPointer;
    uint64_t tablePointer;
} KRWAperture;

static int KRWFail(char *reason, size_t reasonSize, const char *format, ...)
{
    if (reason && reasonSize) {
        va_list arguments;
        va_start(arguments, format);
        vsnprintf(reason, reasonSize, format, arguments);
        va_end(arguments);
    }
    return -1;
}

static bool KRWRange(const KRWReader *reader, uint64_t offset, uint64_t size)
{
    return offset <= reader->length && size <= reader->length - offset;
}

static bool KRWRead16(const KRWReader *reader, uint64_t offset,
                      uint16_t *value)
{
    if (!KRWRange(reader, offset, sizeof(*value))) return false;
    memcpy(value, reader->bytes + offset, sizeof(*value));
    return true;
}

static bool KRWRead32(const KRWReader *reader, uint64_t offset,
                      uint32_t *value)
{
    if (!KRWRange(reader, offset, sizeof(*value))) return false;
    memcpy(value, reader->bytes + offset, sizeof(*value));
    return true;
}

static bool KRWRead64(const KRWReader *reader, uint64_t offset,
                      uint64_t *value)
{
    if (!KRWRange(reader, offset, sizeof(*value))) return false;
    memcpy(value, reader->bytes + offset, sizeof(*value));
    return true;
}

static bool KRWAdd64(uint64_t left, uint64_t right, uint64_t *result)
{
    return !__builtin_add_overflow(left, right, result);
}

static bool KRWNameEquals(const char field[16], const char *name)
{
    char expected[16] = {0};
    size_t length = strlen(name);
    if (length >= sizeof(expected)) return false;
    memcpy(expected, name, length);
    return memcmp(field, expected, sizeof(expected)) == 0;
}

static void KRWCopyName(char output[17], const char input[16])
{
    memcpy(output, input, 16);
    output[16] = 0;
}

static int KRWParseImage(const KRWReader *reader, size_t fileoff,
                         KRWImage *image, char *reason, size_t reasonSize)
{
    memset(image, 0, sizeof(*image));
    if (!KRWRange(reader, fileoff, sizeof(struct mach_header_64))) {
        return KRWFail(reason, reasonSize,
                       "Mach-O header at 0x%zx exceeds kernelcache", fileoff);
    }
    struct mach_header_64 header;
    memcpy(&header, reader->bytes + fileoff, sizeof(header));
    if (header.magic != MH_MAGIC_64 ||
        !KRWRange(reader, fileoff + sizeof(header), header.sizeofcmds)) {
        return KRWFail(reason, reasonSize,
                       "invalid Mach-O header at 0x%zx", fileoff);
    }
    uint64_t cursor = fileoff + sizeof(header);
    const uint64_t commandsEnd = cursor + header.sizeofcmds;
    for (uint32_t index = 0; index < header.ncmds; ++index) {
        struct load_command command;
        if (!KRWRange(reader, cursor, sizeof(command))) {
            return KRWFail(reason, reasonSize,
                           "truncated Mach-O load command");
        }
        memcpy(&command, reader->bytes + cursor, sizeof(command));
        if (command.cmdsize < sizeof(command) ||
            command.cmdsize > commandsEnd - cursor) {
            return KRWFail(reason, reasonSize,
                           "invalid Mach-O load command size");
        }
        if (command.cmd == LC_SEGMENT_64) {
            if (command.cmdsize < sizeof(struct segment_command_64) ||
                image->segmentCount >= KRW_MAX_SEGMENTS) {
                return KRWFail(reason, reasonSize,
                               "invalid or excessive segment table");
            }
            struct segment_command_64 segment;
            memcpy(&segment, reader->bytes + cursor, sizeof(segment));
            uint64_t sectionBytes = 0;
            if (__builtin_mul_overflow((uint64_t)segment.nsects,
                                      sizeof(struct section_64),
                                      &sectionBytes) ||
                sizeof(segment) + sectionBytes > command.cmdsize) {
                return KRWFail(reason, reasonSize,
                               "segment section table exceeds command");
            }
            KRWSegment *output = &image->segments[image->segmentCount++];
            KRWCopyName(output->name, segment.segname);
            output->vmaddr = segment.vmaddr;
            output->vmsize = segment.vmsize;
            output->fileoff = segment.fileoff;
            output->filesize = segment.filesize;
            output->initprot = segment.initprot;
            output->commandOffset = (size_t)cursor;
            output->sectionCount = segment.nsects;
        }
        cursor += command.cmdsize;
    }
    if (cursor != commandsEnd) {
        return KRWFail(reason, reasonSize,
                       "Mach-O load command sizes do not add up");
    }
    return 0;
}

static const KRWSegment *KRWFindSegment(const KRWImage *image,
                                        const char *name)
{
    const KRWSegment *match = NULL;
    for (size_t index = 0; index < image->segmentCount; ++index) {
        if (strcmp(image->segments[index].name, name) != 0) continue;
        if (match) return NULL;
        match = &image->segments[index];
    }
    return match;
}

static int KRWFindSection(const KRWReader *reader,
                          const KRWSegment *segment,
                          const char *name,
                          KRWSection *section,
                          char *reason,
                          size_t reasonSize)
{
    size_t matches = 0;
    for (uint32_t index = 0; index < segment->sectionCount; ++index) {
        uint64_t offset = segment->commandOffset +
            sizeof(struct segment_command_64) +
            (uint64_t)index * sizeof(struct section_64);
        if (!KRWRange(reader, offset, sizeof(struct section_64))) {
            return KRWFail(reason, reasonSize,
                           "section record exceeds kernelcache");
        }
        struct section_64 source;
        memcpy(&source, reader->bytes + offset, sizeof(source));
        if (!KRWNameEquals(source.sectname, name)) continue;
        ++matches;
        section->address = source.addr;
        section->size = source.size;
    }
    if (matches != 1) {
        return KRWFail(reason, reasonSize,
                       "segment %s has %zu sections named %s",
                       segment->name, matches, name);
    }
    return 0;
}

static int KRWEntryName(const KRWReader *reader, uint64_t commandOffset,
                        uint32_t commandSize, const char **name,
                        uint64_t *memberFileoff)
{
    uint32_t nameOffset = 0;
    if (commandSize < 32 ||
        !KRWRead64(reader, commandOffset + 16, memberFileoff) ||
        !KRWRead32(reader, commandOffset + 24, &nameOffset) ||
        nameOffset >= commandSize) {
        return -1;
    }
    const uint8_t *start = reader->bytes + commandOffset + nameOffset;
    size_t available = commandSize - nameOffset;
    if (!memchr(start, 0, available)) return -1;
    *name = (const char *)start;
    return 0;
}

static int KRWParseCollection(const KRWReader *reader,
                              KRWCollection *collection,
                              char *reason,
                              size_t reasonSize)
{
    memset(collection, 0, sizeof(*collection));
    if (KRWParseImage(reader, 0, &collection->root,
                      reason, reasonSize) != 0) return -1;
    const struct mach_header_64 *header = (const void *)reader->bytes;
    uint64_t cursor = sizeof(*header);
    uint64_t commandsEnd = cursor + header->sizeofcmds;
    size_t kernelMatches = 0;
    size_t graphicsMatches = 0;
    size_t aneMatches = 0;
    size_t kernelFileoff = 0;
    size_t graphicsFileoff = 0;
    size_t aneFileoff = 0;
    for (uint32_t index = 0; index < header->ncmds; ++index) {
        struct load_command command;
        memcpy(&command, reader->bytes + cursor, sizeof(command));
        if (command.cmd == KRW_LC_FILESET_ENTRY) {
            const char *name = NULL;
            uint64_t memberFileoff = 0;
            if (KRWEntryName(reader, cursor, command.cmdsize, &name,
                             &memberFileoff) != 0 ||
                memberFileoff > SIZE_MAX) {
                return KRWFail(reason, reasonSize,
                               "invalid fileset member command");
            }
            if (strcmp(name, "com.apple.kernel") == 0) {
                kernelFileoff = (size_t)memberFileoff;
                ++kernelMatches;
            } else if (strcmp(name,
                    "com.apple.iokit.IOMobileGraphicsFamily") == 0) {
                graphicsFileoff = (size_t)memberFileoff;
                ++graphicsMatches;
            } else if (strcmp(name,
                    "com.apple.driver.AppleH11ANEInterface") == 0) {
                collection->aneGeneration = KRWANEGenerationH11;
                aneFileoff = (size_t)memberFileoff;
                ++aneMatches;
            } else if (strcmp(name,
                    "com.apple.driver.AppleH16ANEInterface") == 0) {
                collection->aneGeneration = KRWANEGenerationH16;
                aneFileoff = (size_t)memberFileoff;
                ++aneMatches;
            }
        }
        cursor += command.cmdsize;
    }
    if (cursor != commandsEnd || kernelMatches != 1 ||
        graphicsMatches != 1 || aneMatches != 1) {
        return KRWFail(reason, reasonSize,
                       "required fileset members are not unique");
    }
    if (KRWParseImage(reader, kernelFileoff,
                      &collection->kernel, reason, reasonSize) != 0 ||
        KRWParseImage(reader, graphicsFileoff,
                      &collection->graphics, reason, reasonSize) != 0 ||
        KRWParseImage(reader, aneFileoff,
                      &collection->ane, reason, reasonSize) != 0) {
        return -1;
    }
    return 0;
}

static bool KRWVMToFile(const KRWImage *image, uint64_t address,
                        uint64_t size, uint64_t *fileoff)
{
    for (size_t index = 0; index < image->segmentCount; ++index) {
        const KRWSegment *segment = &image->segments[index];
        if (address < segment->vmaddr) continue;
        uint64_t delta = address - segment->vmaddr;
        if (delta <= segment->filesize &&
            size <= segment->filesize - delta &&
            KRWAdd64(segment->fileoff, delta, fileoff)) return true;
    }
    return false;
}

static bool KRWVMRange(const KRWImage *image, uint64_t address, uint64_t size)
{
    for (size_t index = 0; index < image->segmentCount; ++index) {
        const KRWSegment *segment = &image->segments[index];
        if (address < segment->vmaddr) continue;
        uint64_t delta = address - segment->vmaddr;
        if (delta <= segment->vmsize && size <= segment->vmsize - delta) {
            return true;
        }
    }
    return false;
}

static int64_t KRWSignExtend(uint64_t value, unsigned bits)
{
    const uint64_t sign = UINT64_C(1) << (bits - 1);
    return (int64_t)((value ^ sign) - sign);
}

static bool KRWADRPPage(uint64_t pc, uint32_t instruction,
                        uint64_t *page, uint32_t *reg)
{
    if ((instruction & 0x9f000000u) != 0x90000000u) return false;
    uint64_t immediate = ((instruction >> 29) & 3u) |
        (((uint64_t)(instruction >> 5) & 0x7ffffu) << 2);
    *page = ((pc & ~UINT64_C(0xfff)) +
             ((uint64_t)KRWSignExtend(immediate, 21) << 12));
    *reg = instruction & 0x1fu;
    return true;
}

static bool KRWADRPAdd(uint64_t pc, uint32_t adrp, uint32_t add,
                       uint64_t *address)
{
    uint64_t page = 0;
    uint32_t reg = 0;
    if (!KRWADRPPage(pc, adrp, &page, &reg) ||
        (add & 0xff000000u) != 0x91000000u ||
        (add & 0x1fu) != reg || ((add >> 5) & 0x1fu) != reg) return false;
    uint64_t immediate = (add >> 10) & 0xfffu;
    if (add & (1u << 22)) immediate <<= 12;
    *address = page + immediate;
    return true;
}

static bool KRWADRPLoad(uint64_t pc, uint32_t adrp, uint32_t load,
                        uint64_t *address)
{
    uint64_t page = 0;
    uint32_t reg = 0;
    if (!KRWADRPPage(pc, adrp, &page, &reg) ||
        ((load >> 5) & 0x1fu) != reg) return false;
    uint32_t scale = 0;
    switch (load & 0xffc00000u) {
        case 0x39400000u: scale = 1; break;
        case 0xb9400000u: scale = 4; break;
        case 0xf9400000u: scale = 8; break;
        default: return false;
    }
    *address = page + ((uint64_t)((load >> 10) & 0xfffu) * scale);
    return true;
}

static uint32_t KRWCodeWord(const uint8_t *code, size_t offset)
{
    uint32_t value = 0;
    memcpy(&value, code + offset, sizeof(value));
    return value;
}

typedef struct {
    uint32_t frameSize;
    uint32_t slots[32];
    bool saved[32];
} KRWANEPrologue;

typedef struct {
    uint32_t reg;
    uint32_t offset;
    uint32_t adjustment;
} KRWANESavedRegister;

static bool KRWBranchTarget(uint64_t pc, uint32_t instruction,
                            uint64_t *target)
{
    if ((instruction & 0xfc000000u) != 0x94000000u) return false;
    const int64_t immediate = KRWSignExtend(
        instruction & 0x03ffffffu, 26) * 4;
    *target = pc + (uint64_t)immediate;
    return true;
}

static bool KRWFindFunctionStart(const uint8_t *code, size_t length,
                                 size_t offset, size_t *start)
{
    if (offset >= length || (offset & 3u)) return false;
    for (;;) {
        if (KRWCodeWord(code, offset) == 0xd503245fu) {
            *start = offset;
            return true;
        }
        if (offset < 4) return false;
        offset -= 4;
    }
}

static bool KRWFindUniqueCaller(const uint8_t *code, size_t length,
                                uint64_t vmaddr, uint64_t target,
                                size_t *caller)
{
    bool found = false;
    size_t selected = 0;
    for (size_t offset = 0; offset + 4 <= length; offset += 4) {
        uint64_t branchTarget = 0;
        if (!KRWBranchTarget(vmaddr + offset, KRWCodeWord(code, offset),
                             &branchTarget) || branchTarget != target) {
            continue;
        }
        size_t start = 0;
        if (!KRWFindFunctionStart(code, length, offset, &start) ||
            (found && start != selected)) return false;
        found = true;
        selected = start;
    }
    if (found) *caller = selected;
    return found;
}

static bool KRWDecodeSTPX(uint32_t instruction, bool *preindexed,
                          int32_t *offset, uint32_t *first,
                          uint32_t *second)
{
    const uint32_t mode = instruction & 0xffc00000u;
    if ((mode != 0xa9000000u && mode != 0xa9800000u) ||
        ((instruction >> 5) & 0x1fu) != 31) return false;
    *preindexed = mode == 0xa9800000u;
    *offset = (int32_t)KRWSignExtend((instruction >> 15) & 0x7fu, 7) * 8;
    *first = instruction & 0x1fu;
    *second = (instruction >> 10) & 0x1fu;
    return true;
}

static bool KRWDecodeSubSP(uint32_t instruction, uint32_t *amount)
{
    if ((instruction & 0xff0003ffu) != 0xd10003ffu) return false;
    uint32_t value = (instruction >> 10) & 0xfffu;
    if (instruction & (1u << 22)) value <<= 12;
    *amount = value;
    return true;
}

static int KRWParseANEPrologue(const uint8_t *code, size_t length,
                               size_t start, KRWANEPrologue *prologue)
{
    memset(prologue, 0, sizeof(*prologue));
    KRWANESavedRegister saved[48] = {0};
    size_t savedCount = 0;
    uint32_t adjustment = 0;
    const size_t end = start + 24 * 4 < length ?
        start + 24 * 4 : length;
    for (size_t offset = start; offset + 4 <= end; offset += 4) {
        const uint32_t instruction = KRWCodeWord(code, offset);
        bool preindexed = false;
        int32_t pairOffset = 0;
        uint32_t first = 0;
        uint32_t second = 0;
        uint32_t subtraction = 0;
        if (KRWDecodeSTPX(instruction, &preindexed, &pairOffset,
                          &first, &second)) {
            if (preindexed) {
                if (pairOffset >= 0 ||
                    (uint32_t)(-pairOffset) > UINT32_MAX - adjustment) {
                    return -1;
                }
                adjustment += (uint32_t)(-pairOffset);
                pairOffset = 0;
            }
            if (pairOffset < 0 || savedCount + 2 > 48) return -1;
            saved[savedCount++] = (KRWANESavedRegister){
                first, (uint32_t)pairOffset, adjustment,
            };
            saved[savedCount++] = (KRWANESavedRegister){
                second, (uint32_t)pairOffset + 8, adjustment,
            };
        } else if (KRWDecodeSubSP(instruction, &subtraction)) {
            if (subtraction > UINT32_MAX - adjustment) return -1;
            adjustment += subtraction;
        }
    }
    if (adjustment == 0 || savedCount == 0) return -1;
    prologue->frameSize = adjustment;
    for (size_t index = 0; index < savedCount; ++index) {
        if (saved[index].reg >= 31 || saved[index].adjustment > adjustment ||
            saved[index].offset >
                UINT32_MAX - (adjustment - saved[index].adjustment)) {
            return -1;
        }
        prologue->slots[saved[index].reg] = adjustment -
            saved[index].adjustment + saved[index].offset;
        prologue->saved[saved[index].reg] = true;
    }
    return 0;
}

static bool KRWDecodeAddX(uint32_t instruction, uint32_t *destination,
                          uint32_t *source, uint32_t *immediate)
{
    if ((instruction & 0xff000000u) != 0x91000000u) return false;
    uint32_t value = (instruction >> 10) & 0xfffu;
    if (instruction & (1u << 22)) value <<= 12;
    *destination = instruction & 0x1fu;
    *source = (instruction >> 5) & 0x1fu;
    *immediate = value;
    return true;
}

static bool KRWDecodeLDRX(uint32_t instruction, uint32_t *destination,
                          uint32_t *source, uint32_t *offset)
{
    if ((instruction & 0xffc00000u) != 0xf9400000u) return false;
    *destination = instruction & 0x1fu;
    *source = (instruction >> 5) & 0x1fu;
    *offset = ((instruction >> 10) & 0xfffu) * 8;
    return true;
}

static bool KRWDecodeLDRW(uint32_t instruction, uint32_t *destination,
                          uint32_t *source, uint32_t *offset)
{
    if ((instruction & 0xffc00000u) != 0xb9400000u) return false;
    *destination = instruction & 0x1fu;
    *source = (instruction >> 5) & 0x1fu;
    *offset = ((instruction >> 10) & 0xfffu) * 4;
    return true;
}

static bool KRWDecodeSTRX(uint32_t instruction, uint32_t *value,
                          uint32_t *base, uint32_t *offset)
{
    if ((instruction & 0xffc00000u) != 0xf9000000u) return false;
    *value = instruction & 0x1fu;
    *base = (instruction >> 5) & 0x1fu;
    *offset = ((instruction >> 10) & 0xfffu) * 8;
    return true;
}

static bool KRWDecodeSTRW(uint32_t instruction, uint32_t *value,
                          uint32_t *base, uint32_t *offset)
{
    if ((instruction & 0xffc00000u) != 0xb9000000u) return false;
    *value = instruction & 0x1fu;
    *base = (instruction >> 5) & 0x1fu;
    *offset = ((instruction >> 10) & 0xfffu) * 4;
    return true;
}

static bool KRWIsCMPWImmediate(uint32_t instruction, uint32_t immediate)
{
    return (instruction & 0xffc0001fu) == 0x7100001fu &&
        ((instruction >> 10) & 0xfffu) == immediate;
}

static bool KRWIsMaximum(uint32_t instruction, uint32_t destination,
                         uint32_t other)
{
    const uint32_t output = instruction & 0x1fu;
    const uint32_t left = (instruction >> 5) & 0x1fu;
    const uint32_t right = (instruction >> 16) & 0x1fu;
    if ((instruction & 0xffe00000u) == 0x9ac00000u) {
        return output == destination && left == destination && right == other;
    }
    return (instruction & 0xffe00c00u) == 0x9a800000u &&
        ((instruction >> 12) & 0xfu) == 8 &&
        output == destination && left == destination && right == other;
}

static int KRWFindANEReadFlow(const uint8_t *code, size_t length,
                              uint32_t *resultRegister,
                              uint32_t *linkOffset)
{
    size_t matches = 0;
    uint32_t selectedRegister = 0;
    uint32_t selectedLink = 0;
    for (size_t offset = 20; offset + 25 * 4 <= length; offset += 4) {
        if (!KRWIsCMPWImmediate(KRWCodeWord(code, offset), 0x101)) continue;
        bool haveStore = false;
        bool haveObjectLoad = false;
        bool haveContextLoad = false;
        uint32_t result = 0;
        uint32_t context = 0;
        uint32_t link = 0;
        for (size_t back = offset; back > offset - 20; back -= 4) {
            const uint32_t instruction = KRWCodeWord(code, back - 4);
            uint32_t value = 0;
            uint32_t base = 0;
            uint32_t field = 0;
            if (!haveStore &&
                KRWDecodeSTRW(instruction, &value, &base, &field) &&
                field == 0x94) {
                result = base;
                haveStore = true;
            } else if (haveStore && !haveObjectLoad &&
                       KRWDecodeLDRW(instruction, &value, &base, &field) &&
                       field == 0x48) {
                haveObjectLoad = true;
            } else if (haveObjectLoad &&
                       KRWDecodeLDRX(instruction, &value, &base, &field)) {
                context = base;
                link = field;
                haveContextLoad = true;
                break;
            }
        }
        if (!haveContextLoad) continue;
        bool envelope = false;
        for (size_t next = offset + 4;
             next < offset + 25 * 4 && next + 4 <= length; next += 4) {
            uint32_t value = 0;
            uint32_t base = 0;
            uint32_t field = 0;
            if (!KRWDecodeLDRX(KRWCodeWord(code, next),
                               &value, &base, &field) ||
                base != context || field != link + 8) continue;
            const size_t storeEnd = next + 12 * 4 < length ?
                next + 12 * 4 : length;
            for (size_t store = next; store + 4 <= storeEnd; store += 4) {
                if (KRWDecodeSTRW(KRWCodeWord(code, store),
                                  &value, &base, &field) &&
                    base == result && field == 0x90) {
                    envelope = true;
                    break;
                }
            }
            if (envelope) break;
        }
        if (!envelope) continue;
        ++matches;
        selectedRegister = result;
        selectedLink = link;
    }
    if (matches != 1) return -1;
    *resultRegister = selectedRegister;
    *linkOffset = selectedLink;
    return 0;
}

static int KRWFindANEWriteFlow(const uint8_t *code, size_t length,
                               uint32_t *pointerRegister)
{
    size_t matches = 0;
    uint32_t selected = 0;
    for (size_t offset = 0; offset + 5 * 4 <= length; offset += 4) {
        uint32_t value = 0;
        uint32_t pointer = 0;
        uint32_t field = 0;
        uint32_t other = 0;
        uint32_t otherBase = 0;
        uint32_t otherField = 0;
        if (!KRWDecodeLDRX(KRWCodeWord(code, offset),
                           &value, &pointer, &field) || field != 0 ||
            !KRWDecodeLDRX(KRWCodeWord(code, offset + 4),
                           &other, &otherBase, &otherField)) continue;
        for (size_t delta = 2; delta <= 3; ++delta) {
            uint32_t stored = 0;
            uint32_t storeBase = 0;
            uint32_t storeField = 0;
            if (!KRWIsMaximum(KRWCodeWord(code, offset + delta * 4),
                              value, other) ||
                !KRWDecodeSTRX(KRWCodeWord(code, offset + (delta + 1) * 4),
                               &stored, &storeBase, &storeField) ||
                stored != value || storeBase != pointer || storeField != 0) {
                continue;
            }
            ++matches;
            selected = pointer;
            break;
        }
    }
    if (matches != 1) return -1;
    *pointerRegister = selected;
    return 0;
}

static bool KRWValidANEGeometry(const KRWKernelLayout *layout)
{
    const bool legacy = layout->readPostObjectLinkOffset == 0 &&
        layout->readSinkLowPlane == 235 &&
        layout->readSinkHighPlane == 236 &&
        layout->writeLowPlane == 91 && layout->writeHighPlane == 92;
    const uint32_t link = layout->readPostObjectLinkOffset;
    const bool redirect = link >= 0x2600 && link <= 0x2738 &&
        (link & 7u) == 0 && layout->readSinkLowPlane == 237 &&
        layout->readSinkHighPlane == 238 &&
        layout->writeLowPlane == 93 && layout->writeHighPlane == 94;
    return legacy || redirect;
}

// The exact ANE driver supplies every input. A unique PlanarMap helper leads
// to its immediate caller and consumer. Their saved-register stack slots,
// measured in bytes from each final SP, identify the model plane that reaches
// the read result and write pointer. The driver code also supplies the context
// link offset. No device name, build, or profile contributes a value.
static int KRWFindANEGeometry(const KRWReader *reader,
                              const KRWSegment *text,
                              KRWKernelLayout *layout,
                              char *reason,
                              size_t reasonSize)
{
    static const uint8_t helperSignature[] = {
        0x30, 0x84, 0x40, 0xb9, 0x10, 0xf6, 0x7e, 0xd3,
        0x1f, 0xc2, 0x30, 0xeb, 0xa3, 0xc1, 0x30, 0x8b,
        0xb0, 0x01, 0x10, 0x8b, 0xb0, 0x75, 0xe5, 0xf2,
        0x63, 0x00, 0x90, 0x9a, 0x62, 0x00, 0x00, 0xb9,
    };
    if (!KRWRange(reader, text->fileoff, text->filesize) ||
        text->filesize > SIZE_MAX) {
        return KRWFail(reason, reasonSize,
                       "ANE __TEXT_EXEC exceeds kernelcache");
    }
    const uint8_t *code = reader->bytes + text->fileoff;
    const size_t length = (size_t)text->filesize;
    size_t helperMatches = 0;
    size_t helperSite = 0;
    for (size_t offset = 0;
         offset + sizeof(helperSignature) <= length; offset += 4) {
        if (memcmp(code + offset, helperSignature,
                   sizeof(helperSignature)) != 0) continue;
        ++helperMatches;
        helperSite = offset;
    }
    if (helperMatches != 1) {
        return KRWFail(reason, reasonSize,
                       "ANE planar-helper signature count is %zu",
                       helperMatches);
    }
    size_t helperStart = 0;
    if (!KRWFindFunctionStart(code, length, helperSite, &helperStart)) {
        return KRWFail(reason, reasonSize,
                       "ANE planar-helper function start is missing");
    }
    const uint64_t helperAddress = text->vmaddr + helperStart;
    size_t callerSite = 0;
    if (!KRWFindUniqueCaller(code, length, text->vmaddr,
                             helperAddress, &callerSite)) {
        return KRWFail(reason, reasonSize,
                       "ANE planar helper caller is missing or ambiguous");
    }
    const size_t immediateCaller = callerSite;
    const uint64_t immediateAddress = text->vmaddr + immediateCaller;
    size_t consumerSite = 0;
    if (!KRWFindUniqueCaller(code, length, text->vmaddr,
                             immediateAddress, &consumerSite)) {
        return KRWFail(reason, reasonSize,
                       "ANE planar consumer is missing or ambiguous");
    }
    KRWANEPrologue immediatePrologue;
    KRWANEPrologue consumerPrologue;
    if (KRWParseANEPrologue(code, length, immediateCaller,
                            &immediatePrologue) != 0 ||
        KRWParseANEPrologue(code, length, consumerSite,
                            &consumerPrologue) != 0) {
        return KRWFail(reason, reasonSize,
                       "ANE planar frame prologue changed");
    }

    size_t helperCall = 0;
    for (size_t offset = immediateCaller;
         offset + 4 <= length; offset += 4) {
        if (offset != immediateCaller &&
            KRWCodeWord(code, offset) == 0xd503245fu) break;
        uint64_t target = 0;
        if (KRWBranchTarget(text->vmaddr + offset,
                            KRWCodeWord(code, offset), &target) &&
            target == helperAddress) {
            helperCall = offset;
            break;
        }
    }
    uint32_t outputOffset = UINT32_MAX;
    if (helperCall >= 6 * 4) {
        for (size_t offset = helperCall - 6 * 4;
             offset < helperCall; offset += 4) {
            uint32_t destination = 0;
            uint32_t source = 0;
            uint32_t immediate = 0;
            if (KRWDecodeAddX(KRWCodeWord(code, offset),
                              &destination, &source, &immediate) &&
                destination == 2 && source == 31) {
                outputOffset = immediate;
            }
        }
    }
    uint32_t resultRegister = 0;
    uint32_t linkOffset = 0;
    uint32_t writeRegister = 0;
    if (helperCall == 0 || outputOffset == UINT32_MAX ||
        KRWFindANEReadFlow(code, length, &resultRegister, &linkOffset) != 0 ||
        KRWFindANEWriteFlow(code, length, &writeRegister) != 0 ||
        resultRegister >= 31 || writeRegister >= 31 ||
        !consumerPrologue.saved[resultRegister] ||
        !immediatePrologue.saved[writeRegister]) {
        return KRWFail(reason, reasonSize,
                       "ANE carrier data flow changed");
    }
    const uint32_t assignmentOffset = 0x2c;
    const uint32_t readSlot = consumerPrologue.slots[resultRegister];
    const uint32_t writeSlot = immediatePrologue.slots[writeRegister];
    const uint64_t readStart =
        (uint64_t)readSlot + immediatePrologue.frameSize;
    const uint64_t assignmentStart =
        (uint64_t)outputOffset + assignmentOffset;
    if (readStart < assignmentStart || writeSlot < assignmentStart) {
        return KRWFail(reason, reasonSize,
                       "ANE carrier plane calculation underflow");
    }
    const uint64_t readBytes = readStart - assignmentStart;
    const uint64_t writeBytes = writeSlot - assignmentStart;
    if ((readBytes & 3u) || (writeBytes & 3u) ||
        readBytes / 4 > UINT32_MAX - 1 ||
        writeBytes / 4 > UINT32_MAX - 1) {
        return KRWFail(reason, reasonSize,
                       "ANE carrier planes are not 32-bit aligned");
    }
    layout->readSinkLowPlane = (uint32_t)(readBytes / 4);
    layout->readSinkHighPlane = layout->readSinkLowPlane + 1;
    layout->writeLowPlane = (uint32_t)(writeBytes / 4);
    layout->writeHighPlane = layout->writeLowPlane + 1;
    layout->readPostObjectLinkOffset =
        linkOffset == 0x2748 ? 0 : linkOffset;
    if (!KRWValidANEGeometry(layout)) {
        return KRWFail(reason, reasonSize,
                       "ANE carrier geometry is unsupported");
    }
    return 0;
}

static int KRWFindHostStats(const KRWReader *reader,
                            const KRWSegment *text,
                            KRWHostStats *result,
                            char *reason,
                            size_t reasonSize)
{
    static const uint8_t legacySignature[8] = {
        0x08, 0x05, 0x80, 0x52, 0xe9, 0x7e, 0xa8, 0x9b,
    };
    if (!KRWRange(reader, text->fileoff, text->filesize)) {
        return KRWFail(reason, reasonSize,
                       "kernel __TEXT_EXEC exceeds file");
    }
    const uint8_t *code = reader->bytes + text->fileoff;
    size_t length = (size_t)text->filesize;
    size_t matches = 0;
    KRWHostStats candidate = {0};
    for (size_t offset = 20; offset + 20 <= length; offset += 4) {
        bool legacy = memcmp(code + offset, legacySignature,
                             sizeof(legacySignature)) == 0;
        bool x1 = KRWCodeWord(code, offset) == 0x2a1703e8u &&
            KRWCodeWord(code, offset + 12) == 0x5280050au &&
            KRWCodeWord(code, offset + 16) == 0x9b6a2508u;
        if (!legacy && !x1) continue;
        uint64_t pc = text->vmaddr + offset;
        uint64_t cache = 0;
        uint64_t backing = 0;
        bool decoded = legacy ?
            KRWADRPAdd(pc + 8, KRWCodeWord(code, offset + 8),
                       KRWCodeWord(code, offset + 12), &cache) :
            KRWADRPAdd(pc + 4, KRWCodeWord(code, offset + 4),
                       KRWCodeWord(code, offset + 8), &cache);
        decoded = decoded && KRWADRPAdd(
            pc - 20, KRWCodeWord(code, offset - 20),
            KRWCodeWord(code, offset - 16), &backing);
        if (!decoded) continue;
        ++matches;
        candidate.control = cache + 0x28;
        candidate.dataFromCode = backing + 8;
    }
    if (matches != 1) {
        return KRWFail(reason, reasonSize,
                       "HOST_VM_INFO64 signature count is %zu", matches);
    }
    *result = candidate;
    return 0;
}

static int KRWFindPIDHash(const KRWReader *reader,
                          const KRWSegment *text,
                          uint64_t *descriptor,
                          char *reason,
                          size_t reasonSize)
{
    static const uint32_t signature[9] = {
        0x4a404008u, 0x5286a5a9u, 0x72affd69u,
        0x1b097d08u, 0x4a483d08u, 0x5294d169u,
        0x72b08d89u, 0x1b097d08u, 0x4a484116u,
    };
    const uint8_t *code = reader->bytes + text->fileoff;
    size_t length = (size_t)text->filesize;
    size_t matches = 0;
    uint64_t candidate = 0;
    for (size_t offset = 0; offset + 18 * 4 <= length; offset += 4) {
        if (memcmp(code + offset, signature, sizeof(signature)) != 0) continue;
        uint64_t address = 0;
        if (!KRWADRPLoad(text->vmaddr + offset + 14 * 4,
                         KRWCodeWord(code, offset + 14 * 4),
                         KRWCodeWord(code, offset + 17 * 4),
                         &address)) continue;
        ++matches;
        candidate = address;
    }
    if (matches != 1) {
        return KRWFail(reason, reasonSize,
                       "PID hash signature count is %zu", matches);
    }
    *descriptor = candidate;
    return 0;
}

// The task_get_exc_guard_behavior MIG server reads the task-owned 32-bit
// behavior and copies it into its reply. The task pointer is x0. The generated
// server then drops that task reference through the fixed sequence below. The
// LDR immediate is therefore the byte distance from task to task_exc_guard.
// Require one complete sequence so an unrelated load cannot select a field.
static int KRWFindTaskExcGuard(const KRWReader *reader,
                               const KRWSegment *text,
                               KRWKernelLayout *layout)
{
    if (!KRWRange(reader, text->fileoff, text->filesize)) return -1;
    const uint8_t *code = reader->bytes + text->fileoff;
    const size_t length = (size_t)text->filesize;
    size_t matches = 0;
    uint32_t selected = 0;
    for (size_t offset = 0; offset + 5 * 4 <= length; offset += 4) {
        uint32_t load = KRWCodeWord(code, offset);
        if ((load & 0xffc003ffu) != 0xb9400008u ||
            KRWCodeWord(code, offset + 4) != 0x2901227fu ||
            KRWCodeWord(code, offset + 8) != 0x91004008u ||
            KRWCodeWord(code, offset + 12) != 0x12800009u ||
            KRWCodeWord(code, offset + 16) != 0xb8690109u) continue;
        uint32_t field = ((load >> 10) & 0xfffu) * sizeof(uint32_t);
        if (field < 0x400 || field > 0x800 || (field & 3u)) continue;
        ++matches;
        selected = field;
    }
    if (matches != 1) return -1;
    layout->remoteCallTaskExcGuardOffset = selected;
    return 0;
}

// thread_set_exception_ports keeps the selected thread_ro pointer in X27
// across its contended mutex call. Find that call from the complete live field
// relationship, then decode the callee prologue to locate X27 relative to FP.
// The same function walks its exception-action array. Its loop increments one
// exception index and one byte offset together, so that second increment is
// the exact byte size of one action on this kernel. No device name, build, or
// absolute address contributes a value.
static int KRWFindRemoteCallTRO(const KRWReader *reader,
                                const KRWSegment *text,
                                KRWKernelLayout *layout)
{
    if (!KRWRange(reader, text->fileoff, text->filesize)) return -1;
    const uint8_t *code = reader->bytes + text->fileoff;
    const size_t length = (size_t)text->filesize;
    size_t matches = 0;
    uint64_t selectedReturn = 0;
    int32_t selectedSpill = 0;
    uint32_t selectedMutex = 0;
    uint32_t selectedCtid = 0;
    uint32_t selectedIPCActive = 0;
    uint32_t selectedActionSize = 0;
    for (size_t offset = 0; offset + 0x150 <= length; offset += 4) {
        uint32_t destination = 0, source = 0, ctid = 0;
        uint32_t mutex = 0, secondMutex = 0, astByte = 0, lockBase = 0;
        uint32_t byteInstruction = KRWCodeWord(code, offset + 0x14);
        if (!KRWDecodeLDRW(KRWCodeWord(code, offset),
                           &destination, &source, &ctid) ||
            destination != 9 || source != 19) continue;
        if (!KRWDecodeAddX(KRWCodeWord(code, offset + 4),
                           &destination, &source, &mutex) ||
            destination != 10 || source != 20) continue;
        if (KRWCodeWord(code, offset + 8) != 0xc8e87d49u ||
            KRWCodeWord(code, offset + 12) != 0xf100011fu ||
            (KRWCodeWord(code, offset + 16) & 0xff00001fu) != 0x54000001u ||
            (byteInstruction & 0xffc00000u) != 0x39400000u ||
            (byteInstruction & 0x1fu) != 8 ||
            ((byteInstruction >> 5) & 0x1fu) != 20) continue;
        if (!KRWDecodeLDRW(KRWCodeWord(code, offset + 0x1c),
                           &destination, &source, &secondMutex) ||
            destination != 8 || source != 19 || secondMutex != ctid) continue;
        if (!KRWDecodeAddX(KRWCodeWord(code, offset + 0x20),
                           &destination, &source, &secondMutex) ||
            destination != 9 || source != 20 || secondMutex != mutex) continue;
        if (!KRWDecodeAddX(KRWCodeWord(code, offset + 0x50),
                           &destination, &source, &lockBase) ||
            destination != 0 || source != 20 ||
            KRWCodeWord(code, offset + 0x54) != 0xaa1303e1u ||
            KRWCodeWord(code, offset + 0x58) != 0x52800002u ||
            lockBase < 8 || mutex != lockBase + 8 ||
            ctid <= lockBase || ctid - lockBase < 0xa0 ||
            ctid - lockBase > 0xd0 || ((ctid - lockBase) & 7u)) continue;
        astByte = ((byteInstruction >> 10) & 0xfffu);
        if (astByte + 5 != lockBase) continue;

        uint64_t callee = 0;
        if (!KRWBranchTarget(text->vmaddr + offset + 0x5c,
                             KRWCodeWord(code, offset + 0x5c),
                             &callee) || callee < text->vmaddr ||
            callee - text->vmaddr + 0x40 > length) continue;
        size_t calleeOffset = (size_t)(callee - text->vmaddr);
        uint32_t frameSize = 0;
        bool preindexed = false;
        int32_t pairOffset = 0;
        uint32_t first = 0, second = 0;
        if (!KRWDecodeSubSP(KRWCodeWord(code, calleeOffset + 4),
                            &frameSize) || frameSize == 0 ||
            !KRWDecodeSTPX(KRWCodeWord(code, calleeOffset + 8),
                           &preindexed, &pairOffset, &first, &second) ||
            preindexed || first != 28 || second != 27 || pairOffset < 0) {
            continue;
        }
        uint32_t fpOffset = UINT32_MAX;
        for (size_t delta = 12; delta < 0x40; delta += 4) {
            uint32_t immediate = 0;
            if (KRWDecodeAddX(KRWCodeWord(code, calleeOffset + delta),
                              &destination, &source, &immediate) &&
                destination == 29 && source == 31) {
                fpOffset = immediate;
                break;
            }
        }
        int64_t spill = (int64_t)pairOffset + 8 - fpOffset;
        if (fpOffset == UINT32_MAX || fpOffset > frameSize ||
            spill < -0x100 || spill > 0 || (spill & 7)) continue;

        // After the lock returns, thread_set_exception_ports iterates the
        // action array. One register advances by one exception type. The next
        // instruction advances a different register by one structure in
        // bytes. Require one such adjacent pair near this proven code path.
        size_t actionSizeMatches = 0;
        uint32_t actionSize = 0;
        for (size_t delta = 0x70; delta + 8 <= 0x150; delta += 4) {
            uint32_t indexDestination = 0, indexSource = 0;
            uint32_t indexStep = 0, byteDestination = 0;
            uint32_t byteSource = 0, byteStep = 0;
            if (!KRWDecodeAddX(KRWCodeWord(code, offset + delta),
                               &indexDestination, &indexSource, &indexStep) ||
                indexDestination != indexSource || indexStep != 1 ||
                !KRWDecodeAddX(KRWCodeWord(code, offset + delta + 4),
                               &byteDestination, &byteSource, &byteStep) ||
                byteDestination != byteSource ||
                byteDestination == indexDestination || byteStep < 0x18 ||
                byteStep > 0x40 || (byteStep & 7u)) continue;
            ++actionSizeMatches;
            actionSize = byteStep;
        }
        if (actionSizeMatches != 1) continue;
        ++matches;
        selectedReturn = text->vmaddr + offset + 0x60;
        selectedSpill = (int32_t)spill;
        selectedMutex = mutex;
        selectedCtid = ctid;
        selectedIPCActive = astByte;
        selectedActionSize = actionSize;
    }
    if (matches != 1) return -1;
    layout->remoteCallTROLockReturn = selectedReturn;
    layout->remoteCallTROSpillFromFP = (uint32_t)selectedSpill;
    layout->remoteCallThreadMutexOffset = selectedMutex;
    layout->remoteCallThreadCtidOffset = selectedCtid;
    layout->remoteCallThreadIPCActiveOffset = selectedIPCActive;
    layout->remoteCallThreadASTOffset = selectedIPCActive + 1;
    layout->remoteCallExceptionActionSize = selectedActionSize;
    return 0;
}

typedef struct {
    uint32_t value;
    uint32_t mask;
} KRWMaskedInstruction;

static int KRWFindAperture(const KRWReader *reader,
                           const KRWSegment *text,
                           KRWAperture *result,
                           char *reason,
                           size_t reasonSize)
{
    static const KRWMaskedInstruction pattern[] = {
        {0xd503245fu, 0xffffffffu}, {0x90000008u, 0x9f00001fu},
        {0x39400108u, 0xffc003ffu}, {0x36000008u, 0xfff8001fu},
        {0xb4000001u, 0xff00001fu}, {0x90000008u, 0x9f00001fu},
        {0xf9400108u, 0xffc003ffu}, {0xb9400108u, 0xffffffffu},
        {0x34000008u, 0xff00001fu}, {0xd2800009u, 0xffffffffu},
        {0x9000000au, 0x9f00001fu}, {0xf940014au, 0xffc003ffu},
        {0x9100414bu, 0xffffffffu}, {0x14000000u, 0xfc000000u},
        {0x91000529u, 0xffffffffu}, {0x9100616bu, 0xffffffffu},
        {0xf1000508u, 0xffffffffu}, {0x54000000u, 0xff00001fu},
    };
    const uint8_t *code = reader->bytes + text->fileoff;
    size_t length = (size_t)text->filesize;
    size_t patternSize = sizeof(pattern) / sizeof(pattern[0]);
    size_t matches = 0;
    KRWAperture candidate = {0};
    for (size_t offset = 0;
         offset + patternSize * 4 <= length; offset += 4) {
        bool match = true;
        for (size_t index = 0; index < patternSize; ++index) {
            if ((KRWCodeWord(code, offset + index * 4) &
                 pattern[index].mask) != pattern[index].value) {
                match = false;
                break;
            }
        }
        if (!match) continue;
        uint64_t pc = text->vmaddr + offset;
        uint64_t count = 0;
        uint64_t table = 0;
        if (!KRWADRPLoad(pc + 5 * 4,
                         KRWCodeWord(code, offset + 5 * 4),
                         KRWCodeWord(code, offset + 6 * 4), &count) ||
            !KRWADRPLoad(pc + 10 * 4,
                         KRWCodeWord(code, offset + 10 * 4),
                         KRWCodeWord(code, offset + 11 * 4), &table)) {
            continue;
        }
        ++matches;
        candidate.countPointer = count;
        candidate.tablePointer = table;
    }
    if (matches != 1) {
        return KRWFail(reason, reasonSize,
                       "physical-aperture signature count is %zu", matches);
    }
    *result = candidate;
    return 0;
}

static size_t KRWFindStringAddresses(const KRWReader *reader,
                                     const KRWImage *root,
                                     const uint8_t *value,
                                     size_t valueSize,
                                     uint64_t addresses[KRW_MAX_STRING_HITS])
{
    size_t count = 0;
    for (size_t segmentIndex = 0;
         segmentIndex < root->segmentCount; ++segmentIndex) {
        const KRWSegment *segment = &root->segments[segmentIndex];
        if (!KRWRange(reader, segment->fileoff, segment->filesize) ||
            segment->filesize < valueSize) continue;
        const uint8_t *bytes = reader->bytes + segment->fileoff;
        for (uint64_t offset = 0;
             offset + valueSize <= segment->filesize; ++offset) {
            if (bytes[offset] != value[0] ||
                memcmp(bytes + offset, value, valueSize) != 0) continue;
            if (count < KRW_MAX_STRING_HITS) {
                addresses[count] = segment->vmaddr + offset;
            }
            ++count;
        }
    }
    return count;
}

static bool KRWAddressInList(uint64_t address,
                             const uint64_t *addresses,
                             size_t count)
{
    for (size_t index = 0; index < count; ++index) {
        if (addresses[index] == address) return true;
    }
    return false;
}

static int KRWFindSocketDebug(const KRWReader *reader,
                              const KRWImage *root,
                              const KRWSegment *text,
                              uint64_t *debug,
                              char *reason,
                              size_t reasonSize)
{
    static const uint8_t string[] = "sbappendstream";
    uint64_t strings[KRW_MAX_STRING_HITS] = {0};
    size_t stringCount = KRWFindStringAddresses(
        reader, root, string, sizeof(string), strings);
    if (stringCount == 0 || stringCount > KRW_MAX_STRING_HITS) {
        return KRWFail(reason, reasonSize,
                       "sbappendstream string count is %zu", stringCount);
    }
    const uint8_t *code = reader->bytes + text->fileoff;
    size_t length = (size_t)text->filesize;
    size_t matches = 0;
    uint64_t candidate = 0;
    for (size_t offset = 20; offset + 8 <= length; offset += 4) {
        uint32_t adrp = KRWCodeWord(code, offset);
        if ((adrp & 0x9f00001fu) != 0x90000001u) continue;
        uint64_t target = 0;
        if (!KRWADRPAdd(text->vmaddr + offset, adrp,
                        KRWCodeWord(code, offset + 4), &target) ||
            !KRWAddressInList(target, strings, stringCount)) continue;

        // This reference is guarded by the exact queue-tail and 32-bit debug
        // flow used by sbappendstream. Requiring the complete flow prevents an
        // unrelated diagnostic string from becoming a writable global.
        if (KRWCodeWord(code, offset - 20) != 0xf9401a74u ||
            (KRWCodeWord(code, offset - 16) & 0x9f00001fu) != 0x90000017u ||
            (KRWCodeWord(code, offset - 12) & 0xffc003ffu) != 0xb94002e9u ||
            KRWCodeWord(code, offset - 8) != 0xaa1403e8u ||
            (KRWCodeWord(code, offset - 4) & 0xff00001fu) != 0x34000009u) {
            continue;
        }
        uint64_t address = 0;
        if (!KRWADRPLoad(text->vmaddr + offset - 16,
                         KRWCodeWord(code, offset - 16),
                         KRWCodeWord(code, offset - 12), &address)) continue;
        ++matches;
        candidate = address;
    }
    if (matches != 1) {
        return KRWFail(reason, reasonSize,
                       "socket debug signature count is %zu", matches);
    }
    *debug = candidate;
    return 0;
}

static int KRWFindSocketGlobals(const KRWReader *reader,
                                const KRWImage *root,
                                const KRWSegment *text,
                                KRWKernelLayout *layout,
                                char *reason,
                                size_t reasonSize)
{
    uint64_t pidHash = 0;
    uint64_t debug = 0;
    KRWAperture aperture = {0};
    if (KRWFindPIDHash(reader, text, &pidHash, reason, reasonSize) != 0 ||
        KRWFindAperture(reader, text, &aperture, reason, reasonSize) != 0 ||
        KRWFindSocketDebug(reader, root, text, &debug,
                           reason, reasonSize) != 0) return -1;
    if (!KRWVMRange(root, pidHash, 8) ||
        !KRWVMRange(root, aperture.countPointer, 8) ||
        !KRWVMRange(root, aperture.tablePointer, 8) ||
        !KRWVMRange(root, debug, 4)) {
        return KRWFail(reason, reasonSize,
                       "resolved socket global is outside BootKC mappings");
    }
    layout->socketPIDHashDescriptor = pidHash;
    layout->socketApertureCountPointer = aperture.countPointer;
    layout->socketApertureTablePointer = aperture.tablePointer;
    layout->socketDebug = debug;
    return 0;
}

static int KRWFindFixupCommand(const KRWReader *reader,
                               uint64_t *dataoff,
                               uint64_t *datasize,
                               char *reason,
                               size_t reasonSize)
{
    const struct mach_header_64 *header = (const void *)reader->bytes;
    uint64_t cursor = sizeof(*header);
    size_t matches = 0;
    for (uint32_t index = 0; index < header->ncmds; ++index) {
        struct load_command command;
        memcpy(&command, reader->bytes + cursor, sizeof(command));
        if (command.cmd == KRW_LC_DYLD_CHAINED_FIXUPS) {
            uint32_t offset = 0;
            uint32_t size = 0;
            if (command.cmdsize < 16 ||
                !KRWRead32(reader, cursor + 8, &offset) ||
                !KRWRead32(reader, cursor + 12, &size)) {
                return KRWFail(reason, reasonSize,
                               "truncated chained-fixup command");
            }
            *dataoff = offset;
            *datasize = size;
            ++matches;
        }
        cursor += command.cmdsize;
    }
    if (matches != 1 || !KRWRange(reader, *dataoff, *datasize)) {
        return KRWFail(reason, reasonSize,
                       "chained-fixup command count is %zu", matches);
    }
    return 0;
}

static int KRWResolveChainedPointers(const KRWReader *reader,
                                     const KRWImage *root,
                                     const uint64_t *addresses,
                                     uint64_t *values,
                                     size_t count,
                                     char *reason,
                                     size_t reasonSize)
{
    uint64_t desiredFileoffs[8] = {0};
    bool found[8] = {false};
    if (count == 0 || count > 8) {
        return KRWFail(reason, reasonSize,
                       "invalid chained-pointer request count");
    }
    for (size_t index = 0; index < count; ++index) {
        if (!KRWVMToFile(root, addresses[index], 8,
                         &desiredFileoffs[index])) {
            return KRWFail(reason, reasonSize,
                           "chained-pointer field is not file-backed");
        }
    }
    uint64_t dataoff = 0;
    uint64_t datasize = 0;
    if (KRWFindFixupCommand(reader, &dataoff, &datasize,
                            reason, reasonSize) != 0) return -1;
    uint32_t version = 0;
    uint32_t startsOffset = 0;
    if (datasize < 28 || !KRWRead32(reader, dataoff, &version) ||
        !KRWRead32(reader, dataoff + 4, &startsOffset) || version != 0) {
        return KRWFail(reason, reasonSize,
                       "unsupported chained-fixup header");
    }
    uint64_t starts = dataoff + startsOffset;
    uint32_t segmentCount = 0;
    if (!KRWRead32(reader, starts, &segmentCount) ||
        segmentCount > root->segmentCount ||
        !KRWRange(reader, starts + 4, (uint64_t)segmentCount * 4)) {
        return KRWFail(reason, reasonSize,
                       "invalid chained starts table");
    }
    uint64_t imageBase = UINT64_MAX;
    for (size_t index = 0; index < root->segmentCount; ++index) {
        if (root->segments[index].vmaddr < imageBase) {
            imageBase = root->segments[index].vmaddr;
        }
    }
    size_t foundCount = 0;
    for (uint32_t segmentIndex = 0;
         segmentIndex < segmentCount; ++segmentIndex) {
        uint32_t relative = 0;
        if (!KRWRead32(reader, starts + 4 + segmentIndex * 4,
                       &relative)) return KRWFail(reason, reasonSize,
                                                  "truncated chained starts");
        if (relative == 0) continue;
        uint64_t record = starts + relative;
        uint32_t recordSize = 0;
        uint16_t pageSize = 0;
        uint16_t pointerFormat = 0;
        uint64_t segmentOffset = 0;
        uint16_t pageCount = 0;
        if (!KRWRead32(reader, record, &recordSize) ||
            !KRWRead16(reader, record + 4, &pageSize) ||
            !KRWRead16(reader, record + 6, &pointerFormat) ||
            !KRWRead64(reader, record + 8, &segmentOffset) ||
            !KRWRead16(reader, record + 20, &pageCount) ||
            recordSize < 22 + (uint64_t)pageCount * 2 ||
            !KRWRange(reader, record, recordSize) || pageSize == 0 ||
            pointerFormat != KRW_CHAINED_PTR_64_KERNEL_CACHE) {
            return KRWFail(reason, reasonSize,
                           "unsupported chained segment record");
        }
        const KRWSegment *segment = &root->segments[segmentIndex];
        if (imageBase + segmentOffset != segment->vmaddr) {
            return KRWFail(reason, reasonSize,
                           "chained segment offset changed");
        }
        for (uint16_t pageIndex = 0; pageIndex < pageCount; ++pageIndex) {
            uint16_t start = 0;
            if (!KRWRead16(reader, record + 22 + pageIndex * 2, &start)) {
                return KRWFail(reason, reasonSize,
                               "truncated chained page table");
            }
            if (start == 0xffffu) continue;
            if (start & 0x8000u) {
                return KRWFail(reason, reasonSize,
                               "multi-start chained page is unsupported");
            }
            uint64_t pointer = segment->fileoff +
                (uint64_t)pageIndex * pageSize + start;
            uint64_t pageEnd = segment->fileoff +
                (uint64_t)(pageIndex + 1) * pageSize;
            uint64_t segmentEnd = segment->fileoff + segment->filesize;
            if (pageEnd > segmentEnd) pageEnd = segmentEnd;
            size_t steps = 0;
            while (pointer < pageEnd && steps++ <= pageSize / 4) {
                uint64_t raw = 0;
                if (!KRWRead64(reader, pointer, &raw)) {
                    return KRWFail(reason, reasonSize,
                                   "chained pointer exceeds kernelcache");
                }
                for (size_t index = 0; index < count; ++index) {
                    if (!found[index] && pointer == desiredFileoffs[index]) {
                        if (((raw >> 30) & 3u) != 0) {
                            return KRWFail(reason, reasonSize,
                                           "pointer uses another cache level");
                        }
                        values[index] = imageBase + (raw & 0x3fffffffu);
                        found[index] = true;
                        ++foundCount;
                    }
                }
                if (foundCount == count) return 0;
                uint64_t next = (raw >> 51) & 0xfffu;
                if (next == 0) break;
                pointer += next * 4;
            }
            if (steps > pageSize / 4 + 1) {
                return KRWFail(reason, reasonSize,
                               "chained pointer loop did not terminate");
            }
        }
    }
    return KRWFail(reason, reasonSize,
                   "required cache pointers are absent from fixups");
}

static int KRWCountScratchOwners(const KRWReader *reader,
                                 uint64_t scratch,
                                 uint64_t scratchSize,
                                 const char *expectedImage,
                                 const char *expectedSegment,
                                 size_t expectedCount,
                                 char *reason,
                                 size_t reasonSize)
{
    const struct mach_header_64 *header = (const void *)reader->bytes;
    uint64_t cursor = sizeof(*header);
    size_t owners = 0;
    size_t expectedOwners = 0;
    for (uint32_t index = 0; index < header->ncmds; ++index) {
        struct load_command command;
        memcpy(&command, reader->bytes + cursor, sizeof(command));
        if (command.cmd == KRW_LC_FILESET_ENTRY) {
            const char *name = NULL;
            uint64_t memberFileoff = 0;
            if (KRWEntryName(reader, cursor, command.cmdsize, &name,
                             &memberFileoff) != 0 ||
                memberFileoff > SIZE_MAX) {
                return KRWFail(reason, reasonSize,
                               "invalid fileset member during ownership check");
            }
            KRWImage member;
            if (KRWParseImage(reader, (size_t)memberFileoff, &member,
                              reason, reasonSize) != 0) return -1;
            for (size_t segmentIndex = 0;
                 segmentIndex < member.segmentCount; ++segmentIndex) {
                const KRWSegment *segment = &member.segments[segmentIndex];
                uint64_t segmentEnd = 0;
                uint64_t scratchEnd = 0;
                if (!KRWAdd64(segment->vmaddr, segment->vmsize, &segmentEnd) ||
                    !KRWAdd64(scratch, scratchSize, &scratchEnd)) {
                    return KRWFail(reason, reasonSize,
                                   "scratch ownership range overflow");
                }
                if (segment->vmsize == 0 || segmentEnd <= scratch ||
                    segment->vmaddr >= scratchEnd) continue;
                ++owners;
                if (expectedImage && expectedSegment &&
                    strcmp(name, expectedImage) == 0 &&
                    strcmp(segment->name, expectedSegment) == 0) {
                    ++expectedOwners;
                }
            }
        }
        cursor += command.cmdsize;
    }
    if (owners != expectedCount || expectedOwners != expectedCount) {
        return KRWFail(reason, reasonSize,
                       "scratch owner count changed (%zu, expected %zu)",
                       owners, expectedCount);
    }
    return 0;
}

static int KRWValidateScratchBytes(const KRWReader *reader,
                                   const KRWImage *root,
                                   uint64_t scratch,
                                   uint64_t scratchSize,
                                   char *reason,
                                   size_t reasonSize)
{
    const KRWSegment *container = NULL;
    for (size_t index = 0; index < root->segmentCount; ++index) {
        const KRWSegment *segment = &root->segments[index];
        uint64_t end = 0;
        uint64_t scratchEnd = 0;
        if (!KRWAdd64(segment->vmaddr, segment->vmsize, &end) ||
            !KRWAdd64(scratch, scratchSize, &scratchEnd)) continue;
        if (segment->vmaddr <= scratch && scratchEnd <= end) {
            if (container) {
                return KRWFail(reason, reasonSize,
                               "scratch has multiple root owners");
            }
            container = segment;
        }
    }
    if (!container || !(container->initprot & VM_PROT_WRITE)) {
        return KRWFail(reason, reasonSize,
                       "scratch is not inside one writable segment");
    }
    uint64_t fileoff = 0;
    if (!KRWVMToFile(root, scratch, scratchSize, &fileoff) ||
        !KRWRange(reader, fileoff, scratchSize)) {
        return KRWFail(reason, reasonSize,
                       "scratch is not file-backed for zero proof");
    }
    const uint8_t *bytes = reader->bytes + fileoff;
    for (uint64_t index = 0; index < scratchSize; ++index) {
        if (bytes[index] != 0) {
            return KRWFail(reason, reasonSize,
                           "scratch contains release-image data");
        }
    }
    return 0;
}

typedef enum {
    KRWScratchDataPad,
    KRWScratchTraceTail,
    KRWScratchPrelinkTail,
} KRWScratchKind;

// The app needs one 0x3000-byte writable range for one KRW lifetime. Each
// candidate must fit one expected fileset owner, map to 0x3000 file bytes,
// and contain only zero bytes in the release kernelcache. A candidate that
// fails any complete-range rule is skipped.
static int KRWResolveScratch(const KRWReader *reader,
                             const KRWCollection *collection,
                             const KRWSegment *kernelData,
                             const KRWSegment *linkinfo,
                             uint64_t addressPrefix,
                             KRWKernelLayout *layout,
                             char *reason,
                             size_t reasonSize)
{
    KRWSection bss = {0};
    const bool haveBSS = KRWFindSection(
        reader, kernelData, "__bss", &bss, NULL, 0) == 0;
    uint64_t dataEnd = 0;
    uint64_t bssEnd = 0;
    const bool haveDataPad = haveBSS &&
        KRWAdd64(kernelData->vmaddr, kernelData->vmsize, &dataEnd) &&
        KRWAdd64(bss.address, bss.size, &bssEnd) &&
        kernelData->vmsize >= layout->scratchSize;

    uint64_t candidates[3] = {0};
    bool available[3] = {false};
    if (haveDataPad) {
        candidates[KRWScratchDataPad] =
            (dataEnd - layout->scratchSize) & ~UINT64_C(0xfff);
        available[KRWScratchDataPad] =
            candidates[KRWScratchDataPad] >= bssEnd &&
            candidates[KRWScratchDataPad] <= dataEnd &&
            layout->scratchSize <=
                dataEnd - candidates[KRWScratchDataPad];
    }
    if (layout->traceRingCounter >= layout->scratchSize) {
        candidates[KRWScratchTraceTail] =
            layout->traceRingCounter - layout->scratchSize;
        available[KRWScratchTraceTail] =
            candidates[KRWScratchTraceTail] >= layout->traceRingBase;
    }
    if (linkinfo->vmaddr >= layout->scratchSize) {
        candidates[KRWScratchPrelinkTail] =
            linkinfo->vmaddr - layout->scratchSize;
        available[KRWScratchPrelinkTail] = true;
    }

    // Prefer the range used by each kernel layout, but accept another range
    // only after the same ownership and zero-byte proof. This lets a new
    // fileset move or remove padding without adding a device row.
    KRWScratchKind order[3];
    if (addressPrefix == 0xfffffeu) {
        order[0] = KRWScratchPrelinkTail;
        order[1] = KRWScratchTraceTail;
        order[2] = KRWScratchDataPad;
    } else if (collection->aneGeneration == KRWANEGenerationH16) {
        order[0] = KRWScratchTraceTail;
        order[1] = KRWScratchDataPad;
        order[2] = KRWScratchPrelinkTail;
    } else {
        order[0] = KRWScratchDataPad;
        order[1] = KRWScratchTraceTail;
        order[2] = KRWScratchPrelinkTail;
    }

    for (size_t index = 0; index < 3; ++index) {
        const KRWScratchKind kind = order[index];
        if (!available[kind]) continue;
        const char *image = NULL;
        const char *segment = NULL;
        size_t owners = 0;
        if (kind == KRWScratchDataPad) {
            image = "com.apple.kernel";
            segment = "__DATA";
            owners = 1;
        } else if (kind == KRWScratchTraceTail) {
            image = "com.apple.iokit.IOMobileGraphicsFamily";
            segment = "__DATA";
            owners = 1;
        }
        if (KRWCountScratchOwners(reader, candidates[kind],
                layout->scratchSize, image, segment, owners,
                NULL, 0) == 0 &&
            KRWValidateScratchBytes(reader, &collection->root,
                candidates[kind], layout->scratchSize,
                NULL, 0) == 0) {
            layout->scratchBase = candidates[kind];
            return 0;
        }
    }
    return KRWFail(reason, reasonSize,
                   "no structurally unused 0x%llx-byte scratch range",
                   layout->scratchSize);
}

static bool KRWCanonicalStaticRange(uint64_t base, uint64_t size,
                                    uint64_t address, uint64_t length)
{
    uint64_t top = 0;
    uint64_t end = 0;
    return size != 0 && KRWAdd64(base, size, &top) &&
        KRWAdd64(address, length, &end) &&
        address >= base && end <= top;
}

int krw_kernel_layout_validate(const KRWKernelLayout *layout,
                               char *reason,
                               size_t reasonSize)
{
    if (!layout || layout->scratchSize != 0x3000 ||
        layout->hostVMInfo64Size != 0x1a0 ||
        (layout->aneGeneration != KRWANEGenerationH11 &&
         layout->aneGeneration != KRWANEGenerationH16) ||
        layout->traceRingCounter != layout->traceRingBase + 0x18000 ||
        layout->bulkReadAckControlBase !=
            layout->hostVMInfo64ControlBase + 0x28 ||
        layout->bulkReadControlBase !=
            layout->hostVMInfo64ControlBase + 0xf0 ||
        !KRWValidANEGeometry(layout)) {
        return KRWFail(reason, reasonSize,
                       "kernel layout relationships are invalid");
    }
    const bool allSocketGlobals = layout->socketPIDHashDescriptor &&
        layout->socketApertureCountPointer &&
        layout->socketApertureTablePointer && layout->socketDebug;
    if (!allSocketGlobals) {
        return KRWFail(reason, reasonSize,
                       "socket carrier globals are incomplete");
    }
    int32_t remoteSpill = (int32_t)layout->remoteCallTROSpillFromFP;
    const bool anyRemote = layout->remoteCallTROLockReturn || remoteSpill ||
        layout->remoteCallThreadMutexOffset ||
        layout->remoteCallThreadCtidOffset ||
        layout->remoteCallThreadIPCActiveOffset ||
        layout->remoteCallThreadASTOffset ||
        layout->remoteCallTaskExcGuardOffset ||
        layout->remoteCallExceptionActionSize;
    const bool allRemote = layout->remoteCallTROLockReturn && remoteSpill &&
        layout->remoteCallThreadMutexOffset &&
        layout->remoteCallThreadCtidOffset &&
        layout->remoteCallThreadIPCActiveOffset &&
        layout->remoteCallThreadASTOffset &&
        layout->remoteCallTaskExcGuardOffset &&
        layout->remoteCallExceptionActionSize;
    uint32_t ctidDistance = layout->remoteCallThreadCtidOffset -
        layout->remoteCallThreadMutexOffset;
    if (anyRemote && (!allRemote || remoteSpill < -0x100 || remoteSpill > 0 ||
        (remoteSpill & 7) || layout->remoteCallThreadMutexOffset > 0x1000 ||
        layout->remoteCallThreadCtidOffset <=
            layout->remoteCallThreadMutexOffset ||
        layout->remoteCallThreadCtidOffset > 0x1000 ||
        ctidDistance < 0x80 || ctidDistance > 0xd0 || (ctidDistance & 7) ||
        layout->remoteCallThreadASTOffset !=
            layout->remoteCallThreadIPCActiveOffset + 1 ||
        layout->remoteCallThreadMutexOffset !=
            layout->remoteCallThreadASTOffset + 0xc ||
        layout->remoteCallTaskExcGuardOffset < 0x400 ||
        layout->remoteCallTaskExcGuardOffset > 0x800 ||
        (layout->remoteCallTaskExcGuardOffset & 3u) ||
        layout->remoteCallExceptionActionSize < 0x18 ||
        layout->remoteCallExceptionActionSize > 0x40 ||
        (layout->remoteCallExceptionActionSize & 7u))) {
        return KRWFail(reason, reasonSize,
                       "optional RemoteCall layout is invalid");
    }
    const struct {
        uint64_t address;
        uint64_t size;
    } ranges[] = {
        {layout->traceRingBase, 0x18000},
        {layout->traceRingCounter, 4},
        {layout->scratchBase, layout->scratchSize},
        {layout->hostVMInfo64ControlBase, 0x28},
        {layout->hostVMInfo64DataBase, layout->hostVMInfo64Size},
        {layout->bulkReadControlBase, 0x28},
        {layout->bulkReadDataBase, 4 * sizeof(uint32_t)},
        {layout->bulkReadAckControlBase, 0x28},
        {layout->bulkReadAckDataBase, 12 * sizeof(uint32_t)},
    };
    for (size_t index = 0; index < sizeof(ranges) / sizeof(ranges[0]);
         ++index) {
        if (!KRWCanonicalStaticRange(layout->staticKernelBase,
                                     layout->imageSize,
                                     ranges[index].address,
                                     ranges[index].size)) {
            return KRWFail(reason, reasonSize,
                           "kernel layout range %zu exceeds BootKC", index);
        }
    }
    if (allSocketGlobals &&
        (!KRWCanonicalStaticRange(layout->staticKernelBase,
                                  layout->imageSize,
                                  layout->socketPIDHashDescriptor, 8) ||
         !KRWCanonicalStaticRange(layout->staticKernelBase,
                                  layout->imageSize,
                                  layout->socketApertureCountPointer, 8) ||
         !KRWCanonicalStaticRange(layout->staticKernelBase,
                                  layout->imageSize,
                                  layout->socketApertureTablePointer, 8) ||
         !KRWCanonicalStaticRange(layout->staticKernelBase,
                                  layout->imageSize,
                                  layout->socketDebug, 4))) {
        return KRWFail(reason, reasonSize,
                       "socket carrier global exceeds BootKC");
    }
    if (layout->remoteCallTROLockReturn &&
        !KRWCanonicalStaticRange(layout->staticKernelBase,
                                 layout->imageSize,
                                 layout->remoteCallTROLockReturn, 4)) {
        return KRWFail(reason, reasonSize,
                       "RemoteCall lock return exceeds BootKC");
    }
    return 0;
}

int krw_kernel_layout_resolve(const void *bytes,
                              size_t length,
                              KRWKernelLayout *layout,
                              char *reason,
                              size_t reasonSize)
{
    if (reason && reasonSize) reason[0] = 0;
    if (!bytes || !layout || length < sizeof(struct mach_header_64)) {
        return KRWFail(reason, reasonSize,
                       "kernel layout arguments are invalid");
    }
    memset(layout, 0, sizeof(*layout));
    const KRWReader reader = {bytes, length};
    KRWCollection collection;
    if (KRWParseCollection(&reader, &collection,
                           reason, reasonSize) != 0) return -1;

    const KRWSegment *kernelText =
        KRWFindSegment(&collection.kernel, "__TEXT");
    const KRWSegment *kernelExec =
        KRWFindSegment(&collection.kernel, "__TEXT_EXEC");
    const KRWSegment *kernelData =
        KRWFindSegment(&collection.kernel, "__DATA");
    const KRWSegment *linkinfo =
        KRWFindSegment(&collection.kernel, "__LINKINFO");
    const KRWSegment *graphicsData =
        KRWFindSegment(&collection.graphics, "__DATA");
    const KRWSegment *aneExec =
        KRWFindSegment(&collection.ane, "__TEXT_EXEC");
    if (!kernelText || !kernelExec || !kernelData ||
        !linkinfo || !graphicsData || !aneExec) {
        return KRWFail(reason, reasonSize,
                       "required kernel, graphics, or ANE segment is missing");
    }
    KRWSection common = {0};
    if (KRWFindSection(&reader, graphicsData, "__common", &common,
                       reason, reasonSize) != 0 || common.size < 0x18004) {
        return KRWFail(reason, reasonSize,
                       "graphics __common cannot hold the trace ring");
    }
    uint64_t commonEnd = 0;
    if (!KRWAdd64(common.address, common.size, &commonEnd)) {
        return KRWFail(reason, reasonSize,
                       "graphics __common range overflow");
    }
    layout->traceRingCounter = commonEnd - 4;
    layout->traceRingBase = layout->traceRingCounter - 0x18000;
    layout->staticKernelBase = kernelText->vmaddr;
    if (linkinfo->vmaddr <= kernelText->vmaddr) {
        return KRWFail(reason, reasonSize,
                       "kernel image boundary is invalid");
    }
    layout->imageSize = linkinfo->vmaddr - kernelText->vmaddr;
    layout->scratchSize = 0x3000;
    layout->hostVMInfo64Size = 0x1a0;
    layout->aneGeneration = collection.aneGeneration;

    const uint64_t addressPrefix = kernelText->vmaddr >> 40;
    if ((collection.aneGeneration != KRWANEGenerationH11 &&
         collection.aneGeneration != KRWANEGenerationH16) ||
        (addressPrefix != 0xffffffu && addressPrefix != 0xfffffeu)) {
        return KRWFail(reason, reasonSize,
                       "ANE generation and kernel address band are unsupported");
    }
    if (KRWResolveScratch(&reader, &collection, kernelData, linkinfo,
                          addressPrefix, layout,
                          reason, reasonSize) != 0) return -1;
    if (KRWFindANEGeometry(&reader, aneExec, layout,
                           reason, reasonSize) != 0) return -1;

    KRWHostStats host = {0};
    if (KRWFindHostStats(&reader, kernelExec, &host,
                         reason, reasonSize) != 0) return -1;
    layout->hostVMInfo64ControlBase = host.control;
    layout->bulkReadAckControlBase = host.control + 0x28;
    layout->bulkReadControlBase = host.control + 0xf0;

    if (KRWFindSocketGlobals(&reader, &collection.root, kernelExec, layout,
                             reason, reasonSize) != 0) return -1;
    // RemoteCall is a bundled consumer, not a core KRW dependency. Keep the
    // fields zero when a future kernel changes this code path so KRW can still
    // initialize and RemoteCall can fail before touching a target.
    if (KRWFindRemoteCallTRO(&reader, kernelExec, layout) != 0 ||
        KRWFindTaskExcGuard(&reader, kernelExec, layout) != 0) {
        layout->remoteCallTROLockReturn = 0;
        layout->remoteCallTROSpillFromFP = 0;
        layout->remoteCallThreadMutexOffset = 0;
        layout->remoteCallThreadCtidOffset = 0;
        layout->remoteCallThreadIPCActiveOffset = 0;
        layout->remoteCallThreadASTOffset = 0;
        layout->remoteCallTaskExcGuardOffset = 0;
        layout->remoteCallExceptionActionSize = 0;
    }

    const uint64_t pointerFields[3] = {
        layout->hostVMInfo64ControlBase + 0x18,
        layout->bulkReadAckControlBase + 0x18,
        layout->bulkReadControlBase + 0x18,
    };
    uint64_t pointerValues[3] = {0};
    if (KRWResolveChainedPointers(&reader, &collection.root,
                                  pointerFields, pointerValues, 3,
                                  reason, reasonSize) != 0) return -1;
    layout->hostVMInfo64DataBase = pointerValues[0];
    layout->bulkReadAckDataBase = pointerValues[1];
    layout->bulkReadDataBase = pointerValues[2];
    if (layout->hostVMInfo64DataBase != host.dataFromCode) {
        return KRWFail(reason, reasonSize,
                       "host cache code and chained pointer disagree");
    }

    return krw_kernel_layout_validate(layout, reason, reasonSize);
}
