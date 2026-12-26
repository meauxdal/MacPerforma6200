// Cold-reset integration test. Firmware and raw traces stay local.
#include "Vreset_top.h"
#include "diagnostics.h"
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <string>
#include <vector>

using Words = std::vector<uint32_t>;
constexpr uint32_t reset_pc = 0xfff00100;
constexpr unsigned rom_words = 1u << 20;
constexpr unsigned reset_word = (reset_pc >> 2) & (rom_words - 1);

static bool diagnostics_test() {
    Diagnostics d;
    uint32_t out;
    auto write = [&](uint32_t a, unsigned be, uint32_t x) {
        return d.access(a, true, be, x, out);
    };
    auto read = [&](uint32_t a, uint32_t expected) {
        return d.access(a, false, 15, 0, out) && out == expected;
    };
    constexpr unsigned ctrl = 0x5300000c, data = 0x51000000, tag = 0x52000000;
    return write(data, 15, 1) && read(data, 0) &&
           write(ctrl - 4, 15, 2) && read(ctrl, 2) &&
           write(data, 15, 0x12345678) && read(data + 0xc0004, 0x12345678) &&
           write(data + 12, 2, 0xffffffff) && read(data + 8, 0xff00) &&
           write(tag + 4, 1, 15) && read(tag + 4, 0x12345670) &&
           write(ctrl, 1, 4) && write(tag + 4, 1, 15) && write(tag + 12, 1, 15) &&
           read(tag + 0x40004, 0x12345677) && read(tag, 0x12345678) &&
           read(tag + 12, 0xff0f) && write(ctrl, 1, 7) &&
           write(data, 15, 0) && write(tag + 4, 1, 0) && read(tag + 4, 0x12345677) &&
           write(0x53000000, 15, 0) && read(ctrl, 0) && read(data, 0x12345678);
}

struct Run {
    std::vector<std::string> events;
    unsigned retired = 0;
    bool ok = false;
    std::string stop = "cycle limit";

    template<typename... Args>
    void log(unsigned cycle, const char *fmt, Args... args) {
        char line[200];
        std::snprintf(line, sizeof line, fmt, args...);
        events.push_back(std::to_string(cycle) + " " + line);
    }
};

