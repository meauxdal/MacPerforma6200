#pragma once
#include <cstdint>
#include <vector>

// Simulation-only hypothesis based on MAME's maccordyceps.cpp and capella.cpp.
// Call once per accepted word. No speculative reads, interrupts or cache hits.
struct Diagnostics {
    std::vector<uint32_t> data = std::vector<uint32_t>(32768);
    std::vector<uint8_t> tags = std::vector<uint8_t>(32768);
    uint32_t control = 0, control_b = 0;
    uint8_t volume = 0xee; // MAME's provisional power-on value

    bool access(uint32_t addr, bool write, unsigned be, uint32_t value, uint32_t &out) {
        out = 0;
        if (addr == 0x5ffffffc && !write) {
            out = 0xa55a2250;
            return true;
        }
        // PrimeTime III identification probe only. No FIFO or audio yet.
        if (addr == 0x50f14800 && be == 8 && !write) {
            out = 0xbb000000;
            return true;
        }
        if (addr == 0x50f14804 && be == 2) {
            if (write) volume = (value >> 8) & 0xee;
            out = uint32_t(volume) << 8;
            return true;
        }
        uint32_t masked = 0;
        for (unsigned i = 0; i < 4; ++i)
            if (be & (1u << i)) masked |= value & (0xffu << (8*i));
        // The ROM writes full words to the upper half of the control slot.
        // Assume replication for these writes, pending a hardware trace.
        if (addr >= 0x53000000 && addr < 0x53000008 && write) {
            control = control_b = 0;
            return true;
        }
        if (addr >= 0x53000008 && addr < 0x53000018) {
            auto &reg = addr < 0x53000010 ? control : control_b;
            if (write && ((addr & 4) ? (be & 1) : be == 15)) reg = masked & 31;
            if (addr & 4) out = reg;
            return true;
        }
        // A 32-bit diagnostic write is replicated on both halves of the
        // 64-bit SRAM word. The tag replaces only the low nibble on reads.
        const unsigned slot = (addr & 0x3ffff) >> 3;
        if ((addr >> 20) == 0x510) {
            if (write && (control & 3) == 2) data[slot] = masked;
            out = data[slot];
            return true;
        }
        if ((addr >> 20) == 0x520) {
            if (write && (control & 5) == 4)
                tags[slot] = masked & ((slot & 3) ? 15 : 7);
            out = data[slot];
            if (addr & 4) out = (out & ~15u) | tags[slot];
            return true;
        }
        return false;
    }
};
