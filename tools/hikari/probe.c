#include <stdint.h>
#include <stdio.h>

__attribute__((noinline)) uint32_t hikari_probe(uint32_t x) {
    const char *label;
    if (x & 1) label = "profile_branch_odd";
    else if (x & 2) label = "profile_branch_even_two";
    else label = "profile_branch_even_zero";
    uint32_t value = x * 7u + 9u;
    for (const unsigned char *p = (const unsigned char *)label; *p; ++p)
        value = (value ^ *p) * 33u;
    return value;
}

int main(void) {
    uint32_t checksum = 0;
    for (uint32_t i = 0; i < 8192; ++i) checksum += hikari_probe(i);
    printf("%08x\n", checksum);
    return checksum == UINT32_C(0xc438c000) ? 0 : 1;
}