static Run simulate(const Words &rom, bool synthetic) {
    Vreset_top t;
    Run r;
    Words ram(8u << 18);
    Diagnostics diag;
    unsigned stores = 0;
    bool via_probe = false;
    t.bus_ready = t.bus_error = t.tb_tick = 0;
    t.bus_rdata = 0;
    t.reset = 1;
    for (int i = 0; i < 8; ++i) {
        t.clk = 0; t.eval();
        t.clk = 1; t.eval();
    }
    t.reset = 0;
    for (unsigned c = 0; c < 100000; ++c) {
        t.clk = 0;
        t.tb_tick = (c % 8 == 7); // provisional bus/4
        t.bus_ready = t.bus_error = 0;
        t.eval();
        const bool overlay = t.overlay;
        const uint32_t addr = t.bus_addr;
        if (t.bus_valid) {
            const unsigned index = addr >> 2;
            t.bus_ready = c % 3 != 0;
            if (t.bus_rom) t.bus_rdata = rom[index & (rom_words - 1)];
            else if (t.bus_ram) t.bus_rdata = ram.at(index);
            else if (t.bus_ready) {
                via_probe = addr == 0x50f01e00 && t.bus_we && t.bus_be == 8 &&
                            (t.bus_wdata >> 24) == 0x20;
                t.bus_error = !diag.access(addr, t.bus_we, t.bus_be, t.bus_wdata, t.bus_rdata);
            }
            else t.bus_rdata = 0;
            t.eval();
            r.log(c, "%s %c addr=%08x be=%x data=%08x line=%u ready=%u error=%u",
                  t.bus_rom ? "ROM" : t.bus_ram ? "RAM" : "device", t.bus_we ? 'W' : 'R',
                  addr, unsigned(t.bus_be), t.bus_we ? t.bus_wdata : t.bus_rdata,
                  unsigned(t.bus_line), unsigned(t.bus_ready), unsigned(t.bus_error));
            if (t.bus_ready && t.bus_ram && t.bus_we) {
                ++stores;
                for (unsigned b = 0; b < 4; ++b) {
                    if (!(t.bus_be & (1u << b))) continue;
                    uint32_t mask = 0xffu << (8 * b);
                    ram[index] = (ram[index] & ~mask) | (t.bus_wdata & mask);
                }
            }
        }
        t.clk = 1; t.eval();
        if (overlay != t.overlay) r.log(c, "overlay=%u", unsigned(t.overlay));
        if (t.exception) {
            r.log(c, "exception SRR0=%08x SRR1=%08x MSR=%08x", t.srr0, t.srr1, t.msr);
            r.stop = "exception";
            break;
        }
        if (t.fault) {
            r.log(c, "fault addr=%08x we=%u be=%x line=%u", t.mem_addr << 2,
                  unsigned(t.mem_we), unsigned(t.mem_be), unsigned(t.mem_line));
            r.stop = "unsupported transaction";
            r.ok = !synthetic && !t.overlay && via_probe && r.retired == 154;
            if (r.ok) r.stop = "VIA1 write";
            break;
        }
        if (!t.trace_valid || !t.trace_last) continue;
        r.log(c, "retire pc=%08x insn=%08x", t.trace_pc, t.trace_insn);
        // The real reset vector branches over one word. Check the first
        // four retired instructions independently against image offsets.
        const unsigned offset = r.retired + (!synthetic && r.retired != 0);
        if ((synthetic || r.retired < 4) &&
            (t.trace_pc != reset_pc + offset * 4 || t.trace_insn != rom.at(reset_word + offset))) {
            r.stop = "unexpected retirement";
            break;
        }
        ++r.retired;
        if (t.trace_fold && r.retired < 1024) {
            r.log(c, "fold pc=%08x insn=%08x", t.trace_pc + 4, t.trace_fold_insn);
            ++r.retired;
        }
        if (synthetic && t.trace_pc == reset_pc + 8 * 4) {
            r.log(c, "r7=%08x ram=%08x stores=%u", uint32_t(t.trace_reg_val), ram[64], stores);
            r.ok = !t.overlay && stores == 3 && ram[64] == 0x12ab00ab &&
                   t.trace_reg_we && t.trace_reg_idx == 7 && uint32_t(t.trace_reg_val) == ram[64];
            r.stop = "RAM readback";
            break;
        }
        if (r.retired >= 1024) {
            r.stop = "retirement limit";
            break;
        }
    }
    t.final();
    return r;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    const bool synthetic = argc == 1;
    Words rom(rom_words);
    if (synthetic) {
        if (!diagnostics_test()) {
            std::fprintf(stderr, "Capella diagnostic test failed\n");
            return 1;
        }
        std::puts("Capella diagnostic windows PASS");
        const uint32_t program[] = {
            0x3c604100, 0x80830000, // lis r3,0x4100 ; lwz r4,0(r3) releases overlay
            0x3ca01234, 0x60a55678, // r5 = 0x12345678
            0x90a00100, 0x38c000ab, // stw r5,0x100(0) ; li r6,0xab
            0x98c00101, 0xb0c00102, // stb r6,0x101(0) ; sth r6,0x102(0)
            0x80e00100, 0x48000000  // lwz r7,0x100(0) ; b .
        };
        std::copy(std::begin(program), std::end(program), rom.begin() + reset_word);
    } else {
        std::ifstream input(argv[1], std::ios::binary);
        std::vector<unsigned char> bytes(rom_words * 4);
        if (argc != 2 || !input.read(reinterpret_cast<char *>(bytes.data()), bytes.size()) ||
            input.peek() != EOF) {
            std::fprintf(stderr, "Expected one 4 MiB ROM image\n");
            return 2;
        }
        for (size_t i = 0; i < bytes.size(); ++i)
            rom[i / 4] = (rom[i / 4] << 8) | bytes[i];
    }
    const Run a = simulate(rom, synthetic), b = simulate(rom, synthetic);
    bool same = a.events == b.events && a.stop == b.stop && a.retired == b.retired;
    for (size_t i = 0; i < a.events.size(); ++i)
        if (i < 16 || i + 64 >= a.events.size() || a.events[i].find(" device ") != std::string::npos ||
            a.events[i].find(" overlay=") != std::string::npos)
            std::puts(a.events[i].c_str());
    std::printf("%s stop=%s retired=%u repeat=%s\n", synthetic ? "synthetic" : "firmware",
                a.stop.c_str(), a.retired, same ? "identical" : "different");
    return same && a.ok && b.ok ? 0 : 1;
}
